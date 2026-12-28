library(tinytest)
if (file.exists("_setup.R")) source("_setup.R")

# DSMB open and closed reports (R/dsmb_report.R, R/dsmb_report_render.R).
# A five-subject synthetic crossover trial is built through zzedc's own
# functions; the period and treatment of every event are written out by
# hand from the visit dates and each subject's randomized arm.

if (!exists("dsmb_report_data")) exit_file("DSMB report functions not available")
for (fn in c("ensure_data_entries_table", "db_insert_data_entry",
             ".dsmb_randomized")) {
  assign(fn, get(fn, envir = asNamespace("zzedc")))
}

spec_list <- function() {
  list(
    study_id = "T-CROSS", study_name = "Synthetic crossover",
    protocol_code = "T-PROTO", enrollment_target = 6L,
    baseline_visit = "V1",
    segments = list(
      list(label = "Baseline", from = "V1", to = "V2", period = NULL,
           phase = "pre_treatment"),
      list(label = "Period I", from = "V2", to = "V3", period = 1L,
           phase = "treatment"),
      list(label = "Washout", from = "V3", to = "V4", period = NULL,
           phase = "off_treatment"),
      list(label = "Period II", from = "V4", to = "V5", period = 2L,
           phase = "treatment"),
      list(label = "Follow-up", from = "V5", to = NULL, period = NULL,
           phase = "off_treatment")),
    arm_sequences = list(
      "1" = list(label = "AB", treatments = list("active", "placebo")),
      "0" = list(label = "BA", treatments = list("placebo", "active"))),
    treatments = list(active = list(ab = "A", name = "Active"),
                      placebo = list(ab = "B", name = "Placebo")),
    disposition = list(form = "disp", status_field = "status",
                       date_field = "status_date", reason_field = "reason",
                       last_visit_field = "last_visit",
                       values = list("Completed" = "Completed",
                                     "In study" = "In study",
                                     "Withdrawn" = "Withdrawn",
                                     "Lost to follow-up" = "Lost to follow-up",
                                     "Deceased" = "Deceased")),
    assessments = list(
      list(label = "PSQI", form = "vis", field = "psqi",
           visits = list("V1", "V3")),
      list(label = "ESS", form = "vis", field = "ess",
           visits = list("V1", "V3"))))
}

dates <- list(
  S1 = c(V1 = "2026-01-05", V2 = "2026-01-12", V3 = "2026-02-09",
         V4 = "2026-03-09", V5 = "2026-04-06"),
  S2 = c(V1 = "2026-01-06", V2 = "2026-01-13", V3 = "2026-02-10"),
  S3 = c(V1 = "2026-03-02", V2 = "2026-03-09"),
  S4 = c(V1 = "2026-01-07"),
  S5 = c(V1 = "2026-01-08", V2 = "2026-01-15", V3 = "2026-02-12"))
# subject, onset, term. The expected phase follows from `dates` above.
events <- data.frame(
  subject_id = c("S1", "S1", "S1", "S1", "S1", "S2", "S3", "S4", "S5"),
  onset = c("2026-01-05", "2026-01-20", "2026-02-20", "2026-03-15",
            "2026-04-10", "2026-03-01", "2026-03-20", "2026-01-08",
            "2026-01-20"),
  term = c("Headache", "Dry mouth", "Cough", "Dizziness", "Rash",
           "Back pain", "Nausea", "Pain", "Fatigue"),
  segment = c("Baseline", "Period I", "Washout", "Period II", "Follow-up",
              "Washout", "Period I", "Baseline", "Period I"),
  stringsAsFactors = FALSE)

