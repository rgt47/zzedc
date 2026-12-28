#' Eligibility Exceptions (internal)
#'
#' A recorded, single-use permission to randomize one participant who
#' does not meet the eligibility criteria. The screening record stays
#' `Not Eligible` and the eligibility rules are never relaxed; the
#' exception only lets the Randomize button proceed for that one
#' subject, and using it records an `ELIGIBILITY` protocol deviation.
#'
#' This models the United States route described in the vignette
#' "Enrolling a Participant Who Does Not Meet the Eligibility
#' Criteria": prior sponsor and IRB approval, recorded with their
#' references and dates, for a single participant. It is off unless
#' the study turns it on, through the `eligibility_exceptions` section
#' of `config.yml` (`enabled: true`, `roles`: who may grant one).
#' It must stay off for a study under the EU Clinical Trials
#' Regulation, which has no such route.
#'
#' @name eligibility_exceptions
#' @keywords internal
NULL


#' Settings for eligibility exceptions
#'
#' Read from the `zzedc.eligibility_exceptions` option, which the app
#' sets from `config.yml`'s `eligibility_exceptions` section.
#'
#' @return List with `enabled` (logical) and `roles` (character).
#' @keywords internal
#' @noRd
.eligibility_exception_settings <- function() {
  opt <- getOption("zzedc.eligibility_exceptions")
  roles <- as.character(unlist(opt$roles %||% "Admin"))
  list(enabled = isTRUE(opt$enabled), roles = roles)
}


