library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# Risk indicators, Phase 2 slice 3 (R/risk_indicators.R, R/dsm_plan.R):
# registry checks in dsm_validate_spec(), grains, and the built-ins
# audit_integrity, security_check, and unblinding_events.

ns <- asNamespace("zzedc")
if (!exists(".ri_unblinding_events", envir = ns)) {
  exit_file("slice 3 built-ins not available")
}
for (fn in c("db_insert_user", "ensure_edc_users_table",
             "ensure_data_entries_table", "db_insert_data_entry",
             ".ri_definitions", ".ri_registry_env", ".append_audit_record",
             ".with_db_transaction", "ri_register", "ri_registry", "ri_run")) {
  assign(fn, get(fn, envir = ns))
}

# ---------------------------------------------------------------------------
# Registry and grains
# ---------------------------------------------------------------------------

reg <- ri_registry()
expect_true(all(c("audit_integrity", "security_check", "unblinding_events")
                %in% reg$name), info = "the slice 3 built-ins are registered")
expect_equal(reg$grains[reg$name == "audit_integrity"], "study",
             info = "audit_integrity is study-level only")
expect_equal(reg$grains[reg$name == "unblinding_events"], "study, site")
expect_error(ri_register("bad_grain", function(conn, study_id, window_start,
                         window_end, grain, params) NULL,
                         category = "other", description = "x",
                         grains = "arm"),
             pattern = "grains", info = "arm is never a registrable grain")

ri_register("lower_is_worse", function(conn, study_id, window_start,
                                       window_end, grain, params) {
  data.frame(grain_key = "study", numerator = 1, denominator = 1, value = 1)
}, category = "other", direction = "lower_worse",
description = "Test type, lower is worse", replace = TRUE)

# ---------------------------------------------------------------------------
# Spec validation against the registry
# ---------------------------------------------------------------------------

spec_with <- function(indicators, stopping_rules = NULL) {
  s <- list(
    dsm_spec_version = 1L, study_id = "RB-2026", risk_tier = "moderate",
    interim_analyses = list(efficacy = FALSE, futility = FALSE),
    independent_monitor = list(type = "none"),
    review = list(report_frequency_months = 6L),
    risks = list(list(id = "r1", category = "data_quality",
                      description = "Risk", likelihood = "medium",
                      impact = "medium", critical = TRUE,
                      indicators = indicators)))
  if (!is.null(stopping_rules)) s$stopping_rules <- stopping_rules
  s
}

v <- dsm_validate_spec(spec_with(list(
  list(indicator = "sae_rate", grain = "study", warning = 0.1))))
expect_true(v$success, info = "an unregistered type does not block a plan")
expect_equal(nrow(v$warnings), 1L, info = "but it is a warning")
expect_true(grepl("not a registered indicator type", v$warnings$message))
expect_equal(v$warnings$path, "risks[1].indicators[1].indicator")

v <- dsm_validate_spec(spec_with(list(
  list(indicator = "correction_rate", warning = 0.5, alert = 0.2))))
expect_false(v$success, info = "higher_worse: alert below warning")
expect_true(grepl("at least the warning", v$problems$message))

v <- dsm_validate_spec(spec_with(list(
  list(indicator = "lower_is_worse", warning = 0.5, alert = 0.8))))
expect_false(v$success, info = "lower_worse: alert above warning")
expect_true(grepl("at most the warning", v$problems$message))
expect_true(dsm_validate_spec(spec_with(list(
  list(indicator = "lower_is_worse", warning = 0.8, alert = 0.5))))$success,
  info = "lower_worse: alert below warning is valid")
expect_true(dsm_validate_spec(spec_with(list(
  list(indicator = "correction_rate", warning = 0.2, alert = 0.2))))$success,
  info = "equal thresholds are allowed")

v <- dsm_validate_spec(spec_with(list(
  list(indicator = "audit_integrity", grain = "site", alert = 1))))
expect_false(v$success, info = "a grain the type cannot compute")
expect_true(grepl("only by study", v$problems$message))
v <- dsm_validate_spec(spec_with(list(
  list(indicator = "audit_integrity", grain = "arm", alert = 1))))
expect_true(v$success,
            info = "arm grain is restricted, not a registry problem")
expect_equal(nrow(v$warnings), 0L)

# ---------------------------------------------------------------------------
# A study database
# ---------------------------------------------------------------------------

old_key <- Sys.getenv("DB_ENCRYPTION_KEY")
old_salt <- getOption("zzedc.auth_salt")
options(zzedc.auth_salt = "ri-builtin-test-salt")
cache <- get(".db_adapter_cache", envir = ns)
old_adapter <- cache$adapter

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
pw_hash <- function(u) {
  digest::digest(paste0("pw-", u, resolve_auth_salt()), algo = "sha256")
}
for (u in list(c("pi1", "PI"), c("coord1", "Coordinator"))) {
  db_insert_user(conn, username = u[1], password_hash = pw_hash(u[1]),
                 full_name = u[1], email = paste0(u[1], "@example.org"),
                 role = u[2], active = TRUE, created_by = "setup")
}
uid <- DBI::dbGetQuery(conn, "SELECT user_id, username FROM edc_users")
uid <- stats::setNames(uid$user_id, uid$username)
ensure_data_entries_table(conn)
stopifnot(isTRUE(add_site(conn, "S01", "One", "setup")$success))
stopifnot(isTRUE(add_site(conn, "S02", "Two", "setup")$success))
for (s in list(c("U-1", "S01"), c("U-2", "S01"), c("U-3", "S02"))) {
  stopifnot(isTRUE(db_insert_data_entry(conn, s[1], "vitals",
                                        list(sbp = 120), created_by = "coord1",
                                        is_complete = TRUE,
                                        site_id = s[2])$success))
}