setup_trial <- function() {
  db <- tempfile(fileext = ".db")
  init <- initialize_encrypted_database(db_path = db, overwrite = TRUE)
  Sys.setenv(DB_ENCRYPTION_KEY = init$key)
  get_db_adapter(config = list(db_backend = "sqlite", sqlite = list(path = db)),
                 force_new = TRUE)
  init_audit_logging(db_path = db)
  init_adverse_events(db_path = db)
  init_protocol_compliance(db_path = db)
  conn <- connect_encrypted_db(db_path = db)
  ensure_data_entries_table(conn)
  DBI::dbExecute(conn, "INSERT INTO study_info (study_id, study_name,
                         protocol_id) VALUES ('T-CROSS', 'T', 'T-PROTO')")
  migrate_add_randomization_tables(conn)
  set_randomization_config(conn, "permuted_block", 7L,
                           scheme_params = list(block_size = 2L), created_by = "u")
  for (s in names(dates)) randomize_next_subject(conn, s, randomized_by = "u")
  p <- create_protocol("T-PROTO", "T", "1", "2025-01-01", created_by = "u",
                       db_path = db)
  visit_ids <- sapply(seq_len(5), function(i) {
    add_protocol_visit(p$protocol_id, paste0("V", i), paste0("Visit ", i),
                       i, c(0, 7, 35, 63, 91)[i], 100, 100, db_path = db,
                       created_by = "u")$visit_id
  })
  for (s in names(dates)) {
    for (v in names(dates[[s]])) {
      complete_subject_visit(s, p$protocol_id, visit_ids[as.integer(sub("V", "", v))],
                             dates[[s]][[v]], dates[[s]][["V1"]], "u",
                             db_path = db)
    }
  }
  # PSQI is recorded for every V1 and V3; ESS is missing for S2 at V3.
  for (s in names(dates)) {
    for (v in intersect(c("V1", "V3"), names(dates[[s]]))) {
      d <- list(psqi = 8, ess = if (s == "S2" && v == "V3") NULL else 9)
      db_insert_data_entry(conn, s, "vis", data = d, visit_label = v,
                           visit_date = dates[[s]][[v]], created_by = "u")
    }
  }
  disp <- list(
    S1 = list(status = "Completed", status_date = "2026-04-06", last_visit = "V5"),
    S2 = list(status = "Withdrawn", status_date = "2026-02-10",
              last_visit = "V3", reason = "Withdrew consent"),
    S3 = list(status = "In study"),
    S4 = list(status = "Withdrawn", status_date = "2026-01-07",
              last_visit = "V1", reason = "Withdrew consent"),
    S5 = list(status = "In study"))
  for (s in names(disp)) {
    db_insert_data_entry(conn, s, "disp", data = disp[[s]], created_by = "u")
  }
  for (i in seq_len(nrow(events))) {
    create_adverse_event(
      study_id = "T-CROSS", subject_id = events$subject_id[i],
      onset_date = events$onset[i], ae_term = events$term[i],
      ae_description = events$term[i], severity = "MILD",
      causality = "POSSIBLE", outcome = "RECOVERED", reported_by = "u",
      db_path = db)
  }
  DBI::dbExecute(conn, "CREATE TABLE IF NOT EXISTS edc_users (
    user_id TEXT PRIMARY KEY, username TEXT)")
  list(db = db, conn = conn, protocol_id = p$protocol_id)
}

s <- setup_trial()
conn <- s$conn
spec <- dsmb_read_spec(spec_list())
as_of <- "2026-04-30"

arms <- .dsmb_randomized(conn, spec, with_arm = TRUE)
arm_of <- stats::setNames(arms$arm, arms$subject_id)
first_active <- function(subject) {
  unlist(spec$arm_sequences[[arm_of[[subject]]]]$treatments)[1] == "active"
}
expected_treatment <- function(subject, segment) {
  seq_t <- unlist(spec$arm_sequences[[arm_of[[subject]]]]$treatments)
  switch(segment, "Period I" = seq_t[1], "Period II" = seq_t[2], NA_character_)
}

# --- specification checks ------------------------------------------------
bad <- spec_list(); bad$segments[[2]]$phase <- "nonsense"
expect_error(dsmb_read_spec(bad), "phase", info = "unknown phase refused")
bad <- spec_list(); bad$arm_sequences[["1"]]$treatments <- list("active")
expect_error(dsmb_read_spec(bad), "treatments for", info = "arm needs one treatment per period")
ex_path <- system.file("dsmb-templates", "dsmb_report_spec.example.json",
                       package = "zzedc")
if (nzchar(ex_path)) {
  ex <- dsmb_read_spec(ex_path)
  expect_equal(ex$study_id, "EXAMPLE-001", info = "shipped example spec reads")
  expect_equal(length(ex$arm_sequences), 2L)
}
bad <- spec_list(); bad$disposition <- NULL
expect_error(dsmb_read_spec(bad), "lacks", info = "missing section named")

# --- period and treatment at onset ---------------------------------------
closed_denied <- dsmb_report_data(conn, spec, "closed", as_of = as_of,
                                  user_id = "nobody")
expect_false(closed_denied$success, info = "closed report refused without a grant")
expect_true(grepl("blinded", closed_denied$error), info = "refusal says why")

grant_unblinded_access(conn, "T-CROSS", "stat1", granted_by = "admin1")
closed <- dsmb_report_data(conn, spec, "closed", as_of = as_of,
                           user_id = "stat1", label_style = "active_placebo")
