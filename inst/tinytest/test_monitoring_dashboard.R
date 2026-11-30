library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# Monitoring dashboard, read-only (R/monitoring_dashboard.R; Phase 2
# slice 4a of docs/nih-dsm-monitoring-plan-design-2026-11-23.md).

ns <- asNamespace("zzedc")
if (!exists("monitoring_server", envir = ns)) {
  exit_file("monitoring dashboard not available")
}
for (fn in c("db_insert_user", "ensure_edc_users_table",
             "ensure_data_entries_table", "db_insert_data_entry",
             ".ri_definitions", ".ri_dashboard_data", ".ri_dashboard_studies",
             ".ri_sparkline", "monitoring_server", "monitoring_ui", "ri_run",
             "ri_breaches")) {
  assign(fn, get(fn, envir = ns))
}

old_key <- Sys.getenv("DB_ENCRYPTION_KEY")
old_db_path <- Sys.getenv("ZZEDC_DB_PATH", unset = NA_character_)
old_salt <- getOption("zzedc.auth_salt")
options(zzedc.auth_salt = "dashboard-test-salt")
cache <- get(".db_adapter_cache", envir = ns)
old_adapter <- cache$adapter

db <- tempfile(fileext = ".db")
Sys.setenv(ZZEDC_DB_PATH = db)
get_db_adapter(config = list(db_backend = "sqlite", sqlite = list(path = db)),
               force_new = TRUE)
init <- initialize_encrypted_database(db_path = db, overwrite = TRUE)
Sys.setenv(DB_ENCRYPTION_KEY = init$key)
stopifnot(isTRUE(init_audit_logging(db_path = db)$success))
stopifnot(isTRUE(init_electronic_signatures(db_path = db)$success))
stopifnot(isTRUE(init_version_control(db_path = db)$success))
stopifnot(isTRUE(init_data_correction(db_path = db)$success))
conn <- connect_encrypted_db(db_path = db)

.session <- function(role, username) {
  shiny::reactiveValues(authenticated = TRUE,
                        authentication_timestamp = Sys.time(),
                        user_id = paste0("U_", username), username = username,
                        full_name = username, role = role, site_id = NULL,
                        must_change_password = FALSE)
}

# ---------------------------------------------------------------------------
# Empty database
# ---------------------------------------------------------------------------

expect_equal(.ri_dashboard_studies(conn), character(0),
             info = "no plan tables: no studies, and no error")
html <- paste(as.character(monitoring_ui("mon")), collapse = "")
expect_true(grepl("mon-tiles", html) && grepl("mon-breaches", html),
            info = "the UI has the tiles and the breach table")
shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("Coordinator", "cal")), {
  expect_null(data(), info = "no plan recorded: no dashboard data")
  expect_true(grepl("No monitoring plan has been recorded",
                    as.character(output$summary$html)))
})
expect_false(DBI::dbExistsTable(conn, "ri_runs"),
             info = "viewing the dashboard creates no tables")

# ---------------------------------------------------------------------------
# A study with a plan
# ---------------------------------------------------------------------------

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
n_subj <- 0L
ins <- function(sbp, site) {
  n_subj <<- n_subj + 1L
  stopifnot(isTRUE(db_insert_data_entry(
    conn, sprintf("D-%02d", n_subj), "vitals", list(sbp = sbp),
    created_by = "coord1", is_complete = TRUE, site_id = site)$success))
}
for (i in 1:3) ins(120, "S01")
for (i in 1:2) ins(NA, "S02")

