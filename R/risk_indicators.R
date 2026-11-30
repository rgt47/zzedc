# Risk indicator engine (Phase 2, slices 1 and 2 of
# docs/nih-dsm-monitoring-plan-design-2026-11-23.md, Section 7):
# the indicator registry, threshold statuses, runs and results, the
# first two built-in indicators, and breaches with their review. The
# dashboard, templates, and the study indicators file come in later
# slices.
#
# Indicator definitions are read from the signed spec of the plan
# version in effect rather than copied into a table of their own: plan
# versions are immutable, so a copy could only drift from the spec it
# came from. Each definition gets a key built from what identifies it
# (risk, indicator, parameters, grain, window), not from the plan
# version or list position, so an amendment that changes only a
# threshold keeps the same key.


# =============================================================================
# Registry
# =============================================================================

.ri_registry_env <- new.env(parent = emptyenv())

.ri_fun_args <- c("conn", "study_id", "window_start", "window_end", "grain",
                  "params")


#' Register a Risk Indicator Type
#'
#' Adds an indicator type to the registry that [ri_run()] evaluates.
#' The built-in types are registered when the registry is first used.
#'
#' `fun` must have the arguments `conn`, `study_id`, `window_start`,
#' `window_end`, `grain`, and `params`, and return a data frame with
#' the columns `grain_key`, `numerator`, `denominator`, and `value`:
#' aggregates only, never participant-level values. `window_start` is
#' `NULL` for a cumulative indicator; both bounds are `POSIXct` in UTC.
#' `grain` is `"study"` or `"site"`. The engine, not `fun`, applies the
#' thresholds.
#'
#' @param name Indicator type name, such as `"missing_field_rate"`.
#' @param fun The computation (see Details).
#' @param category One of the monitoring-plan risk categories.
#' @param direction `"higher_worse"` or `"lower_worse"`.
#' @param description One sentence describing the value.
#' @param data_sources Character vector of the tables `fun` reads.
#' @param grains The grains the type can compute: `"study"`, `"site"`,
#'   or both (the default). A definition with another grain gives an
#'   `error` result in a run and a problem in [dsm_validate_spec()].
#' @param replace Whether an existing type of the same name may be
#'   replaced. Defaults to `FALSE`.
#' @return `invisible(TRUE)`.
#' @export
ri_register <- function(name, fun, category,
                        direction = c("higher_worse", "lower_worse"),
                        description, data_sources = character(0),
                        grains = c("study", "site"), replace = FALSE) {
  if (!is.character(name) || length(name) != 1 || !nzchar(name) ||
        !grepl("^[a-z][a-z0-9_]*$", name)) {
    stop("name must be a single lower-case identifier", call. = FALSE)
  }
  if (!is.function(fun) || !all(.ri_fun_args %in% names(formals(fun)))) {
    stop("fun must take the arguments ",
         paste(.ri_fun_args, collapse = ", "), call. = FALSE)
  }
  if (!isTRUE(category %in% .dsm_risk_categories())) {
    stop("category must be one of ",
         paste(.dsm_risk_categories(), collapse = ", "), call. = FALSE)
  }
  direction <- match.arg(direction)
  if (!is.character(description) || length(description) != 1) {
    stop("description must be a single string", call. = FALSE)
  }
  if (!is.character(grains) || length(grains) == 0 ||
        !all(grains %in% c("study", "site"))) {
    stop("grains must be \"study\", \"site\", or both", call. = FALSE)
  }
  if (!isTRUE(replace) && exists(name, envir = .ri_registry_env,
                                 inherits = FALSE)) {
    stop("indicator type '", name, "' is already registered", call. = FALSE)
  }
  assign(name, list(name = name, fun = fun, category = category,
                    direction = direction, description = description,
                    data_sources = as.character(data_sources),
                    grains = unique(grains)),
         envir = .ri_registry_env)
  invisible(TRUE)
}


#' Registered Risk Indicator Types
#'
#' @return A data frame with one row per registered type: `name`,
#'   `category`, `direction`, `grains`, `description`, `data_sources`
#'   (lists comma separated).
#' @export
ri_registry <- function() {
  .ri_ensure_builtins()
  nms <- sort(ls(.ri_registry_env))
  if (length(nms) == 0) {
    return(data.frame(name = character(0), category = character(0),
                      direction = character(0), grains = character(0),
                      description = character(0),
                      data_sources = character(0)))
  }
  do.call(rbind, lapply(nms, function(n) {
    t <- get(n, envir = .ri_registry_env)
    data.frame(name = t$name, category = t$category,
               direction = t$direction,
               grains = paste(t$grains, collapse = ", "),
               description = t$description,
               data_sources = paste(t$data_sources, collapse = ", "))
  }))
}


#' Look Up a Registered Type (internal)
#' @param name Type name.
#' @return The registry entry, or `NULL`.
#' @keywords internal
.ri_type <- function(name) {
  .ri_ensure_builtins()
  if (!is.character(name) || length(name) != 1 ||
        !exists(name, envir = .ri_registry_env, inherits = FALSE)) {
    return(NULL)
  }
  get(name, envir = .ri_registry_env)
}


# =============================================================================
# Thresholds
# =============================================================================

#' Status of One Result (internal)
#'
#' Design Section 7.3: `insufficient` below the minimum denominator
#' (or when there is no value), else `alert` at or beyond the alert
#' threshold, `warning` at or beyond the warning threshold, `within`
#' otherwise. 'At or beyond' follows `direction`, so a boundary value
#' takes the worse status.
#'
#' @param value,denominator Numbers (`value` may be `NA`).
#' @param min_denominator Minimum denominator, or `NULL`.
#' @param warning,alert Thresholds, or `NULL`.
#' @param direction `"higher_worse"` or `"lower_worse"`.
#' @return One of `"insufficient"`, `"alert"`, `"warning"`, `"within"`.
#' @keywords internal
.ri_status <- function(value, denominator, min_denominator, warning, alert,
                       direction) {
  if (is.na(value) || is.na(denominator)) return("insufficient")
  if (!is.null(min_denominator) && denominator < min_denominator) {
    return("insufficient")
  }
  reached <- function(t) {
    if (is.null(t)) return(FALSE)
    if (identical(direction, "lower_worse")) value <= t else value >= t
  }
  if (reached(alert)) "alert" else if (reached(warning)) "warning" else "within"
}


# =============================================================================
# Definitions from the spec
# =============================================================================

