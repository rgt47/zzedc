# Google Sheets Server Integration for ZZedc
# Enhances the main server logic to handle Google Sheets forms

#' Create enhanced server logic that includes Google Sheets integration
#' @param input Shiny input object
#' @param output Shiny output object
#' @param session Shiny session object
create_enhanced_server <- function(input, output, session) {

  # Load authentication logic (always needed)
  source("auth.R", local = TRUE)

  # Mirror the Display popover's three inputs (gear icon, every tab
  # -- see R/rgtlab_theme.R's .zzedc_display_settings_control(),
  # mounted by both ui.R and gsheets_ui_integration.R) into this
  # session's display_settings reactiveValues (created in server.R,
  # in scope here the same way user_input is -- see that file's own
  # comment on lexical scoping). renderPanel() call sites
  # (inst/app/edc.R) read display_settings$columns/$tooltip_mode
  # rather than input$display_columns/input$display_tooltip_mode
  # directly, so there is exactly one place that holds "the current
  # session's display preference," independent of which popover
  # instance (ui.R's or gsheets_ui_integration.R's) is actually on
  # screen. ignoreNULL = TRUE: a popover not yet opened client-side
  # has not registered these inputs at all, and NULL must not
  # overwrite the reactiveValues' own defaults.
  shiny::observeEvent(input$display_dark_mode, {
    display_settings$dark_mode <- identical(input$display_dark_mode, "dark")
  }, ignoreNULL = TRUE)
  shiny::observeEvent(input$display_columns, {
    display_settings$columns <- as.integer(input$display_columns)
  }, ignoreNULL = TRUE)
  shiny::observeEvent(input$display_tooltip_mode, {
    display_settings$tooltip_mode <- input$display_tooltip_mode
  }, ignoreNULL = TRUE)

  # Check if Google Sheets integration is available
  if (exists("gsheets_integration_data")) {
    message("Initializing Google Sheets server integration")
    initialize_gsheets_server(input, output, session, user_input)
  } else {
    message("No Google Sheets integration found, using traditional forms")
  }

  # Initialize traditional modules
  initialize_traditional_server(input, output, session)

  # Initialize setup management
  initialize_setup_server(input, output, session)

  # Automatic logoff after cfg$auth$session_timeout_minutes of
  # inactivity (HIPAA 164.312(a)(2)(iii)). enable_session_timeout()
  # existed but was never called, so sessions never timed out. The
  # timeout itself is recorded in the audit log as a LOGOUT.
  zzedc:::enable_session_timeout(session, user_input, cfg$auth %||% list())

  # Record the end of an authenticated session (browser closed or
  # connection lost) in the audit log. reactiveValues are read with
  # isolate(): this callback runs outside any reactive context.
  session$onSessionEnded(function() {
    who <- shiny::isolate(user_input$username)
    was_authenticated <- isTRUE(shiny::isolate(user_input$authenticated))
    message("Session ended for user: ", who %||% "unknown")
    if (was_authenticated && !is.null(who)) {
      ctx <- zzedc::session_audit_context(session)
      tryCatch(
        log_security_event(
          event_type = "SESSION_END", user_id = who,
          description = "Session ended (browser closed or connection lost)",
          severity = "info", ip_address = ctx$ip_address,
          session_id = ctx$session_id
        ),
        error = function(e) message("Could not record session end: ", conditionMessage(e))
      )
    }
  })
}

