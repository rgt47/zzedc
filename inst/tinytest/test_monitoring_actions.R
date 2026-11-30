library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# Monitoring dashboard actions (R/monitoring_dashboard.R, Phase 2
# slice 4b): run now, breach review, and the signed close.

ns <- asNamespace("zzedc")
if (!exists(".ri_breach_move_check", envir = ns)) {
  exit_file("monitoring dashboard actions not available")
}
for (fn in c("db_insert_user", "ensure_edc_users_table",
             "ensure_data_entries_table", "db_insert_data_entry",
             "monitoring_server", "ri_breaches", "ri_breach_events",
             "ri_breach_update", "ri_runs", ".ri_breach_move_check")) {
  assign(fn, get(fn, envir = ns))
}

old_key <- Sys.getenv("DB_ENCRYPTION_KEY")
old_db_path <- Sys.getenv("ZZEDC_DB_PATH", unset = NA_character_)
old_salt <- getOption("zzedc.auth_salt")
options(zzedc.auth_salt = "actions-test-salt")
cache <- get(".db_adapter_cache", envir = ns)
old_adapter <- cache$adapter

db <- tempfile(fileext = ".db")
# Signatures and denied-action records use the default database.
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
ensure_edc_users_table(conn)
pw_hash <- function(u) {
  digest::digest(paste0("pw-", u, resolve_auth_salt()), algo = "sha256")
}
for (u in list(c("pi1", "PI"), c("coord1", "Coordinator"),
               c("dm1", "Data Manager"))) {
  db_insert_user(conn, username = u[1], password_hash = pw_hash(u[1]),
                 full_name = paste("User", u[1]),
                 email = paste0(u[1], "@example.org"), role = u[2],
                 active = TRUE, created_by = "setup")
}
users <- DBI::dbGetQuery(conn, "SELECT user_id, username, role FROM edc_users")
uid <- stats::setNames(users$user_id, users$username)
.session <- function(username) {
  shiny::reactiveValues(
    authenticated = TRUE, authentication_timestamp = Sys.time(),
    user_id = uid[[username]], username = username, full_name = username,
    role = users$role[users$username == username], site_id = NULL,
    must_change_password = FALSE)
}

ensure_data_entries_table(conn)
stopifnot(isTRUE(add_site(conn, "S01", "One", "setup")$success))
stopifnot(isTRUE(add_site(conn, "S02", "Two", "setup")$success))
n_subj <- 0L
ins <- function(sbp, site) {
  n_subj <<- n_subj + 1L
  stopifnot(isTRUE(db_insert_data_entry(
    conn, sprintf("M-%02d", n_subj), "vitals", list(sbp = sbp),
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
  dsm_spec_version = 1L, study_id = "ACT-2026", risk_tier = "moderate",
  interim_analyses = list(efficacy = FALSE, futility = FALSE),
  independent_monitor = list(type = "none"),
  review = list(report_frequency_months = 6L),
  risks = list(list(
    id = "dq", category = "data_quality", description = "Data quality",
    likelihood = "medium", impact = "medium", critical = TRUE,
    indicators = list(
      mfr(grain = "study", warning = 0.3, alert = 0.6,
          review_role = "Data Manager"),
      mfr(grain = "site", warning = 0.5, alert = 0.9)))))
p <- dsm_import_spec(conn, spec, user_id = uid[["coord1"]])$plan_id
stopifnot(!is.null(p))
stopifnot(dsm_transition(conn, p, "internal_review", uid[["coord1"]])$success)
code <- apply_electronic_signature(
  table_name = "dsm_plan_versions", record_id = as.character(p),
  signer_user_id = uid[["pi1"]], signer_full_name = "pi1",
  signature_meaning = "APPROVED_BY", password = "pw-pi1",
  password_hash = pw_hash("pi1"), db_path = db)$signature_code
stopifnot(dsm_transition(conn, p, "signed", uid[["pi1"]],
                         signature_code = code)$success)
stopifnot(dsm_transition(conn, p, "submitted", uid[["coord1"]],
                         effective_date = "2026-10-01",
                         as_of = "2026-10-02")$success)
stopifnot(dsm_record_ico_decision(conn, p, "approved", "2026-10-10",
                                  user_id = uid[["coord1"]],
                                  document_ref = "letter",
                                  as_of = "2026-10-12")$success)
stopifnot(dsm_transition(conn, p, "in_effect", uid[["coord1"]],
                         effective_date = "2026-10-15",
                         as_of = "2026-10-15")$success)

n_q <- function(sql) DBI::dbGetQuery(conn, sql)$n
n_sigs <- function() n_q("SELECT COUNT(*) AS n FROM electronic_signatures
                          WHERE table_name = 'ri_breaches'")
state_of <- function(id) {
  b <- ri_breaches(conn, "ACT-2026")
  b$state[b$breach_id == id]
}

# ---------------------------------------------------------------------------
# Run now
# ---------------------------------------------------------------------------

shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("coord1")), {
  session$setInputs(run_now = 1)
})
expect_equal(nrow(ri_runs(conn, "ACT-2026")), 0L,
             info = "a Coordinator cannot run the indicators")
expect_true(n_q("SELECT COUNT(*) AS n FROM audit_log WHERE event_type =
                 'ACCESS' AND operation = 'DENIED'
                 AND details LIKE '%run risk indicators%'") >= 1,
            info = "the refused run is audited")

shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("dm1")), {
  session$setInputs(run_now = 1)
  expect_equal(nrow(data()$breaches), 2L,
               info = "the dashboard shows the breaches the run opened")
})
runs <- ri_runs(conn, "ACT-2026")
expect_equal(nrow(runs), 1L, info = "a Data Manager runs the indicators")
expect_equal(runs$started_by, uid[["dm1"]],
             info = "the run records the user id, not the username")
run_audit <- DBI::dbGetQuery(conn, "SELECT user_id, session_id FROM audit_log
                                    WHERE event_type = 'RISK_INDICATOR_RUN'")
expect_equal(run_audit$user_id, uid[["dm1"]])
expect_false(is.na(run_audit$session_id),
             info = "the run's audit record carries the session token")

br <- ri_breaches(conn, "ACT-2026")
study_id_b <- br$breach_id[br$grain == "study"]
site_id_b <- br$breach_id[br$grain == "site"]

# ---------------------------------------------------------------------------
# Review
# ---------------------------------------------------------------------------

row_of <- function(rows, id) which(rows$Breach == id)

shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("coord1")), {
  session$setInputs(show_closed = FALSE)
  session$setInputs(breaches_rows_selected = row_of(breach_rows(), study_id_b))
  expect_equal(selected_breach()$Breach, study_id_b)
  session$setInputs(to_state = "acknowledged", note = "", review_btn = 1)
})
expect_equal(state_of(study_id_b), "open",
             info = "a Coordinator cannot review a Data Manager's breach")

shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("dm1")), {
  session$setInputs(show_closed = FALSE)
  session$setInputs(breaches_rows_selected = row_of(breach_rows(), study_id_b))
  session$setInputs(to_state = "acknowledged", note = "", review_btn = 1)
  expect_equal(state_of(study_id_b), "acknowledged",
               info = "the review role acknowledges")
  session$setInputs(breaches_rows_selected = row_of(breach_rows(), study_id_b))
  session$setInputs(to_state = "action_taken", note = "", review_btn = 2)
  expect_equal(state_of(study_id_b), "acknowledged",
               info = "action taken needs a note")
  session$setInputs(note = "Site S02 retrained", review_btn = 3)
  expect_equal(state_of(study_id_b), "action_taken")

  # Close: the dialog opens only after the other checks pass
  session$setInputs(to_state = "closed", note = "", review_btn = 4)
  expect_null(pending_close(), info = "no resolution: no signing dialog")
  session$setInputs(note = "Retraining done; rate back within", review_btn = 5)
  expect_equal(pending_close()$breach_id, study_id_b,
               info = "a valid close asks for the signature")
  sigs <- n_sigs()
  session$setInputs(close_password = "wrong", confirm_close = 1)
  expect_equal(state_of(study_id_b), "action_taken",
               info = "a wrong password does not close")
  expect_equal(n_sigs(), sigs, info = "and leaves no signature")
  session$setInputs(close_password = "pw-dm1", confirm_close = 2)
  expect_equal(state_of(study_id_b), "closed",
               info = "the right password signs and closes")
  expect_null(pending_close())
})
ev <- ri_breach_events(conn, study_id_b)
expect_true(is.na(ev$note[ev$to_state == "acknowledged"]),
            info = "a blank note is stored as no note")
last <- ev[nrow(ev), ]
expect_equal(last$note, "Retraining done; rate back within",
             info = "the resolution is the one shown when signing")
sig <- DBI::dbGetQuery(conn, "SELECT * FROM electronic_signatures
                              WHERE signature_code = ?",
                       params = list(last$signature_code))
expect_equal(c(sig$table_name, sig$record_id, sig$signature_meaning,
               sig$signer_user_id),
             c("ri_breaches", as.character(study_id_b), "REVIEWED_BY",
               uid[["dm1"]]),
             info = "a REVIEWED_BY signature by the reviewer, on the breach")
review_audit <- DBI::dbGetQuery(conn, "
  SELECT session_id FROM audit_log WHERE event_type = 'RISK_THRESHOLD_BREACH'
  AND operation LIKE '%review%'")
expect_true(nrow(review_audit) == 3 && !any(is.na(review_audit$session_id)),
            info = "each review's audit record carries the session token")

# ---------------------------------------------------------------------------
# A close that becomes invalid before signing leaves no signature
# ---------------------------------------------------------------------------

stopifnot(ri_breach_update(conn, site_id_b, "not_actionable", uid[["pi1"]],
                           note = "Known data-entry backlog")$success)
shiny::testServer(monitoring_server, args = list(
  db_pool = conn, user_session = .session("pi1")), {
  session$setInputs(show_closed = FALSE)
  session$setInputs(breaches_rows_selected = row_of(breach_rows(), site_id_b))
  session$setInputs(to_state = "closed", note = "Backlog cleared",
                    review_btn = 1)
  expect_equal(pending_close()$breach_id, site_id_b)

  # Meanwhile the breach is closed elsewhere
  other <- apply_electronic_signature(
    table_name = "ri_breaches", record_id = as.character(site_id_b),
    signer_user_id = uid[["pi1"]], signer_full_name = "pi1",
    signature_meaning = "REVIEWED_BY", password = "pw-pi1",
    password_hash = pw_hash("pi1"))$signature_code
  stopifnot(ri_breach_update(conn, site_id_b, "closed", uid[["pi1"]],
                             note = "Closed elsewhere",
                             signature_code = other)$success)
  sigs <- n_sigs()
  session$setInputs(close_password = "pw-pi1", confirm_close = 1)
  expect_equal(n_sigs(), sigs,
               info = "the stale close is refused before any signature")
  expect_null(pending_close())
})
expect_equal(utils::tail(ri_breach_events(conn, site_id_b), 1)$note,
             "Closed elsewhere", info = "the earlier close stands")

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
