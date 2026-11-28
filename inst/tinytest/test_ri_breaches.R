library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# Risk indicator breaches, Phase 2 slice 2 (R/risk_indicators.R; design
# docs/nih-dsm-monitoring-plan-design-2026-11-23.md, Section 7.5).

ns <- asNamespace("zzedc")
if (!exists("ri_breach_update", envir = ns)) {
  exit_file("risk indicator breaches not available")
}
for (fn in c("db_insert_user", "ensure_edc_users_table",
             "ensure_data_entries_table", "db_insert_data_entry",
             ".ri_definitions", ".ri_registry_env", "ri_register", "ri_run",
             "ri_breaches", "ri_breach_events", "ri_breach_update")) {
  assign(fn, get(fn, envir = ns))
}

old_key <- Sys.getenv("DB_ENCRYPTION_KEY")
old_salt <- getOption("zzedc.auth_salt")
options(zzedc.auth_salt = "ri-breach-test-salt")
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
for (u in list(c("pi1", "PI"), c("coord1", "Coordinator"),
               c("dm1", "Data Manager"))) {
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
  r <- db_insert_data_entry(conn, sprintf("B-%02d", n_subj), "vitals",
                            list(sbp = sbp), created_by = "coord1",
                            is_complete = TRUE, site_id = site)
  stopifnot(isTRUE(r$success))
}
# S01: three present; S02: two missing. Study 2 of 5 = 0.4.
for (i in 1:3) ins(120, "S01")
for (i in 1:2) ins(NA, "S02")

ri_register("constant_one", function(conn, study_id, window_start,
                                     window_end, grain, params) {
  data.frame(grain_key = "study", numerator = 1, denominator = 1, value = 1)
}, category = "other", description = "Test type, always 1", replace = TRUE)

mfr <- function(...) {
  utils::modifyList(list(indicator = "missing_field_rate",
                         params = list(crf_code = "vitals", field = "sbp")),
                    list(...))
}
spec <- list(
  dsm_spec_version = 1L, study_id = "BR-2026", risk_tier = "moderate",
  interim_analyses = list(efficacy = FALSE, futility = FALSE),
  independent_monitor = list(type = "none"),
  review = list(report_frequency_months = 6L),
  risks = list(list(
    id = "dq", category = "data_quality", description = "Data quality",
    likelihood = "medium", impact = "medium", critical = TRUE,
    indicators = list(
      mfr(grain = "study", warning = 0.3, alert = 0.6,
          review_role = "Data Manager"),
      mfr(grain = "site", warning = 0.5, alert = 0.9),
      list(indicator = "constant_one", grain = "study", warning = 0.5)
    ))),
  stopping_rules = list(list(description = "Stop on missing data",
                             indicator = "missing_field_rate"))
)
defs <- .ri_definitions(spec)
key_study <- defs[[1]]$def_key
key_site <- defs[[2]]$def_key
key_const <- defs[[3]]$def_key

coord <- uid[["coord1"]]
pi <- uid[["pi1"]]
dm <- uid[["dm1"]]
p <- dsm_import_spec(conn, spec, user_id = coord)$plan_id
stopifnot(!is.null(p))
stopifnot(dsm_transition(conn, p, "internal_review", coord)$success)
sign <- function(table, record, signer, meaning) {
  apply_electronic_signature(
    table_name = table, record_id = as.character(record),
    signer_user_id = signer, signer_full_name = signer,
    signature_meaning = meaning,
    password = paste0("pw-", names(uid)[uid == signer]),
    password_hash = pw_hash(names(uid)[uid == signer]),
    db_path = db)$signature_code
}
stopifnot(dsm_transition(conn, p, "signed", pi,
                         signature_code = sign("dsm_plan_versions", p, pi,
                                               "APPROVED_BY"))$success)
stopifnot(dsm_transition(conn, p, "submitted", coord,
                         effective_date = "2026-10-01",
                         as_of = "2026-10-02")$success)
stopifnot(dsm_record_ico_decision(conn, p, "approved", "2026-10-10",
                                  user_id = coord, document_ref = "letter",
                                  as_of = "2026-10-12")$success)
stopifnot(dsm_transition(conn, p, "in_effect", coord,
                         effective_date = "2026-10-15",
                         as_of = "2026-10-15")$success)

