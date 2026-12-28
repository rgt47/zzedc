# Rendering and audited generation of DSMB reports. The data come from
# dsmb_report_data() (R/dsmb_report.R). Output is one self-contained HTML
# file, which a browser prints to PDF.

.dsmb_css <- '
  body { font-family: Inter, Helvetica, Arial, sans-serif; color: #1f2933;
         margin: 2rem auto; max-width: 1100px; padding: 0 1rem; }
  h1 { font-size: 1.6rem; margin-bottom: 0.2rem; }
  h2 { font-size: 1.2rem; margin-top: 2rem; border-bottom: 1px solid #cbd2d9;
       padding-bottom: 0.2rem; }
  .meta { color: #52606d; font-size: 0.9rem; }
  .banner { padding: 0.5rem 0.8rem; margin: 1rem 0; font-weight: 600;
            border-left: 4px solid #334155; background: #f1f5f9; }
  .banner.closed { border-color: #b91c1c; background: #fef2f2; }
  table { border-collapse: collapse; margin: 0.6rem 0; font-size: 0.85rem;
          width: 100%; }
  caption { text-align: left; font-weight: 600; padding: 0.3rem 0; }
  th, td { border: 1px solid #cbd2d9; padding: 0.25rem 0.5rem;
           text-align: left; vertical-align: top; }
  th { background: #f1f5f9; font-variant: small-caps; }
  .note { color: #52606d; font-size: 0.8rem; }
  img { max-width: 100%; }
  @media print { h2 { page-break-after: avoid; } table { page-break-inside: auto; } }
'

.dsmb_table <- function(df, caption = NULL) {
  if (is.null(df) || nrow(df) == 0) {
    return(htmltools::p(class = 'note', if (!is.null(caption)) paste0(caption, ': '),
                        'none.'))
  }
  head <- htmltools::tags$tr(lapply(names(df), htmltools::tags$th))
  rows <- lapply(seq_len(nrow(df)), function(i) {
    htmltools::tags$tr(lapply(df[i, ], function(v) {
      htmltools::tags$td(if (is.na(v)) '' else as.character(v))
    }))
  })
  htmltools::tags$table(
    if (!is.null(caption)) htmltools::tags$caption(caption),
    htmltools::tags$thead(head), htmltools::tags$tbody(rows))
}


.dsmb_sentence <- function(x) {
  x <- tolower(gsub('_', ' ', x))
  paste0(toupper(substring(x, 1, 1)), substring(x, 2))
}


.dsmb_pretty_listing <- function(df) {
  if (is.null(df) || nrow(df) == 0) return(df)
  for (col in intersect(c('severity', 'causality', 'outcome', 'expectedness',
                          'deviation_type'), names(df))) {
    df[[col]] <- .dsmb_sentence(df[[col]])
  }
  if ('is_serious' %in% names(df)) {
    df$is_serious <- ifelse(df$is_serious == 1, 'Yes', 'No')
  }
  labels <- c(subject_id = 'Subject', sequence = 'Sequence',
              treatment_label = 'Treatment', ae_term = 'Event',
              segment = 'Phase', severity = 'Severity',
              causality = 'Relationship', outcome = 'Outcome',
              is_serious = 'Serious', expectedness = 'Expected',
              onset_date = 'Onset', deviation_type = 'Type',
              deviation_date = 'Date', description = 'Description')
  names(df) <- ifelse(names(df) %in% names(labels), labels[names(df)], names(df))
  df
}


.dsmb_enrollment_figure <- function(curve) {
  if (is.null(curve) || nrow(curve) < 2) return(NULL)
  tryCatch({
    p <- ggplot2::ggplot(curve, ggplot2::aes(x = .data$month_end)) +
      ggplot2::geom_step(ggplot2::aes(y = .data$cumulative), linewidth = 0.9) +
      ggplot2::geom_hline(yintercept = curve$target[1], linetype = 'dashed',
                          na.rm = TRUE) +
      ggplot2::labs(x = NULL, y = 'Cumulative subjects at baseline visit',
                    caption = 'Dashed line: enrollment target') +
      ggplot2::theme_minimal(base_size = 11)
    f <- tempfile(fileext = '.png')
    on.exit(unlink(f), add = TRUE)
    grDevices::png(f, width = 900, height = 380, res = 110)
    print(p)
    grDevices::dev.off()
    uri <- paste0('data:image/png;base64,',
                  jsonlite::base64_enc(readBin(f, 'raw', file.size(f))))
    htmltools::tags$img(src = uri, alt = 'Cumulative enrollment')
  }, error = function(e) NULL)
}


#' Render a DSMB Report as HTML
#'
#' @param report The result of [dsmb_report_data()].
#' @return An `htmltools` document.
#' @export
dsmb_report_html <- function(report) {
  m <- report$meta
  closed <- identical(m$type, 'closed')
  e <- report$enrollment
  banner <- if (closed) {
    htmltools::div(class = 'banner closed',
      'CLOSED REPORT. Contains treatment-level data. For DSMB voting members ',
      'and the unblinded statistician only.')
  } else {
    htmltools::div(class = 'banner',
      'OPEN REPORT. Treatments are pooled; no treatment or sequence ',
      'information is shown.')
  }
  ae_cols <- report$ae_summary
  names(ae_cols) <- sub(': subjects$', ': subjects n (%)',
                        sub(': events$', ': events n', names(ae_cols)))
  names(ae_cols)[1:2] <- c('Characteristic', 'Category')

  completeness <- report$completeness
  if (!is.null(completeness)) {
    names(completeness) <- c('Assessment', 'Visit', 'Group', 'Expected',
                             'Complete', 'Incomplete', 'Pending', 'Missed',
                             'Dropout')
    if (!closed) completeness$Group <- NULL
  }

  htmltools::tags$html(
    htmltools::tags$head(
      htmltools::tags$meta(charset = 'utf-8'),
      htmltools::tags$title(paste(m$study_id, toupper(m$type), 'DSMB report')),
      htmltools::tags$style(htmltools::HTML(.dsmb_css))),
    htmltools::tags$body(
      htmltools::h1(paste0(m$study_name, ': ', toupper(m$type), ' DSMB report')),
      htmltools::p(class = 'meta',
        paste0('Data as of ', m$as_of, '. Generated ', m$generated_at,
               if (!is.na(m$generated_by)) paste0(' by ', m$generated_by) else '',
               if (closed) paste0('. Treatment labels: ',
                 if (identical(m$label_style, 'ab')) 'A and B' else 'Active and Placebo')
               else '', '.')),
      banner,
      htmltools::h2('1. Enrollment'),
      htmltools::p(sprintf('%d randomized%s; %d started a treatment period.',
                           e$randomized,
                           if (!is.na(e$target)) sprintf(' of a target of %d', e$target) else '',
                           e$started_treatment)),
      .dsmb_enrollment_figure(e$curve),
      htmltools::h2('2. Subject status'),
      .dsmb_table(report$status, 'Subject status'),
      .dsmb_table(report$withdrawals, 'Withdrawals and loss to follow-up'),
      htmltools::h2('3. Baseline characteristics'),
      .dsmb_table(report$baseline),
      htmltools::h2('4. Assessment completeness by visit'),
      .dsmb_table(completeness),
      htmltools::p(class = 'note',
        'Expected: randomized subjects whose visit window has opened. ',
        'Complete: the assessment has a value. Incomplete: the visit was ',
        'entered without a value. Dropout: no entry and the subject had left ',
        'the study by the window close. Pending: window still open. Missed: ',
        'window closed without an entry. Each assessment uses its own field.'),
      htmltools::h2('5. Safety'),
      htmltools::p(sprintf(
        'Serious adverse events and unanticipated problems recorded up to the data cut-off: %d. %d event%s began before the first dose and %s excluded from the tables.',
        report$serious_events, report$ae_pretreatment,
        if (report$ae_pretreatment == 1) '' else 's',
        if (report$ae_pretreatment == 1) 'is' else 'are')),
      .dsmb_table(ae_cols, 'Summary of adverse events'),
      .dsmb_table(.dsmb_pretty_listing(report$ae_listing),
                  'Listing of adverse events'),
      htmltools::h2('6. Protocol deviations'),
      .dsmb_table(.dsmb_pretty_listing(report$deviation_summary), 'Summary by type'),
      .dsmb_table(.dsmb_pretty_listing(report$deviation_listing),
                  'Listing of protocol deviations'),
      htmltools::h2('Notes'),
      lapply(report$footnotes, function(f) htmltools::p(class = 'note', f))
    )
  )
}


#' Generate a DSMB Report File, with an Audit Record
#'
#' Builds the report ([dsmb_report_data()]), records a `REPORT_GENERATED`
#' audit event, then writes the HTML file. The audit record is written
#' first: under the `regulated` profile a report whose disclosure cannot be
#' recorded is not produced. The record holds the report type, the cut-off
#' date and the subject identifiers disclosed; it never holds a treatment
#' or sequence.
#'
#' @inheritParams dsmb_report_data
#' @param output_file Path of the HTML file to write.
#' @param ip_address,session_id Client address and session token for the
#'   audit record.
#' @param display_name Name shown in the report header in place of
#'   `user_id`.
#' @return `list(success = TRUE, path, report)`, or `list(success = FALSE,
#'   error)`.
#' @export
dsmb_generate_report <- function(conn, spec, type = c('open', 'closed'),
                                 output_file, as_of = NULL, user_id = NULL,
                                 label_style = 'ab', ip_address = NULL,
                                 session_id = NULL, display_name = NULL) {
  type <- match.arg(type)
  report <- tryCatch(
    dsmb_report_data(conn, spec, type, as_of = as_of, user_id = user_id,
                     label_style = label_style),
    error = function(e) list(success = FALSE, error = conditionMessage(e)))
  if (!isTRUE(report$success)) return(report)
  if (!is.null(display_name)) report$meta$generated_by <- display_name
  tryCatch({
    log_record_read(
      conn, paste0('dsmb_', type, '_report'),
      subject_ids = report$subject_ids, event_type = 'REPORT_GENERATED',
      filters = list(as_of = report$meta$as_of), user_id = user_id,
      ip_address = ip_address, session_id = session_id)
    htmltools::save_html(dsmb_report_html(report), output_file)
    list(success = TRUE, path = output_file, report = report)
  }, error = function(e) list(success = FALSE, error = conditionMessage(e)))
}