#' Initialize Google Sheets server logic
initialize_gsheets_server <- function(input, output, session, user_input) {

  gsheets_data <- get("gsheets_integration_data", envir = .GlobalEnv)

  # Initialize validation cache and load rules from database
  source("R/validation_cache.R", local = TRUE)
  setup_global_validation_cache()

  tryCatch({
    # The application's pool (global.R), not a direct RSQLite
    # connection to cfg$database$path: the pool follows the configured
    # backend and its encryption.
    result <- load_validation_rules_from_db(db_pool)
    if (result$count > 0) {
      message("Loaded ", result$count, " validation rules for real-time validation")
    }
  }, error = function(e) {
    warning("Could not load validation rules: ", e$message)
  })

  # Generate form UIs
  for (i in 1:nrow(gsheets_data$forms_data$forms_overview)) {
    form_name <- gsheets_data$forms_data$forms_overview$workingname[i]

    # Create closure to capture form_name
    local({
      local_form_name <- form_name

      output[[paste0("gsheets_form_", local_form_name)]] <- renderUI({
        if (!user_input$authenticated) {
          div(class = "alert alert-warning",
            h4("Authentication Required"),
            p("Please log in to access forms.")
          )
        } else {
          generate_form_ui(local_form_name, gsheets_data$forms_data)
        }
      })
    })
  }

  # Generate form server logic (save handlers)
  generate_gsheets_form_server(gsheets_data$forms_data, input, output, session,
                                user_input)

  # Forms overview outputs
  output$db_status <- renderText({
    tryCatch({
      tables <- DBI::dbListTables(db_pool)
      user_count <- 0
      if ("edc_users" %in% tables) {
        user_count <- DBI::dbGetQuery(db_pool, "SELECT COUNT(*) as count FROM edc_users WHERE active = 1")$count
      }
      paste("✅ Database connected (", db_config$db_backend, ")\n",
            "Tables:", length(tables), "\n",
            "Active users:", user_count)
    }, error = function(e) {
      paste("❌ Database not available:", e$message)
    })
  })

  # Form management handlers
  observeEvent(input$refresh_gsheets, {
    showModal(modalDialog(
      title = "Refresh from Google Sheets",
      "This will reload configuration from Google Sheets. Continue?",
      footer = tagList(
        modalButton("Cancel"),
        actionButton("confirm_refresh", "Refresh", class = "btn-warning")
      )
    ))
  })

  observeEvent(input$confirm_refresh, {
    removeModal()
    run_gsheets_import(input$refresh_sheet_id)
  })

  # Verify through the application's pool, so it works on every
  # backend. (It used to source the SQLite-only builders and check the
  # legacy edc_forms tables, which the current importer does not use.)
  observeEvent(input$verify_setup, {
    tryCatch({
      count <- function(sql) {
        tryCatch(DBI::dbGetQuery(db_pool, sql)[[1]][1], error = function(e) NA)
      }
      users <- count("SELECT COUNT(*) FROM edc_users WHERE active = 1")
      forms <- count("SELECT COUNT(*) FROM crf_definitions")
      ok <- isTRUE(users > 0) && isTRUE(forms > 0)
      shinyalert::shinyalert(
        if (ok) "Setup looks complete" else "Setup incomplete",
        paste0("Active users: ", users, "\nForms: ", forms,
               if (!ok) "\n\nImport users and forms from Google Sheets, or add them in the application." else ""),
        type = if (ok) "success" else "warning")
    }, error = function(e) {
      shinyalert::shinyalert("Error", paste("Verification failed:", e$message), type = "error")
    })
  })
}


#' Import from Google Sheets into the running study (any backend)
#'
#' The application's Google Sheets actions used to source
#' setup_from_gsheets.R from the application directory, which does not
#' contain it, and the legacy builders it used rebuilt SQLite tables.
#' They now call the package's importer against this study's own
#' database (global.R's db_config), adding new users, forms, and rules
#' and leaving existing ones unchanged.
run_gsheets_import <- function(sheet_id) {
  # Defect 3 (zzedc-modernization-whitepaper-2026-11-13.md, Section
  # 2.2): the "Sheets refresh" case -- both call sites
  # (observeEvent(input$confirm_refresh, ...) and
  # observeEvent(input$run_gsheets_setup, ...)) had no authentication
  # check, reachable via Shiny.setInputValue() regardless of whether
  # Setup/Forms Overview is rendered to this session. Checked here,
  # the one place both calls funnel through, rather than duplicated
  # at each call site.
  zzedc::require_authenticated_action(
    user_input, session, db_path, "import a Google Sheets workbook"
  )
  if (is.null(sheet_id) || !nzchar(trimws(sheet_id))) {
    shinyalert::shinyalert("Google Sheets ID needed",
      "Enter the workbook's ID or URL first.", type = "error")
    return(invisible(NULL))
  }
  withProgress(message = "Importing from Google Sheets...", value = 0.3, {
    res <- tryCatch(
      zzedc::setup_zzedc_from_gsheets(
        sheet_id = trimws(sheet_id),
        adapter_config = db_config,
        create_database = FALSE,
        imported_by = user_input$username %||% "gsheets_import",
        salt = zzedc::resolve_auth_salt(cfg)
      ),
      error = function(e) list(success = FALSE, error = conditionMessage(e))
    )
  })
  if (!is.null(res$error) && is.null(res$users)) {
    shinyalert::shinyalert("Import failed", res$error, type = "error")
    return(invisible(res))
  }
  summary <- paste0(
    "Users: ", res$users$imported %||% 0, " added, ", res$users$skipped %||% 0,
    " already present\n",
    "Forms: ", res$forms$imported_forms %||% 0, " added (",
    res$forms$imported_fields %||% 0, " fields), ", res$forms$skipped %||% 0,
    " already present\n",
    "Validation rules: ", res$validation_rules$imported %||% 0, " imported",
    if (!isTRUE(res$success)) "\n\nSome items failed; see the R console for details." else
      "\n\nReload the page to see new forms."
  )
  if (!isTRUE(res$success)) print(res$errors)
  shinyalert::shinyalert(
    if (isTRUE(res$success)) "Import complete" else "Import finished with errors",
    summary, type = if (isTRUE(res$success)) "success" else "warning")
  invisible(res)
}

