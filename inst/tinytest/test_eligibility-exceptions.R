library(tinytest)

# R/eligibility_exceptions.R: a single-use, recorded permission to
# randomize one participant recorded Not Eligible.

if (requireNamespace("RSQLite", quietly = TRUE)) {
  old_opt <- options(zzedc.eligibility_exceptions = NULL)
  on.exit(options(old_opt), add = TRUE)

  # Pure decision first.
  decide <- zzedc:::randomization_eligibility_decision
  rule_err <- list(eligible = list(kind = "dsl_rule", message = "criteria not met"))
  exc <- data.frame(exception_id = 1L, subject_id = "S1")

  expect_true(decide("Eligible", list())$ok, info = "eligible, no rule errors: randomize")
  expect_false(decide("Eligible", rule_err)$ok, info = "eligible with a failing rule: refused")
  expect_false(decide("Not Eligible", list(), exc, enabled = FALSE)$ok,
               info = "feature off: an exception row changes nothing")
  expect_false(decide("Not Eligible", list(), NULL, enabled = TRUE)$ok,
               info = "not eligible and no exception: refused")
  d <- decide("Not Eligible", list(), exc, enabled = TRUE)
  expect_true(d$ok && d$use_exception, info = "not eligible with an exception: randomize using it")
  expect_false(decide("", list(), exc, enabled = TRUE)$ok,
               info = "blank eligibility is never randomized, exception or not")
  expect_false(decide("Eligible", list(), exc, enabled = TRUE)$use_exception,
               info = "an eligible subject does not consume an exception")

  # Database functions.
  conn <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
  DBI::dbExecute(conn, "CREATE TABLE study_info (study_id TEXT)")
  DBI::dbExecute(conn, "INSERT INTO study_info VALUES ('ST1')")
  zzedc:::.ensure_audit_tables(conn)
  grant <- function(subject = "S1", role = "Statistician", ...) {
    args <- utils::modifyList(list(
      conn = conn, subject_id = subject, failed_criteria = "Age 54 (minimum 55)",
      reason = "Otherwise suitable; sponsor and IRB approved.",
      sponsor_approval_ref = "MM-17", sponsor_approval_date = "2026-12-01",
      irb_approval_ref = "IRB-4", irb_approval_date = "2026-12-08",
      granted_by = "U1", actor_role = role, today = as.Date("2026-12-20")
    ), list(...))
    suppressWarnings(do.call(zzedc:::grant_eligibility_exception, args))
  }

  expect_false(grant()$success, info = "feature off: nothing can be granted")

  options(zzedc.eligibility_exceptions = list(enabled = TRUE, roles = list("Statistician")))
  expect_false(grant(role = "PI")$success, info = "a role not configured is refused")
  expect_false(grant(role = "Admin")$success, info = "Admin is refused when not configured")
  expect_false(grant(irb_approval_ref = "")$success, info = "a missing approval is refused")
  expect_false(grant(reason = "short")$success, info = "a reason under 10 characters is refused")
  expect_false(grant(irb_approval_date = "2026-12-31")$success,
               info = "a future approval date is refused")

  ok <- grant()
  expect_true(isTRUE(ok$success), info = "a complete request from a configured role is recorded")
  expect_false(grant()$success, info = "a second unused exception for the same subject is refused")
  expect_true(!is.null(zzedc:::active_eligibility_exception(conn, "S1")),
              info = "the subject holds the exception")
  expect_null(zzedc:::active_eligibility_exception(conn, "S2"),
              info = "an exception for one subject does not cover another")

  DBI::dbExecute(conn, "UPDATE eligibility_exceptions SET status = 'USED' WHERE subject_id = 'S1'")
  expect_null(zzedc:::active_eligibility_exception(conn, "S1"),
              info = "a used exception cannot be used again")
  expect_equal(nrow(zzedc:::list_eligibility_exceptions(conn)), 1L,
               info = "the used exception stays on record")
  DBI::dbDisconnect(conn)
}
