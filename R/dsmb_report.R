# DSMB open and closed reports
#
# A periodic report to a Data and Safety Monitoring Board has two parts. The
# open report pools all treatments and may be seen by blinded users. The
# closed report breaks safety and retention down by treatment sequence and
# by the treatment in force when an event began, and is shown only to users
# holding an unblinding grant (is_unblinded()).
#
# This is not the monitoring-plan report of design Section 8
# (dsm_render_report(), which is not built). It reads the study's own data
# and takes everything study-specific, such as form and field names, the
# visits that open and close each treatment period, the enrollment target,
# and which treatment each randomization arm receives in each period, from
# a specification (dsmb_read_spec()). Nothing here assumes two periods.
#
# Period and treatment at the onset of an event are derived from the dates
# of the completed visits and the randomized arm. They are never read from
# free text.

.dsmb_label_styles <- c('ab', 'active_placebo')

#' Read and Check a DSMB Report Specification
#'
#' The specification is a JSON file naming what is study-specific. See
#' `inst/dsmb-templates/dsmb_report_spec.example.json`
#' (`system.file('dsmb-templates', package = 'zzedc')`).
#'
#' Labels may be left out. A treatment without `ab` gets the next letter
#' (A, B, ...) in the order the treatments are listed, one without
#' `name` gets its key, and an arm sequence without `label` gets the
#' `ab` letters of its treatments in period order, such as `AB`.
#'
#' @param path Path to a JSON file, or an already-parsed list.
#' @return The specification, a list, with missing labels filled in. Stops
#'   with a message naming the first problem found.
#' @export
dsmb_read_spec <- function(path) {
  spec <- if (is.list(path)) {
    path
  } else {
    jsonlite::fromJSON(path, simplifyVector = FALSE)
  }
  need <- c('study_id', 'protocol_code', 'baseline_visit', 'segments',
            'arm_sequences', 'treatments', 'disposition', 'assessments')
  absent <- setdiff(need, names(spec))
  if (length(absent) > 0) {
    stop('DSMB report specification lacks: ', paste(absent, collapse = ', '),
         call. = FALSE)
  }
  phases <- vapply(spec$segments, function(s) s$phase %||% '', character(1))
  if (!all(phases %in% c('pre_treatment', 'treatment', 'off_treatment'))) {
    stop("Each segment needs a phase: 'pre_treatment', 'treatment' or ",
         "'off_treatment'", call. = FALSE)
  }
  periods <- unlist(lapply(spec$segments, function(s) s$period))
  if (anyDuplicated(periods) > 0) {
    stop('Two segments claim the same treatment period', call. = FALSE)
  }
  for (arm in names(spec$arm_sequences)) {
    tr <- unlist(spec$arm_sequences[[arm]]$treatments)
    if (length(tr) != length(periods)) {
      stop('Arm ', arm, ' gives ', length(tr), ' treatments for ',
           length(periods), ' periods', call. = FALSE)
    }
    if (!all(tr %in% names(spec$treatments))) {
      stop('Arm ', arm, ' names a treatment that is not defined',
           call. = FALSE)
    }
  }
  tr_keys <- names(spec$treatments)
  if (length(tr_keys) > length(LETTERS)) {
    stop('A specification may define at most 26 treatments', call. = FALSE)
  }
  for (i in seq_along(tr_keys)) {
    t <- spec$treatments[[tr_keys[i]]] %||% list()
    t$ab <- t$ab %||% LETTERS[i]
    t$name <- t$name %||% tr_keys[i]
    spec$treatments[[tr_keys[i]]] <- t
  }
  abs <- vapply(spec$treatments, function(t) as.character(t$ab), character(1))
  if (anyDuplicated(abs) > 0) {
    stop('Two treatments have the same ab label: ',
         abs[anyDuplicated(abs)], call. = FALSE)
  }
  for (arm in names(spec$arm_sequences)) {
    s <- spec$arm_sequences[[arm]]
    s$label <- s$label %||%
      paste(abs[unlist(s$treatments)], collapse = '')
    spec$arm_sequences[[arm]] <- s
  }
  spec
}