mfr <- function(...) {
  utils::modifyList(list(indicator = "missing_field_rate",
                         params = list(crf_code = "vitals", field = "sbp")),
                    list(...))
}
spec <- list(
  dsm_spec_version = 1L, study_id = "DB-2026", risk_tier = "moderate",
  interim_analyses = list(efficacy = FALSE, futility = FALSE),
  independent_monitor = list(type = "none"),
  review = list(report_frequency_months = 6L),
  risks = list(list(
    id = "dq", category = "data_quality", description = "Data quality",
    likelihood = "medium", impact = "medium", critical = TRUE,
    indicators = list(
      mfr(grain = "study", warning = 0.3, alert = 0.6),
      mfr(grain = "site", warning = 0.5, alert = 0.9),
      mfr(grain = "arm", warning = 0.5)))))
defs <- .ri_definitions(spec)
coord <- uid[["coord1"]]
pi <- uid[["pi1"]]
p <- dsm_import_spec(conn, spec, user_id = coord)$plan_id
stopifnot(!is.null(p))

expect_equal(.ri_dashboard_studies(conn), "DB-2026")
d0 <- .ri_dashboard_data(conn, "DB-2026")
expect_null(d0$plan, info = "a draft is not in effect")
expect_true(grepl("No monitoring-plan version is in effect", d0$warnings))
expect_equal(nrow(d0$history), 1L, info = "the draft's history is shown")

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

d1 <- .ri_dashboard_data(conn, "DB-2026")
expect_equal(d1$plan$version, 1L, info = "the version in effect")
expect_equal(d1$plan$report_frequency_months, 6L)
expect_null(d1$latest_run, info = "no runs yet")
expect_true(any(grepl("No risk indicator run", d1$warnings)))
expect_equal(d1$tiles$status, c("not_run", "not_run", "restricted"),
             info = "tiles come from the plan; the arm definition is restricted")

# ---------------------------------------------------------------------------
# Runs, including one for an earlier window end
# ---------------------------------------------------------------------------

run_now <- ri_run(conn, "DB-2026", user_id = coord)
stopifnot(run_now$success)
run_old <- ri_run(conn, "DB-2026", as_of = "2020-01-01 00:00:00",
                  user_id = coord)
stopifnot(run_old$success, run_old$run_id > run_now$run_id)

d2 <- .ri_dashboard_data(conn, "DB-2026")
expect_equal(d2$latest_run$run_id, run_now$run_id,
             info = "the latest run is chosen by as_of, not by run_id")
tl <- d2$tiles
site_tile <- tl[tl$def_key == defs[[2]]$def_key, ]
expect_equal(site_tile$status, "alert",
             info = "a site tile shows its worst site")
expect_equal(site_tile$worst_grain_key, "S02")
expect_equal(c(site_tile$numerator, site_tile$denominator), c(2, 2))
study_tile <- tl[tl$def_key == defs[[1]]$def_key, ]
expect_equal(c(study_tile$status, study_tile$value), c("warning", "0.4"))
expect_equal(length(study_tile$trend[[1]]), 2L,
             info = "one trend point per recent run")
expect_true(is.na(study_tile$trend[[1]][1]) &&
              study_tile$trend[[1]][2] == 0.4,
            info = "the trend is in as_of order, earliest first")
expect_equal(tl$status[3], "restricted",
             info = "arm results are never shown")
expect_equal(nrow(d2$breaches), 2L,
             info = "the study warning and the S02 alert are breaches")

# Escalation: three more missing at S02, study 5 of 8 = 0.625
for (i in 1:3) ins(NA, "S02")
Sys.sleep(1.1)
esc <- ri_run(conn, "DB-2026", user_id = coord)
stopifnot(esc$breaches_escalated == 1L)

# ---------------------------------------------------------------------------
# Overdue and stale warnings
# ---------------------------------------------------------------------------

d3 <- .ri_dashboard_data(conn, "DB-2026")
expect_false(any(d3$breaches$overdue), info = "nothing overdue today")
expect_equal(length(d3$warnings), 0L, info = "no warnings today")

later <- Sys.time() + as.difftime(20, units = "days")
d4 <- .ri_dashboard_data(conn, "DB-2026", now = later)
expect_true(all(d4$breaches$overdue),
            info = "both alert breaches are overdue after 20 days")
