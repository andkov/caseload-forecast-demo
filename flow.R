# knitr::stitch_rmd(script="flow.R", output="stitched-output/flow.md")
rm(list = ls(all.names = TRUE)) # Clear the memory of variables from previous run. This is not called by knitr, because it's above the first chunk.

# bash: Rscript flow.R

# ---- environment-check ------------------------------------------------------
# Check if environment is properly set up before running the workflow
cat("🔍 Checking project setup...\n")

# Quick validation of critical requirements
setup_ok <- TRUE
setup_messages <- c()

# Check critical packages for analysis
required_packages <- c("dplyr", "tidyr", "magrittr", "ggplot2", "DBI", "RSQLite", "config")
for (pkg in required_packages) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    setup_ok <- FALSE
    setup_messages <- c(setup_messages, paste("❌ Missing package:", pkg))
  }
}

# Check data availability
if (!dir.exists("data-private")) {
  setup_ok <- FALSE
  setup_messages <- c(setup_messages, "❌ Missing: data-private directory")
}

# Report results
if (!setup_ok) {
  cat("\n🚨 SETUP ISSUES DETECTED:\n")
  for (msg in setup_messages) {
    cat("  ", msg, "\n")
  }
  cat("\n⚠️  Flow execution will continue, but may fail.\n")
  cat("=====================================\n\n")
} else {
  cat("✅ Environment check passed!\n")
  cat("=====================================\n\n")
}

# ---- introduction -----------------------------------------------------------
# This script orchestrates the execution of various data manipulation, analysis,
# and reporting tasks for the project. It defines a sequence of operations
# (referred to as `ds_rail`) that are executed in order, using helper functions
# such as `run_r`, `run_sql`, `run_rmd`, and `run_python`.
#
# Key Features:
# - Supports multiple file types and execution modalities (R scripts, SQL files,
#   R Markdown documents, Python scripts).
# - Logs execution details for traceability.
# - Ensures all required source files exist before execution.
#
# Usage:
# - Modify the `ds_rail` tibble to specify the tasks and their corresponding file paths.
# - Run the script to execute the defined workflow.
# - Check the log file for execution details and troubleshooting.
#
# Note:
# - This script is designed to be constant between projects, except for the `ds_rail`
#   section, which should be customized for each project.

# ---- load-sources ------------------------------------------------------------
base::source("./scripts/runtime-helpers.R")

# ---- load-packages -----------------------------------------------------------
library(magrittr)
if(requireNamespace("purrr", quietly = TRUE)) {
  requireNamespace("purrr")
} else {
  cat("Note: purrr package not available, using base R alternatives\n")
}
if(requireNamespace("rlang", quietly = TRUE)) {
  requireNamespace("rlang")  
} else {
  cat("Note: rlang package not available, using base R alternatives\n")
}
# Note: OuhscMunge and config packages are optional for basic functionality# ---- declare-globals ---------------------------------------------------------
# Allow multiple files below to have the same chunk name.
#    If the `root.dir` option is properly managed in the Rmd files, no files will be overwritten.
options(knitr.duplicate.label = "allow")

# Non-local runs (R_CONFIG_ACTIVE or CFD_EXPECTED_ENVIRONMENT set) must load a
# valid profile; only an unconfigured local workstation may use the fallback.
explicit_profile <- nzchar(Sys.getenv("R_CONFIG_ACTIVE")) || nzchar(Sys.getenv("CFD_EXPECTED_ENVIRONMENT"))
config_available <- file.exists("config.yml") && requireNamespace("config", quietly = TRUE)
if (explicit_profile || config_available) {
  config <- load_runtime_config()
  run_id <- init_runtime(config)
  strict_mode <- isTRUE(config$runtime$strict_mode)
  log_event("info", "flow_configured", strict_mode = strict_mode)
}
if(exists("config")) {
  # Ensure path_log_flow exists, provide fallback if not defined in config.yml
  if(is.null(config$path_log_flow)) {
    config$path_log_flow <- paste0("logs/flow-", Sys.Date(), ".log")
  }
  use_logging <- TRUE
} else {
  cat("Note: Using simplified configuration (config.yml or config package not available)\n")
  config <- list(path_log_flow = paste0("logs/flow-", Sys.Date(), ".log"))
  use_logging <- FALSE
  strict_mode <- FALSE
  init_runtime(list(runtime = list(environment = "local", log_format = "text")))
}
path_run_status <- config$runtime$path_run_status %||% "./data-private/logs/run-status.json"

