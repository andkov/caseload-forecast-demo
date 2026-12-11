# Tests for scripts/runtime-helpers.R
# Run: Rscript scripts/tests/run-tests.R

source(file.path(project_root, "scripts", "runtime-helpers.R"))
config_path <- file.path(project_root, "config.yml")

test_that("default profile is local and lenient; production is strict JSON", {
  local_cfg <- load_runtime_config(config_path, profile = "default", expected_environment = "")
  expect_equal(local_cfg$runtime$environment, "local")
  expect_false(local_cfg$runtime$strict_mode)

  prod_cfg <- load_runtime_config(config_path, profile = "production", expected_environment = "production")
  expect_equal(prod_cfg$runtime$environment, "production")
  expect_true(prod_cfg$runtime$strict_mode)
  expect_false(prod_cfg$runtime$debug)
  expect_equal(prod_cfg$runtime$log_format, "json")
  # inherited from default, not lost by the profile override
  expect_equal(prod_cfg$forecast_horizon, 24)
  expect_match(prod_cfg$ferry$source_url, "^https://")
  expect_equal(local_cfg$ferry$snapshot_check, "fail")
  expect_equal(prod_cfg$ferry$snapshot_check, "warn")
})

test_that("each named profile resolves to its own environment", {
  for (p in c("development", "staging", "production")) {
    expect_equal(load_runtime_config(config_path, profile = p, expected_environment = p)$runtime$environment, p)
  }
})

test_that("a production container cannot silently fall back to the local profile", {
  expect_error(
    load_runtime_config(config_path, profile = "default", expected_environment = "production"),
    "Expected environment 'production'"
  )
})

test_that("production rejects debug, non-strict, offline, and non-https settings", {
  write_cfg <- function(prod_block) {
    path <- tempfile(fileext = ".yml")
    writeLines(c(
      "default:",
      "  runtime: {environment: local, strict_mode: false, debug: false}",
      "  ferry: {source_url: 'https://example.org/a.csv', offline: false}",
      "production:",
      prod_block
    ), path)
    path
  }
  expect_error(load_runtime_config(write_cfg("  runtime: {environment: production, strict_mode: true, debug: true}"), "production", ""), "debug")
  expect_error(load_runtime_config(write_cfg("  runtime: {environment: production, strict_mode: false}"), "production", ""), "strict_mode")
  expect_error(load_runtime_config(write_cfg(c("  runtime: {environment: production, strict_mode: true}", "  ferry: {offline: true}")), "production", ""), "offline")
  expect_error(load_runtime_config(write_cfg(c("  runtime: {environment: production, strict_mode: true}", "  ferry: {source_url: 'http://example.org/a.csv'}")), "production", ""), "https")
  expect_error(load_runtime_config(write_cfg("  runtime: {environment: prod}"), "production", ""), "runtime\\$environment")
})

test_that("redact masks secret-looking fields recursively and keeps others", {
  out <- redact(list(user = "a", access_token = "abc", nested = list(Password = "p", rows = 3)))
  expect_equal(out$user, "a")
  expect_equal(out$access_token, "[REDACTED]")
  expect_equal(out$nested$Password, "[REDACTED]")
  expect_equal(out$nested$rows, 3)
})

test_that("JSON log events carry run_id and never contain secret values", {
  withr::local_options(cfd.run_id = "run-123", cfd.environment = "staging")
  line <- format_log_event("info", "step_completed", list(step = "x.R", sas_token = "sv=secret"), format = "json")
  rec <- jsonlite::fromJSON(line)
  expect_equal(rec$run_id, "run-123")
  expect_equal(rec$environment, "staging")
  expect_equal(rec$event, "step_completed")
  expect_false(grepl("sv=secret", line, fixed = TRUE))
})

test_that("run id prefers explicit env vars", {
  withr::local_envvar(CFD_RUN_ID = "", CONTAINER_APP_JOB_EXECUTION_NAME = "job-exec-7")
  expect_equal(new_run_id(), "job-exec-7")
  withr::local_envvar(CFD_RUN_ID = "explicit")
  expect_equal(new_run_id(), "explicit")
})

test_that("download request has a timeout and retries only transient statuses", {
  req <- build_fetch_request("https://example.org/data.csv", timeout_seconds = 5,
                             max_attempts = 4, backoff_seconds = 2)
  expect_equal(req$policies$retry_max_tries, 4)
  expect_true(req$policies$retry_on_failure)
  transient <- req$policies$retry_is_transient
  expect_true(transient(httr2::response(status_code = 503)))
  expect_true(transient(httr2::response(status_code = 429)))
  expect_false(transient(httr2::response(status_code = 404)))
  expect_equal(req$policies$retry_backoff(3), 8)
  expect_false(is.null(req$options$timeout_ms))
})

test_that("fetch_with_retry writes the body to the destination", {
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 200, body = charToRaw("a,b\n1,2\n"))
  })
  dest <- tempfile(fileext = ".csv")
  fetch_with_retry("https://example.org/data.csv", dest, 5, 3, 0)
  expect_equal(readLines(dest), c("a,b", "1,2"))
})

test_that("a failed download leaves no partial file", {
  httr2::local_mocked_responses(function(req) httr2::response(status_code = 404))
  dest <- tempfile(fileext = ".csv")
  expect_error(fetch_with_retry("https://example.org/missing.csv", dest, 5, 3, 0))
  expect_false(file.exists(dest))
  expect_length(list.files(dirname(dest), pattern = "\\.part$"), 0)
})

test_that("fetch_with_retry refuses non-https URLs", {
  expect_error(fetch_with_retry("http://example.org/a.csv", tempfile()), "https")
})

test_that("run_rail stops at the first failure and reports completed steps", {
  ds <- data.frame(fx = c("ok", "boom", "ok"), path = c("a", "b", "c"), stringsAsFactors = FALSE)
  ran <- character()
  runners <- list(ok = function(p) { ran <<- c(ran, p); TRUE }, boom = function(p) stop("kaput"))
  err <- tryCatch(run_rail(ds, runners), error = function(e) e)
  expect_s3_class(err, "error")
  expect_match(conditionMessage(err), "Step failed: b: kaput")
  expect_equal(ran, "a")
  steps <- attr(err, "steps")
  expect_equal(vapply(steps, `[[`, "", "status"), c("succeeded", "failed"))
})

test_that("write_run_status writes a readable status document", {
  withr::local_options(cfd.run_id = "run-9", cfd.environment = "local")
  path <- file.path(tempdir(), "status-test", "run-status.json")
  write_run_status(path, "failed", steps = list(list(step = "a", status = "failed")), error = "boom")
  doc <- jsonlite::read_json(path)
  expect_equal(doc$status, "failed")
  expect_equal(doc$run_id, "run-9")
  expect_equal(doc$error, "boom")
  expect_false(file.exists(paste0(path, ".tmp")))
})
