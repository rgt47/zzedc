# Risk indicator engine (Phase 2, slice 1 of
# docs/nih-dsm-monitoring-plan-design-2026-11-23.md, Section 7):
# the indicator registry, threshold statuses, runs and results, and the
# first two built-in indicators. Breaches, the dashboard, templates,
# and the study indicators file come in later slices.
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
#' @param replace Whether an existing type of the same name may be
#'   replaced. Defaults to `FALSE`.
#' @return `invisible(TRUE)`.
#' @export
ri_register <- function(name, fun, category,
                        direction = c("higher_worse", "lower_worse"),
                        description, data_sources = character(0),
                        replace = FALSE) {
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
  if (!isTRUE(replace) && exists(name, envir = .ri_registry_env,
                                 inherits = FALSE)) {
    stop("indicator type '", name, "' is already registered", call. = FALSE)
  }
  assign(name, list(name = name, fun = fun, category = category,
                    direction = direction, description = description,
                    data_sources = as.character(data_sources)),
         envir = .ri_registry_env)
  invisible(TRUE)
}


#' Registered Risk Indicator Types
#'
#' @return A data frame with one row per registered type: `name`,
#'   `category`, `direction`, `description`, `data_sources` (comma
#'   separated).
#' @export
ri_registry <- function() {
  .ri_ensure_builtins()
  nms <- sort(ls(.ri_registry_env))
  if (length(nms) == 0) {
    return(data.frame(name = character(0), category = character(0),
                      direction = character(0), description = character(0),
                      data_sources = character(0)))
  }
  do.call(rbind, lapply(nms, function(n) {
    t <- get(n, envir = .ri_registry_env)
    data.frame(name = t$name, category = t$category,
               direction = t$direction, description = t$description,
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
#' Idempotent. Creates `ri_runs` and `ri_results`. Both are
#' append-only: a run is written once, with its final status, after
#' every indicator has been computed. Also creates the monitoring-plan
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
  if (!isTRUE(def$grain %in% c("study", "site"))) {
    return(fail(paste0("grain '", def$grain, "' is not supported")))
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
#' @return `list(success = TRUE, run_id, status, results)` or
#'   `list(success = FALSE, error)`. `status` is `completed` or
#'   `completed_with_errors`.
#' @export
ri_run <- function(conn, study_id, as_of = Sys.time(), user_id) {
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

    run_id <- .with_db_transaction(conn, function(c) {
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

      if (!is.null(results)) {
        for (i in seq_len(nrow(results))) {
          r <- results[i, ]
          DBI::dbExecute(c, "
            INSERT INTO ri_results (
              run_id, def_key, risk_id, ri_type, grain, grain_key,
              numerator, denominator, value, status, direction, warning,
              alert, min_denominator, window_start, window_end, message
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ", params = unname(as.list(c(list(run_id), as.list(r)))))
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
        user_id = user_id
      )
      run_id
    })

    list(success = TRUE, run_id = run_id, status = status,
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


#' Register the Built-in Indicator Types (internal)
#'
#' Idempotent; called whenever the registry is read.
#'
#' @return `invisible(TRUE)`.
#' @keywords internal
.ri_ensure_builtins <- function() {
  if (exists("missing_field_rate", envir = .ri_registry_env,
             inherits = FALSE)) {
    return(invisible(TRUE))
  }
  ri_register(
    "missing_field_rate", .ri_missing_field_rate, category = "data_quality",
    direction = "higher_worse",
    description = paste(
      "Share of complete entries of a form (params crf_code) in which a",
      "field (params field) is blank or missing."),
    data_sources = c("data_entries", "subjects"))
  ri_register(
    "correction_rate", .ri_correction_rate, category = "data_quality",
    direction = "higher_worse",
    description = paste(
      "Applied corrections per complete entry, over entries created in",
      "the window (optionally one form, params crf_code)."),
    data_sources = c("data_entries", "correction_requests", "subjects"))
  invisible(TRUE)
}
