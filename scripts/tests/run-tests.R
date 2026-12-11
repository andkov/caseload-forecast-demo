# Run the testthat suite. Usage (from project root): Rscript scripts/tests/run-tests.R
# Exits non-zero on any failure so CI can gate on it.

project_root <- normalizePath(".")
if (!file.exists(file.path(project_root, "config.yml"))) {
  stop("Run from the project root (config.yml not found in ", project_root, ")")
}
results <- testthat::test_dir(
  file.path(project_root, "scripts", "tests", "testthat"),
  env      = list2env(list(project_root = project_root), parent = globalenv()),
  reporter = "summary",
  stop_on_failure = TRUE
)