# open log (structured JSON logs stay on stderr for the container log driver)
if( interactive() || identical(getOption("cfd.log_format"), "json") ) {
  sink_log <- FALSE
} else if(use_logging) {
  message("Creating flow log file at ", config$path_log_flow)

  if( !dir.exists(dirname(config$path_log_flow)) ) {
    # Create a month-specific directory, so they're easier to find & compress later.
    dir.create(dirname(config$path_log_flow), recursive=T)
  }

  file_log  <- file(
    description   = config$path_log_flow,
    open          = "wt"
  )
  sink(
    file    = file_log,
    type    = "message"
  )
  sink_log <- TRUE
} else {
  sink_log <- FALSE
}

# Typically, only `ds_rail` changes.  Everything else in this file is constant between projects.
ds_rail  <- tibble::tribble(
  ~fx         , ~path,

  # ===============================
  # PHASE 1: FERRY (Data Import)  
  # ===============================
  
  # Example: 
  # Main ETL (Extract-Transform-Load) from Google Sheets to local formats
  # "run_r"     , "manipulation/0-ellis.R",              # Core data import and prep - creates long and wide format datasets
  # "run_r"     , "manipulation/1-ellis-ua-admin.R",              # Enhance geography data with bookstore infrastructure - creates enhanced datasets
  # "run_r"     , "manipulation/2-ellis-extra.R",              # Adding extra custom data in future developments
  # "run_r"     , "manipulation/last-ellis.R",              
  
  # specific to the caseload-forecast-demo repository
   "run_r"     , "manipulation/1-ferry.R",              # Imports from sources and creates the initial staging db 

  # ===============================
  # PHASE 2: ELLIS (Data Transformation)
  # ===============================
  
   "run_r"     , "manipulation/2-ellis.R",              # Transforms raw data into 6 tidy analysis-ready tables

  # ===============================
  # PHASE 3: MINT (Model-Ready Preparation)
  # ===============================
  # Mint lanes consume Ellis output + EDA-confirmed decisions
  # to produce serialized ts/xreg objects for Train lanes.
  # EDA scripts (analysis/eda-*) are advisory and run outside the flow.
   "run_r"     , "manipulation/3-mint-IS.R",            # Prepare model-ready data slices for IS forecasting

  # ===============================
  # PHASE 4: TRAIN (Model Estimation)
  # ===============================
  # Train lanes consume Mint artifacts only (never Ellis output directly).
   "run_r"     , "manipulation/4-train-IS.R",           # Estimate model tiers (naive, ARIMA, ARIMA+xreg)

  # ===============================
  # PHASE 5: FORECAST (Prediction)
  # ===============================
   "run_r"     , "manipulation/5-forecast-IS.R",        # Generate 24-month horizon forecasts

  # ===============================
  # PHASE 6: REPORT (Deliverables)
  # ===============================

  # EDA-2: Exploratory analysis report (time series diagnostics, stationarity)
   "run_qmd"   , "analysis/eda-2/eda-2.qmd",             # Exploratory data analysis report

  # Lane 6 — Report: Forecast summary, model comparison, backtest evidence
   "run_qmd"   , "analysis/report-1/report-1.qmd",       # IS caseload forecast report (Lanes 3-5 → HTML)

  # Primary analysis reports (Quarto format) - WITH IMPROVED ERROR HANDLING
  # "run_qmd"   , "analysis/eda-1/eda-1.qmd",            # Main exploratory data analysis report
  #"run_qmd"   , "analysis/Data-visualization/Data-visual.qmd", # Data visualization report
  # "run_qmd"   , "analysis/report-example-2/eda-1.qmd", # Analysis report example
  
  # Documentation and template examples
  # "run_qmd"   , "analysis/analysis-templatization/README.qmd" # Analysis documentation template
  
  # ===============================
  # PHASE 4: ADVANCED REPORTS (OPTIONAL)
  # ===============================  
  # Commented out by default - uncomment as needed
  
  # "run_qmd"   , "analysis/report-example-3/eda-1.qmd",        # Additional EDA report
  # "run_qmd"   , "analysis/report-example/annotation-layer-quarto.qmd", # Annotation layer example
  # "run_qmd"   , "analysis/report-example/combined-in-quarto.qmd",      # Combined report example  
  # "run_qmd"   , "analysis/report-example/combined-in-quarto-alt.qmd"   # Alternative combined report

)