expect_true(closed$success, info = "closed report built for an unblinded user")

lst <- closed$ae_listing
lst <- lst[match(paste(events$subject_id, events$onset), paste(lst$subject_id, lst$onset_date)), ]
expect_equal(lst$segment, events$segment, info = "phase at onset from visit dates")
want <- mapply(expected_treatment, events$subject_id, events$segment)
want_label <- ifelse(is.na(want), NA_character_,
                     ifelse(want == "active", "Active", "Placebo"))
expect_equal(unname(lst$treatment_label), unname(want_label),
             info = "treatment at onset from randomized arm and period")
expect_equal(lst$sequence, unname(vapply(events$subject_id, function(x) {
  spec$arm_sequences[[arm_of[[x]]]]$label }, character(1))),
  info = "sequence label from the arm")

# --- denominators, pre-dose events, labels -------------------------------
expect_equal(closed$ae_pretreatment, 2L, info = "two events began before the first dose")
sm <- closed$ae_summary
any_row <- sm[sm$characteristic == "Any adverse event", ]
n_started_active <- sum(vapply(c("S1", "S2", "S3", "S5"), function(x) 1L, integer(1)))
expect_true(all(c("Active: subjects", "Placebo: subjects") %in% names(sm)),
            info = "closed summary has a column per treatment")
expect_equal(as.integer(sub(" .*", "", any_row[["Active: subjects"]])) <=
               length(unique(events$subject_id)), TRUE)
# Events by treatment: Period I and II events only, pre-dose excluded.
on_treatment <- events[events$segment %in% c("Period I", "Period II"), ]
act <- sum(mapply(expected_treatment, on_treatment$subject_id,
                  on_treatment$segment) == "active")
expect_equal(any_row[["Active: events"]], act, info = "events on active")
expect_equal(any_row[["Placebo: events"]], nrow(on_treatment) - act,
             info = "events on placebo")
expect_equal(any_row[["Washout and follow-up: events"]], 3L,
             info = "washout, open washout and follow-up events")

ab <- dsmb_report_data(conn, spec, "closed", as_of = as_of, user_id = "stat1")
expect_true(all(c("A: subjects", "B: subjects") %in% names(ab$ae_summary)),
            info = "default labels are A and B")
expect_false(dsmb_report_data(conn, spec, "closed", as_of = as_of,
                              user_id = "stat1", label_style = "x")$success,
             info = "unknown label style refused")

# Labels left out of the spec are filled in, not an error.
bare <- spec
bare$treatments <- list(active = list(), placebo = list())
bare$arm_sequences[["1"]]$label <- NULL
bare$arm_sequences[["0"]]$label <- NULL
filled <- dsmb_read_spec(bare)
expect_equal(filled$treatments$active$ab, "A",
             info = "missing ab: letters in listed order")
expect_equal(filled$treatments$placebo$ab, "B")
expect_equal(filled$treatments$placebo$name, "placebo",
             info = "missing name: the treatment key")
expect_equal(filled$arm_sequences[["1"]]$label, "AB",
             info = "missing sequence label: ab letters in period order")
expect_equal(filled$arm_sequences[["0"]]$label, "BA")
bare_ab <- dsmb_report_data(conn, bare, "closed", as_of = as_of,
                            user_id = "stat1")
expect_true(bare_ab$success, info = "closed report built from unlabeled spec")
expect_true(all(c("A: subjects", "B: subjects") %in% names(bare_ab$ae_summary)))
expect_true(all(bare_ab$ae_listing$sequence %in% c("AB", "BA", NA)),
            info = "sequence labels derived")
bare_nm <- dsmb_report_data(conn, bare, "closed", as_of = as_of,
                            user_id = "stat1", label_style = "active_placebo")
expect_true(bare_nm$success, info = "named labels fall back to the keys")
expect_true("active: subjects" %in% names(bare_nm$ae_summary))
dup <- spec; dup$treatments$placebo$ab <- "A"
expect_error(dsmb_read_spec(dup), "same ab label",
             info = "duplicate ab labels refused")
bad_res <- dsmb_report_data(conn, dup, "closed", as_of = as_of,
                            user_id = "stat1")
expect_false(bad_res$success, info = "bad spec returns success = FALSE")
expect_true(grepl("same ab label", bad_res$error))

# --- open report carries nothing from the arms ---------------------------
open <- dsmb_report_data(conn, spec, "open", as_of = as_of)
expect_true(open$success)
expect_equal(names(.dsmb_randomized(conn, spec)), "subject_id",
             info = "open path selects no arm column")
