# Google Sheets UI Integration for ZZedc
# Modifies the main UI to include Google Sheets forms dynamically

# Load the form loader
source("gsheets_form_loader.R")

#' Create enhanced UI that includes Google Sheets forms
create_enhanced_ui <- function() {

  # Try to load Google Sheets forms
  gsheets_integration <- integrate_gsheets_forms()

  # home.R, edc.R, report1.R, report2.R, report3.R, and export.R are
  # server-side scripts: each does `output$<id> <- renderUI(...)` and
  # relies on reactive objects (db_pool, input, session) that only
  # exist once the per-session server() call is running (see
  # gsheets_server_integration.R's initialize_traditional_server(),
  # which already sources every one of them in that context). This
  # function builds the static UI once, before any session exists, so
  # `output` is never bound here; `source(<file>, local = TRUE)$value`
  # on one of these files always threw "object 'output' not found",
  # silently crashing the whole enhanced UI (caught by ui.R's
  # tryCatch) and falling back to the traditional navbar -- regardless
  # of what the rest of this function does. The UI side only needs a
  # placeholder matching each file's own output id.
  .safe_internal_ui <- function(ui_fn_name, id, fallback) {
    fn <- tryCatch(utils::getFromNamespace(ui_fn_name, "zzedc"), error = function(e) NULL)
    if (!is.null(fn) && is.function(fn)) fn(id) else div(class = "alert alert-warning", fallback)
  }

  # Build navigation tabs
  nav_tabs <- list()

  # 1. Always include Home tab
  nav_tabs[["home"]] <- bslib::nav_panel(
    title = "Home",
    icon = bsicons::bs_icon("house"),
    value = "home",
    uiOutput("hometab")
  )

  # 2. Include Google Sheets forms if available
  if (!is.null(gsheets_integration) && gsheets_integration$has_gsheets_forms) {

    message("Adding Google Sheets forms to UI")

    # Add each Google Sheets form as a tab
    for (i in 1:nrow(gsheets_integration$forms_data$forms_overview)) {
      form_name <- gsheets_integration$forms_data$forms_overview$workingname[i]
      form_display_name <- gsheets_integration$forms_data$forms_overview$fullname[i]

      nav_tabs[[form_name]] <- bslib::nav_panel(
        title = form_display_name,
        icon = bsicons::bs_icon("clipboard-data"),
        value = form_name,
        uiOutput(paste0("gsheets_form_", form_name))
      )
    }

    # Add Forms Overview tab
    nav_tabs[["forms_overview"]] <- bslib::nav_panel(
      title = "Forms Overview",
      icon = bsicons::bs_icon("list-check"),
      value = "forms_overview",
      create_forms_overview_ui(gsheets_integration$forms_data)
    )

  } else {
    # 3. Include traditional EDC tab if no Google Sheets forms
    nav_tabs[["edc"]] <- bslib::nav_panel(
      title = "EDC Forms",
      icon = bsicons::bs_icon("clipboard-data"),
      value = "edc",
      uiOutput("ui")
    )
  }

  # 4. Always include Reports tabs
  nav_tabs[["reports1"]] <- bslib::nav_panel(
    title = "Basic Reports",
    icon = bsicons::bs_icon("bar-chart"),
    value = "reports1",
    uiOutput("rep1")
  )

  nav_tabs[["reports2"]] <- bslib::nav_panel(
    title = "Quality Reports",
    icon = bsicons::bs_icon("shield-check"),
    value = "reports2",
    uiOutput("rep2")
  )

  nav_tabs[["reports3"]] <- bslib::nav_panel(
    title = "Statistical Reports",
    icon = bsicons::bs_icon("graph-up"),
    value = "reports3",
    uiOutput("htable")
  )

  nav_tabs[["reports5"]] <- bslib::nav_panel(
    title = "Subject Case Report",
    icon = bsicons::bs_icon("person-lines-fill"),
    value = "report5",
    uiOutput("rep5")
  )

  nav_tabs[["reports6"]] <- bslib::nav_panel(
    title = "Manuscripts",
    icon = bsicons::bs_icon("file-earmark-text"),
    value = "report6",
    uiOutput("rep6")
  )

  # 5. Always include Data Explorer and Export. Data Explorer is a
  # real package module (R/data_module.R), not a flat script -- there
  # never was a data.R in this directory, so source("data.R", ...)
  # failed with "cannot open file" every time this branch was reached.
  nav_tabs[["data"]] <- bslib::nav_panel(
    title = "Data Explorer",
    icon = bsicons::bs_icon("table"),
    value = "data",
    .safe_internal_ui("data_ui", "data", "Data Explorer module not available")
  )

  nav_tabs[["export"]] <- bslib::nav_panel(
    title = "Export Data",
    icon = bsicons::bs_icon("download"),
    value = "export",
    uiOutput("export")
  )

  # 6. Setup (Google Sheets management), Compliance (electronic
  # signatures, training records), Corrections (data correction
  # requests), Validation Rules (the DSL rule editor), and Admin (user
  # management, backup/restore, audit trail, system config) are
  # administrative, not day-to-day navigation, and as five more
  # top-level tabs pushed the navbar to 12 items -- more than fit on
  # one row, so the browser wrapped them onto a visually cluttered
  # second line. Grouped here under one "Admin" nav_menu() dropdown
  # (a single top-level item) instead, so the top bar stays one row;
  # each keeps its own nav_panel() value, so nav_select() (e.g. from a
  # Home tile) still targets them individually. Compliance, Corrections,
  # Validation Rules, and Admin use the same .safe_internal_ui()
  # defined above for the Data Explorer tab -- those package modules
  # exist fully implemented and tested but were never mounted anywhere
  # in inst/app/ before this change (confirmed by a repo-wide grep for
  # cfr_compliance_server(/admin_dashboard_server(: zero matches) --
  # so a build missing one of them degrades to a warning panel instead
  # of a hard failure.
  nav_tabs[["admin_menu"]] <- bslib::nav_menu(
    title = "Admin",
    icon = bsicons::bs_icon("shield-lock"),
    bslib::nav_panel(
      title = "Setup",
      icon = bsicons::bs_icon("gear"),
      value = "setup",
      create_setup_ui()
    ),
    bslib::nav_panel(
      title = "Compliance",
      icon = bsicons::bs_icon("patch-check"),
      value = "compliance",
      .safe_internal_ui("cfr_compliance_ui", "compliance",
                         "Compliance module not available")
    ),
    bslib::nav_panel(
      title = "Corrections",
      icon = bsicons::bs_icon("pencil-square"),
      value = "corrections",
      .safe_internal_ui("data_correction_ui", "corrections",
                         "Data correction module not available")
    ),
    bslib::nav_panel(
      title = "Validation Rules",
      icon = bsicons::bs_icon("check2-square"),
      value = "rules",
      .safe_internal_ui("validation_rules_ui", "rules",
                         "Validation rule editor not available")
    ),
    bslib::nav_panel(
      title = "Monitoring",
      icon = bsicons::bs_icon("activity"),
      value = "monitoring",
      .safe_internal_ui("monitoring_ui", "monitoring",
                         "Monitoring dashboard not available")
    ),
    bslib::nav_panel(
      title = "DSMB Reports",
      icon = bsicons::bs_icon("file-earmark-medical"),
      value = "dsmb_reports",
      .safe_internal_ui("dsmb_report_ui", "dsmb_reports",
                         "DSMB reports not available")
    ),
    bslib::nav_panel(
      title = "Admin",
      icon = bsicons::bs_icon("shield-lock"),
      value = "admin",
      .safe_internal_ui("admin_dashboard_ui", "admin",
                         "Admin dashboard not available")
    )
  )

  # Build the complete UI
  app_title <- if (exists("cfg", inherits = TRUE)) {
    get("cfg", inherits = TRUE)$app$name %||% "ZZedc - Electronic Data Capture"
  } else {
    "ZZedc - Electronic Data Capture"
  }

  ui <- bslib::page_navbar(
    title = div(
      img(src="brain2.png", height="30px", style="margin-right: 10px;"),
      app_title
    ),
    # Palette/fonts match rgtlab.org (the maintainer's lab site,
    # source ~/prj/web/rgtlab/custom.scss): UCSD navy/gold identity,
    # Newsreader serif headings, Public Sans body text, cream
    # background. bs_theme() variables recolor every default
    # Bootstrap-class element across every tab (buttons, links, form
    # controls) without touching each module's own R code; the
    # frosted-glass navbar and uppercase nav-link treatment that
    # theme variables can't express come from
    # zzedc:::.rgtlab_chrome_styles() below.
    theme = bslib::bs_theme(
      version = 5,
      primary = "#182B49",
      secondary = "#00629B",
      success = "#2e7d32",
      info = "#0277bd",
      warning = "#ef6c00",
      danger = "#c62828",
      bg = "#FBFAF6",
      fg = "#1c2733",
      base_font = bslib::font_google("Public Sans"),
      heading_font = bslib::font_google("Newsreader"),
      "navbar-bg" = "#FBFAF6",
      "card-border-color" = "#e3e0d6",
      "border-radius" = "4px"
    ),
    window_title = "ZZedc Portal",
    id = "main_nav",

    # The login modal placeholder must render regardless of which tab
    # is active. A bare uiOutput() passed as one of page_navbar()'s
    # ... children becomes its own blank, untitled nav tab (bslib
    # warns "Navigation containers expect a collection of
    # nav_panel()/nav_menu()s..."), and Shiny suspends rendering for
    # outputs inside a tab pane that isn't the active one -- so
    # output$uiLogin's renderUI() (which calls showModal()) never ran
    # on initial page load, and the login modal only appeared once a
    # user happened to click into a tab whose own separate uiLogin
    # instance was visibility-triggered. header = is rendered outside
    # the tabset, so it always evaluates. Fixing the root cause: see
    # inst/app/gsheets_server_integration.R for the authentication
    # guard around every module mounted behind this navbar.
    header = uiOutput("uiLogin"),

    shinyjs::useShinyjs(),
    tags$head(
      tags$link(rel = "stylesheet", type = "text/css", href = "style.css"),
      tags$link(rel = "icon", href = "logo.png", type = "image/png"),
      zzedc:::.rgtlab_tile_styles(),
      zzedc:::.rgtlab_chrome_styles(),
      zzedc:::.zzedc_crf_reset_message_handlers(),
      zzedc:::.zzedc_login_modal_scripts(),
      zzedc:::.zzedc_dark_mode_overrides()
    ),

    # Add all navigation tabs. nav_tabs is keyed by id (nav_tabs[["home"]],
    # etc.) for lookup/readability above; splicing it with those names
    # still attached makes page_navbar() see named ... arguments and
    # reject them ("Tabs should all be unnamed arguments, but some are
    # named"), so strip the names for the splice itself.
    !!!unname(nav_tabs),

    bslib::nav_spacer(),
    bslib::nav_item(uiOutput("logout_nav_slot", inline = TRUE)),
    # Per-session Display control (dark mode / form columns /
    # tooltip verbosity, Part C) -- see ui.R's identical addition
    # and R/rgtlab_theme.R's .zzedc_display_settings_control() for
    # why this is a plain nav_item, not role-gated.
    zzedc:::.zzedc_display_settings_control(),

    # Google Sheets integration data (hidden)
    if (!is.null(gsheets_integration)) {
      tags$script(paste0("
        window.gsheetsFormsAvailable = true;
        window.gsheetsFormsCount = ", nrow(gsheets_integration$forms_data$forms_overview), ";
      "))
    } else {
      tags$script("window.gsheetsFormsAvailable = false;")
    }
  )

  # Store integration data globally for server use
  if (!is.null(gsheets_integration)) {
    assign("gsheets_integration_data", gsheets_integration, envir = .GlobalEnv)
  }

  return(ui)
}

#' Create forms overview UI
create_forms_overview_ui <- function(forms_data) {

  # Create cards for each form
  form_cards <- list()

  for (i in 1:nrow(forms_data$forms_overview)) {
    form_name <- forms_data$forms_overview$workingname[i]
    form_display_name <- forms_data$forms_overview$fullname[i]
    form_visits <- forms_data$forms_overview$visits[i]

    # Get field count
    field_count <- length(forms_data$form_loaders[[form_name]])

    form_card <- bslib::card(
      bslib::card_header(
        class = "bg-primary text-white",
        h5(form_display_name, class = "mb-0")
      ),
      bslib::card_body(
        p(paste("Form ID:", form_name)),
        p(paste("Visits:", form_visits)),
        p(paste("Fields:", "Multiple")), # Would need to count from database
        hr(),
        div(
          actionButton(
            paste0("goto_", form_name),
            "Open Form",
            class = "btn btn-primary btn-sm",
            onclick = paste0("$('#main_nav').trigger('shown.bs.tab', '#", form_name, "');")
          ),
          actionButton(
            paste0("preview_", form_name),
            "Preview",
            class = "btn btn-outline-secondary btn-sm ms-2"
          )
        )
      )
    )

    form_cards[[i]] <- form_card
  }

  # Layout the cards
  tagList(
    div(class = "container-fluid",
      h2("Forms Overview"),
      p("This study includes the following data collection forms:"),

      # Forms grid
      div(class = "row",
        lapply(form_cards, function(card) {
          div(class = "col-md-6 col-lg-4 mb-3", card)
        })
      ),

      hr(),

      # Management section
      h3("Form Management"),
      p("Manage your Google Sheets forms and configuration:"),

      div(class = "row",
        div(class = "col-md-6",
          bslib::card(
            bslib::card_header("Google Sheets Configuration"),
            bslib::card_body(
              textInput("refresh_sheet_id", "Google Sheets ID or URL:",
                        value = if (exists("cfg")) cfg$gsheets$sheet_id %||% "" else ""),
              p(class = "small text-muted",
                "Refresh imports new users, forms, and rules from the workbook; ",
                "existing ones are left unchanged."),
              actionButton("refresh_gsheets", "Refresh from Google Sheets", class = "btn btn-warning"),
              br(), br(),
              actionButton("export_config", "Export Configuration", class = "btn btn-info")
            )
          )
        ),
        div(class = "col-md-6",
          bslib::card(
            bslib::card_header("System Status"),
            bslib::card_body(
              p("Database Status:"),
              verbatimTextOutput("db_status"),
              br(),
              actionButton("verify_setup", "Verify Setup", class = "btn btn-success")
            )
          )
        )
      )
    )
  )
}

#' Create setup management UI
create_setup_ui <- function() {
  tagList(
    div(class = "container-fluid",
      h2("ZZedc Setup & Configuration"),

      # Setup options
      div(class = "row",
        div(class = "col-md-6",
          bslib::card(
            bslib::card_header(class = "bg-primary text-white", "Google Sheets Setup"),
            bslib::card_body(
              p("Import users, forms, and validation rules from a Google Sheets ",
                "workbook into this study's database (any database backend). ",
                "Users and forms that already exist are left unchanged."),
              p(class = "small text-muted",
                "The workbook needs the tabs Study_Users, Data_Dictionary, and ",
                "validation_rules; see ?zzedc::setup_zzedc_from_gsheets."),

              textInput("gsheets_sheet_id", "Google Sheets ID or URL:",
                        value = if (exists("cfg")) cfg$gsheets$sheet_id %||% "" else ""),

              actionButton("detect_gsheets_sheet", "Detect Sheet",
                           class = "btn btn-outline-secondary btn-sm"),
              p(class = "small text-muted mt-1",
                "Searches your Google Drive for a workbook with ",
                "Study_Users and Data_Dictionary tabs and fills in its ID ",
                "above for you to confirm -- it does not import anything ",
                "by itself."),

              br(),
              actionButton("run_gsheets_setup", "Import into this study",
                         class = "btn btn-primary btn-lg"),

              br(), br(),
              div(id = "setup_progress", style = "display: none;",
                h5("Setup Progress:"),
                div(class = "progress",
                  div(class = "progress-bar", role = "progressbar", style = "width: 0%")
                )
              )
            )
          )
        ),

        div(class = "col-md-6",
          bslib::card(
            bslib::card_header(class = "bg-info text-white", "Import Database"),
            bslib::card_body(
              p("Import from existing ZZedc database:"),
              fileInput("import_db", "Select Database File", accept = ".db"),
              actionButton("import_database", "Import Database", class = "btn btn-secondary")
            )
          )
        )
      ),

      br(),

      # Current configuration display
      div(class = "row",
        div(class = "col-12",
          bslib::card(
            bslib::card_header("Current Configuration"),
            bslib::card_body(
              verbatimTextOutput("current_config_display")
            )
          )
        )
      ),

      br(),

      # Help and documentation
      div(class = "row",
        div(class = "col-12",
          bslib::card(
            bslib::card_header("Documentation & Help"),
            bslib::card_body(
              h5("Quick Start Guide"),
              p("New to ZZedc? Follow these steps:"),
              tags$ol(
                tags$li("Create your Google Sheets with authentication and form definitions"),
                tags$li("Enter sheet names above and click 'Setup from Google Sheets'"),
                tags$li("Once setup completes, navigate to your forms to start data entry")
              ),

              h5("Resources"),
              tags$ul(
                tags$li(a("Google Sheets Setup Guide", href = "#", onclick = "alert('Open GSHEETS_SETUP_GUIDE.md')")),
                tags$li(a("ZZedc User Guide", href = "#", onclick = "alert('Open ZZEDC_USER_GUIDE.md')")),
                tags$li(a("Troubleshooting", href = "#", onclick = "alert('See documentation')")
                )
              )
            )
          )
        )
      )
    )
  )
}