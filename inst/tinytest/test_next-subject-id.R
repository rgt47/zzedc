# next_subject_id(): the Screening form's suggested ID for a new subject.

conn <- DBI::dbConnect(RSQLite::SQLite(), ':memory:')
DBI::dbExecute(conn, 'CREATE TABLE subjects (subject_id TEXT PRIMARY KEY)')

expect_null(zzedc:::next_subject_id(conn),
            info = 'no subjects yet: nothing to continue')

DBI::dbExecute(conn, "INSERT INTO subjects VALUES ('SIM001'), ('SIM002'), ('SIM040')")
expect_identical(zzedc:::next_subject_id(conn), 'SIM041',
                 info = 'continues the highest number, keeping the padding')

DBI::dbExecute(conn, "INSERT INTO subjects VALUES ('TEST-9')")
expect_identical(zzedc:::next_subject_id(conn), 'SIM041',
                 info = 'the most common prefix wins over a stray ID')

DBI::dbExecute(conn, 'CREATE TABLE randomization_history (subject_id TEXT)')
DBI::dbExecute(conn, "INSERT INTO randomization_history VALUES ('SIM041')")
expect_identical(zzedc:::next_subject_id(conn), 'SIM042',
                 info = 'a subject randomized but not yet saved is taken')

DBI::dbExecute(conn, "INSERT INTO subjects VALUES ('SIM999')")
expect_identical(zzedc:::next_subject_id(conn), 'SIM1000',
                 info = 'the number may outgrow its padding')

DBI::dbDisconnect(conn)
