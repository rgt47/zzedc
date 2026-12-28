# DSMB report specification template
*2026-12-28 09:28 PST*

`dsmb_report_spec.example.json` describes a made-up parallel-group
trial with two arms, one treatment period, and a follow-up phase. Copy
it, rename it `dsmb_report_spec.json`, and replace each name with
your study's own. Check it with `zzedc::dsmb_read_spec(path)`.

The DSMB Reports tab finds the file through the option
`zzedc.dsmb_report_spec`, the environment variable
`ZZEDC_DSMB_SPEC`, or a `dsmb_report_spec.json` in the app's
working directory, in that order.

## Keys

- `study_id`, `protocol_code`: as stored in zzedc. Randomization is
  read from `randomization_history` by `study_id`, and visit dates
  from the protocol named by `protocol_code`.
- `study_name` (optional): the report title; defaults to
  `study_id`.
- `enrollment_target` (optional): drawn on the enrollment figure.
- `baseline_visit`: the visit code whose completed date counts as
  enrollment.
- `segments`: the study phases in order. Each runs from the
  completed date of its `from` visit to that of its `to` visit
  (`null` for open-ended). `phase` is `pre_treatment`,
  `treatment`, or `off_treatment`. A treatment segment has a
  `period` number (1, 2, ...); other segments have `null`.
- `arm_sequences`: keyed by the arm codes your randomization list
  stores. `treatments` gives one treatment per period, in period
  order; a crossover trial lists two or more.
- `treatments`: keyed by the names used in `arm_sequences`.
  `ab` is the coded label (A, B) and `name` the plain one; the
  closed report shows one or the other.
- `disposition`: the form and fields holding each subject's study
  status. `values` maps the report's categories (the keys shown
  here) to the values your form stores.
- `assessments`: the fields whose completeness is reported, and at
  which visits.
- `baseline_characteristics` (optional): the form and fields
  summarized at baseline.

Labels may be left out: a treatment without `ab` gets the next
letter in listed order, one without `name` gets its key, and an arm
without `label` gets its treatments' letters, such as `AB`.

The open report never shows arms or treatments. Keep arm and
treatment names in this file neutral if the file is visible to
blinded staff.