#' Initialize traditional server modules
initialize_traditional_server <- function(input, output, session) {

  # Cross-module hand-off for the EDC tab's "Request Correction" row
  # action (inst/app/edc.R's crf_entries_table): a reactiveVal
  # (doubling as getter/setter, so either side can read or clear it
  # with no further plumbing) carrying the entry_id whose correction
  # the user just asked to start. edc.R sets it and switches to the
  # Corrections tab (bslib::nav_select()); data_correction_server()
  # (mounted below) reads it once the tab is shown, pre-fills Table
  # Name/Record ID, and clears it. Created here, before source("edc.R")
  # and the correction_server_fn mount below, since both share this
  # function's environment (source(..., local = TRUE) and a plain
  # function argument respectively).
  rv_pending_correction_entry <- shiny::reactiveVal(NULL)

  # Only load traditional modules if Google Sheets forms are not available
  if (!exists("gsheets_integration_data")) {
    # Load traditional EDC forms
    if (file.exists("edc.R")) {
      source("edc.R", local = TRUE)
    }
  }

  # Always load reports (they work with any database structure)
  if (file.exists("report1.R")) {
    source("report1.R", local = TRUE)
  }
  if (file.exists("report2.R")) {
    source("report2.R", local = TRUE)
  }
  if (file.exists("report3.R")) {
    source("report3.R", local = TRUE)
  }
  if (file.exists("report4.R")) {
    source("report4.R", local = TRUE)
  }
  if (file.exists("report5.R")) {
    source("report5.R", local = TRUE)
  }
  if (file.exists("report6.R")) {
    source("report6.R", local = TRUE)
  }
  # Drill-through from a report's summary count to a modal listing of
  # the matching entries (reuses rv_pending_correction_entry above).
  if (file.exists("report_drilldown.R")) {
    source("report_drilldown.R", local = TRUE)
  }

  # Data Explorer is a real Shiny module (R/data_module.R), not a flat
  # script like the files above -- previously nothing here ever
  # called data_server(), so its outputs (data-*) were never bound to
  # anything despite data_ui() rendering a working-looking control
  # panel. (The `if (file.exists("data.R"))` this replaced always
  # evaluated FALSE: no such file was ever shipped.)
  data_server_fn <- tryCatch(
    utils::getFromNamespace("data_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(data_server_fn)) {
    data_server_fn("data", user_id = reactive(user_input$user_id),
                    authenticated = reactive(isTRUE(user_input$authenticated)))
  }

  # Same reasoning and the same getFromNamespace() pattern as
  # data_server above: cfr_compliance_server() and
  # admin_dashboard_server() were never called anywhere in inst/app/,
  # so the Compliance and Admin tabs this file's companion
  # gsheets_ui_integration.R now renders would otherwise show a
  # working-looking UI with no reactive logic behind any of it --
  # including both electronic-signature observeEvent handlers,
  # which were themselves still stubs until this same change (see
  # R/cfr_compliance_module.R).
  #
  # user_input is this session's reactiveValues login state (defined
  # in server.R, in scope here via lexical scoping since this file is
  # sourced with local = TRUE into server()'s own environment -- the
  # same way initialize_gsheets_server() above already relies on it).
  # Both user_id and user_session are passed as the forms each
  # module's own code already expects: cfr_compliance_server() calls
  # user_id() as a function, so it needs a live reactive, not a
  # snapshot taken before login happens; admin_dashboard_server()
  # reads user_session$role directly as a reactiveValues object.
  #
  # None of these three is mounted until user_input$authenticated
  # first becomes TRUE, so before login the Admin/Compliance/
  # Corrections tabs are a static UI shell. Once mounted they stay
  # mounted (Shiny cannot unmount a module), so after logout or
  # automatic logoff each module, and each of the submodules
  # admin_dashboard_server() mounts, checks user_session itself
  # (.module_access_guard(), R/authorization.R) before rendering data
  # or acting on an input. The corrections module also enforces the
  # reviewer roles for approve/reject/apply on the server.
  # once = TRUE + ignoreInit = TRUE: don't fire on the initial
  # (FALSE) value, fire exactly once on the first transition to
  # TRUE, and never re-mount the module again afterward (a second
  # login in the same session would otherwise call moduleServer()
  # again with the same id).
  cfr_compliance_server_fn <- tryCatch(
    utils::getFromNamespace("cfr_compliance_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(cfr_compliance_server_fn)) {
    shiny::observeEvent(isTRUE(user_input$authenticated), {
      if (isTRUE(user_input$authenticated)) {
        cfr_compliance_server_fn("compliance", user_id = reactive(user_input$user_id),
                                 user_session = user_input)
      }
    }, once = TRUE, ignoreInit = TRUE)
  }

  admin_dashboard_server_fn <- tryCatch(
    utils::getFromNamespace("admin_dashboard_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(admin_dashboard_server_fn)) {
    shiny::observeEvent(isTRUE(user_input$authenticated), {
      if (isTRUE(user_input$authenticated)) {
        # db_path and db_adapter come from global.R. Without db_path
        # the module defaulted to "./data/zzedc.db" relative to the
        # app directory, so the Backup tab copied a file that was not
        # the study database (or did not exist).
        admin_dashboard_server_fn("admin", db_pool = db_pool, user_session = user_input,
                                  db_path = reactive(db_path),
                                  db_adapter = db_adapter)
      }
    }, once = TRUE, ignoreInit = TRUE)
  }

  # Monitoring dashboard (read-only): mounted on first login like the
  # modules above, and guarded by user_session after logout.
  monitoring_server_fn <- tryCatch(
    utils::getFromNamespace("monitoring_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(monitoring_server_fn)) {
    shiny::observeEvent(isTRUE(user_input$authenticated), {
      if (isTRUE(user_input$authenticated)) {
        monitoring_server_fn("monitoring", db_pool = db_pool,
                             user_session = user_input)
      }
    }, once = TRUE, ignoreInit = TRUE)
  }

  # DSMB open and closed reports: mounted on first login. The closed
  # report is gated inside the module by an unblinding grant.
  dsmb_report_server_fn <- tryCatch(
    utils::getFromNamespace("dsmb_report_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(dsmb_report_server_fn)) {
    shiny::observeEvent(isTRUE(user_input$authenticated), {
      if (isTRUE(user_input$authenticated)) {
        dsmb_report_server_fn("dsmb_reports", db_pool = db_pool,
                              user_session = user_input)
      }
    }, once = TRUE, ignoreInit = TRUE)
  }

  # Data corrections and the validation-rule editor. Both modules
  # create or read their own tables, so those tables are ensured here
  # (idempotent DDL, not data exposure, so it runs unconditionally).
  # The correction module is mounted on first login, as above, and
  # guards itself after logout (user_session). Its approve/reject/
  # apply handlers are also role-gated on the server
  # (.correction_reviewer_roles, R/data_correction.R).
  correction_server_fn <- tryCatch(
    utils::getFromNamespace("data_correction_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(correction_server_fn)) {
    zzedc::init_data_correction(db_path = db_path)
    shiny::observeEvent(isTRUE(user_input$authenticated), {
      if (isTRUE(user_input$authenticated)) {
        correction_server_fn("corrections",
                             current_user = reactive(user_input$username),
                             user_role = reactive(user_input$role),
                             db_path = db_path,
                             user_session = user_input,
                             pending_entry_id = rv_pending_correction_entry)
      }
    }, once = TRUE, ignoreInit = TRUE)
  }

  rules_server_fn <- tryCatch(
    utils::getFromNamespace("validation_rules_server", "zzedc"),
    error = function(e) NULL
  )
  if (!is.null(rules_server_fn)) {
    zzedc::init_dsl_rules_db()
    rules_server_fn("rules", user_info = reactive({
      req(isTRUE(user_input$authenticated))
      list(user_id = user_input$user_id, username = user_input$username,
           role = user_input$role)
    }))
  }

  if (file.exists("export.R")) {
    source("export.R", local = TRUE)
  }

  # Load home module
  if (file.exists("home.R")) {
    source("home.R", local = TRUE)
  }
}

#' Initialize setup management server
initialize_setup_server <- function(input, output, session) {

  # Current configuration display
  output$current_config_display <- renderText({
    config_info <- c()

    # Database info, from the database the application actually opened
    # (global.R's db_config/db_path/db_pool).
    if (exists("db_config")) {
      config_info <- c(config_info, paste("Database backend:", db_config$db_backend))
      if (!is.na(db_path)) {
        config_info <- c(config_info, paste("Database:", db_path))
        config_info <- c(config_info, paste("Database exists:", file.exists(db_path)))
      }
      tables <- tryCatch(DBI::dbListTables(db_pool), error = function(e) character(0))
      config_info <- c(config_info, paste("Database tables:", length(tables)))
    }

    # Google Sheets integration status
    if (exists("gsheets_integration_data")) {
      gsheets_data <- get("gsheets_integration_data", envir = .GlobalEnv)
      config_info <- c(config_info, "")
      config_info <- c(config_info, "Google Sheets Integration: ✅ ACTIVE")
      config_info <- c(config_info, paste("Forms available:", nrow(gsheets_data$forms_data$forms_overview)))
    } else {
      config_info <- c(config_info, "")
      config_info <- c(config_info, "Google Sheets Integration: ❌ NOT ACTIVE")
    }

    # Forms directory
    if (dir.exists("forms_generated")) {
      form_files <- list.files("forms_generated", pattern = "\\.R$")
      config_info <- c(config_info, paste("Generated form files:", length(form_files)))
    }

    paste(config_info, collapse = "\n")
  })

  # Google Sheets import into this study. It used to source
  # setup_from_gsheets.R from the application directory, which does
  # not contain that file, so it failed every time; see
  # run_gsheets_import().
  observeEvent(input$run_gsheets_setup, {
    run_gsheets_import(input$gsheets_sheet_id)
  })

  # Suggests a sheet ID for the field above; never imports anything
  # itself. See detect_gsheets_candidates().
  observeEvent(input$detect_gsheets_sheet, {
    withProgress(message = "Searching Google Drive...", value = 0.3, {
      candidates <- zzedc::detect_gsheets_candidates()
    })
    problem <- attr(candidates, "problem")
    if (!is.null(problem)) {
      shinyalert::shinyalert("Could not search Google Drive", problem, type = "error")
      return(invisible(NULL))
    }
    if (nrow(candidates) == 0) {
      shinyalert::shinyalert(
        "No matching sheet found",
        paste("No spreadsheet in your Google Drive has both a Study_Users",
              "and a Data_Dictionary tab. Paste the ID manually, or check",
              "that it's shared with the signed-in Google account."),
        type = "warning")
      return(invisible(NULL))
    }
    best <- candidates[1, ]
    updateTextInput(session, "gsheets_sheet_id", value = best$id)
    others <- if (nrow(candidates) > 1) {
      paste0("\n\n", nrow(candidates) - 1, " other candidate(s) also found; ",
             "this is the most recently modified.")
    } else {
      ""
    }
    shinyalert::shinyalert(
      "Sheet found",
      paste0("\"", best$name, "\" (last modified ", best$modified_time, ").\n\n",
             "Its ID has been filled in above -- review it, then click ",
             "\"Import into this study\" to confirm.", others),
      type = "success")
  })

  # Database import handler
  observeEvent(input$import_database, {
    req(input$import_db)

    file_path <- input$import_db$datapath
    file_name <- input$import_db$name

    if (!grepl("\\.db$", file_name)) {
      shinyalert::shinyalert("Error", "Please select a .db file", type = "error")
      return()
    }

    withProgress(message = "Importing database...", {
      tryCatch({
        # Copy to data directory
        new_path <- file.path("data", paste0("imported_", Sys.Date(), "_", file_name))

        if (!dir.exists("data")) {
          dir.create("data")
        }

        file.copy(file_path, new_path)

        shinyalert::shinyalert("Success",
          paste("Database imported to:", new_path,
                "\n\nUpdate your config.yml to use this database."),
          type = "success")

      }, error = function(e) {
        shinyalert::shinyalert("Error",
          paste("Import failed:", e$message),
          type = "error")
      })
    })
  })
}

#' Helper function for null coalescing
`%||%` <- function(x, y) {
  if (is.null(x) || length(x) == 0 || (is.character(x) && x == "")) y else x
}
