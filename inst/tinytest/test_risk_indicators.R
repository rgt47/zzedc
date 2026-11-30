library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# Risk indicator engine, Phase 2 slice 1 (R/risk_indicators.R; design
# docs/nih-dsm-monitoring-plan-design-2026-11-23.md, Section 7).

ns <- asNamespace("zzedc")
if (!exists("ri_run", envir = ns)) exit_file("risk indicator engine not available")
for (fn in c("db_insert_user", "ensure_edc_users_table",
             "ensure_data_entries_table", "db_insert_data_entry",
             ".ri_status", ".ri_definitions", ".ri_registry_env",
             "ri_register", "ri_registry", "ri_run", "ri_results",
             "ri_runs")) {
  assign(fn, get(fn, envir = ns))
}

old_key <- Sys.getenv("DB_ENCRYPTION_KEY")
old_salt <- getOption("zzedc.auth_salt")
options(zzedc.auth_salt = "ri-test-salt")
cache <- get(".db_adapter_cache", envir = ns)
old_adapter <- cache$adapter

# ---------------------------------------------------------------------------
# Registry
# ---------------------------------------------------------------------------

reg <- ri_registry()
expect_true(all(c("missing_field_rate", "correction_rate") %in% reg$name),
            info = "the built-in types are registered")
expect_equal(reg$direction[reg$name == "missing_field_rate"], "higher_worse",
             info = "a built-in carries its direction")
expect_error(ri_register("missing_field_rate", function(conn, study_id,
                         window_start, window_end, grain, params) NULL,
                         category = "data_quality", description = "x"),
             pattern = "already registered",
             info = "a registered name is not silently replaced")
expect_error(ri_register("bad_fun", function(conn) NULL,
                         category = "data_quality", description = "x"),
             pattern = "must take the arguments",
             info = "a computation with the wrong arguments is refused")
expect_error(ri_register("bad_cat", function(conn, study_id, window_start,
                         window_end, grain, params) NULL,
                         category = "budget", description = "x"),
             pattern = "category", info = "an unknown category is refused")

# ---------------------------------------------------------------------------
# Thresholds
# ---------------------------------------------------------------------------

expect_equal(.ri_status(0.10, 50, NULL, 0.10, 0.20, "higher_worse"),
             "warning", info = "a value on the warning threshold is a warning")
expect_equal(.ri_status(0.20, 50, NULL, 0.10, 0.20, "higher_worse"),
             "alert", info = "a value on the alert threshold is an alert")
expect_equal(.ri_status(0.09, 50, NULL, 0.10, 0.20, "higher_worse"),
             "within", info = "below both thresholds is within")
expect_equal(.ri_status(0.80, 50, NULL, 0.90, 0.80, "lower_worse"),
             "alert", info = "lower_worse: at the alert threshold is an alert")
expect_equal(.ri_status(0.85, 50, NULL, 0.90, 0.80, "lower_worse"),
             "warning", info = "lower_worse: between thresholds is a warning")
expect_equal(.ri_status(0.95, 50, NULL, 0.90, 0.80, "lower_worse"),
             "within", info = "lower_worse: above both is within")
expect_equal(.ri_status(0.90, 9, 10, 0.10, 0.20, "higher_worse"),
             "insufficient", info = "below the minimum denominator")
expect_equal(.ri_status(NA, 0, NULL, 0.10, 0.20, "higher_worse"),
             "insufficient", info = "no value is insufficient")
expect_equal(.ri_status(0.15, 50, NULL, NULL, 0.20, "higher_worse"),
             "within", info = "a missing warning threshold is skipped")

# ---------------------------------------------------------------------------
# Definition keys
# ---------------------------------------------------------------------------