# ---------------------------------------------------------------------------
# Opening, attaching, and escalating
# ---------------------------------------------------------------------------

run1 <- ri_run(conn, "BR-2026", user_id = "coord1")
expect_true(run1$success, info = run1$error %||% "")
expect_equal(run1$breaches_opened, 3L,
             info = "study warning, site S02 alert, and the constant type")
expect_equal(run1$breaches_escalated, 0L)

br <- ri_breaches(conn, "BR-2026")
expect_equal(nrow(br), 3L, info = "three breaches")
expect_true(all(br$state == "open"), info = "new breaches are open")
b_study <- br[br$def_key == key_study, ]
b_site <- br[br$def_key == key_site, ]
b_const <- br[br$def_key == key_const, ]
expect_equal(b_study$severity, "warning", info = "0.4 is a warning")
expect_equal(b_site$grain_key, "S02",
             info = "only the site past its threshold has a breach")
expect_equal(b_site$severity, "alert", info = "S02 at 100% is an alert")
expect_equal(b_study$review_role, "Data Manager",
             info = "the definition's review role is kept on the breach")
expect_true(is.na(b_const$review_role), info = "no review role given")
expect_equal(c(b_study$stopping_rule, b_const$stopping_rule), c(1L, 0L),
             info = "a breach of a type a stopping rule names is flagged")
r1 <- run1$results
expect_equal(b_study$first_result_id,
             r1$result_id[r1$def_key == key_study],
             info = "the breach points at the result that opened it")
expect_equal(b_study$opened_run_id, run1$run_id)

run2 <- ri_run(conn, "BR-2026", user_id = "coord1")
expect_equal(c(run2$breaches_opened, run2$breaches_escalated), c(0L, 0L),
             info = "the same results attach to the open breaches")
expect_equal(nrow(ri_breaches(conn, "BR-2026")), 3L,
             info = "no new breach for a key that already has one open")

# Three more missing at S02: study 5 of 8 = 0.625, past the 0.6 alert
for (i in 1:3) ins(NA, "S02")
run3 <- ri_run(conn, "BR-2026", user_id = "coord1")
expect_equal(c(run3$breaches_opened, run3$breaches_escalated), c(0L, 1L),
             info = "warning to alert escalates the study breach only")
ev <- ri_breach_events(conn, b_study$breach_id)
expect_equal(ev$event_type, c("opened", "escalated"))
expect_equal(ev$severity, c("warning", "alert"))
expect_equal(ev$to_state, c("open", "open"),
             info = "escalation changes the severity, not the state")
expect_equal(ev$run_id[2], run3$run_id, info = "the escalation names its run")
expect_equal(ri_breaches(conn, "BR-2026")$severity[
  ri_breaches(conn, "BR-2026")$breach_id == b_study$breach_id], "alert")

# ---------------------------------------------------------------------------
# Review
# ---------------------------------------------------------------------------

id <- b_study$breach_id
r <- ri_breach_update(conn, id, "acknowledged", coord)
expect_false(r$success, info = "a coordinator may not review this breach")
expect_true(grepl("Data Manager or pi", r$error))
expect_false(ri_breach_update(conn, id, "closed", dm)$success,
             info = "open cannot move straight to closed")
expect_false(ri_breach_update(conn, id, "reopened", dm)$success,
             info = "an unknown state is refused")
expect_true(ri_breach_update(conn, id, "acknowledged", dm)$success,
            info = "the review role acknowledges")
r <- ri_breach_update(conn, id, "action_taken", dm)
expect_false(r$success, info = "action_taken needs a note")
expect_true(grepl("needs a note", r$error))
expect_true(ri_breach_update(conn, id, "action_taken", dm,
                             note = "Site S02 retrained on vitals")$success)

r <- ri_breach_update(conn, id, "closed", dm, note = "Resolved")
expect_false(r$success, info = "closing needs a signature")
expect_true(grepl("electronic signature", r$error))
sig_dm <- sign("ri_breaches", id, dm, "REVIEWED_BY")
expect_true(nzchar(sig_dm), info = "a REVIEWED_BY signature on the breach")
r <- ri_breach_update(conn, id, "closed", dm, signature_code = sig_dm)
expect_false(r$success, info = "closing needs a resolution")
r <- ri_breach_update(conn, id, "closed", pi, note = "Resolved",
                      signature_code = sig_dm)
