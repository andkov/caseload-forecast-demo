# Runtime helpers shared by flow.R and pipeline lanes.
# Provides: environment-profile loading with production guards, run IDs,
# structured logging with secret redaction, HTTP download with timeout and
# bounded retry, and a machine-readable run-status file.
# Provider-neutral: no cloud SDK calls happen here.

# ---- declare-globals ---------------------------------------------------------
cfd_allowed_environments <- c("local", "development", "staging", "production")
cfd_transient_status     <- c(408L, 429L, 500L, 502L, 503L, 504L)
cfd_redact_pattern       <- "(?i)(secret|password|passwd|token|credential|connection.?string|sas|authorization|api.?key|cookie)"

# ---- declare-functions -------------------------------------------------------

#' Load and validate the active config profile.
#'
#' The profile is chosen by R_CONFIG_ACTIVE (config package convention).
#' If CFD_EXPECTED_ENVIRONMENT is set (containers set it), the loaded profile
#' must match it, so a production container can never silently fall back to
#' the local default profile.
#'
#' @param file Path to config.yml.
#' @param profile Config profile name.
#' @param expected_environment Optional environment the caller requires.
#' @return The config list.
load_runtime_config <- function(
  file                 = Sys.getenv("R_CONFIG_FILE", "config.yml"),
  profile              = Sys.getenv("R_CONFIG_ACTIVE", "default"),
  expected_environment = Sys.getenv("CFD_EXPECTED_ENVIRONMENT", "")
) {
  if (!file.exists(file)) stop("Configuration file not found: ", file)
  cfg <- config::get(file = file, config = profile)

  env <- cfg$runtime$environment
  if (is.null(env) || !env %in% cfd_allowed_environments) {
    stop("config profile '", profile, "' must set runtime$environment to one of: ",
         paste(cfd_allowed_environments, collapse = ", "))
  }
  if (nzchar(expected_environment) && !identical(env, expected_environment)) {
    stop("Expected environment '", expected_environment, "' but profile '", profile,
         "' resolves to '", env, "'. Set R_CONFIG_ACTIVE correctly.")
  }
  if (env %in% c("staging", "production")) {
    if (!isTRUE(cfg$runtime$strict_mode)) stop(env, " requires runtime$strict_mode: true")
    if (isTRUE(cfg$runtime$debug))        stop(env, " must not enable runtime$debug")
    if (isTRUE(cfg$ferry$offline))        stop(env, " must not use ferry$offline")
  }
  if (!is.null(cfg$ferry$source_url) && !grepl("^https://", cfg$ferry$source_url)) {
    stop("ferry$source_url must use https://")
  }
  cfg
}

#' Resolve a run (correlation) ID.
#'
#' Uses CFD_RUN_ID, then the Azure Container Apps job execution name, else a
#' generated UTC timestamp + random suffix.
new_run_id <- function() {
  for (var in c("CFD_RUN_ID", "CONTAINER_APP_JOB_EXECUTION_NAME")) {
    val <- Sys.getenv(var, "")
    if (nzchar(val)) return(val)
  }
  paste0(
    format(Sys.time(), "%Y%m%dT%H%M%SZ", tz = "UTC"), "-",
    paste(sample(c(0:9, letters[1:6]), 8, replace = TRUE), collapse = "")
  )
}

#' Set process-wide logging context.
init_runtime <- function(cfg, run_id = new_run_id()) {
  options(
    cfd.run_id      = run_id,
    cfd.environment = cfg$runtime$environment,
    cfd.log_format  = cfg$runtime$log_format %||% "text",
    cfd.strict      = isTRUE(cfg$runtime$strict_mode)
  )
  invisible(run_id)
}

`%||%` <- function(a, b) if (is.null(a)) b else a

#' Replace values whose names look like secrets. Recurses into lists.
redact <- function(x) {
  if (!is.list(x)) return(x)
  nms <- names(x)
  for (i in seq_along(x)) {
    if (!is.null(nms) && nzchar(nms[i]) && grepl(cfd_redact_pattern, nms[i], perl = TRUE)) {
      x[[i]] <- "[REDACTED]"
    } else if (is.list(x[[i]])) {
      x[[i]] <- redact(x[[i]])
    }
  }
  x
}