# Randomization rows are a fixture here; the randomization functions
# are tested in their own files.
DBI::dbExecute(conn, "
  CREATE TABLE randomization_history (
    history_id INTEGER PRIMARY KEY, study_id TEXT NOT NULL,
    arrival_order INTEGER NOT NULL, subject_id TEXT NOT NULL,
    covariates_json TEXT, arm INTEGER NOT NULL,
    randomized_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP, randomized_by TEXT)
")
for (i in 1:3) {
  DBI::dbExecute(conn, "
    INSERT INTO randomization_history (study_id, arrival_order, subject_id,
                                       arm)
    VALUES ('RB-2026', ?, ?, 1)
  ", params = list(i, sprintf("U-%d", i)))
}
audit <- function(event_type, record_id, details) {
  .with_db_transaction(conn, function(c) {
    .append_audit_record(c, event_type = event_type, table_name = "x",
                         record_id = record_id, operation = "fixture",
                         details = details, user_id = "system")
  })
}
audit("EMERGENCY_UNBLIND", "U-1", "{}")
audit("EMERGENCY_UNBLIND", "U-3", "{}")

spec <- spec_with(list(
  list(indicator = "audit_integrity", grain = "study", alert = 1),
  list(indicator = "security_check", grain = "study", alert = 1),
  list(indicator = "unblinding_events", grain = "site", window_days = 30L,
       warning = 1, alert = 2),
  list(indicator = "unblinding_events", grain = "study", warning = 1,
       alert = 2)))
defs <- .ri_definitions(spec)
coord <- uid[["coord1"]]
pi <- uid[["pi1"]]
p <- dsm_import_spec(conn, spec, user_id = coord)$plan_id
stopifnot(!is.null(p))
stopifnot(dsm_transition(conn, p, "internal_review", coord)$success)
code <- apply_electronic_signature(
  table_name = "dsm_plan_versions", record_id = as.character(p),
  signer_user_id = pi, signer_full_name = "pi1",
  signature_meaning = "APPROVED_BY", password = "pw-pi1",
  password_hash = pw_hash("pi1"), db_path = db)$signature_code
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

pick <- function(res, k) res[res$def_key == defs[[k]]$def_key, ]

# ---------------------------------------------------------------------------
# Runs
# ---------------------------------------------------------------------------

run <- ri_run(conn, "RB-2026", user_id = "coord1")
expect_true(run$success, info = run$error %||% "")
expect_equal(run$status, "completed", info = "no indicator errors")
res <- run$results

ai <- pick(res, 1)
expect_equal(c(ai$value, ai$status), c("0", "within"),
             info = "an intact audit chain is 0, within")

sc <- pick(res, 2)
expect_equal(sc$status, "insufficient",
             info = "no compliance check recorded is insufficient")

ub <- pick(res, 3)
expect_equal(ub$grain_key, c("S01", "S02"), info = "one row per site")
expect_equal(ub$numerator, c(1, 1), info = "one unblinding at each site")
expect_equal(ub$denominator, c(2, 1), info = "randomized subjects per site")
expect_equal(ub$value, c(1, 1), info = "the value is a count, not a rate")
expect_equal(ub$status, c("warning", "warning"))
ubs <- pick(res, 4)
expect_equal(c(ubs$numerator, ubs$denominator, ubs$value), c(2, 3, 2),
             info = "study: two unblindings among three randomized")
expect_equal(ubs$status, "alert", info = "two unblindings reach the alert")

early <- ri_run(conn, "RB-2026", as_of = "2020-01-01 00:00:00",
                user_id = "coord1")
eu <- pick(early$results, 3)
expect_equal(eu$status, "insufficient",
             info = "before any randomization or unblinding there is no data")

# A compliance check that found plaintext storage
audit("COMPLIANCE_CHECK", NA_character_,
      '{"at_rest":"yes","profile":"standard"}')
audit("COMPLIANCE_CHECK", NA_character_,
      '{"at_rest":"no","profile":"development"}')
sc2 <- pick(ri_run(conn, "RB-2026", user_id = "coord1")$results, 2)
expect_equal(c(sc2$value, sc2$status), c("1", "alert"),
             info = "the latest check, not any earlier one, is used")

# A broken audit chain. The append-only trigger is dropped only to
# simulate tampering below the application.
DBI::dbExecute(conn, "DROP TRIGGER IF EXISTS zzedc_audit_log_no_update")
DBI::dbExecute(conn, "UPDATE audit_log SET operation = 'tampered'
                      WHERE audit_id = (SELECT MIN(audit_id) FROM audit_log)")
ai2 <- pick(ri_run(conn, "RB-2026", user_id = "coord1")$results, 1)
expect_equal(c(ai2$value, ai2$status), c("1", "alert"),
             info = "a failed chain verification is 1, an alert")

DBI::dbDisconnect(conn)
unlink(db)
cache$adapter <- old_adapter
rm(list = "lower_is_worse", envir = .ri_registry_env)
options(zzedc.auth_salt = old_salt)
if (nzchar(old_key)) {
  Sys.setenv(DB_ENCRYPTION_KEY = old_key)
} else {
  Sys.unsetenv("DB_ENCRYPTION_KEY")
}