run_r <- function( minion ) {
  message("\nStarting `", basename(minion), "` at ", Sys.time(), ".")
  base::source(minion, local=new.env())
  message("Completed `", basename(minion), "`.")
  return( TRUE )
}
run_sql <- function( minion ) {
  message("\nStarting `", basename(minion), "` at ", Sys.time(), ".")
  if(requireNamespace("OuhscMunge", quietly = TRUE) && exists("config", envir = .GlobalEnv)) {
    config_obj <- get("config", envir = .GlobalEnv)
    if(!is.null(config_obj$dsn_staging)) {
      OuhscMunge::execute_sql_file(minion, config_obj$dsn_staging)
    } else {
      warning("No dsn_staging configuration found. Skipping: ", minion)
    }
  } else {
    warning("SQL execution requires OuhscMunge package and configuration. Skipping: ", minion)
  }
  message("Completed `", basename(minion), "`.")
  return( TRUE )
}
run_rmd <- function( minion ) {
  message("Pandoc available: ", rmarkdown::pandoc_available())
  message("Pandoc version: ", rmarkdown::pandoc_version())

  message("\nStarting `", basename(minion), "` at ", Sys.time(), ".")
  path_out <- rmarkdown::render(minion, envir=new.env())
  Sys.sleep(3) # Sleep for three secs, to let pandoc finish
  message(path_out)

  # Uncomment to save a dated version to a different location.
  #   Do this before the undated version, in case someone left it open (& locked it)
  # path_out_archive <- strftime(Sys.Date(), config$path_report_screen_archive)
  # if( !dir.exists(dirname(path_out_archive)) ) {
  #   # Create a month-specific directory, so they're easier to find & compress later.
  #   message("Creating subdirectory for archived eligibility reports: `", dirname(path_out_archive), "`.")
  #   dir.create(dirname(path_out_archive), recursive=T)
  # }
  # archive_successful <- file.copy(path_out, path_out_archive, overwrite=TRUE)
  # message("Archive success: ", archive_successful, " at `", path_out_archive, "`.")
  
  # Uncomment to copy the undated version to a different location.
  # If saving to a remote drive, this works better than trying to save directly from `rmarkdown::render()`.
  # To use this, you'll need a version of `run_rmd()` that's specialized for the specific rmd.
  # fs::file_copy(path_out, config$path_out_remote, overwrite = TRUE)

  return( TRUE )
}

run_qmd <- function( minion ) {
  # Outside strict mode (local default) render problems are reported but
  # tolerated, preserving the original workstation behavior.
  tryCatch({
    message("\nStarting `", basename(minion), "` at ", Sys.time(), ".")

    if (!requireNamespace("quarto", quietly = TRUE)) {
      if (strict_mode) stop("quarto R package not installed")
      message("quarto package not installed - skipping ", basename(minion))
      return( TRUE )
    }
    quarto_path <- quarto::quarto_path()
    if (is.null(quarto_path) || nchar(quarto_path) == 0) {
      if (strict_mode) stop("quarto CLI not found")
      message("quarto CLI not found - skipping ", basename(minion))
      return( TRUE )
    }

    # Use absolute path so quarto can find the file regardless of CWD
    minion_abs <- normalizePath(minion, mustWork = FALSE)
    quarto::quarto_render(minion_abs)  # quarto infers execute_dir from file location

    message("Completed `", basename(minion), "`.")
    return( TRUE )

  }, error = function(e) {
    if (strict_mode) stop(e)
    message("Error rendering ", basename(minion), ": ", conditionMessage(e))
    log_event("warn", "render_failed", step = minion, message = conditionMessage(e))
    return( TRUE )
  })
}
run_python <- function( minion ) {
  message("\nStarting `", basename(minion), "` at ", Sys.time(), ".")
  # reticulate::use_python(Sys.which("python3"))
  reticulate::source_python(minion)
  # reticulate::source_python(minion, envir = NULL)
  message("Completed `", basename(minion), "`.")
  return( TRUE )
}

