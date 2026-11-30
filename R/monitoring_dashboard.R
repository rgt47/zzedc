# Monitoring dashboard (Phase 2, slices 4a and 4b of
# docs/nih-dsm-monitoring-plan-design-2026-11-23.md, Section 7.10): the
# monitoring plan in effect, its indicators, and their breaches, with
# a button to run the indicators and a review panel for breaches,
# including the signed close.
#
# Everything shown is an aggregate (indicator results, breach states,
# plan lifecycle), so no read of participant records is logged here.


.ri_status_rank <- c(within = 1L, insufficient = 2L, error = 3L,
                     warning = 4L, alert = 5L)


#' Parse a Stored UTC Timestamp (internal)
#' @param x Character or `POSIXct`.
#' @return `POSIXct` in UTC.
#' @keywords internal
.ri_parse_ts <- function(x) {
  if (inherits(x, "POSIXct")) return(x)
  as.POSIXct(as.character(x), tz = "UTC")
}


#' Studies With a Monitoring Plan (internal)
#'
#' A zzedc database holds one study, but plans are keyed by the study
#' id in their spec, so the dashboard reads the ids from the plans.
#'
#' @param conn A DBI connection or pool.
#' @return Character vector, possibly empty.
#' @keywords internal
.ri_dashboard_studies <- function(conn) {
  if (!isTRUE(tryCatch(.dsm_tables_exist(conn), error = function(e) FALSE))) {
    return(character(0))
  }
  sort(DBI::dbGetQuery(conn, "
    SELECT DISTINCT study_id FROM dsm_plan_versions
  ")$study_id)
}


#' Data Behind the Monitoring Dashboard (internal)
#'
#' Reads only; never creates tables or runs indicators.
#'
#' Runs are ordered by `as_of`, then `run_id`, so a run made for an
#' earlier window end does not stand in for the latest one. The tiles
#' come from the definitions of the plan version in effect, so a
#' definition with grain `arm` is shown as restricted (its results
#' are never stored) and one not yet computed as not run.
#'
#' An alert breach is overdue once it has been at alert severity for
#' longer than option `zzedc.ri_alert_open_days` (default 14 days),
#' counted from the event that set the severity to alert: its opening,
#' or its escalation. The latest run is stale once its `as_of` is
#' older than option `zzedc.ri_stale_run_days` (default 31 days). There
#' is no warning for an overdue monitoring report yet, because reports
#' are not produced yet.
#'
#' @param conn A DBI connection or pool.
#' @param study_id The study.
#' @param n_runs Number of recent runs for the trend lines.
#' @param now Time of evaluation (`POSIXct`).
#' @return A list: `plan` (or `NULL`), `runs`, `latest_run` (or
#'   `NULL`), `tiles`, `breaches`, `history`, `amendments`, and
#'   `warnings` (character).
#' @keywords internal
.ri_dashboard_data <- function(conn, study_id, n_runs = 10L,
                               now = Sys.time()) {
  out <- list(plan = NULL, runs = NULL, latest_run = NULL, tiles = NULL,
              breaches = NULL, history = NULL, amendments = NULL,
              warnings = character(0))
  plan <- dsm_plan_in_effect(conn, study_id)
  out$history <- tryCatch(dsm_plan_history(conn, study_id),
                          error = function(e) NULL)
  out$amendments <- tryCatch(dsm_amendments(conn, study_id),
                             error = function(e) NULL)
  if (is.null(plan)) {
    out$warnings <- "No monitoring-plan version is in effect for this study."
    return(out)
  }

  spec_json <- DBI::dbGetQuery(conn, "
    SELECT spec_json FROM dsm_plan_versions WHERE plan_id = ?
  ", params = list(plan$plan_id))$spec_json[1]
  spec <- jsonlite::fromJSON(spec_json, simplifyVector = FALSE)
  plan$report_frequency_months <- spec$review$report_frequency_months
  out$plan <- plan

  runs <- ri_runs(conn, study_id)
  if (nrow(runs) > 0) {
    runs$as_of_t <- .ri_parse_ts(runs$as_of)
    runs <- runs[order(runs$as_of_t, runs$run_id, decreasing = TRUE), ,
                 drop = FALSE]
    runs <- utils::head(runs, n_runs)
    out$runs <- runs
    out$latest_run <- runs[1, , drop = FALSE]
  }

  results <- if (is.null(out$runs)) NULL else DBI::dbGetQuery(conn, sprintf("
    SELECT run_id, def_key, grain_key, numerator, denominator, value, status
    FROM ri_results WHERE run_id IN (%s)
  ", paste(rep("?", nrow(out$runs)), collapse = ", ")),
    params = as.list(as.integer(out$runs$run_id)))

  worst_row <- function(r) {
    if (is.null(r) || nrow(r) == 0) return(NULL)
    r[which.max(.ri_status_rank[r$status]), , drop = FALSE]
  }
  defs <- .ri_definitions(spec)
  chron <- if (is.null(out$runs)) integer(0) else rev(out$runs$run_id)
  out$tiles <- do.call(rbind, lapply(defs, function(d) {
    restricted <- identical(d$grain, "arm")
    latest <- if (restricted || is.null(out$latest_run)) NULL else {
      results[results$run_id == out$latest_run$run_id &
                results$def_key == d$def_key, , drop = FALSE]
    }
    w <- worst_row(latest)
    trend <- if (restricted) numeric(0) else vapply(chron, function(id) {
      x <- worst_row(results[results$run_id == id &
                               results$def_key == d$def_key, , drop = FALSE])
      if (is.null(x)) NA_real_ else as.numeric(x$value)
    }, numeric(1))
    status <- if (restricted) "restricted" else if (is.null(w)) "not_run" else
      w$status
    data.frame(
      def_key = d$def_key, risk_id = d$risk_id, ri_type = d$ri_type,
      grain = d$grain, status = status,
      worst_grain_key = if (is.null(w)) NA_character_ else w$grain_key,
      value = if (is.null(w)) NA_real_ else as.numeric(w$value),
      numerator = if (is.null(w)) NA_real_ else as.numeric(w$numerator),
      denominator = if (is.null(w)) NA_real_ else as.numeric(w$denominator),
      n_rows = if (is.null(latest)) 0L else nrow(latest),
      warning = d$warning %||% NA_real_, alert = d$alert %||% NA_real_,
      trend = I(list(trend)))
  }))

  br <- ri_breaches(conn, study_id)
  if (nrow(br) > 0) {
    br$alert_since <- as.POSIXct(NA, tz = "UTC")
    for (i in which(br$severity == "alert")) {
      ev <- ri_breach_events(conn, br$breach_id[i])
      first_alert <- ev$event_at[ev$severity == "alert"][1]
      br$alert_since[i] <- .ri_parse_ts(first_alert)
    }
    br$alert_days <- as.numeric(difftime(now, br$alert_since, units = "days"))
    limit <- as.numeric(getOption("zzedc.ri_alert_open_days", 14))
    br$overdue <- br$state != "closed" & br$severity == "alert" &
      !is.na(br$alert_days) & br$alert_days > limit
  }
  out$breaches <- br

  warnings <- character(0)
  if (is.null(out$latest_run)) {
    warnings <- c(warnings, "No risk indicator run has been recorded.")
  } else {
    stale <- as.numeric(getOption("zzedc.ri_stale_run_days", 31))
    age <- as.numeric(difftime(now, out$latest_run$as_of_t, units = "days"))
    if (age > stale) {
      warnings <- c(warnings, sprintf(
        "The latest run is %d days old (limit %d).", floor(age), stale))
    }
  }
  if (nrow(br) > 0 && any(br$overdue)) {
    n <- sum(br$overdue)
    warnings <- c(warnings, sprintf(
      "%d alert breach%s open longer than %d days.", n,
      if (n == 1) " has been" else "es have been",
      as.integer(getOption("zzedc.ri_alert_open_days", 14))))
  }
  out$warnings <- warnings
  out
}


#' Inline SVG Trend Line (internal)
#'
#' @param values Numeric values in time order; `NA` values are skipped.
#' @param width,height Size in pixels.
#' @return An `htmltools` tag, or `NULL` with fewer than two values.
#' @keywords internal
.ri_sparkline <- function(values, width = 96, height = 28) {
  ok <- which(!is.na(values))
  if (length(ok) < 2) return(NULL)
  v <- values[ok]
  x <- (ok - 1) / max(length(values) - 1, 1) * (width - 4) + 2
  rng <- range(v)
  y <- if (diff(rng) == 0) rep(height / 2, length(v)) else
    height - 2 - (v - rng[1]) / diff(rng) * (height - 4)
  pts <- paste(sprintf("%.1f,%.1f", x, y), collapse = " ")
  htmltools::HTML(sprintf(paste0(
    '<svg width="%d" height="%d" viewBox="0 0 %d %d" role="img" ',
    'aria-label="trend over recent runs"><polyline points="%s" ',
    'fill="none" stroke="currentColor" stroke-width="1.5"/></svg>'),
    width, height, width, height, pts))
}


#' Breach Table for Display (internal)
#'
#' @param br The `breaches` element of `.ri_dashboard_data()`, or `NULL`.
#' @param show_closed Whether to keep closed breaches.
#' @return A data frame with display column names (zero rows when
#'   there is nothing to show).
#' @keywords internal
.ri_breach_table <- function(br, show_closed = FALSE) {
  if (!is.null(br) && nrow(br) > 0 && !show_closed) {
    br <- br[br$state != "closed", , drop = FALSE]
  }
  if (is.null(br) || nrow(br) == 0) return(data.frame())
  data.frame(
    Breach = br$breach_id, Risk = br$risk_id, Indicator = br$ri_type,
    Grain = br$grain, Where = br$grain_key, State = br$state,
    Severity = br$severity, Opened = br$opened_at,
    `Days at alert` = ifelse(is.na(br$alert_days), NA, floor(br$alert_days)),
    Overdue = ifelse(br$overdue, "yes", ""),
    `Stopping rule` = ifelse(br$stopping_rule == 1, "yes", ""),
    Reviewer = ifelse(is.na(br$review_role), "PI", br$review_role),
    check.names = FALSE)
}


#' Plan History for Display (internal)
#'
#' @param h The `history` element of `.ri_dashboard_data()`, or `NULL`.
#' @param users `data.frame(user_id, username)` for showing who acted.
#' @return A data frame with display column names (zero rows when
#'   there is nothing to show).
#' @keywords internal
.ri_history_table <- function(h, users = NULL) {
  if (is.null(h) || nrow(h) == 0) return(data.frame())
  who <- as.character(h$user_id)
  if (!is.null(users) && nrow(users) > 0) {
    name <- users$username[match(who, users$user_id)]
    who <- ifelse(is.na(name), who, name)
  }
  blank <- function(x) ifelse(is.na(x), "", as.character(x))
  data.frame(
    Version = h$version, From = blank(h$from_status), To = h$to_status,
    `Recorded (UTC)` = blank(h$event_at), Effective = blank(h$effective_date),
    By = who, `ICO decision` = blank(h$ico_decision),
    Signature = blank(h$signature_code), Document = blank(h$document_ref),
    Note = blank(h$note), check.names = FALSE)
}


.ri_run_roles <- c("Admin", "PI", "Data Manager")

.ri_state_label <- c(open = "open", acknowledged = "acknowledged",
                     action_taken = "action taken",
                     not_actionable = "not actionable", closed = "closed")


.ri_tile_theme <- c(alert = "danger", warning = "warning", error = "secondary",
                    insufficient = "light", within = "success",
                    restricted = "light", not_run = "light")

.ri_status_label <- c(alert = "Alert", warning = "Warning", error = "Error",
                      insufficient = "Insufficient data", within = "Within",
                      restricted = "Restricted", not_run = "Not yet run")


#' One Indicator Tile (internal)
#' @param t One row of the `tiles` data frame.
#' @return A `bslib::value_box`.
#' @keywords internal
.ri_tile <- function(t) {
  value <- if (t$status %in% c("restricted", "not_run") || is.na(t$value)) {
    .ri_status_label[[t$status]]
  } else {
    format(signif(t$value, 3))
  }
  detail <- if (t$status == "restricted") {
    "Results by arm are computed only for unblinded review."
  } else if (t$status == "not_run") {
    "No result in the latest run."
  } else {
    paste0(.ri_status_label[[t$status]],
           if (!is.na(t$worst_grain_key) && t$grain == "site")
             paste0(" (worst site: ", t$worst_grain_key, ")") else "",
           if (!is.na(t$denominator))
             sprintf("; %s of %s", format(t$numerator), format(t$denominator))
           else "")
  }
  thresholds <- paste0(
    if (!is.na(t$warning)) paste0("warning ", t$warning) else NULL,
    if (!is.na(t$warning) && !is.na(t$alert)) ", " else NULL,
    if (!is.na(t$alert)) paste0("alert ", t$alert) else NULL)
  bslib::value_box(
    title = paste0(t$risk_id, ": ", t$ri_type, " (", t$grain, ")"),
    value = value,
    showcase = .ri_sparkline(t$trend[[1]]),
    showcase_layout = "top right",
    theme = .ri_tile_theme[[t$status]],
    p(detail),
    if (nzchar(thresholds)) p(class = "small", thresholds)
  )
}


#' Monitoring Dashboard UI
#'
#' The data and safety monitoring plan in effect: the plan, one tile
#' per indicator with a trend over recent runs, the breaches with a
#' review panel, and the plan's history and amendments.
#'
#' @param id The namespace id for the module.
#' @return UI elements.
#' @keywords internal
monitoring_ui <- function(id) {
  ns <- NS(id)
  div(
    class = "p-3",
    h4("Monitoring"),
    p(class = "text-muted",
      "The monitoring plan in effect and its risk indicators. Indicators ",
      "are also run by a scheduled job (ri_run()). Select a breach to ",
      "review it; closing one needs your electronic signature."),
    uiOutput(ns("study_picker")),
    uiOutput(ns("summary")),
    uiOutput(ns("warnings")),
    div(class = "d-flex align-items-center gap-3 mb-3",
        actionButton(ns("run_now"), "Run indicators now",
                     class = "btn btn-primary"),
        span(class = "text-muted small",
             "Evaluates every indicator of the plan in effect, as of now. ",
             "Admin, PI, or Data Manager.")),
    h5("Indicators"),
    uiOutput(ns("tiles")),
    h5(class = "mt-4", "Breaches"),
    checkboxInput(ns("show_closed"), "Include closed breaches", value = FALSE),
    DT::DTOutput(ns("breaches")),
    uiOutput(ns("review_panel")),
    h5(class = "mt-4", "Plan history"),
    DT::DTOutput(ns("history")),
    h5(class = "mt-4", "Amendments"),
    DT::DTOutput(ns("amendments")),
    div(class = "mt-3",
        actionButton(ns("refresh"), "Refresh",
                     class = "btn btn-outline-secondary"))
  )
}


#' Monitoring Dashboard Server
#'
#' @param id The namespace id for the module.
#' @param db_pool Database connection or pool (or a reactive returning
#'   one).
#' Any signed-in user may view the dashboard. Running the indicators
#' needs the `Admin`, `PI`, or `Data Manager` role; a refused attempt is
#' recorded as an `ACCESS`/`DENIED` audit event. A breach may be
#' reviewed by a user holding its review role, or `PI`, as
#' [ri_breach_update()] decides. Before a close is signed, every other
#' condition is checked, so a close that would be refused leaves no
#' signature behind. Runs, reviews, and signatures carry the session's
#' client address and token ([session_audit_context()]). The run date
#' cannot be set here: a run for an earlier window end would open and
#' escalate breaches as if current.
#'
#' @param user_session Reactive values with the authenticated user
#'   (`authenticated`, `user_id` from `edc_users.user_id`, `username`,
#'   `role`). Nothing is shown unless a user is signed in.
#' @return Invisible `NULL`.
#' @keywords internal
monitoring_server <- function(id, db_pool = NULL, user_session = NULL) {
  moduleServer(id, function(input, output, session) {
    .db <- function() if (shiny::is.reactive(db_pool)) db_pool() else db_pool
    guard <- .module_access_guard(user_session = user_session,
                                  session = session)
    refresh <- reactiveVal(0)
    observeEvent(input$refresh, refresh(refresh() + 1))

    studies <- reactive({
      guard$require()
      refresh()
      conn <- .db()
      shiny::req(conn)
      .ri_dashboard_studies(conn)
    })

    output$study_picker <- renderUI({
      s <- studies()
      if (length(s) < 2) return(NULL)
      selectInput(session$ns("study"), "Study", choices = s)
    })

    study <- reactive({
      s <- studies()
      if (length(s) == 0) return(NULL)
      if (!is.null(input$study) && input$study %in% s) input$study else s[1]
    })

    data <- reactive({
      guard$require()
      refresh()
      conn <- .db()
      shiny::req(conn)
      st <- study()
      if (is.null(st)) return(NULL)
      .ri_dashboard_data(conn, st)
    })

    output$summary <- renderUI({
      d <- data()
      if (is.null(d)) {
        return(div(class = "alert alert-secondary",
                   "No monitoring plan has been recorded in this database."))
      }
      br <- d$breaches
      open <- if (is.null(br) || nrow(br) == 0) br else br[br$state != "closed", ]
      n_open <- if (is.null(open)) 0L else nrow(open)
      n_alert <- if (is.null(open)) 0L else sum(open$severity == "alert")
      bslib::layout_columns(
        bslib::value_box(
          title = "Plan in effect",
          value = if (is.null(d$plan)) "None" else
            paste("Version", d$plan$version),
          if (!is.null(d$plan)) p(paste("In effect from",
                                        d$plan$in_effect_from))),
        bslib::value_box(
          title = "Latest run",
          value = if (is.null(d$latest_run)) "None" else
            format(d$latest_run$as_of_t, "%Y-%m-%d"),
          if (!is.null(d$latest_run)) p(paste0(
            "As of ", format(d$latest_run$as_of_t, "%Y-%m-%d %H:%M"),
            " UTC; ", d$latest_run$status))),
        bslib::value_box(title = "Open breaches", value = n_open,
                         theme = if (n_open > 0) "warning" else NULL),
        bslib::value_box(title = "Open at alert", value = n_alert,
                         theme = if (n_alert > 0) "danger" else NULL)
      )
    })

    output$warnings <- renderUI({
      d <- data()
      if (is.null(d) || length(d$warnings) == 0) return(NULL)
      div(class = "alert alert-warning", role = "alert",
          tags$ul(class = "mb-0", lapply(d$warnings, tags$li)))
    })

    output$tiles <- renderUI({
      d <- data()
      if (is.null(d) || is.null(d$tiles) || nrow(d$tiles) == 0) {
        return(p(class = "text-muted", "No indicators to show."))
      }
      do.call(bslib::layout_column_wrap,
              c(list(width = "280px"),
                lapply(seq_len(nrow(d$tiles)),
                       function(i) .ri_tile(d$tiles[i, ]))))
    })

    breach_rows <- reactive({
      d <- data()
      .ri_breach_table(if (is.null(d)) NULL else d$breaches,
                       show_closed = isTRUE(input$show_closed))
    })

    output$breaches <- DT::renderDT({
      shown <- breach_rows()
      if (nrow(shown) == 0) {
        return(DT::datatable(data.frame(Message = "No breaches."),
                             rownames = FALSE, options = list(dom = "t")))
      }
      DT::datatable(shown, rownames = FALSE, selection = "single",
                    options = list(pageLength = 10))
    })

    # --- Actions -----------------------------------------------------------

    .user_id <- function() as.character(user_session$user_id %||% NA)
    .audit_ctx <- function() session_audit_context(session)

    observeEvent(input$run_now, {
      guard$require_action("run risk indicators", roles = .ri_run_roles)
      conn <- .db()
      st <- study()
      shiny::req(conn, st)
      ctx <- .audit_ctx()
      r <- ri_run(conn, st, user_id = .user_id(),
                  ip_address = ctx$ip_address, session_id = ctx$session_id)
      if (isTRUE(r$success)) {
        shiny::showNotification(sprintf(
          "Indicators run (%s): %d breach%s opened, %d escalated.",
          r$status, r$breaches_opened, if (r$breaches_opened == 1) "" else "es",
          r$breaches_escalated), type = "message")
        refresh(refresh() + 1)
      } else {
        shiny::showNotification(paste("Not run:", r$error), type = "error",
                                duration = 8)
      }
    })

    selected_breach <- reactive({
      i <- input$breaches_rows_selected
      rows <- breach_rows()
      if (length(i) != 1 || nrow(rows) < i) return(NULL)
      rows[i, , drop = FALSE]
    })

    output$review_panel <- renderUI({
      b <- selected_breach()
      if (is.null(b)) {
        return(p(class = "text-muted small mt-2",
                 "Select a breach in the table to review it."))
      }
      moves <- .ri_breach_moves[[b$State]]
      bslib::card(
        class = "mt-3",
        bslib::card_header(sprintf("Review breach %s: %s, %s (%s)", b$Breach,
                                   b$Indicator, b$Where, b$Severity)),
        bslib::card_body(
          p(sprintf("State: %s. Reviewed by: %s.", .ri_state_label[[b$State]],
                    if (identical(b$Reviewer, "PI")) "PI" else
                      paste(b$Reviewer, "or PI"))),
          if (length(moves) == 0) {
            p("This breach is closed.")
          } else {
            tagList(
              selectInput(session$ns("to_state"), "Move to",
                          choices = stats::setNames(moves, .ri_state_label[moves])),
              textAreaInput(session$ns("note"),
                            "Note (required for action taken, not actionable, and closing)",
                            rows = 3, width = "100%"),
              actionButton(session$ns("review_btn"), "Record",
                           class = "btn btn-primary"))
          }))
    })

    pending_close <- reactiveVal(NULL)

    observeEvent(input$review_btn, {
      guard$require_action("review a risk indicator breach")
      conn <- .db()
      b <- selected_breach()
      shiny::req(conn, b, input$to_state)
      chk <- .ri_breach_move_check(conn, b$Breach, input$to_state, .user_id(),
                                   note = input$note)
      if (!is.null(chk$problem)) {
        shiny::showNotification(paste("Not recorded:", chk$problem),
                                type = "error", duration = 8)
        return()
      }
      if (input$to_state == "closed") {
        pending_close(list(breach_id = b$Breach, note = input$note))
        shiny::showModal(shiny::modalDialog(
          title = paste("Sign and close breach", b$Breach),
          p("Your electronic signature (Reviewed by) records that you have ",
            "reviewed this breach and its resolution:"),
          tags$blockquote(class = "border-start ps-3", input$note),
          passwordInput(session$ns("close_password"), "Confirm password"),
          footer = tagList(
            shiny::modalButton("Cancel"),
            actionButton(session$ns("confirm_close"), "Sign and close",
                         class = "btn btn-danger"))))
        return()
      }
      ctx <- .audit_ctx()
      r <- ri_breach_update(conn, b$Breach, input$to_state, .user_id(),
                            note = input$note, ip_address = ctx$ip_address,
                            session_id = ctx$session_id)
      .review_done(r)
    })

    observeEvent(input$confirm_close, {
      guard$require_action("close a risk indicator breach")
      conn <- .db()
      pc <- pending_close()
      shiny::req(conn, pc)
      password <- input$close_password %||% ""
      updateTextInput(session, "close_password", value = "")
      uid <- .user_id()
      # Checked again here, immediately before signing: the breach may
      # have moved since the dialog opened, and a refused close must
      # not leave a signature behind.
      chk <- .ri_breach_move_check(conn, pc$breach_id, "closed", uid,
                                   note = pc$note)
      if (!is.null(chk$problem)) {
        shiny::removeModal()
        pending_close(NULL)
        shiny::showNotification(paste("Not closed:", chk$problem),
                                type = "error", duration = 8)
        return()
      }
      signer <- DBI::dbGetQuery(conn, "
        SELECT full_name, password_hash FROM edc_users WHERE user_id = ?
      ", params = list(uid))
      if (nrow(signer) == 0 || !nzchar(password)) {
        shiny::showNotification("Enter your password to sign.",
                                type = "error")
        return()
      }
      ctx <- .audit_ctx()
      sig <- apply_electronic_signature(
        table_name = "ri_breaches", record_id = as.character(pc$breach_id),
        signer_user_id = uid, signer_full_name = signer$full_name[1],
        signature_meaning = "REVIEWED_BY", password = password,
        password_hash = signer$password_hash[1],
        ip_address = ctx$ip_address, session_id = ctx$session_id)
      if (!isTRUE(sig$success)) {
        shiny::showNotification(paste("Not signed:", sig$error %||% sig$message),
                                type = "error", duration = 8)
        return()
      }
      r <- ri_breach_update(conn, pc$breach_id, "closed", uid, note = pc$note,
                            signature_code = sig$signature_code,
                            ip_address = ctx$ip_address,
                            session_id = ctx$session_id)
      shiny::removeModal()
      pending_close(NULL)
      .review_done(r)
    })

    .review_done <- function(r) {
      if (isTRUE(r$success)) {
        shiny::showNotification(sprintf("Breach %s: %s.", r$breach_id,
                                        .ri_state_label[[r$state]]),
                                type = "message")
        updateTextAreaInput(session, "note", value = "")
        refresh(refresh() + 1)
      } else {
        shiny::showNotification(paste("Not recorded:", r$error),
                                type = "error", duration = 8)
      }
    }

    history_rows <- reactive({
      d <- data()
      users <- tryCatch(DBI::dbGetQuery(.db(), "
        SELECT user_id, username FROM edc_users
      "), error = function(e) NULL)
      .ri_history_table(if (is.null(d)) NULL else d$history, users)
    })

    output$history <- DT::renderDT({
      h <- history_rows()
      if (nrow(h) == 0) return(NULL)
      DT::datatable(h, rownames = FALSE, selection = "none",
                    options = list(pageLength = 10))
    })

    output$amendments <- DT::renderDT({
      d <- data()
      a <- if (is.null(d)) NULL else d$amendments
      if (is.null(a) || nrow(a) == 0) {
        return(DT::datatable(data.frame(Message = "No amendments."),
                             rownames = FALSE, options = list(dom = "t")))
      }
      DT::datatable(a, rownames = FALSE, selection = "none",
                    options = list(pageLength = 5))
    })

    invisible(NULL)
  })
}