#' Indicator Definitions of a Spec (internal)
#'
#' @param spec A spec list.
#' @return A list of definitions, each a list with `def_key`, `risk_id`,
#'   `ri_type`, `params`, `grain`, `window_days`, `warning`, `alert`,
#'   `min_denominator`, `review_role`, and `duplicate` (`TRUE` for a
#'   second definition with the same key).
#' @keywords internal
.ri_definitions <- function(spec) {
  defs <- list()
  seen <- character(0)
  for (r in spec$risks %||% list()) {
    for (d in r$indicators %||% list()) {
      grain <- d$grain %||% "study"
      window_days <- d$window_days %||% NULL
      key_src <- list(risk_id = r$id, indicator = d$indicator,
                      params = d$params %||% list(), grain = grain,
                      window_days = window_days)
      def_key <- substr(digest::digest(.dsm_canonical_json(key_src),
                                       algo = "sha256", serialize = FALSE),
                        1, 16)
      defs[[length(defs) + 1]] <- list(
        def_key = def_key, risk_id = r$id, ri_type = d$indicator,
        params = d$params %||% list(), grain = grain,
        window_days = window_days, warning = d$warning %||% NULL,
        alert = d$alert %||% NULL,
        min_denominator = d$min_denominator %||% NULL,
        review_role = d$review_role %||% NULL,
        duplicate = def_key %in% seen)
      seen <- c(seen, def_key)
    }
  }
  defs
}


# =============================================================================
# Tables
# =============================================================================