expect_false(r$success, info = "another user's signature is refused")
expect_true(grepl("was applied by", r$error))
sig_wrong <- sign("ri_breaches", id, dm, "APPROVED_BY")
r <- ri_breach_update(conn, id, "closed", dm, note = "Resolved",
                      signature_code = sig_wrong)
expect_false(r$success, info = "a signature with another meaning is refused")
expect_true(grepl("not REVIEWED_BY", r$error))
sig_other <- sign("ri_breaches", b_site$breach_id, dm, "REVIEWED_BY")
r <- ri_breach_update(conn, id, "closed", dm, note = "Resolved",
                      signature_code = sig_other)
expect_false(r$success, info = "a signature on another breach is refused")
expect_true(grepl("is not on breach", r$error))

n_before <- nrow(ri_breach_events(conn, id))
expect_equal(n_before, 4L, info = "refused moves write no events")
r <- ri_breach_update(conn, id, "closed", dm,
                      note = "Retraining done; rate reviewed at next run",
                      signature_code = sig_dm)
expect_true(r$success, info = r$error %||% "")
cl <- ri_breaches(conn, "BR-2026", state = "closed")
expect_equal(cl$breach_id, id, info = "the state filter finds it")
expect_equal(cl$resolution, "Retraining done; rate reviewed at next run")
expect_false(is.na(cl$closed_at))
last <- utils::tail(ri_breach_events(conn, id), 1)
expect_equal(last$signature_code, sig_dm,
             info = "the closing event holds the signature")
expect_false(ri_breach_update(conn, id, "acknowledged", dm)$success,
             info = "a closed breach does not move")

# Breach with no review role: pi only; not_actionable needs a note
cid <- b_const$breach_id
expect_false(ri_breach_update(conn, cid, "acknowledged", dm)$success,
             info = "with no review role, only pi may review")
expect_false(ri_breach_update(conn, cid, "not_actionable", pi)$success,
             info = "not_actionable needs a note")
expect_true(ri_breach_update(conn, cid, "not_actionable", pi,
                             note = "Test indicator")$success)
expect_false(ri_breach_update(conn, cid, "acknowledged", pi,
                              signature_code = "X")$success,
             info = "a closed path does not go back")

# A signature is used once
sig_pi <- sign("ri_breaches", cid, pi, "REVIEWED_BY")
expect_true(ri_breach_update(conn, cid, "closed", pi, note = "Closed",
                             signature_code = sig_pi)$success)

# ---------------------------------------------------------------------------
# After closing, a new breach opens for the same key
# ---------------------------------------------------------------------------

run4 <- ri_run(conn, "BR-2026", user_id = "coord1")
expect_equal(run4$breaches_opened, 2L,
             info = "the study and constant keys open new breaches")
br4 <- ri_breaches(conn, "BR-2026")
expect_equal(sum(br4$def_key == key_study), 2L,
             info = "a closed breach is kept; a new one opens beside it")
expect_equal(br4$state[br4$def_key == key_study][1], "open",
             info = "the newest study breach is open")
expect_equal(br4$severity[br4$def_key == key_study][1], "alert",
             info = "it opens at the current severity")

# ---------------------------------------------------------------------------
# Audit
# ---------------------------------------------------------------------------

n_events <- DBI::dbGetQuery(conn, "SELECT COUNT(*) AS n FROM ri_breach_events")$n
n_audit <- DBI::dbGetQuery(conn, "SELECT COUNT(*) AS n FROM audit_log
                                  WHERE event_type = 'RISK_THRESHOLD_BREACH'")$n
expect_equal(n_audit, n_events, info = "one audit record per breach event")
expect_true(isTRUE(verify_audit_integrity(db_path = db)$valid),
            info = "the audit chain verifies after breaches and reviews")

DBI::dbDisconnect(conn)
unlink(db)
cache$adapter <- old_adapter
rm(list = "constant_one", envir = .ri_registry_env)
options(zzedc.auth_salt = old_salt)
if (nzchar(old_key)) {
  Sys.setenv(DB_ENCRYPTION_KEY = old_key)
} else {
  Sys.unsetenv("DB_ENCRYPTION_KEY")
}