# Check if all files exist before execution
file_found <- sapply(ds_rail$path, file.exists)
if( !all(file_found) ) {
  warning("--Missing files-- \n", paste0(ds_rail$path[!file_found], collapse="\n"))
  stop("All source files to be run should exist.")
}

# ---- load-data ---------------------------------------------------------------

# ---- tweak-data --------------------------------------------------------------

# ---- run ---------------------------------------------------------------------
message("Starting flow of `", basename(base::getwd()), "` at ", Sys.time(), ".")

warn_level_initial <- as.integer(options("warn"))
# options(warn=0)  # warnings are stored until the top–level function returns
# options(warn=2)  # treat warnings as errors

flow_started_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
log_event("info", "run_started", steps = nrow(ds_rail))
write_run_status(path_run_status, "running", started_at = flow_started_at)

runners <- list(run_r = run_r, run_sql = run_sql, run_rmd = run_rmd,
                run_qmd = run_qmd, run_python = run_python)
flow_result <- NULL
elapsed_duration <- system.time({
  flow_result <- tryCatch(
    run_rail(ds_rail, runners),
    error = function(e) {
      list(status = "failed", steps = attr(e, "steps") %||% list(),
           error = conditionMessage(e))
    }
  )
})
write_run_status(path_run_status, flow_result$status, steps = flow_result$steps,
                 error = flow_result$error, started_at = flow_started_at)
log_event(if (flow_result$status == "succeeded") "info" else "error",
          paste0("run_", flow_result$status),
          seconds = round(elapsed_duration[["elapsed"]], 1))

message("Completed flow of `", basename(base::getwd()), "` at ", Sys.time(), "")
elapsed_duration
options(warn=warn_level_initial)  # Restore the whatever warning level you started with.

# ---- close-log ---------------------------------------------------------------
# close(file_log)
if( sink_log ) {
  sink(file = NULL, type = "message") # ends the last diversion (of the specified type).
  if(exists("config") && !is.null(config$path_log_flow)) {
    message("Closing flow log file at ", gsub("/", "\\\\", config$path_log_flow))
  } else {
    message("Closing flow log file")
  }
}

if (!identical(flow_result$status, "succeeded")) {
  if (interactive()) {
    stop("Flow failed: ", flow_result$error)
  } else {
    quit(save = "no", status = 1)
  }
}

# bash: Rscript flow.R
# radian: source("flow.R")

# ---- introduction -----------------------------------------------------------
# This script orchestrates the execution of various data manipulation, analysis,
# and reporting tasks for the project. It defines a sequence of operations
# (referred to as `ds_rail`) that are executed in order, using helper functions
# such as `run_r`, `run_sql`, `run_rmd`, and `run_python`.
#
# Key Features:
# - Supports multiple file types and execution modalities (R scripts, SQL files,
#   R Markdown documents, Python scripts).
# - Logs execution details for traceability.
# - Ensures all required source files exist before execution.
#
# Usage:
# - Modify the `ds_rail` tibble to specify the tasks and their corresponding file paths.
# - Run the script to execute the defined workflow.
# - Check the log file for execution details and troubleshooting.
#
# Note:
# - This script is designed to be constant between projects, except for the `ds_rail`
#   section, which should be customized for each project.

# Load the copilot context automation
if (file.exists("scripts/update-copilot-context.R")) {
  source("scripts/update-copilot-context.R")
  message("✓ Copilot context automation loaded. Use: add_to_instructions('mission', 'glossary', ...)")
}