shown <- paste(utils::capture.output(utils::str(open, max.level = 3)), collapse = " ")
expect_false(grepl("Active|Placebo|\\bAB\\b|\\bBA\\b", shown),
             info = "no treatment or sequence text in the open report object")
cols <- unlist(lapply(open, function(x) if (is.data.frame(x)) names(x)))
expect_false(any(c("sequence", "treatment", "treatment_label", "arm") %in% cols),
             info = "no treatment or sequence column in any open table")
page <- paste(as.character(dsmb_report_html(open)), collapse = "")
expect_false(grepl("Active|Placebo|Sequence", gsub("no treatment or sequence", "", page)),
             info = "no treatment words in the open HTML")

# --- status, completeness ------------------------------------------------
st <- open$status
get_n <- function(label) as.integer(sub(" .*", "", st[[2]][st$status == label]))
expect_equal(get_n("Randomized"), 5L)
expect_equal(get_n("Withdrawn"), 2L)
expect_equal(get_n("In study"), 2L)
expect_equal(get_n("Completed"), 1L)

cm <- open$completeness
v3_psqi <- cm[cm$assessment == "PSQI" & cm$visit == "V3", ]
v3_ess <- cm[cm$assessment == "ESS" & cm$visit == "V3", ]
expect_true(v3_psqi$complete != v3_ess$complete,
            info = "PSQI and ESS completeness are counted on their own fields")
expect_true(grepl("^1 ", v3_ess$incomplete), info = "S2 has an ESS gap at V3")

# --- audit and file -------------------------------------------------------
out <- tempfile(fileext = ".html")
res <- dsmb_generate_report(conn, spec, "closed", out, as_of = as_of,
                            user_id = "nobody")
expect_false(res$success, info = "generation refused without a grant")
expect_false(file.exists(out), info = "no file written when refused")

res <- dsmb_generate_report(conn, spec, "closed", out, as_of = as_of,
                            user_id = "stat1", display_name = "Dr S")
expect_true(res$success && file.exists(out), info = "closed report written")
log <- DBI::dbGetQuery(conn, "SELECT user_id, details FROM audit_log
                              WHERE event_type = 'REPORT_GENERATED'")
expect_equal(nrow(log), 1L, info = "one REPORT_GENERATED record")
expect_equal(log$user_id, "stat1")
expect_false(grepl("Active|Placebo|AB|BA|treatment", log$details),
             info = "audit details name no treatment or sequence")

# --- Shiny module (headless; the app itself is checked separately) -------
spec_file <- tempfile(fileext = ".json")
writeLines(jsonlite::toJSON(spec_list(), auto_unbox = TRUE, null = "null"),
           spec_file)
old_opt <- options(zzedc.dsmb_report_spec = spec_file)
server <- get("dsmb_report_server", envir = asNamespace("zzedc"))
make_user <- function(id, role) {
  shiny::reactiveValues(authenticated = TRUE, user_id = id,
                        username = paste0("name_", id), role = role)
}

shiny::testServer(server, args = list(db_pool = conn,
                                      user_session = make_user("pi1", "PI")), {
  session$setInputs(type = "closed", as_of = as.Date(as_of), generate = 1,
                    label_style = "ab")
  expect_null(generated(), info = "blinded user gets no closed report from the UI")
  session$setInputs(type = "open", generate = 2)
  expect_false(is.null(generated()), info = "blinded user gets the open report")
  expect_true(file.exists(generated()$file))
})

shiny::testServer(server, args = list(db_pool = conn,
                                      user_session = make_user("stat1", "Statistician")), {
  session$setInputs(type = "closed", as_of = as.Date(as_of), generate = 1,
                    label_style = "ab")
  expect_equal(generated()$type, "closed", info = "unblinded user gets the closed report")
})

shiny::testServer(server, args = list(db_pool = conn,
                                      user_session = make_user("c1", "Coordinator")), {
  session$setInputs(type = "open", as_of = as.Date(as_of), generate = 1)
  expect_null(generated(), info = "a role outside the allowed set is refused")
})
options(old_opt)

DBI::dbDisconnect(conn)
unlink(s$db)


# .dsmb_pct() with one denominator and several counts (the categorical
# baseline rows) must keep every count, not recycle the first.
expect_identical(zzedc:::.dsmb_pct(c(3L, 1L), 4L),
                 c('3 (75.0%)', '1 (25.0%)'),
                 info = 'one denominator, several counts')
expect_identical(zzedc:::.dsmb_pct(c(0L, 2L), 0L), c('0', '2'),
                 info = 'zero denominator gives bare counts')
