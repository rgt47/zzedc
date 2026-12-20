# Shiny module: generate and download DSMB open and closed reports.
# The report logic is in R/dsmb_report.R and R/dsmb_report_render.R.

.dsmb_report_roles <- c('Admin', 'PI', 'Data Manager', 'Statistician')

#' Locate the DSMB Report Specification (internal)
#'
#' Looks for, in order, the option `zzedc.dsmb_report_spec`, the
#' environment variable `ZZEDC_DSMB_SPEC`, and `dsmb_report_spec.json` in
#' the working directory.
#'
#' @return A path, or `NA_character_` when none exists.
#' @keywords internal
.dsmb_spec_path <- function() {
  candidates <- c(getOption('zzedc.dsmb_report_spec', ''),
                  Sys.getenv('ZZEDC_DSMB_SPEC', ''),
                  file.path(getwd(), 'dsmb_report_spec.json'))
  hit <- candidates[nzchar(candidates) & file.exists(candidates)]
  if (length(hit) == 0) NA_character_ else hit[1]
}


#' DSMB Reports UI
#'
#' @param id The namespace id for the module.
#' @keywords internal
dsmb_report_ui <- function(id) {
  ns <- NS(id)
  div(
    class = 'p-3',
    h4('DSMB reports'),
    p(class = 'text-muted',
      'The open report pools all treatments. The closed report shows ',
      'treatment-level results and needs an unblinding grant. Every report ',
      'generated is recorded in the audit trail.'),
    uiOutput(ns('problem')),
    uiOutput(ns('controls')),
    uiOutput(ns('result'))
  )
}


#' DSMB Reports Server
#'
#' Admin, PI, Data Manager and Statistician roles may generate the open
#' report. The closed report also needs an unblinding grant for the
#' signed-in user ([is_unblinded()]), which is checked again when the
#' report is built. A refused attempt is recorded as an `ACCESS`/`DENIED`
#' audit event.
#'
#' @param id The namespace id for the module.
#' @param db_pool Database connection or pool (or a reactive returning
#'   one).
#' @param user_session Reactive values with the authenticated user
#'   (`authenticated`, `user_id`, `username`, `role`).
#' @return Invisible `NULL`.
#' @keywords internal
dsmb_report_server <- function(id, db_pool = NULL, user_session = NULL) {
  moduleServer(id, function(input, output, session) {
    .db <- function() if (shiny::is.reactive(db_pool)) db_pool() else db_pool
    guard <- .module_access_guard(user_session = user_session,
                                  allowed_roles = .dsmb_report_roles,
                                  session = session)
    .user_id <- function() as.character(user_session$user_id %||% NA)
    generated <- reactiveVal(NULL)

    spec <- reactive({
      guard$require()
      path <- .dsmb_spec_path()
      if (is.na(path)) {
        return(list(error = paste(
          'No DSMB report specification found. Set the option',
          'zzedc.dsmb_report_spec or the environment variable',
          'ZZEDC_DSMB_SPEC to a specification file.')))
      }
      tryCatch(list(spec = dsmb_read_spec(path)),
               error = function(e) list(error = conditionMessage(e)))
    })

    can_see_closed <- reactive({
      s <- spec()
      conn <- .db()
      shiny::req(conn, !is.null(s$spec))
      is_unblinded(conn, s$spec$study_id, .user_id())
    })

    output$problem <- renderUI({
      guard$require()
      s <- spec()
      if (is.null(s$error)) return(NULL)
      div(class = 'alert alert-warning', s$error)
    })

    output$controls <- renderUI({
      s <- spec()
      shiny::req(is.null(s$error))
      closed_ok <- can_see_closed()
      tagList(
        radioButtons(
          session$ns('type'), 'Report',
          choices = c('Open report' = 'open',
                      if (closed_ok) c('Closed report' = 'closed')),
          selected = 'open'),
        if (!closed_ok) {
          p(class = 'text-muted small',
            'The closed report is shown only to users with an unblinding grant.')
        },
        dateInput(session$ns('as_of'), 'Data as of', value = .dsm_today()),
        conditionalPanel(
          condition = sprintf("input['%s'] == 'closed'", session$ns('type')),
          selectInput(session$ns('label_style'), 'Treatment labels',
                      choices = c('A and B (analysis plan)' = 'ab',
                                  'Active and Placebo' = 'active_placebo'))),
        actionButton(session$ns('generate'), 'Generate report',
                     class = 'btn btn-primary')
      )
    })

    observeEvent(input$generate, {
      guard$require_action('generate a DSMB report')
      conn <- .db()
      s <- spec()
      shiny::req(conn, is.null(s$error), input$type)
      ctx <- session_audit_context(session)
      file <- tempfile(pattern = paste0('dsmb_', input$type, '_'),
                       fileext = '.html')
      res <- dsmb_generate_report(
        conn, s$spec, input$type, output_file = file, as_of = input$as_of,
        user_id = .user_id(),
        display_name = as.character(user_session$username %||% NA),
        label_style = input$label_style %||% 'ab',
        ip_address = ctx$ip_address, session_id = ctx$session_id)
      if (!isTRUE(res$success)) {
        shiny::showNotification(paste('Not generated:', res$error),
                                type = 'error', duration = 8)
        generated(NULL)
        return()
      }
      generated(list(file = file, type = input$type,
                     as_of = res$report$meta$as_of))
    })

    output$result <- renderUI({
      g <- generated()
      if (is.null(g)) return(NULL)
      html <- paste(readLines(g$file, warn = FALSE), collapse = '\n')
      tagList(
        div(class = 'd-flex align-items-center gap-3 my-3',
            downloadButton(session$ns('download'), 'Download HTML',
                           class = 'btn btn-outline-secondary'),
            span(class = 'text-muted small',
                 'Open the file in a browser and print to PDF.')),
        tags$iframe(srcdoc = html, title = 'DSMB report',
                    style = 'width:100%;height:75vh;border:1px solid #cbd2d9;'))
    })

    output$download <- downloadHandler(
      filename = function() {
        g <- generated()
        paste0('dsmb_', g$type, '_report_', g$as_of, '.html')
      },
      content = function(file) {
        guard$require_action('download a DSMB report')
        g <- generated()
        shiny::req(g)
        file.copy(g$file, file, overwrite = TRUE)
      })

    invisible(NULL)
  })
}