.ind <- function(...) {
  utils::modifyList(list(indicator = "missing_field_rate", grain = "site",
                         window_days = 30L, warning = 0.2, alert = 0.5,
                         params = list(crf_code = "vitals", field = "sbp")),
                    list(...))
}
.spec_with <- function(indicators) {
  list(
    dsm_spec_version = 1L, study_id = "RI-2026", risk_tier = "moderate",
    interim_analyses = list(efficacy = FALSE, futility = FALSE),
    independent_monitor = list(type = "none"),
    review = list(report_frequency_months = 6L),
    risks = list(list(id = "dq", category = "data_quality",
                      description = "Data quality", likelihood = "medium",
                      impact = "medium", critical = TRUE,
                      indicators = indicators))
  )
}
k1 <- .ri_definitions(.spec_with(list(.ind())))[[1]]$def_key
k2 <- .ri_definitions(.spec_with(list(.ind(warning = 0.3, alert = 0.6))))[[1]]$def_key
k3 <- .ri_definitions(.spec_with(list(.ind(window_days = 60L))))[[1]]$def_key
expect_identical(k1, k2,
                 info = "changing only a threshold keeps the definition key")
expect_false(identical(k1, k3), info = "changing the window changes the key")
dd <- .ri_definitions(.spec_with(list(.ind(), .ind())))
expect_true(dd[[2]]$duplicate && !dd[[1]]$duplicate,
            info = "a repeated definition is marked as a duplicate")

# ---------------------------------------------------------------------------
# A study database with entries, sites, and a plan in effect
# ---------------------------------------------------------------------------

db <- tempfile(fileext = ".db")
get_db_adapter(config = list(db_backend = "sqlite", sqlite = list(path = db)),
               force_new = TRUE)
init <- initialize_encrypted_database(db_path = db, overwrite = TRUE)
Sys.setenv(DB_ENCRYPTION_KEY = init$key)
stopifnot(isTRUE(init_audit_logging(db_path = db)$success))
stopifnot(isTRUE(init_electronic_signatures(db_path = db)$success))
stopifnot(isTRUE(init_version_control(db_path = db)$success))
stopifnot(isTRUE(init_data_correction(db_path = db)$success))
conn <- connect_encrypted_db(db_path = db)
ensure_edc_users_table(conn)
for (u in list(c("pi1", "PI"), c("coord1", "Coordinator"))) {
  db_insert_user(conn, username = u[1],
                 password_hash = digest::digest(
                   paste0("pw-", u[1], resolve_auth_salt()), algo = "sha256"),
                 full_name = u[1], email = paste0(u[1], "@example.org"),
                 role = u[2], active = TRUE, created_by = "setup")
}
uid <- DBI::dbGetQuery(conn, "SELECT user_id, username FROM edc_users")
uid <- stats::setNames(uid$user_id, uid$username)
ensure_data_entries_table(conn)
stopifnot(isTRUE(add_site(conn, "S01", "One", "setup")$success))
stopifnot(isTRUE(add_site(conn, "S02", "Two", "setup")$success))