#' Format one log event as a single line.
format_log_event <- function(level, event, fields = list(),
                             format = getOption("cfd.log_format", "text")) {
  record <- c(
    list(
      timestamp   = format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC"),
      level       = level,
      event       = event,
      run_id      = getOption("cfd.run_id", NA_character_),
      environment = getOption("cfd.environment", NA_character_)
    ),
    redact(fields)
  )
  if (identical(format, "json")) {
    as.character(jsonlite::toJSON(record, auto_unbox = TRUE, null = "null", na = "null"))
  } else {
    extra <- if (length(fields)) {
      paste(sprintf("%s=%s", names(record)[-(1:5)], vapply(record[-(1:5)], function(v) paste(format(v), collapse = ","), "")), collapse = " ")
    } else ""
    trimws(sprintf("[%s] %s %s run_id=%s %s", record$timestamp, toupper(level), event, record$run_id, extra))
  }
}

#' Emit a structured log event to stderr (captured by container log drivers).
log_event <- function(level = c("info", "warn", "error", "debug"), event, ...) {
  level <- match.arg(level)
  message(format_log_event(level, event, list(...)))
  invisible(NULL)
}

#' Download a URL to a file with a timeout and bounded retry.
#'
#' Retries only transient failures (network errors, 408/429/5xx) with
#' exponential backoff. Writes to a temp file first, then renames, so a
#' failed or interrupted download never leaves a partial file at `dest`.
build_fetch_request <- function(url, timeout_seconds = 60, max_attempts = 3,
                                backoff_seconds = 2) {
  if (!grepl("^https://", url)) stop("Only https:// URLs are allowed: ", url)
  httr2::request(url) |>
    httr2::req_user_agent("caseload-forecast-demo") |>
    httr2::req_timeout(timeout_seconds) |>
    httr2::req_retry(
      max_tries        = max_attempts,
      retry_on_failure = TRUE,
      is_transient     = function(resp) httr2::resp_status(resp) %in% cfd_transient_status,
      backoff          = function(attempt) backoff_seconds * 2^(attempt - 1)
    )
}

fetch_with_retry <- function(url, dest, timeout_seconds = 60, max_attempts = 3,
                             backoff_seconds = 2) {
  req <- build_fetch_request(url, timeout_seconds, max_attempts, backoff_seconds)
  tmp <- tempfile(tmpdir = dirname(dest), fileext = ".part")
  on.exit(if (file.exists(tmp)) unlink(tmp), add = TRUE)
  resp <- httr2::req_perform(req, path = tmp)
  if (!file.exists(tmp)) writeBin(httr2::resp_body_raw(resp), tmp)
  if (!file.rename(tmp, dest)) stop("Could not move download into place: ", dest)
  log_event("info", "http_download_completed", url = url, status = httr2::resp_status(resp),
            bytes = file.size(dest))
  invisible(dest)
}

#' Atomically write the machine-readable run status (batch readiness signal).
write_run_status <- function(path, status, steps = list(), error = NULL,
                             started_at = NULL) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  payload <- list(
    run_id      = getOption("cfd.run_id", NA_character_),
    environment = getOption("cfd.environment", NA_character_),
    status      = status,
    started_at  = started_at,
    finished_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    steps       = steps,
    error       = error
  )
  tmp <- paste0(path, ".tmp")
  jsonlite::write_json(payload, tmp, auto_unbox = TRUE, pretty = TRUE, null = "null")
  file.rename(tmp, path)
  invisible(path)
}

#' Execute a rail of pipeline steps, recording each outcome.
#'
#' Any step error stops the rail (the runner decides what counts as an error;
#' e.g. run_qmd tolerates render failures only when strict mode is off).
#' @return list(status, steps); on failure the error is re-raised with the
#'   step list attached as attribute "steps".
run_rail <- function(ds_rail, runners) {
  steps <- list()
  for (i in seq_len(nrow(ds_rail))) {
    fx <- ds_rail$fx[i]; path <- ds_rail$path[i]
    t0 <- Sys.time()
    log_event("info", "step_started", step = path, runner = fx)
    outcome <- tryCatch({ runners[[fx]](path); "succeeded" },
                        error = function(e) e)
    secs <- round(as.numeric(difftime(Sys.time(), t0, units = "secs")), 1)
    if (inherits(outcome, "error")) {
      steps[[length(steps) + 1]] <- list(step = path, status = "failed", seconds = secs)
      log_event("error", "step_failed", step = path, seconds = secs,
                message = conditionMessage(outcome))
      err <- simpleError(paste0("Step failed: ", path, ": ", conditionMessage(outcome)))
      attr(err, "steps") <- steps
      stop(err)
    }
    steps[[length(steps) + 1]] <- list(step = path, status = "succeeded", seconds = secs)
    log_event("info", "step_completed", step = path, seconds = secs)
  }
  list(status = "succeeded", steps = steps)
}