expect_true(any(grepl("2 alert breaches have been open longer than 14 days",
                      d4$warnings)))
b_study <- d4$breaches[d4$breaches$grain == "study", ]
b_site <- d4$breaches[d4$breaches$grain == "site", ]
parse_ts <- get(".ri_parse_ts", envir = ns)
expect_true(b_study$alert_since > parse_ts(b_study$opened_at),
            info = "an escalated breach is at alert from its escalation")
expect_equal(b_site$alert_since, parse_ts(b_site$opened_at),
             info = "a breach opened at alert is at alert from its opening")

old_opt <- options(zzedc.ri_alert_open_days = 30)
expect_false(any(.ri_dashboard_data(conn, "DB-2026", now = later)$
                   breaches$overdue),
             info = "the limit is an option")
options(old_opt)

d5 <- .ri_dashboard_data(conn, "DB-2026",
                         now = Sys.time() + as.difftime(40, units = "days"))
expect_true(any(grepl("The latest run is 4[0-9] days old", d5$warnings)),
            info = "a stale latest run is a warning")

# ---------------------------------------------------------------------------
# Trend lines
# ---------------------------------------------------------------------------

expect_null(.ri_sparkline(c(NA, 0.2)), info = "one value draws no line")
svg <- as.character(.ri_sparkline(c(0.1, NA, 0.3)))
expect_true(grepl("<polyline", svg) && grepl("trend over recent runs", svg))
expect_true(grepl("2.0,26.0", svg) && grepl("94.0,2.0", svg),
            info = "first and last points span the box; NA is skipped")

# ---------------------------------------------------------------------------
# The module
# ---------------------------------------------------------------------------

shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("Coordinator", "cal")), {
  expect_equal(study(), "DB-2026")
  expect_null(output$study_picker, info = "one study: no picker")
  summary_html <- as.character(output$summary$html)
  expect_true(grepl("Version 1", summary_html))
  expect_true(grepl("Open at alert", summary_html))
  tiles_html <- as.character(output$tiles$html)
  expect_true(grepl("dq: missing_field_rate \\(site\\)", tiles_html),
              info = "a tile per definition")
  expect_true(grepl("worst site: S02", tiles_html))
  expect_true(grepl("Restricted", tiles_html),
              info = "the arm definition is shown as restricted")
  expect_true(grepl("<polyline", tiles_html), info = "tiles have trends")
  session$setInputs(show_closed = FALSE)
  rows <- breach_rows()
  expect_equal(nrow(rows), 2L, info = "the breach table lists open breaches")
  expect_equal(sort(rows$Where), c("S02", "study"))
  expect_true(all(rows$Severity == "alert"))
  hist <- history_rows()
  expect_equal(nrow(hist), 6L, info = "every lifecycle event is listed")
  expect_true(all(hist$By %in% c("coord1", "pi1")),
              info = "events show usernames, not internal user ids")
  expect_equal(hist$Signature[hist$To == "signed"], code)
})

us <- .session("Coordinator", "cal")
shiny::testServer(monitoring_server, args = list(db_pool = conn,
                                                 user_session = us), {
  us$authenticated <- FALSE
  session$flushReact()
  expect_error(data(), info = "nothing is read after sign-out")
})

expect_true(isTRUE(verify_audit_integrity(db_path = db)$valid),
            info = "audit chain verifies")

DBI::dbDisconnect(conn)
unlink(db)
cache$adapter <- old_adapter
options(zzedc.auth_salt = old_salt)
if (is.na(old_db_path)) {
  Sys.unsetenv("ZZEDC_DB_PATH")
} else {
  Sys.setenv(ZZEDC_DB_PATH = old_db_path)
}
if (nzchar(old_key)) {
  Sys.setenv(DB_ENCRYPTION_KEY = old_key)
} else {
  Sys.unsetenv("DB_ENCRYPTION_KEY")
}