#' Create the eligibility_exceptions table if absent
#' @keywords internal
#' @noRd
.ensure_eligibility_exceptions_table <- function(conn) {
  prepare_auto_increment(conn, "eligibility_exceptions", "exception_id")
  DBI::dbExecute(conn, sprintf("
    CREATE TABLE IF NOT EXISTS eligibility_exceptions (
      exception_id %s,
      study_id TEXT NOT NULL,
      subject_id TEXT NOT NULL,
      failed_criteria TEXT NOT NULL,
      reason TEXT NOT NULL,
      sponsor_approval_ref TEXT NOT NULL,
      sponsor_approval_date TEXT NOT NULL,
      irb_approval_ref TEXT NOT NULL,
      irb_approval_date TEXT NOT NULL,
      granted_by TEXT NOT NULL,
      granted_at TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'GRANTED',
      used_by TEXT,
      used_at TEXT,
      deviation_id INTEGER
    )
  ", auto_increment_ddl("eligibility_exceptions", "exception_id")))
  invisible(TRUE)
}


#' Grant an eligibility exception for one participant
#'
#' Records the sponsor's and the IRB's prior approval to enroll one
#' participant who fails an eligibility criterion. Refused when the
#' feature is off, when `actor_role` is not one of the configured
#' roles, when any approval detail is missing, when the subject is
#' already randomized, or when the subject already holds an unused
#' exception.
#'
#' @param conn A DBI connection or pool.
#' @param subject_id The participant's subject ID.
#' @param failed_criteria Which criterion or criteria the participant
#'   fails, in words.
#' @param reason Why the participant should be enrolled (at least 10
#'   characters).
#' @param sponsor_approval_ref,irb_approval_ref Reference numbers or
#'   identifiers of the two approvals.
#' @param sponsor_approval_date,irb_approval_date Approval dates
#'   (`Date` or `YYYY-MM-DD`), not in the future.
#' @param granted_by User ID recording the exception.
#' @param actor_role That user's role.
#' @param study_id The study; defaults to the database's study.
#' @param today Date used to reject future approval dates (for tests).
#' @return List with `success` and either `exception_id` or `error`.
#' @keywords internal
grant_eligibility_exception <- function(conn, subject_id, failed_criteria,
                                        reason, sponsor_approval_ref,
                                        sponsor_approval_date,
                                        irb_approval_ref, irb_approval_date,
                                        granted_by, actor_role,
                                        study_id = NULL,
                                        today = Sys.Date()) {
  settings <- .eligibility_exception_settings()
  if (!settings$enabled) {
    return(list(success = FALSE, error = paste(
      "Eligibility exceptions are not enabled for this study."
    )))
  }
  denied <- require_role(actor_role, settings$roles,
                         "grant an eligibility exception")
  if (!is.null(denied)) return(denied)

  blank <- function(x) is.null(x) || length(x) != 1 || is.na(x) ||
    !nzchar(trimws(as.character(x)))
  required <- list(subject_id = subject_id, failed_criteria = failed_criteria,
                   reason = reason, sponsor_approval_ref = sponsor_approval_ref,
                   sponsor_approval_date = sponsor_approval_date,
                   irb_approval_ref = irb_approval_ref,
                   irb_approval_date = irb_approval_date,
                   granted_by = granted_by)
  missing <- names(required)[vapply(required, blank, logical(1))]
  if (length(missing) > 0) {
    return(list(success = FALSE, error = paste(
      "Required:", paste(missing, collapse = ", ")
    )))
  }
  if (nchar(trimws(reason)) < 10) {
    return(list(success = FALSE,
                error = "The reason must be at least 10 characters."))
  }
  dates <- list(sponsor_approval_date = sponsor_approval_date,
                irb_approval_date = irb_approval_date)
  parsed <- lapply(dates, function(d) {
    tryCatch(as.Date(as.character(d)), error = function(e) as.Date(NA))
  })
  bad <- names(parsed)[vapply(parsed, function(d) is.na(d) || d > today,
                              logical(1))]
  if (length(bad) > 0) {
    return(list(success = FALSE, error = paste(
      "Approval dates must be valid and not in the future:",
      paste(bad, collapse = ", ")
    )))
  }

  study_id <- study_id %||% .current_study_id(conn)
  subject_id <- trimws(as.character(subject_id))
  if (.randomization_tables_exist(conn)) {
    done <- DBI::dbGetQuery(conn, "
      SELECT 1 FROM randomization_history WHERE study_id = ? AND subject_id = ?
    ", params = list(study_id, subject_id))
    if (nrow(done) > 0) {
      return(list(success = FALSE, error = paste0(
        "Subject '", subject_id, "' has already been randomized."
      )))
    }
  }
  .ensure_eligibility_exceptions_table(conn)
  if (!is.null(active_eligibility_exception(conn, subject_id, study_id))) {
    return(list(success = FALSE, error = paste0(
      "Subject '", subject_id, "' already has an unused exception."
    )))
  }

  id <- .with_db_transaction(conn, function(c) {
    new_id <- DBI::dbGetQuery(c, "
      INSERT INTO eligibility_exceptions (
        study_id, subject_id, failed_criteria, reason,
        sponsor_approval_ref, sponsor_approval_date,
        irb_approval_ref, irb_approval_date, granted_by, granted_at, status
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'GRANTED')
      RETURNING exception_id AS id
    ", params = list(
      study_id, subject_id, trimws(failed_criteria), trimws(reason),
      trimws(sponsor_approval_ref), format(parsed$sponsor_approval_date),
      trimws(irb_approval_ref), format(parsed$irb_approval_date),
      as.character(granted_by), format(Sys.time(), "%Y-%m-%d %H:%M:%S")
    ))$id
    .append_audit_record(
      c, event_type = "PERMISSION_CHANGE", table_name = "eligibility_exceptions",
      record_id = as.character(new_id),
      operation = paste0("Granted eligibility exception for subject '",
                         subject_id, "'"),
      details = as.character(jsonlite::toJSON(list(
        study_id = study_id, subject_id = subject_id,
        failed_criteria = failed_criteria,
        sponsor_approval_ref = sponsor_approval_ref,
        irb_approval_ref = irb_approval_ref
      ), auto_unbox = TRUE)),
      user_id = as.character(granted_by)
    )
    new_id
  })
  list(success = TRUE, exception_id = id)
}


#' The unused exception a subject holds, if any
#'
#' @param conn A DBI connection or pool.
#' @param subject_id The subject.
#' @param study_id The study; defaults to the database's study.
#' @return A one-row data frame, or `NULL`.
#' @keywords internal
active_eligibility_exception <- function(conn, subject_id, study_id = NULL) {
  if (!DBI::dbExistsTable(conn, "eligibility_exceptions")) return(NULL)
  study_id <- study_id %||% .current_study_id(conn)
  row <- DBI::dbGetQuery(conn, "
    SELECT * FROM eligibility_exceptions
    WHERE study_id = ? AND subject_id = ? AND status = 'GRANTED'
    ORDER BY exception_id DESC LIMIT 1
  ", params = list(study_id, trimws(as.character(subject_id))))
  if (nrow(row) == 0) NULL else row
}


#' All eligibility exceptions for a study
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study; defaults to the database's study.
#' @return A data frame, newest first; zero rows if there are none.
#' @keywords internal
list_eligibility_exceptions <- function(conn, study_id = NULL) {
  if (!DBI::dbExistsTable(conn, "eligibility_exceptions")) {
    return(data.frame())
  }
  study_id <- study_id %||% .current_study_id(conn)
  DBI::dbGetQuery(conn, "
    SELECT * FROM eligibility_exceptions WHERE study_id = ?
    ORDER BY exception_id DESC
  ", params = list(study_id))
}


#' May this subject be randomized?
#'
#' The decision the Randomize button makes, kept free of Shiny and the
#' database so it can be tested directly.
#'
#' @param eligible The form's eligibility value.
#' @param rule_errors The form's failing validation rules (a list).
#' @param exception The subject's unused exception (from
#'   [active_eligibility_exception()]), or `NULL`.
#' @param enabled Whether eligibility exceptions are on for the study.
#' @return List with `ok`, `use_exception` and `message`.
#' @keywords internal
randomization_eligibility_decision <- function(eligible, rule_errors,
                                               exception = NULL,
                                               enabled = FALSE) {
  rule_text <- if (length(rule_errors) > 0) {
    paste(vapply(rule_errors, function(e) e$message, character(1)),
          collapse = "; ")
  } else {
    NULL
  }
  refuse <- function(msg) list(ok = FALSE, use_exception = FALSE, message = msg)
  if (identical(eligible, "Eligible")) {
    if (!is.null(rule_text)) return(refuse(paste("Cannot randomize:", rule_text)))
    return(list(ok = TRUE, use_exception = FALSE, message = NULL))
  }
  if (isTRUE(enabled) && identical(eligible, "Not Eligible") &&
        !is.null(exception)) {
    if (!is.null(rule_text)) return(refuse(paste("Cannot randomize:", rule_text)))
    return(list(ok = TRUE, use_exception = TRUE, message = NULL))
  }
  refuse(if (isTRUE(enabled)) {
    paste("Set Overall Eligibility to \"Eligible\" before randomizing,",
          "or, for a participant who does not meet the criteria, record",
          "\"Not Eligible\" and have an approved eligibility exception",
          "recorded first.")
  } else {
    "Set Overall Eligibility to \"Eligible\" before randomizing."
  })
}


#' Mark an exception used and record its ELIGIBILITY deviation
#'
#' Called after the subject has been randomized. Records a `MAJOR`
#' `ELIGIBILITY` protocol deviation, reportable to the IRB and the
#' sponsor, against the study's active protocol, in the same
#' transaction that marks the exception used.
#'
#' @param conn A DBI connection or pool.
#' @param exception One row from [active_eligibility_exception()].
#' @param used_by User ID who randomized the subject.
#' @return List with `success` and `deviation_id`, or `error`.
#' @keywords internal
use_eligibility_exception <- function(conn, exception, used_by) {
  protocol <- tryCatch(DBI::dbGetQuery(conn, "
    SELECT protocol_id FROM protocol_definitions WHERE status = 'ACTIVE'
    ORDER BY effective_date DESC LIMIT 1
  "), error = function(e) data.frame())
  if (nrow(protocol) == 0) {
    return(list(success = FALSE, error = paste(
      "No active protocol to record the eligibility deviation against."
    )))
  }
  tryCatch({
    dev_id <- .with_db_transaction(conn, function(c) {
      dev <- .insert_protocol_deviation(
        c, protocol_id = protocol$protocol_id[1],
        subject_id = exception$subject_id,
        deviation_type = "ELIGIBILITY", severity = "MAJOR",
        deviation_date = format(Sys.Date()),
        description = sprintf(paste(
          "Randomized under an eligibility exception. Criteria not met: %s.",
          "Reason: %s. Sponsor approval %s (%s); IRB approval %s (%s).",
          "Exception recorded by %s."),
          exception$failed_criteria, exception$reason,
          exception$sponsor_approval_ref, exception$sponsor_approval_date,
          exception$irb_approval_ref, exception$irb_approval_date,
          exception$granted_by),
        reported_by = as.character(used_by),
        irb_reportable = TRUE, sponsor_reportable = TRUE
      )
      DBI::dbExecute(c, "
        UPDATE eligibility_exceptions
        SET status = 'USED', used_by = ?, used_at = ?, deviation_id = ?
        WHERE exception_id = ? AND status = 'GRANTED'
      ", params = list(as.character(used_by),
                       format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
                       dev$deviation_id, exception$exception_id))
      dev$deviation_id
    })
    list(success = TRUE, deviation_id = dev_id)
  }, error = function(e) list(success = FALSE, error = conditionMessage(e)))
}