ins <- function(subject, data, site = NULL, complete = TRUE, group = NULL,
                user = "coord1") {
  r <- db_insert_data_entry(conn, subject, "vitals", data, created_by = user,
                            is_complete = complete, dde_group_id = group,
                            site_id = site)
  stopifnot(isTRUE(r$success))
  r$entry_id
}
# S01: A-1 (sbp present), A-4 (DDE pair, sbp present in the first entry)
# S02: A-2 (sbp blank), A-5 (sbp missing)
# No site: B-9 (sbp NA), enrolled and then its site cleared
e_a1 <- ins("A-1", list(sbp = 120), site = "S01")
ins("A-2", list(sbp = ""), site = "S02")
ins("A-3", list(sbp = NA), site = "S02", complete = FALSE)
ins("A-4", list(sbp = 110), site = "S01", group = "G1")
ins("A-4", list(sbp = NA), group = "G1", user = "pi1")
ins("A-5", list(hr = 70), site = "S02")
ins("B-9", list(sbp = NA), site = "S01")
DBI::dbExecute(conn, "UPDATE subjects SET site_id = NULL WHERE subject_id = 'B-9'")
# An old entry, outside a 30-day window
e_old <- ins("A-6", list(sbp = NA), site = "S01")
DBI::dbExecute(conn, "UPDATE data_entries SET created_date = '2020-01-01 00:00:00'
                      WHERE entry_id = ?", params = list(e_old))

# One applied correction, to A-1's entry
cr <- create_correction_request("data_entries", e_a1, "sbp", "120", "125",
                                "TRANSCRIPTION_ERROR", reason_details = "x",
                                requested_by = "coord1", db_path = db)
approve_correction(cr$request_id, reviewed_by = "dm", db_path = db)
stopifnot(isTRUE(apply_correction(cr$request_id, "dm", db_path = db)$success))

# A custom type that fails, to check that the run continues
ri_register("always_fails", function(conn, study_id, window_start,
                                     window_end, grain, params) {
  stop("deliberate failure")
}, category = "other", description = "Test type that errors", replace = TRUE)

spec <- .spec_with(list(
  .ind(),
  .ind(grain = "study", window_days = NULL, warning = 0.4, alert = 0.6,
       min_denominator = 3L),
  list(indicator = "correction_rate", grain = "study", window_days = 30L,
       warning = 0.1, alert = 0.5),
  list(indicator = "missing_field_rate", grain = "arm", warning = 0.2,
       params = list(crf_code = "vitals", field = "sbp")),
  list(indicator = "sae_rate", grain = "study", warning = 0.1),
  list(indicator = "always_fails", grain = "study", warning = 0.1)
))

expect_false(ri_run(conn, "RI-2026", user_id = "coord1")$success,
             info = "no run without a plan in effect")

coord <- uid[["coord1"]]
pi <- uid[["pi1"]]
p <- dsm_import_spec(conn, spec, user_id = coord)$plan_id
stopifnot(dsm_transition(conn, p, "internal_review", coord)$success)
code <- apply_electronic_signature(
  table_name = "dsm_plan_versions", record_id = as.character(p),
  signer_user_id = pi, signer_full_name = "pi1",
  signature_meaning = "APPROVED_BY", password = "pw-pi1",
  password_hash = digest::digest(paste0("pw-pi1", resolve_auth_salt()),
                                 algo = "sha256"),
  db_path = db)$signature_code
stopifnot(dsm_transition(conn, p, "signed", pi, signature_code = code)$success)
stopifnot(dsm_transition(conn, p, "submitted", coord,
                         effective_date = "2026-10-01",
                         as_of = "2026-10-02")$success)
stopifnot(dsm_record_ico_decision(conn, p, "approved", "2026-10-10",
                                  user_id = coord, document_ref = "letter",
                                  as_of = "2026-10-12")$success)
stopifnot(dsm_transition(conn, p, "in_effect", coord,
                         effective_date = "2026-10-15",
                         as_of = "2026-10-15")$success)
stopifnot(!is.null(dsm_plan_in_effect(conn, "RI-2026")))

# ---------------------------------------------------------------------------
# A run
# ---------------------------------------------------------------------------

head_before <- DBI::dbGetQuery(conn, "SELECT MAX(audit_id) AS id FROM audit_log")$id
run <- ri_run(conn, "RI-2026", user_id = "coord1")
expect_true(run$success, info = run$error %||% "")
expect_equal(run$status, "completed_with_errors",
             info = "the run completes, with errors recorded")
res <- run$results

site_rows <- res[res$def_key == .ri_definitions(spec)[[1]]$def_key, ]
expect_equal(sort(site_rows$grain_key), c("(no site)", "S01", "S02"),
             info = "one row per site, plus entries with no site")
by_key <- function(k) site_rows[site_rows$grain_key == k, ]
expect_equal(c(by_key("S01")$numerator, by_key("S01")$denominator), c(0, 2),
             info = "S01: A-1 and the first entry of A-4's pair, none missing")
expect_equal(c(by_key("S02")$numerator, by_key("S02")$denominator), c(2, 2),
             info = "S02: blank and absent both count as missing; drafts excluded")
expect_equal(c(by_key("(no site)")$numerator, by_key("(no site)")$denominator),
             c(1, 1), info = "the subject with no site is kept, not dropped")
expect_equal(by_key("S02")$status, "alert", info = "S02 at 100% is an alert")
expect_equal(by_key("S01")$status, "within", info = "S01 at 0% is within")

study_row <- res[res$def_key == .ri_definitions(spec)[[2]]$def_key, ]
expect_equal(c(study_row$numerator, study_row$denominator), c(4, 6),
             info = paste("cumulative: the old entry is counted, and site",
                          "rows of the windowed definition sum to 3 of 5"))
expect_equal(sum(site_rows$denominator), 5,
             info = "the 30-day window excludes the old entry")
expect_equal(study_row$status, "alert",
             info = "4 of 6 (0.667) is at or beyond the 0.6 alert")
expect_true(is.na(study_row$window_start), info = "cumulative has no start")

corr <- res[res$ri_type == "correction_rate", ]
expect_equal(c(corr$numerator, corr$denominator), c(1, 5),
             info = "one applied correction over five entries in the window")
expect_equal(corr$status, "warning",
             info = "0.2 is past the 0.1 warning and below the 0.5 alert")

expect_equal(nrow(res[res$grain == "arm", ]), 0L,
             info = "arm-grain definitions are not computed or stored")
unreg <- res[res$ri_type == "sae_rate", ]
expect_equal(unreg$status, "error", info = "an unregistered type is an error")
expect_true(grepl("not registered", unreg$message))
fails <- res[res$ri_type == "always_fails", ]
expect_equal(fails$status, "error", info = "a failing computation is an error")
expect_true(grepl("deliberate failure", fails$message),
            info = "the error message is kept")

rr <- ri_runs(conn, "RI-2026")
expect_equal(nrow(rr), 1L, info = "one run recorded")
expect_equal(c(rr$n_definitions, rr$n_errors, rr$n_restricted), c(6L, 2L, 1L),
             info = "the run counts definitions, errors, and restricted")
expect_equal(rr$audit_head_id, head_before,
             info = "the run records the audit head it started from")
expect_equal(rr$plan_id, p, info = "the run records the plan version")

ev <- DBI::dbGetQuery(conn, "SELECT record_id, user_id, details FROM audit_log
                             WHERE event_type = 'RISK_INDICATOR_RUN'")
expect_equal(nrow(ev), 1L, info = "the run is audited once")
expect_equal(ev$record_id, as.character(run$run_id))
expect_true(isTRUE(verify_audit_integrity(db_path = db)$valid),
            info = "the audit chain verifies after the run")

# Results are aggregates only: no field values are stored
expect_false(any(grepl("120|125|110", unlist(res[, c("grain_key", "message")]))),
             info = "no participant field values appear in the results")

# ---------------------------------------------------------------------------
# A run as of an earlier time
# ---------------------------------------------------------------------------

early <- ri_run(conn, "RI-2026", as_of = "2020-01-15 00:00:00",
                user_id = "coord1")
expect_true(early$success, info = early$error %||% "")
er <- early$results
er_study <- er[er$def_key == .ri_definitions(spec)[[2]]$def_key, ]
expect_equal(c(er_study$numerator, er_study$denominator), c(1, 1),
             info = "as_of excludes entries created later")
expect_equal(er_study$status, "insufficient",
             info = "1 entry is below the minimum denominator of 3")
er_site <- er[er$def_key == .ri_definitions(spec)[[1]]$def_key, ]
expect_equal(c(er_site$grain_key, er_site$numerator, er_site$denominator),
             c("S01", "1", "1"),
             info = "the 30-day window before as_of holds only the old entry")

empty <- ri_run(conn, "RI-2026", as_of = "2019-06-01 00:00:00",
                user_id = "coord1")
em <- empty$results
em_site <- em[em$def_key == .ri_definitions(spec)[[1]]$def_key, ]
expect_equal(em_site$status, "insufficient",
             info = "a window with no entries is insufficient, not an error")
expect_equal(em_site$message, "no data in the window")

DBI::dbDisconnect(conn)
unlink(db)
cache$adapter <- old_adapter
rm(list = "always_fails", envir = .ri_registry_env)
options(zzedc.auth_salt = old_salt)
if (nzchar(old_key)) {
  Sys.setenv(DB_ENCRYPTION_KEY = old_key)
} else {
  Sys.unsetenv("DB_ENCRYPTION_KEY")
}