#' Visit Dates of Completed Visits (internal)
#' @keywords internal
.dsmb_visit_dates <- function(conn, spec) {
  rows <- DBI::dbGetQuery(conn, '
    SELECT sv.subject_id, v.visit_code, sv.actual_date
    FROM subject_visits sv
    JOIN protocol_visits v ON v.visit_id = sv.visit_id
    JOIN protocol_definitions p ON p.protocol_id = v.protocol_id
    WHERE p.protocol_code = ? AND sv.status = \'COMPLETED\'
  ', params = list(spec$protocol_code))
  rows$actual_date <- as.Date(substr(rows$actual_date, 1, 10))
  rows
}


#' Protocol Visit Windows (internal)
#' @keywords internal
.dsmb_windows <- function(conn, spec) {
  DBI::dbGetQuery(conn, '
    SELECT v.visit_code, v.target_day, v.window_before, v.window_after
    FROM protocol_visits v
    JOIN protocol_definitions p ON p.protocol_id = v.protocol_id
    WHERE p.protocol_code = ? ORDER BY v.visit_order
  ', params = list(spec$protocol_code))
}


#' Latest Complete Entries of One Form, One Row per Field (internal)
#'
#' @return A data frame with `subject_id`, `visit_label`, `visit_date` and
#'   one column per field in the stored JSON.
#' @keywords internal
.dsmb_form_entries <- function(conn, form) {
  rows <- DBI::dbGetQuery(conn, '
    SELECT subject_id, visit_label, visit_date, data_json
    FROM data_entries
    WHERE form_name = ? AND is_complete = 1 AND superseded_by IS NULL
    ORDER BY created_date, entry_id
  ', params = list(form))
  if (nrow(rows) == 0) {
    return(data.frame(subject_id = character(), visit_label = character(),
                      visit_date = character(), stringsAsFactors = FALSE))
  }
  key <- paste(rows$subject_id, rows$visit_label)
  rows <- rows[!duplicated(key, fromLast = TRUE), , drop = FALSE]
  fields <- lapply(rows$data_json, function(j) {
    f <- jsonlite::fromJSON(j, simplifyVector = TRUE)
    f <- lapply(f, function(v) if (is.null(v) || length(v) == 0) NA else v)
    as.data.frame(f, stringsAsFactors = FALSE)
  })
  out <- cbind(rows[, c('subject_id', 'visit_label', 'visit_date')],
               dplyr::bind_rows(fields))
  rownames(out) <- NULL
  out
}


#' Randomized Subjects, Optionally with Their Arm (internal)
#'
#' The open report calls this without `with_arm`, so no arm value is
#' selected and none can reach it.
#' @keywords internal
.dsmb_randomized <- function(conn, spec, with_arm = FALSE) {
  cols <- if (with_arm) 'subject_id, arm' else 'subject_id'
  out <- DBI::dbGetQuery(conn, paste0(
    'SELECT ', cols, ' FROM randomization_history WHERE study_id = ?'),
    params = list(spec$study_id))
  if (with_arm) out$arm <- as.character(out$arm)
  out
}


#' Disposition of Each Subject (internal)
#' @keywords internal
.dsmb_disposition <- function(conn, spec, subject_ids) {
  d <- spec$disposition
  ent <- .dsmb_form_entries(conn, d$form)
  out <- data.frame(subject_id = subject_ids, stringsAsFactors = FALSE)
  col <- function(nm) {
    if (!is.null(nm) && nm %in% names(ent)) ent[[nm]][match(subject_ids, ent$subject_id)]
    else rep(NA_character_, length(subject_ids))
  }
  out$status_raw <- as.character(col(d$status_field))
  out$status_date <- as.Date(as.character(col(d$date_field)))
  out$reason <- as.character(col(d$reason_field))
  out$last_visit <- as.character(col(d$last_visit_field))
  v <- unlist(d$values)
  out$status <- ifelse(is.na(out$status_raw), 'Not recorded',
                       names(v)[match(out$status_raw, v)])
  out$status[is.na(out$status)] <- 'Other'
  out
}


#' Segment (Study Phase) in Force on a Date (internal)
#'
#' A segment runs from the completed date of its `from` visit up to, but
#' not including, the completed date of its `to` visit; with no `to`, or a
#' `to` visit not yet completed, it is open. When the visit that would end a
#' segment is missing the segment stays open, so an event is placed in the
#' latest segment that has started.
#'
#' @return The index of the segment in `spec$segments`, or `NA`.
#' @keywords internal
.dsmb_segment_at <- function(onset, dates, spec) {
  hit <- NA_integer_
  for (i in seq_along(spec$segments)) {
    s <- spec$segments[[i]]
    from <- dates[s$from]
    to <- if (is.null(s$to)) as.Date(NA) else dates[s$to]
    if (is.na(from) || onset < from) next
    if (is.na(to) || onset < to) hit <- i
  }
  hit
}


.dsmb_pct <- function(n, d) {
  # ifelse() takes its length from the test; recycle d to the counts so a
  # single denominator does not keep only the first count.
  d <- rep_len(d, length(n))
  ifelse(d > 0, sprintf('%d (%.1f%%)', n, 100 * n / d), sprintf('%d', n))
}


.dsmb_dates_by_subject <- function(visit_dates) {
  by_subject <- split(visit_dates, visit_dates$subject_id)
  lapply(by_subject, function(v) stats::setNames(v$actual_date, v$visit_code))
}


#' Treatment in Force for a Subject and Segment (internal)
#' @keywords internal
.dsmb_treatment <- function(arm, segment, spec) {
  period <- spec$segments[[segment]]$period
  if (is.null(period) || is.na(arm)) return(NA_character_)
  unlist(spec$arm_sequences[[arm]]$treatments)[period]
}


.dsmb_treatment_label <- function(t, spec, label_style) {
  if (is.na(t)) return(NA_character_)
  key <- if (identical(label_style, 'ab')) 'ab' else 'name'
  spec$treatments[[t]][[key]]
}


#' Adverse Events with Study Phase, and Treatment When Closed (internal)
#'
#' @param arms A data frame of `subject_id`, `arm`, or `NULL` for the open
#'   report, which then carries no treatment column.
#' @keywords internal
.dsmb_adverse_events <- function(conn, spec, visit_dates, arms = NULL,
                                 label_style = 'ab', as_of) {
  ae <- DBI::dbGetQuery(conn, '
    SELECT subject_id, ae_term, severity, is_serious, causality, outcome,
           expectedness, onset_date
    FROM adverse_events WHERE study_id = ? ORDER BY onset_date, ae_id
  ', params = list(spec$study_id))
  ae$onset_date <- as.Date(substr(ae$onset_date, 1, 10))
  ae <- ae[!is.na(ae$onset_date) & ae$onset_date <= as_of, , drop = FALSE]
  dates <- .dsmb_dates_by_subject(visit_dates)
  seg <- vapply(seq_len(nrow(ae)), function(i) {
    d <- dates[[ae$subject_id[i]]]
    if (is.null(d)) return(NA_integer_)
    .dsmb_segment_at(ae$onset_date[i], d, spec)
  }, integer(1))
  ae$segment <- vapply(seg, function(i) {
    if (is.na(i)) 'Before enrollment' else spec$segments[[i]]$label
  }, character(1))
  ae$phase <- vapply(seg, function(i) {
    if (is.na(i)) 'pre_treatment' else spec$segments[[i]]$phase
  }, character(1))
  if (!is.null(arms)) {
    arm <- arms$arm[match(ae$subject_id, arms$subject_id)]
    ae$sequence <- vapply(arm, function(a) {
      if (is.na(a)) NA_character_ else spec$arm_sequences[[a]]$label
    }, character(1))
    treat <- vapply(seq_len(nrow(ae)), function(i) {
      if (is.na(seg[i])) NA_character_ else .dsmb_treatment(arm[i], seg[i], spec)
    }, character(1))
    ae$treatment <- treat
    ae$treatment_label <- vapply(treat, .dsmb_treatment_label, character(1),
                                 spec = spec, label_style = label_style)
  }
  ae
}


#' Subjects Who Started Each Treatment Period (internal)
#'
#' Exposure is taken from the completed date of the visit that starts a
#' period. This proxies actual dosing, which the data may not record.
#'
#' @return A data frame of `subject_id`, `period`, `started`, and, when
#'   `arms` is given, `treatment`.
#' @keywords internal
.dsmb_exposure <- function(subject_ids, visit_dates, spec, as_of, arms = NULL) {
  dates <- .dsmb_dates_by_subject(visit_dates)
  rows <- list()
  for (i in seq_along(spec$segments)) {
    s <- spec$segments[[i]]
    if (is.null(s$period)) next
    for (sid in subject_ids) {
      d <- dates[[sid]][s$from]
      started <- !is.null(d) && !is.na(d) && d <= as_of
      treatment <- NA_character_
      if (!is.null(arms)) {
        arm <- arms$arm[match(sid, arms$subject_id)]
        treatment <- .dsmb_treatment(arm, i, spec)
      }
      rows[[length(rows) + 1]] <- data.frame(
        subject_id = sid, period = s$period, started = started,
        treatment = treatment, stringsAsFactors = FALSE)
    }
  }
  do.call(rbind, rows)
}


.dsmb_ae_categories <- function(ae) {
  sev <- c(MILD = 'Mild', MODERATE = 'Moderate', SEVERE = 'Severe')
  cau <- c(UNRELATED = 'Not related', UNLIKELY = 'Unlikely related',
           POSSIBLE = 'Possibly related', PROBABLE = 'Probably related',
           DEFINITE = 'Definitely related')
  cat_of <- function(characteristic, category, hit) {
    list(characteristic = characteristic, category = category, hit = hit)
  }
  c(
    list(cat_of('Any adverse event', 'Any', rep(TRUE, nrow(ae))),
         cat_of('Seriousness', 'Serious', ae$is_serious == 1),
         cat_of('Seriousness', 'Non-serious', ae$is_serious != 1)),
    lapply(names(sev), function(k) {
      cat_of('Severity', sev[[k]], ae$severity == k)
    }),
    lapply(names(cau), function(k) {
      cat_of('Relationship to study treatment', cau[[k]], ae$causality == k)
    }),
    list(cat_of('Outcome', 'Recovered', ae$outcome == 'RECOVERED'),
         cat_of('Outcome', 'Recovering', ae$outcome == 'RECOVERING'),
         cat_of('Outcome', 'Other or unknown',
                !ae$outcome %in% c('RECOVERED', 'RECOVERING')))
  )
}


#' Adverse Event Summary by Group (internal)
#'
#' @param ae Adverse events already restricted to one group each through
#'   `groups`, a named list of logical vectors over the rows of `ae`.
#' @param denominators Named integer vector, subjects at risk per group.
#' @return A data frame with `characteristic`, `category`, and for each
#'   group a `<group>: subjects` and `<group>: events` column.
#' @keywords internal
.dsmb_ae_summary <- function(ae, groups, denominators) {
  cats <- .dsmb_ae_categories(ae)
  rows <- lapply(cats, function(cat) {
    row <- data.frame(characteristic = cat$characteristic,
                      category = cat$category, stringsAsFactors = FALSE)
    for (g in names(groups)) {
      sel <- groups[[g]] & cat$hit
      n_sub <- length(unique(ae$subject_id[sel]))
      row[[paste0(g, ': subjects')]] <- .dsmb_pct(n_sub, denominators[[g]])
      row[[paste0(g, ': events')]] <- sum(sel)
    }
    row
  })
  do.call(rbind, rows)
}


#' Completeness of Each Assessment at Each Visit (internal)
#'
#' Expected: randomized subjects whose visit window has opened by `as_of`.
#' Complete: the assessment field has a value. Incomplete: a visit entry
#' exists without a value. With no visit entry: Dropout when the subject has
#' left the study (withdrawn or lost to follow-up) on or before the window
#' closed, Pending while the window is still open, otherwise Missed.
#' Each assessment is counted on its own field.
#'
#' @keywords internal
.dsmb_completeness <- function(conn, spec, subject_ids, baseline_dates,
                               disposition, as_of, group = NULL) {
  windows <- .dsmb_windows(conn, spec)
  left <- disposition$status %in% c('Withdrawn', 'Lost to follow-up')
  out <- list()
  for (a in spec$assessments) {
    ent <- .dsmb_form_entries(conn, a$form)
    for (code in unlist(a$visits)) {
      w <- windows[windows$visit_code == code, ]
      if (nrow(w) == 0) next
      opens <- baseline_dates + w$target_day - w$window_before
      closes <- baseline_dates + w$target_day + w$window_after
      expected <- !is.na(opens) & opens <= as_of
      e <- ent[ent$visit_label == code, , drop = FALSE]
      idx <- match(subject_ids, e$subject_id)
      has_entry <- !is.na(idx)
      value <- rep(NA, length(subject_ids))
      value[has_entry] <- e[[a$field]][idx[has_entry]]
      state <- ifelse(!expected, NA_character_,
        ifelse(has_entry & !is.na(value), 'Complete',
        ifelse(has_entry, 'Incomplete',
        ifelse(left & !is.na(disposition$status_date) &
                 disposition$status_date <= closes, 'Dropout',
        ifelse(closes >= as_of, 'Pending', 'Missed')))))
      groups <- if (is.null(group)) rep('All', length(subject_ids)) else group
      for (g in unique(groups)) {
        in_g <- groups == g & expected
        n_exp <- sum(in_g)
        cnt <- function(s) sum(in_g & state == s, na.rm = TRUE)
        out[[length(out) + 1]] <- data.frame(
          assessment = a$label, visit = code, group = g, expected = n_exp,
          complete = .dsmb_pct(cnt('Complete'), n_exp),
          incomplete = .dsmb_pct(cnt('Incomplete'), n_exp),
          pending = .dsmb_pct(cnt('Pending'), n_exp),
          missed = .dsmb_pct(cnt('Missed'), n_exp),
          dropout = .dsmb_pct(cnt('Dropout'), n_exp),
          stringsAsFactors = FALSE)
      }
    }
  }
  if (length(out) == 0) return(NULL)
  do.call(rbind, out)
}


.dsmb_status_table <- function(disposition, group = NULL) {
  levels <- c('Completed', 'In study', 'Withdrawn', 'Lost to follow-up',
              'Deceased', 'Not recorded', 'Other')
  groups <- if (is.null(group)) rep('All randomized', nrow(disposition)) else group
  cols <- unique(groups)
  tab <- data.frame(status = c('Randomized', levels), stringsAsFactors = FALSE)
  for (g in cols) {
    n_g <- sum(groups == g)
    tab[[g]] <- c(as.character(n_g), vapply(levels, function(l) {
      .dsmb_pct(sum(groups == g & disposition$status == l), n_g)
    }, character(1)))
  }
  tab[tab$status %in% c('Randomized', 'Completed', 'In study', 'Withdrawn',
                        'Lost to follow-up', 'Deceased') |
        tab[[ncol(tab)]] != '0', , drop = FALSE]
}


.dsmb_summarize_baseline <- function(conn, spec, subject_ids, group = NULL) {
  b <- spec$baseline_characteristics
  if (is.null(b)) return(NULL)
  ent <- .dsmb_form_entries(conn, b$form)
  ent <- ent[match(subject_ids, ent$subject_id), , drop = FALSE]
  groups <- if (is.null(group)) rep('All randomized', length(subject_ids)) else group
  rows <- list()
  for (g in unique(groups)) {
    sel <- groups == g
    for (f in unlist(b$numeric)) {
      x <- suppressWarnings(as.numeric(ent[[f]][sel]))
      rows[[length(rows) + 1]] <- data.frame(
        characteristic = f, group = g,
        value = if (all(is.na(x))) 'no data' else
          sprintf('%.1f (SD %.1f), n = %d', mean(x, na.rm = TRUE),
                  stats::sd(x, na.rm = TRUE), sum(!is.na(x))),
        stringsAsFactors = FALSE)
    }
    for (f in unlist(b$categorical)) {
      x <- as.character(ent[[f]][sel])
      tb <- table(x, useNA = 'no')
      rows[[length(rows) + 1]] <- data.frame(
        characteristic = f, group = g,
        value = if (length(tb) == 0) 'no data' else
          paste(sprintf('%s: %s', names(tb), .dsmb_pct(as.integer(tb), sum(sel))),
                collapse = '; '),
        stringsAsFactors = FALSE)
    }
  }
  do.call(rbind, rows)
}


.dsmb_deviations <- function(conn, spec, arms = NULL, as_of) {
  d <- DBI::dbGetQuery(conn, '
    SELECT d.subject_id, d.deviation_type, d.severity, d.deviation_date,
           d.description
    FROM protocol_deviations d
    JOIN protocol_definitions p ON p.protocol_id = d.protocol_id
    WHERE p.protocol_code = ?
    ORDER BY d.deviation_date, d.deviation_id
  ', params = list(spec$protocol_code))
  d <- d[as.Date(substr(d$deviation_date, 1, 10)) <= as_of, , drop = FALSE]
  if (!is.null(arms)) {
    arm <- arms$arm[match(d$subject_id, arms$subject_id)]
    d$sequence <- vapply(arm, function(a) {
      if (is.na(a)) NA_character_ else spec$arm_sequences[[a]]$label
    }, character(1))
  }
  d
}


.dsmb_enrollment_curve <- function(baseline_dates, target, as_of) {
  d <- sort(baseline_dates[!is.na(baseline_dates) & baseline_dates <= as_of])
  if (length(d) == 0) return(NULL)
  months <- seq(as.Date(format(min(d), '%Y-%m-01')),
                as.Date(format(as_of, '%Y-%m-01')), by = 'month')
  ends <- c(months[-1] - 1, as_of)
  data.frame(month_end = ends,
             cumulative = vapply(ends, function(e) sum(d <= e), integer(1)),
             target = target %||% NA_integer_)
}


#' Assemble the Data of a DSMB Report
#'
#' Builds the tables of an open or closed DSMB report from the study
#' database. The closed report is refused to a user without an unblinding
#' grant. The open report never selects a randomization arm.
#'
#' Safety tables use as denominators the subjects who started a treatment
#' period (per treatment in the closed report). Events before the first
#' dose are listed apart and are not counted as adverse events. Events in
#' washout and follow-up form their own group.
#'
#' @param conn A DBI connection or pool to the study database.
#' @param spec A specification from [dsmb_read_spec()].
#' @param type `'open'` or `'closed'`.
#' @param as_of Data cut-off date; defaults to today in the monitoring time
#'   zone.
#' @param user_id The requesting user's id; required for a closed report.
#' @param label_style `'ab'` labels treatments A and B (the statistical
#'   analysis plan's partially unblinded form); `'active_placebo'` names
#'   them. Closed reports only.
#' @return A list with `success`, and on success `meta` and the tables.
#' @export
dsmb_report_data <- function(conn, spec, type = c('open', 'closed'),
                             as_of = NULL, user_id = NULL,
                             label_style = 'ab') {
  type <- match.arg(type)
  if (!label_style %in% .dsmb_label_styles) {
    return(list(success = FALSE, error = paste(
      'label_style must be one of:', paste(.dsmb_label_styles, collapse = ', '))))
  }
  spec <- tryCatch(dsmb_read_spec(spec), error = function(e) e)
  if (inherits(spec, 'error')) {
    return(list(success = FALSE, error = conditionMessage(spec)))
  }
  closed <- identical(type, 'closed')
  if (closed) {
    denied <- require_unblinded(conn, spec$study_id, user_id,
                                'view the closed DSMB report')
    if (!is.null(denied)) return(denied)
  }
  as_of <- as.Date(as_of %||% .dsm_today())

  randomized <- .dsmb_randomized(conn, spec, with_arm = closed)
  ids <- sort(randomized$subject_id)
  arms <- if (closed) randomized else NULL
  visit_dates <- .dsmb_visit_dates(conn, spec)
  base_lookup <- visit_dates[visit_dates$visit_code == spec$baseline_visit, ]
  baseline_dates <- base_lookup$actual_date[match(ids, base_lookup$subject_id)]
  disposition <- .dsmb_disposition(conn, spec, ids)
  disposition$status[!is.na(disposition$status_date) &
                       disposition$status_date > as_of] <- 'In study'
  group <- if (closed) {
    vapply(randomized$arm[match(ids, randomized$subject_id)],
           function(a) spec$arm_sequences[[a]]$label, character(1))
  } else NULL

  ae <- .dsmb_adverse_events(conn, spec, visit_dates, arms, label_style, as_of)
  expo <- .dsmb_exposure(ids, visit_dates, spec, as_of, arms)
  started_any <- unique(expo$subject_id[expo$started])

  pre <- ae$phase == 'pre_treatment'
  ae_post <- ae[!pre, , drop = FALSE]
  if (closed) {
    tr <- unique(unlist(lapply(spec$arm_sequences, function(a) a$treatments)))
    groups <- stats::setNames(lapply(tr, function(t) {
      ae_post$phase == 'treatment' & ae_post$treatment %in% t
    }), vapply(tr, .dsmb_treatment_label, character(1), spec = spec,
               label_style = label_style))
    denominators <- stats::setNames(lapply(tr, function(t) {
      length(unique(expo$subject_id[expo$started & expo$treatment %in% t]))
    }), names(groups))
  } else {
    groups <- list('During a treatment period' = ae_post$phase == 'treatment')
    denominators <- list('During a treatment period' = length(started_any))
  }
  groups[['Washout and follow-up']] <- ae_post$phase == 'off_treatment'
  denominators[['Washout and follow-up']] <- length(started_any)

  listing_cols <- c('subject_id', 'ae_term', 'segment', 'severity', 'causality',
                    'outcome', 'is_serious', 'expectedness', 'onset_date')
  if (closed) listing_cols <- c(listing_cols[1], 'sequence', 'treatment_label',
                                listing_cols[-1])
  dev <- .dsmb_deviations(conn, spec, arms, as_of)

  list(
    success = TRUE,
    meta = list(
      type = type, study_id = spec$study_id,
      study_name = spec$study_name %||% spec$study_id,
      as_of = as.character(as_of),
      label_style = if (closed) label_style else NA_character_,
      generated_at = format(Sys.time(), '%Y-%m-%d %H:%M:%S %Z'),
      generated_by = user_id %||% NA_character_),
    subject_ids = ids,
    enrollment = list(
      randomized = length(ids), target = spec$enrollment_target %||% NA_integer_,
      started_treatment = length(started_any),
      curve = .dsmb_enrollment_curve(baseline_dates, spec$enrollment_target, as_of)),
    status = .dsmb_status_table(disposition, group),
    withdrawals = {
      w <- disposition[disposition$status %in% c('Withdrawn', 'Lost to follow-up'), ]
      w[, c('subject_id', 'status', 'last_visit', 'status_date', 'reason')]
    },
    baseline = .dsmb_summarize_baseline(conn, spec, ids, group),
    completeness = .dsmb_completeness(conn, spec, ids, baseline_dates,
                                      disposition, as_of, group),
    ae_summary = .dsmb_ae_summary(ae_post, groups, denominators),
    ae_pretreatment = sum(pre),
    ae_listing = ae[, listing_cols, drop = FALSE],
    serious_events = sum(ae$is_serious == 1),
    deviation_summary = {
      if (nrow(dev) == 0) NULL else {
        s <- stats::aggregate(subject_id ~ deviation_type, data = dev,
                              FUN = function(x) c(length(x), length(unique(x))))
        data.frame(deviation_type = s$deviation_type,
                   events = s$subject_id[, 1], subjects = s$subject_id[, 2])
      }
    },
    deviation_listing = dev,
    footnotes = c(
      'Subjects at risk are those who started a treatment period, taken from the completed date of the visit that starts it. This proxies dosing.',
      'Events before the first dose are not adverse events under the analysis plan and are excluded from the tables; they appear in the listing.',
      'Percentages of subjects use the subjects at risk of the column. Events are counts.',
      if (closed) {
        'Treatment is the one in force on the date the event began, from the randomized sequence and the visit dates.'
      } else NULL)
  )
}
