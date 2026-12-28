library(tinytest)

# The Randomization admin tab's unblinded-access list showed internal
# user IDs; .username_for() maps them to usernames for display.

if (requireNamespace('RSQLite', quietly = TRUE)) {
  conn <- DBI::dbConnect(RSQLite::SQLite(), ':memory:')
  DBI::dbExecute(conn, 'CREATE TABLE edc_users (user_id TEXT, username TEXT)')
  DBI::dbExecute(conn, "INSERT INTO edc_users VALUES ('USER_1_1', 'stat_a'), ('USER_1_2', 'admin_b')")
  f <- zzedc:::.username_for

  expect_equal(f(conn, c('USER_1_2', 'USER_1_1')), c('admin_b', 'stat_a'),
               info = 'IDs map to usernames, in the order given')
  expect_equal(f(conn, c('USER_1_1', 'USER_GONE')), c('stat_a', 'USER_GONE'),
               info = 'an ID with no account row falls back to the ID')
  expect_equal(f(conn, character(0)), character(0),
               info = 'no grants gives no names')
  DBI::dbExecute(conn, 'DROP TABLE edc_users')
  expect_equal(f(conn, 'USER_1_1'), 'USER_1_1',
               info = 'a failed lookup falls back to the IDs rather than erroring')
  DBI::dbDisconnect(conn)
}