#' Add the Risk Indicator Tables to a Study Database
#'
#' Idempotent. Creates `ri_runs`, `ri_results`, `ri_breaches`, and
#' `ri_breach_events`. All four are append-only: a run is written once,
#' with its final status, after every indicator has been computed, and
#' a breach changes state only by a new event. Also creates the monitoring-plan
#' tables ([migrate_add_dsm_tables()]), which brings the audit trail's
#' event types up to date.
#'
#' @param conn A DBI connection or pool.
#' @param adapter Optional `DatabaseAdapter`; resolved from
#'   `get_db_adapter()` when `NULL`.
#' @return `invisible(TRUE)`.
#' @export
migrate_add_ri_tables <- function(conn, adapter = NULL) {
  adapter <- adapter %||% get_db_adapter()
  migrate_add_dsm_tables(conn, adapter = adapter)
  dialect <- adapter$dialect()
  text_type <- dialect$text_type
  int_type <- dialect$integer_type
  real_type <- if (adapter$backend_name() %in% c("postgresql", "duckdb")) {
    "DOUBLE PRECISION"
  } else if (adapter$backend_name() == "mysql") {
    "DOUBLE"
  } else {
    "REAL"
  }

  adapter$prepare_auto_increment(conn, "ri_runs", "run_id")
  DBI::dbExecute(conn, sprintf("
    CREATE TABLE IF NOT EXISTS ri_runs (
      run_id %s,
      study_id %s NOT NULL,
      plan_id %s NOT NULL,
      plan_version %s NOT NULL,
      spec_hash %s NOT NULL,
      as_of %s NOT NULL,
      started_by %s NOT NULL,
      started_at %s NOT NULL,
      finished_at %s NOT NULL,
      audit_head_id %s,
      indicators_file_hash %s,
      status %s NOT NULL,
      n_definitions %s NOT NULL,
      n_errors %s NOT NULL,
      n_restricted %s NOT NULL
    )
  ", adapter$auto_increment_column("ri_runs", "run_id"),
     text_type, int_type, int_type, text_type, text_type, text_type,
     text_type, text_type, int_type, text_type, text_type, int_type,
     int_type, int_type))

  adapter$prepare_auto_increment(conn, "ri_results", "result_id")
  DBI::dbExecute(conn, sprintf("
    CREATE TABLE IF NOT EXISTS ri_results (
      result_id %s,
      run_id %s NOT NULL REFERENCES ri_runs(run_id),
      def_key %s NOT NULL,
      risk_id %s NOT NULL,
      ri_type %s NOT NULL,
      grain %s NOT NULL,
      grain_key %s,
      numerator %s,
      denominator %s,
      value %s,
      status %s NOT NULL,
      direction %s,
      warning %s,
      alert %s,
      min_denominator %s,
      window_start %s,
      window_end %s,
      message %s
    )
  ", adapter$auto_increment_column("ri_results", "result_id"),
     int_type, text_type, text_type, text_type, text_type, text_type,
     real_type, real_type, real_type, text_type, text_type, real_type,
     real_type, int_type, text_type, text_type, text_type))

  DBI::dbExecute(conn, "
    CREATE INDEX IF NOT EXISTS idx_ri_results_run ON ri_results(run_id)
  ")

  # A breach row is written once, when the breach opens; its state and
  # severity are read from its events, which are only ever appended.
  adapter$prepare_auto_increment(conn, "ri_breaches", "breach_id")
  DBI::dbExecute(conn, sprintf("
    CREATE TABLE IF NOT EXISTS ri_breaches (
      breach_id %s,
      study_id %s NOT NULL,
      def_key %s NOT NULL,
      risk_id %s NOT NULL,
      ri_type %s NOT NULL,
      grain %s NOT NULL,
      grain_key %s NOT NULL,
      opened_run_id %s NOT NULL REFERENCES ri_runs(run_id),
      first_result_id %s NOT NULL REFERENCES ri_results(result_id),
      opened_at %s NOT NULL,
      review_role %s,
      stopping_rule %s NOT NULL
    )
  ", adapter$auto_increment_column("ri_breaches", "breach_id"),
     text_type, text_type, text_type, text_type, text_type, text_type,
     int_type, int_type, text_type, text_type, int_type))

  adapter$prepare_auto_increment(conn, "ri_breach_events", "event_id")
  DBI::dbExecute(conn, sprintf("
    CREATE TABLE IF NOT EXISTS ri_breach_events (
      event_id %s,
      breach_id %s NOT NULL REFERENCES ri_breaches(breach_id),
      event_type %s NOT NULL,
      from_state %s,
      to_state %s NOT NULL,
      severity %s NOT NULL,
      run_id %s,
      result_id %s,
      user_id %s NOT NULL,
      event_at %s NOT NULL,
      note %s,
      signature_code %s
    )
  ", adapter$auto_increment_column("ri_breach_events", "event_id"),
     int_type, text_type, text_type, text_type, text_type, int_type,
     int_type, text_type, text_type, text_type, text_type))

  DBI::dbExecute(conn, "
    CREATE INDEX IF NOT EXISTS idx_ri_breaches_key
    ON ri_breaches(study_id, def_key, grain_key)
  ")
  DBI::dbExecute(conn, "
    CREATE INDEX IF NOT EXISTS idx_ri_breach_events_breach
    ON ri_breach_events(breach_id)
  ")
  invisible(TRUE)
}


# =============================================================================
# Runs
# =============================================================================

.ri_ts <- function(x) format(x, tz = "UTC", "%Y-%m-%d %H:%M:%S")


#' Compute One Definition (internal)
#'
#' Never throws: an unknown type, a duplicate definition, a `fun` that
#' errors, or a result of the wrong shape each give one result row with
#' status `error` and a message.
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study.
#' @param def One definition from `.ri_definitions()`.
#' @param as_of `POSIXct`, the end of the window.
#' @return A data frame of result rows (without `run_id`).
#' @keywords internal
.ri_compute <- function(conn, study_id, def, as_of) {
  window_start <- if (is.null(def$window_days)) {
    NULL
  } else {
    as_of - as.difftime(def$window_days, units = "days")
  }
  type <- .ri_type(def$ri_type)
  row <- function(grain_key, numerator, denominator, value, status,
                  message = NA_character_) {
    num_or_na <- function(x) if (is.null(x)) NA_real_ else as.numeric(x)
    data.frame(
      def_key = def$def_key, risk_id = def$risk_id, ri_type = def$ri_type,
      grain = def$grain, grain_key = grain_key,
      numerator = as.numeric(numerator), denominator = as.numeric(denominator),
      value = as.numeric(value), status = status,
      direction = if (is.null(type)) NA_character_ else type$direction,
      warning = num_or_na(def$warning), alert = num_or_na(def$alert),
      min_denominator = if (is.null(def$min_denominator)) NA_integer_ else
        as.integer(def$min_denominator),
      window_start = if (is.null(window_start)) NA_character_ else
        .ri_ts(window_start),
      window_end = .ri_ts(as_of), message = message)
  }
  fail <- function(msg) row(NA_character_, NA, NA, NA, "error", msg)

  if (isTRUE(def$duplicate)) {
    return(fail("the plan defines this indicator twice"))
  }
  if (is.null(type)) {
    return(fail(paste0("indicator type '", def$ri_type,
                       "' is not registered")))
  }
  if (!isTRUE(def$grain %in% (type$grains %||% c("study", "site")))) {
    return(fail(paste0("indicator type '", def$ri_type,
                       "' does not support grain '", def$grain, "'")))
  }

  out <- tryCatch(
    type$fun(conn = conn, study_id = study_id, window_start = window_start,
             window_end = as_of, grain = def$grain, params = def$params),
    error = function(e) e)
  if (inherits(out, "error")) return(fail(conditionMessage(out)))
  need <- c("grain_key", "numerator", "denominator", "value")
  if (!is.data.frame(out) || !all(need %in% names(out))) {
    return(fail(paste("the computation did not return the columns",
                      paste(need, collapse = ", "))))
  }
  if (nrow(out) == 0) {
    return(row(if (def$grain == "study") "study" else NA_character_, 0, 0,
               NA, "insufficient", "no data in the window"))
  }
  do.call(rbind, lapply(seq_len(nrow(out)), function(i) {
    v <- as.numeric(out$value[i])
    d <- as.numeric(out$denominator[i])
    row(as.character(out$grain_key[i]), out$numerator[i], d, v,
        .ri_status(v, d, def$min_denominator, def$warning, def$alert,
                   type$direction))
  }))
}


#' Run the Risk Indicators of a Study's Plan
#'
#' Evaluates every indicator definition in the monitoring-plan version
#' in effect, then writes the run, its results, and a
#' `RISK_INDICATOR_RUN` audit record in one transaction. Indicators are
#' computed before that transaction opens, so an indicator that opens
#' its own connection does not contend with it.
#'
#' Definitions with grain `arm` are not computed and not stored (design
#' Section 7.7); the run counts them in `n_restricted`.
#'
#' A result at `warning` or `alert` opens a breach for its definition
#' and grain key, unless one is already open (not `closed`): a result
#' then escalates the open breach from `warning` to `alert`, or leaves
#' it unchanged. A later result back within the thresholds does not
#' close a breach; only a review does ([ri_breach_update()]). Breaches
#' are opened in the same transaction as the run.
#'
#' The plan is the version in effect when the run executes; `as_of`
#' sets the end of each indicator's window, not the plan version used.
#' Data are not filtered by `study_id`, which only selects the plan: a
#' zzedc database holds one study.
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study whose plan is evaluated.
#' @param as_of End of the evaluation window (`POSIXct`, or a string
#'   read as UTC). Defaults to now.
#' @param user_id The user running the indicators.
#' @param ip_address,session_id Client address and session token for
#'   the audit records, when the run is started from the application
#'   (see [session_audit_context()]).
#' @return `list(success = TRUE, run_id, status, breaches_opened,
#'   breaches_escalated, results)` or `list(success = FALSE, error)`.
#'   `status` is `completed` or `completed_with_errors`.
#' @export
ri_run <- function(conn, study_id, as_of = Sys.time(), user_id,
                   ip_address = NULL, session_id = NULL) {
  tryCatch({
    if (missing(user_id) || !is.character(user_id) || length(user_id) != 1 ||
          !nzchar(user_id)) {
      stop("user_id is required")
    }
    as_of <- if (inherits(as_of, "POSIXct")) as_of else
      as.POSIXct(as_of, tz = "UTC")
    if (is.na(as_of)) stop("as_of is not a valid time")

    plan <- dsm_plan_in_effect(conn, study_id)
    if (is.null(plan)) {
      stop("no monitoring-plan version is in effect for study ", study_id)
    }
    migrate_add_ri_tables(conn)
    spec_json <- DBI::dbGetQuery(conn, "
      SELECT spec_json FROM dsm_plan_versions WHERE plan_id = ?
    ", params = list(plan$plan_id))$spec_json[1]
    spec <- jsonlite::fromJSON(spec_json, simplifyVector = FALSE)

    started_at <- .ri_ts(Sys.time())
    audit_head <- tryCatch(
      DBI::dbGetQuery(conn, "SELECT MAX(audit_id) AS id FROM audit_log")$id[1],
      error = function(e) NA)

    defs <- .ri_definitions(spec)
    restricted <- vapply(defs, function(d) identical(d$grain, "arm"),
                         logical(1))
    results <- lapply(defs[!restricted], function(d) {
      .ri_compute(conn, study_id, d, as_of)
    })
    results <- if (length(results) == 0) NULL else do.call(rbind, results)
    n_errors <- if (is.null(results)) 0L else sum(results$status == "error")
    status <- if (n_errors > 0) "completed_with_errors" else "completed"
    finished_at <- .ri_ts(Sys.time())

    stop_types <- unlist(lapply(spec$stopping_rules %||% list(),
                                function(s) s$indicator))

    written <- .with_db_transaction(conn, function(c) {
      .lock_dsm_study(c, study_id)
      run_id <- DBI::dbGetQuery(c, "
        INSERT INTO ri_runs (
          study_id, plan_id, plan_version, spec_hash, as_of, started_by,
          started_at, finished_at, audit_head_id, indicators_file_hash,
          status, n_definitions, n_errors, n_restricted
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        RETURNING run_id AS id
      ", params = list(
        study_id, plan$plan_id, plan$version, plan$spec_hash, .ri_ts(as_of),
        user_id, started_at, finished_at, as.integer(audit_head),
        NA_character_, status, length(defs), n_errors, sum(restricted)
      ))$id[1]

      result_ids <- integer(0)
      if (!is.null(results)) {
        for (i in seq_len(nrow(results))) {
          r <- results[i, ]
          result_ids[i] <- DBI::dbGetQuery(c, "
            INSERT INTO ri_results (
              run_id, def_key, risk_id, ri_type, grain, grain_key,
              numerator, denominator, value, status, direction, warning,
              alert, min_denominator, window_start, window_end, message
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            RETURNING result_id AS id
          ", params = unname(as.list(c(list(run_id), as.list(r)))))$id[1]
        }
      }

      counts <- if (is.null(results)) list() else
        as.list(table(results$status))
      .append_audit_record(
        c, event_type = "RISK_INDICATOR_RUN", table_name = "ri_runs",
        record_id = run_id,
        operation = sprintf("Risk indicators run for plan version %s (%s)",
                            plan$version, status),
        details = .dsm_json(list(
          study_id = study_id, plan_id = plan$plan_id,
          plan_version = plan$version, spec_hash = plan$spec_hash,
          as_of = .ri_ts(as_of), audit_head_id = audit_head,
          n_definitions = length(defs), n_restricted = sum(restricted),
          status_counts = counts)),
        user_id = user_id, ip_address = ip_address, session_id = session_id
      )

      breach_counts <- .ri_open_breaches(
        c, study_id, run_id, results, result_ids, defs, stop_types,
        user_id, finished_at, ip_address = ip_address,
        session_id = session_id)
      c(list(run_id = run_id), breach_counts)
    })
    run_id <- written$run_id

    list(success = TRUE, run_id = run_id, status = status,
         breaches_opened = written$opened,
         breaches_escalated = written$escalated,
         results = ri_results(conn, run_id))
  }, error = function(e) {
    list(success = FALSE, error = conditionMessage(e))
  })
}


#' Results of a Risk Indicator Run
#'
#' @param conn A DBI connection or pool.
#' @param run_id The run.
#' @return A data frame of the run's results, in the order they were
#'   computed (empty when there are none or the tables do not exist).
#' @export
ri_results <- function(conn, run_id) {
  if (!isTRUE(tryCatch(DBI::dbExistsTable(conn, "ri_results"),
                       error = function(e) FALSE))) {
    return(data.frame(result_id = integer(0), run_id = integer(0),
                      def_key = character(0), status = character(0)))
  }
  DBI::dbGetQuery(conn, "
    SELECT * FROM ri_results WHERE run_id = ? ORDER BY result_id
  ", params = list(run_id))
}


#' Risk Indicator Runs of a Study
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study.
#' @return A data frame of runs, most recent first (empty when there
#'   are none or the tables do not exist).
#' @export
ri_runs <- function(conn, study_id) {
  if (!isTRUE(tryCatch(DBI::dbExistsTable(conn, "ri_runs"),
                       error = function(e) FALSE))) {
    return(data.frame(run_id = integer(0), study_id = character(0),
                      status = character(0)))
  }
  DBI::dbGetQuery(conn, "
    SELECT * FROM ri_runs WHERE study_id = ? ORDER BY run_id DESC
  ", params = list(study_id))
}


# =============================================================================
# Breaches
# =============================================================================

.ri_severity_rank <- c(warning = 1L, alert = 2L)

# Moves a reviewer can make (design Section 7.5). `acknowledged` may
# also be judged not actionable, which the design's diagram leaves out
# but which a reviewer needs once a breach has been looked into.
.ri_breach_moves <- list(
  open = c("acknowledged", "not_actionable"),
  acknowledged = c("action_taken", "not_actionable"),
  action_taken = "closed",
  not_actionable = "closed",
  closed = character(0)
)


#' Append One Breach Event and Its Audit Record (internal)
#'
#' @param conn A DBI connection, inside a transaction.
#' @param breach_id,event_type,from_state,to_state,severity,run_id,result_id,user_id,at,note,signature_code
#'   Event content.
#' @param ip_address,session_id Client address and session token for
#'   the audit record, when the event comes from the application.
#' @return The new `event_id`.
#' @keywords internal
.ri_insert_breach_event <- function(conn, breach_id, event_type, from_state,
                                    to_state, severity, user_id, at,
                                    run_id = NULL, result_id = NULL,
                                    note = NULL, signature_code = NULL,
                                    ip_address = NULL, session_id = NULL) {
  na_chr <- function(x) if (is.null(x)) NA_character_ else as.character(x)
  na_int <- function(x) if (is.null(x)) NA_integer_ else as.integer(x)
  event_id <- DBI::dbGetQuery(conn, "
    INSERT INTO ri_breach_events (
      breach_id, event_type, from_state, to_state, severity, run_id,
      result_id, user_id, event_at, note, signature_code
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    RETURNING event_id AS id
  ", params = list(breach_id, event_type, na_chr(from_state), to_state,
                   severity, na_int(run_id), na_int(result_id), user_id, at,
                   na_chr(note), na_chr(signature_code)))$id[1]

  .append_audit_record(
    conn, event_type = "RISK_THRESHOLD_BREACH",
    table_name = "ri_breach_events", record_id = event_id,
    operation = sprintf("Breach %s %s: %s -> %s (%s)", breach_id, event_type,
                        if (is.null(from_state)) "(new)" else from_state,
                        to_state, severity),
    details = .dsm_json(list(breach_id = breach_id, event_type = event_type,
                             from_state = from_state, to_state = to_state,
                             severity = severity, run_id = run_id,
                             result_id = result_id,
                             signature_code = signature_code)),
    user_id = user_id, ip_address = ip_address, session_id = session_id
  )
  event_id
}


#' Current State of Breaches (internal)
#'
#' @param conn A DBI connection or pool.
#' @param breach_ids Breach ids.
#' @return A data frame with `breach_id`, `state`, `severity`,
#'   `last_event_at`, `closed_at`, and `resolution`, one row per breach
#'   that has events.
#' @keywords internal
.ri_breach_current <- function(conn, breach_ids) {
  empty <- data.frame(breach_id = integer(0), state = character(0),
                      severity = character(0), last_event_at = character(0),
                      closed_at = character(0), resolution = character(0))
  if (length(breach_ids) == 0) return(empty)
  ev <- DBI::dbGetQuery(conn, sprintf("
    SELECT breach_id, event_id, to_state, severity, event_at, note
    FROM ri_breach_events WHERE breach_id IN (%s) ORDER BY event_id
  ", paste(rep("?", length(breach_ids)), collapse = ", ")),
    params = as.list(as.integer(breach_ids)))
  if (nrow(ev) == 0) return(empty)
  do.call(rbind, lapply(split(ev, ev$breach_id), function(e) {
    last <- e[nrow(e), ]
    closed <- last$to_state == "closed"
    data.frame(breach_id = last$breach_id, state = last$to_state,
               severity = last$severity, last_event_at = last$event_at,
               closed_at = if (closed) last$event_at else NA_character_,
               resolution = if (closed) last$note else NA_character_)
  }))
}


#' Open or Escalate Breaches From a Run's Results (internal)
#'
#' Runs inside the run's transaction, after its results are written.
#'
#' @param conn A DBI connection, inside a transaction.
#' @param study_id,run_id The run.
#' @param results The run's result rows, or `NULL`.
#' @param result_ids Their `result_id`s, in the same order.
#' @param defs The definitions from `.ri_definitions()`.
#' @param stop_types Indicator types named by the plan's stopping rules.
#' @param user_id The user running the indicators.
#' @param at Timestamp for the events.
#' @param ip_address,session_id Passed to the audit records.
#' @return `list(opened, escalated)` counts.
#' @keywords internal
.ri_open_breaches <- function(conn, study_id, run_id, results, result_ids,
                              defs, stop_types, user_id, at,
                              ip_address = NULL, session_id = NULL) {
  counts <- list(opened = 0L, escalated = 0L)
  if (is.null(results)) return(counts)
  hits <- which(results$status %in% names(.ri_severity_rank) &
                  !is.na(results$grain_key))
  if (length(hits) == 0) return(counts)
  def_by_key <- stats::setNames(defs, vapply(defs, `[[`, "", "def_key"))

  for (i in hits) {
    r <- results[i, ]
    open <- DBI::dbGetQuery(conn, "
      SELECT breach_id FROM ri_breaches
      WHERE study_id = ? AND def_key = ? AND grain_key = ?
      ORDER BY breach_id
    ", params = list(study_id, r$def_key, r$grain_key))$breach_id
    cur <- .ri_breach_current(conn, open)
    cur <- cur[cur$state != "closed", , drop = FALSE]

    if (nrow(cur) == 0) {
      def <- def_by_key[[r$def_key]]
      breach_id <- DBI::dbGetQuery(conn, "
        INSERT INTO ri_breaches (
          study_id, def_key, risk_id, ri_type, grain, grain_key,
          opened_run_id, first_result_id, opened_at, review_role,
          stopping_rule
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        RETURNING breach_id AS id
      ", params = list(
        study_id, r$def_key, r$risk_id, r$ri_type, r$grain, r$grain_key,
        run_id, result_ids[i], at,
        if (is.null(def$review_role)) NA_character_ else def$review_role,
        as.integer(r$ri_type %in% stop_types)
      ))$id[1]
      .ri_insert_breach_event(conn, breach_id, "opened", NULL, "open",
                              r$status, user_id, at, run_id = run_id,
                              result_id = result_ids[i],
                              ip_address = ip_address,
                              session_id = session_id)
      counts$opened <- counts$opened + 1L
    } else {
      b <- cur[nrow(cur), ]
      if (.ri_severity_rank[[r$status]] > .ri_severity_rank[[b$severity]]) {
        .ri_insert_breach_event(conn, b$breach_id, "escalated", b$state,
                                b$state, r$status, user_id, at,
                                run_id = run_id, result_id = result_ids[i],
                                ip_address = ip_address,
                                session_id = session_id)
        counts$escalated <- counts$escalated + 1L
      }
    }
  }
  counts
}


#' Breaches of a Study
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study.
#' @param state Optional state or states to keep (`open`,
#'   `acknowledged`, `action_taken`, `not_actionable`, `closed`).
#' @return A data frame, most recent first: the breach columns plus its
#'   current `state`, `severity`, `last_event_at`, `closed_at`, and
#'   `resolution` (empty when there are none or the tables do not
#'   exist).
#' @export
ri_breaches <- function(conn, study_id, state = NULL) {
  if (!isTRUE(tryCatch(DBI::dbExistsTable(conn, "ri_breaches"),
                       error = function(e) FALSE))) {
    return(data.frame(breach_id = integer(0), study_id = character(0),
                      state = character(0), severity = character(0)))
  }
  b <- DBI::dbGetQuery(conn, "
    SELECT * FROM ri_breaches WHERE study_id = ? ORDER BY breach_id DESC
  ", params = list(study_id))
  cur <- .ri_breach_current(conn, b$breach_id)
  out <- merge(b, cur, by = "breach_id", all.x = TRUE, sort = FALSE)
  out <- out[order(-out$breach_id), , drop = FALSE]
  if (!is.null(state)) out <- out[out$state %in% state, , drop = FALSE]
  rownames(out) <- NULL
  out
}


#' Events of One Breach
#'
#' @param conn A DBI connection or pool.
#' @param breach_id The breach.
#' @return A data frame of its events, oldest first.
#' @export
ri_breach_events <- function(conn, breach_id) {
  if (!isTRUE(tryCatch(DBI::dbExistsTable(conn, "ri_breach_events"),
                       error = function(e) FALSE))) {
    return(data.frame(event_id = integer(0), breach_id = integer(0),
                      to_state = character(0)))
  }
  DBI::dbGetQuery(conn, "
    SELECT * FROM ri_breach_events WHERE breach_id = ? ORDER BY event_id
  ", params = list(breach_id))
}


#' Check a Signature Presented to Close a Breach (internal)
#'
#' The signature must exist, be valid, be a `REVIEWED_BY` signature on
#' this breach's row by the user closing it, still match the row, and
#' not have been used before.
#'
#' @param conn A DBI connection, inside a transaction.
#' @param signature_code The code from [apply_electronic_signature()].
#' @param breach_id The breach.
#' @param user_id The user closing it.
#' @return `invisible(TRUE)`; stops with a message otherwise.
#' @keywords internal
.ri_check_breach_signature <- function(conn, signature_code, breach_id,
                                       user_id) {
  if (is.null(signature_code) || !nzchar(signature_code)) {
    stop("Closing a breach needs an electronic signature (REVIEWED_BY) ",
         "on the breach")
  }
  sig <- if (DBI::dbExistsTable(conn, "electronic_signatures")) {
    DBI::dbGetQuery(conn, "
      SELECT * FROM electronic_signatures WHERE signature_code = ?
    ", params = list(signature_code))
  } else {
    data.frame()
  }
  if (nrow(sig) == 0) stop("Signature ", signature_code, " not found")
  if (!isTRUE(as.logical(as.integer(sig$is_valid[1])))) {
    stop("Signature ", signature_code, " has been invalidated")
  }
  if (!identical(sig$table_name[1], "ri_breaches") ||
      !identical(as.character(sig$record_id[1]), as.character(breach_id))) {
    stop("Signature ", signature_code, " is not on breach ", breach_id)
  }
  if (!identical(sig$signature_meaning[1], "REVIEWED_BY")) {
    stop("Signature ", signature_code, " has meaning ",
         sig$signature_meaning[1], ", not REVIEWED_BY")
  }
  if (!identical(as.character(sig$signer_user_id[1]), user_id)) {
    stop("Signature ", signature_code, " was applied by ",
         sig$signer_user_id[1], ", not by ", user_id)
  }
  if (!identical(compute_record_hash(conn, "ri_breaches", breach_id),
                 sig$record_hash[1])) {
    stop("Breach ", breach_id, " has changed since it was signed")
  }
  used <- DBI::dbGetQuery(conn, "
    SELECT COUNT(*) AS n FROM ri_breach_events WHERE signature_code = ?
  ", params = list(signature_code))$n[1]
  if (used > 0) stop("Signature ", signature_code, " has already been used")
  invisible(TRUE)
}


#' Can This User Make This Move? (internal)
#'
#' Every check of [ri_breach_update()] except the signature: the
#' breach exists, the move is allowed from its current state, the user
#' holds its review role (or `pi`), and a note is given where one is
#' required. The application calls it before asking for a signature,
#' so that a move that would be refused does not leave an unused
#' signature behind; [ri_breach_update()] calls it again inside its
#' transaction.
#'
#' @param conn A DBI connection or pool.
#' @param breach_id,to_state,user_id,note As for [ri_breach_update()].
#' @return `list(problem, from, severity, allowed_roles)`; `problem` is
#'   `NULL` when the move may be made.
#' @keywords internal
.ri_breach_move_check <- function(conn, breach_id, to_state, user_id,
                                  note = NULL) {
  fail <- function(msg, ...) list(problem = msg, ...)
  if (!isTRUE(to_state %in% names(.ri_breach_moves))) {
    return(fail(paste0("Unknown breach state: ", to_state)))
  }
  b <- DBI::dbGetQuery(conn, "
    SELECT breach_id, review_role FROM ri_breaches WHERE breach_id = ?
  ", params = list(breach_id))
  if (nrow(b) == 0) return(fail(paste0("Breach ", breach_id, " not found")))
  cur <- .ri_breach_current(conn, breach_id)
  from <- cur$state[1]
  allowed <- c(if (!is.na(b$review_role[1])) b$review_role[1], "pi")
  info <- list(from = from, severity = cur$severity[1],
               allowed_roles = allowed)
  if (!to_state %in% .ri_breach_moves[[from]]) {
    return(c(list(problem = paste0("A breach cannot move from ", from,
                                   " to ", to_state)), info))
  }
  role <- DBI::dbGetQuery(conn, "
    SELECT role FROM edc_users WHERE user_id = ?
  ", params = list(user_id))$role
  if (length(role) == 0 || !.normalize_role_name(role[1]) %in%
        .normalize_role_name(allowed)) {
    return(c(list(problem = paste0(
      "Only a user with role ", paste(allowed, collapse = " or "),
      " may review this breach")), info))
  }
  has_note <- !is.null(note) && nzchar(trimws(note))
  if (to_state %in% c("action_taken", "not_actionable", "closed") &&
        !has_note) {
    return(c(list(problem = if (to_state == "closed") {
      "Closing a breach needs a resolution"
    } else {
      paste0("Moving a breach to ", to_state, " needs a note")
    }), info))
  }
  c(list(problem = NULL), info)
}


#' Move a Breach Through Its Review
#'
#' Allowed moves (design Section 7.5): `open` -> `acknowledged` or
#' `not_actionable`; `acknowledged` -> `action_taken` or
#' `not_actionable`; `action_taken` or `not_actionable` -> `closed`.
#'
#' Every move is made by a user whose role is the definition's
#' `review_role`, recorded when the breach opened, or `pi`; with no
#' `review_role`, only `pi`. `action_taken` and `not_actionable` need a
#' `note` saying what was done or why nothing was. Closing needs a
#' `note`, which is the resolution, and a `REVIEWED_BY` signature on the
#' breach (table `ri_breaches`, record `breach_id`) applied by the same
#' user. The signature binds to the breach row, which does not change,
#' not to the resolution text: the text is held in the closing event,
#' written in the same transaction with the signature code and its own
#' audit record.
#'
#' zzedc takes no action on the study for a breach, including one whose
#' indicator a stopping rule names (`stopping_rule` in [ri_breaches()]).
#'
#' @param conn A DBI connection or pool.
#' @param breach_id The breach.
#' @param to_state Target state.
#' @param user_id The user making the move (`edc_users.user_id`).
#' @param note Free text; required as described above.
#' @param signature_code Signature code, to close.
#' @param ip_address,session_id Client address and session token for
#'   the audit record, when the move is made in the application.
#' @return `list(success = TRUE, breach_id, state)` or
#'   `list(success = FALSE, error)`.
#' @export
ri_breach_update <- function(conn, breach_id, to_state, user_id, note = NULL,
                             signature_code = NULL, ip_address = NULL,
                             session_id = NULL) {
  # Evaluated before the transaction opens; see dsm_transition().
  force(note)
  force(signature_code)
  if (!is.null(note) && !nzchar(trimws(note))) note <- NULL
  tryCatch({
    if (!isTRUE(tryCatch(DBI::dbExistsTable(conn, "ri_breaches"),
                         error = function(e) FALSE))) {
      stop("This database has no breaches")
    }
    now <- .ri_ts(Sys.time())

    .with_db_transaction(conn, function(c) {
      study <- DBI::dbGetQuery(c, "
        SELECT study_id FROM ri_breaches WHERE breach_id = ?
      ", params = list(breach_id))$study_id
      if (length(study) == 0) stop("Breach ", breach_id, " not found")
      .lock_dsm_study(c, study[1])

      chk <- .ri_breach_move_check(c, breach_id, to_state, user_id, note)
      if (!is.null(chk$problem)) stop(chk$problem)
      if (to_state == "closed") {
        .ri_check_breach_signature(c, signature_code, breach_id, user_id)
      } else if (!is.null(signature_code)) {
        stop("A signature is used only to close a breach")
      }

      .ri_insert_breach_event(c, breach_id, "review", chk$from, to_state,
                              chk$severity, user_id, now, note = note,
                              signature_code = signature_code,
                              ip_address = ip_address,
                              session_id = session_id)
    })
    list(success = TRUE, breach_id = breach_id, state = to_state)
  }, error = function(e) {
    list(success = FALSE, error = conditionMessage(e))
  })
}


# =============================================================================
# Built-in indicators
# =============================================================================

#' Complete Entries in a Window, With Their Site (internal)
#'
#' Complete entries only, and only the first entry of a double-entered
#' pair, as the reports count them (`get_data_entries(canonical_dde_only
#' = TRUE)`). The site is the subject's current site; a subject with no
#' site, or no `subjects` row, gets `NA`.
#'
#' @param conn A DBI connection or pool.
#' @param crf_code Form code, or `NULL` for every form.
#' @param window_start,window_end `POSIXct` bounds (start may be `NULL`).
#' @return The `get_data_entries()` data frame plus `site_id`.
#' @keywords internal
.ri_entries <- function(conn, crf_code, window_start, window_end) {
  e <- get_data_entries(conn, crf_code = crf_code, include_incomplete = FALSE,
                        canonical_dde_only = TRUE)
  if (nrow(e) > 0) {
    created <- e$created_date
    if (!inherits(created, "POSIXct")) {
      created <- as.POSIXct(as.character(created), tz = "UTC")
    }
    keep <- !is.na(created) & created <= window_end
    if (!is.null(window_start)) keep <- keep & created > window_start
    e <- e[keep, , drop = FALSE]
  }
  e$site_id <- if (nrow(e) == 0) character(0) else NA_character_
  if (nrow(e) > 0 && DBI::dbExistsTable(conn, "subjects") &&
        "site_id" %in% DBI::dbListFields(conn, "subjects")) {
    s <- DBI::dbGetQuery(conn, "SELECT subject_id, site_id FROM subjects")
    e$site_id <- as.character(s$site_id[match(e$subject_id, s$subject_id)])
  }
  e
}


.ri_no_site <- "(no site)"


#' Aggregate Per-Entry Counts by Grain (internal)
#'
#' @param site_id Site of each entry (`NA` for none).
#' @param numerator Per-entry numerator.
#' @param grain `"study"` or `"site"`.
#' @return `data.frame(grain_key, numerator, denominator, value)`; one
#'   row for the study, or one per site, with entries that have no site
#'   under `"(no site)"` so that site rows sum to the study row.
#' @keywords internal
.ri_aggregate <- function(site_id, numerator, grain) {
  key <- if (grain == "site") {
    ifelse(is.na(site_id) | !nzchar(site_id), .ri_no_site, site_id)
  } else {
    rep("study", length(numerator))
  }
  if (length(key) == 0) {
    return(data.frame(grain_key = character(0), numerator = numeric(0),
                      denominator = numeric(0), value = numeric(0)))
  }
  keys <- sort(unique(key))
  num <- vapply(keys, function(k) sum(numerator[key == k]), numeric(1))
  den <- vapply(keys, function(k) sum(key == k), numeric(1))
  data.frame(grain_key = keys, numerator = num, denominator = den,
             value = ifelse(den > 0, num / den, NA_real_), row.names = NULL)
}


#' Is a Field Value Missing? (internal)
#' @param v A parsed field value.
#' @return `TRUE` for `NULL`, `NA`, or a blank string.
#' @keywords internal
.ri_is_missing <- function(v) {
  if (is.null(v) || length(v) == 0) return(TRUE)
  v <- v[[1]]
  if (is.null(v) || (length(v) == 1 && is.na(v))) return(TRUE)
  is.character(v) && !nzchar(trimws(v))
}


.ri_missing_field_rate <- function(conn, study_id, window_start, window_end,
                                   grain, params) {
  crf <- params$crf_code %||% params$form
  field <- params$field
  if (is.null(crf) || is.null(field)) {
    stop("missing_field_rate needs params crf_code and field")
  }
  e <- .ri_entries(conn, crf, window_start, window_end)
  missing <- vapply(e$fields, function(f) .ri_is_missing(f[[field]]),
                    logical(1))
  .ri_aggregate(e$site_id, as.numeric(missing), grain)
}


.ri_correction_rate <- function(conn, study_id, window_start, window_end,
                                grain, params) {
  e <- .ri_entries(conn, params$crf_code %||% params$form %||% NULL,
                   window_start, window_end)
  n <- numeric(nrow(e))
  if (nrow(e) > 0 && DBI::dbExistsTable(conn, "correction_requests")) {
    applied <- DBI::dbGetQuery(conn, "
      SELECT record_id FROM correction_requests
      WHERE table_name = 'data_entries' AND status = 'APPLIED'
    ")$record_id
    n <- vapply(e$entry_id, function(id) sum(applied == id), numeric(1))
  }
  .ri_aggregate(e$site_id, n, grain)
}


#' Sites of Subjects (internal)
#'
#' @param conn A DBI connection or pool.
#' @param subject_ids Subject identifiers.
#' @return Each subject's current site, `NA` when it has none.
#' @keywords internal
.ri_subject_sites <- function(conn, subject_ids) {
  out <- rep(NA_character_, length(subject_ids))
  if (length(subject_ids) > 0 && DBI::dbExistsTable(conn, "subjects") &&
        "site_id" %in% DBI::dbListFields(conn, "subjects")) {
    s <- DBI::dbGetQuery(conn, "SELECT subject_id, site_id FROM subjects")
    out <- as.character(s$site_id[match(subject_ids, s$subject_id)])
  }
  out
}


#' Audit Records of One Type in a Window (internal)
#'
#' Read in R rather than compared in SQL, because the stored timestamp
#' type differs by backend. Audit timestamps are written in UTC.
#'
#' @param conn A DBI connection or pool.
#' @param event_type An audit event type.
#' @param window_start,window_end `POSIXct` bounds (start may be `NULL`).
#' @return `audit_id`, `at` (`POSIXct`), `record_id`, and `details`,
#'   in audit order.
#' @keywords internal
.ri_audit_events <- function(conn, event_type, window_start, window_end) {
  a <- DBI::dbGetQuery(conn, "
    SELECT audit_id, timestamp, record_id, details FROM audit_log
    WHERE event_type = ? ORDER BY audit_id
  ", params = list(event_type))
  at <- a$timestamp
  if (!inherits(at, "POSIXct")) at <- as.POSIXct(as.character(at), tz = "UTC")
  keep <- !is.na(at) & at <= window_end
  if (!is.null(window_start)) keep <- keep & at > window_start
  data.frame(audit_id = a$audit_id[keep], at = at[keep],
             record_id = as.character(a$record_id[keep]),
             details = as.character(a$details[keep]))
}


.ri_audit_integrity <- function(conn, study_id, window_start, window_end,
                                grain, params) {
  v <- verify_audit_integrity(conn = conn)
  if (is.null(v$valid)) stop("verify_audit_integrity() gave no result")
  bad <- as.numeric(!isTRUE(v$valid))
  data.frame(grain_key = "study", numerator = bad, denominator = 1,
             value = bad)
}


.ri_security_check <- function(conn, study_id, window_start, window_end,
                               grain, params) {
  ev <- .ri_audit_events(conn, "COMPLIANCE_CHECK", window_start, window_end)
  if (nrow(ev) == 0) {
    return(data.frame(grain_key = character(0), numerator = numeric(0),
                      denominator = numeric(0), value = numeric(0)))
  }
  last <- tryCatch(jsonlite::fromJSON(ev$details[nrow(ev)]),
                   error = function(e) list())
  bad <- as.numeric(!identical(last$at_rest, "yes"))
  data.frame(grain_key = "study", numerator = bad, denominator = 1,
             value = bad)
}


.ri_unblinding_events <- function(conn, study_id, window_start, window_end,
                                  grain, params) {
  ev <- .ri_audit_events(conn, "EMERGENCY_UNBLIND", window_start, window_end)
  randomized <- character(0)
  if (DBI::dbExistsTable(conn, "randomization_history")) {
    r <- DBI::dbGetQuery(conn, "
      SELECT subject_id, randomized_date FROM randomization_history
    ")
    at <- r$randomized_date
    if (!inherits(at, "POSIXct")) {
      at <- as.POSIXct(as.character(at), tz = "UTC")
    }
    randomized <- unique(r$subject_id[is.na(at) | at <= window_end])
  }
  key_of <- function(ids) {
    if (grain == "site") {
      s <- .ri_subject_sites(conn, ids)
      ifelse(is.na(s) | !nzchar(s), .ri_no_site, s)
    } else {
      rep("study", length(ids))
    }
  }
  ev_key <- key_of(ev$record_id)
  rand_key <- key_of(randomized)
  keys <- sort(unique(c(ev_key, rand_key)))
  if (length(keys) == 0) {
    return(data.frame(grain_key = character(0), numerator = numeric(0),
                      denominator = numeric(0), value = numeric(0)))
  }
  num <- vapply(keys, function(k) sum(ev_key == k), numeric(1))
  den <- vapply(keys, function(k) sum(rand_key == k), numeric(1))
  data.frame(grain_key = keys, numerator = num, denominator = den,
             value = num, row.names = NULL)
}


#' Register the Built-in Indicator Types (internal)
#'
#' Idempotent; called whenever the registry is read.
#'
#' @return `invisible(TRUE)`.
#' @keywords internal
.ri_ensure_builtins <- function() {
  # Registers only the built-ins not yet present, so a study's
  # replacement of one (replace = TRUE) is kept.
  add <- function(name, ...) {
    if (!exists(name, envir = .ri_registry_env, inherits = FALSE)) {
      ri_register(name, ...)
    }
  }
  add(
    "missing_field_rate", .ri_missing_field_rate, category = "data_quality",
    direction = "higher_worse",
    description = paste(
      "Share of complete entries of a form (params crf_code) in which a",
      "field (params field) is blank or missing."),
    data_sources = c("data_entries", "subjects"))
  add(
    "correction_rate", .ri_correction_rate, category = "data_quality",
    direction = "higher_worse",
    description = paste(
      "Applied corrections per complete entry, over entries created in",
      "the window (optionally one form, params crf_code)."),
    data_sources = c("data_entries", "correction_requests", "subjects"))
  add(
    "audit_integrity", .ri_audit_integrity, category = "data_quality",
    direction = "higher_worse", grains = "study",
    description = paste(
      "1 if verify_audit_integrity() fails, else 0. It checks the audit",
      "chain as it is when the run executes, not as of the window end."),
    data_sources = c("audit_log", "audit_chain"))
  add(
    "security_check", .ri_security_check, category = "other",
    direction = "higher_worse", grains = "study",
    description = paste(
      "1 if the latest startup compliance check in the window found",
      "storage not encrypted at rest, else 0; insufficient with no check."),
    data_sources = "audit_log")
  add(
    "unblinding_events", .ri_unblinding_events, category = "other",
    direction = "higher_worse",
    description = paste(
      "Emergency unblindings in the window (a count, not a rate); the",
      "denominator is the number of subjects randomized by the window end."),
    data_sources = c("audit_log", "randomization_history", "subjects"))
  invisible(TRUE)
}
