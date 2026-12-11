#!/usr/bin/env bash
# Container entrypoint: run the pipeline, collect outputs, optionally publish to Azure Blob.
#
# Required:  R_CONFIG_ACTIVE            config.yml profile (default|development|staging|production)
# Optional:  CFD_EXPECTED_ENVIRONMENT   defaults to the profile's environment (guards against
#                                       running the wrong profile)
#            CFD_OUTPUT_DIR             where outputs are collected (default /app/out)
#            CFD_STORAGE_CONTAINER_URL  https://<account>.blob.core.windows.net/<container>
#                                       when set, outputs are uploaded with managed identity
#            AZCOPY_MSI_RESOURCE_STRING resource ID of the user-assigned managed identity
#
# Outputs are published only after a fully successful run, so a failed or interrupted
# run can never overwrite the last good forecast.
set -euo pipefail

log() { printf '{"timestamp":"%s","level":"%s","event":"%s","run_id":"%s","environment":"%s"%s}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${CFD_RUN_ID:-}" "${R_CONFIG_ACTIVE:-}" "${3:-}" >&2; }

if [[ -z "${R_CONFIG_ACTIVE:-}" ]]; then
  echo "R_CONFIG_ACTIVE must be set explicitly (default|development|staging|production)" >&2
  exit 2
fi
if [[ -z "${CFD_EXPECTED_ENVIRONMENT:-}" ]]; then
  if [[ "$R_CONFIG_ACTIVE" == "default" ]]; then
    export CFD_EXPECTED_ENVIRONMENT=local
  else
    export CFD_EXPECTED_ENVIRONMENT="$R_CONFIG_ACTIVE"
  fi
fi
export CFD_RUN_ID="${CFD_RUN_ID:-${CONTAINER_APP_JOB_EXECUTION_NAME:-$(date -u +%Y%m%dT%H%M%SZ)-$$}}"
out_dir="${CFD_OUTPUT_DIR:-/app/out}"

# Graceful shutdown: forward SIGTERM/SIGINT to R and exit without publishing.
child=0
on_term() {
  log warn shutdown_requested
  if [[ $child -ne 0 ]]; then kill -TERM "$child" 2>/dev/null || true; wait "$child" || true; fi
  exit 143
}
trap on_term TERM INT

mkdir -p /app/data-private "$out_dir"
Rscript flow.R &
child=$!
set +e
wait "$child"
status=$?
set -e
child=0
if [[ $status -ne 0 ]]; then
  log error container_run_failed ",\"exit_code\":$status"
  exit "$status"
fi

# ---- collect outputs (self-contained HTML, forecast CSVs, run status) ----------
rm -rf "${out_dir:?}/reports" "${out_dir:?}/forecast"
mkdir -p "$out_dir/reports" "$out_dir/forecast"
cp analysis/eda-2/eda-2.html analysis/report-1/report-1.html "$out_dir/reports/"
cp data-private/derived/forecast/*.csv data-private/derived/forecast/*.yml "$out_dir/forecast/"
cp data-private/logs/run-status.json "$out_dir/"
log info outputs_collected ",\"output_dir\":\"$out_dir\""

# ---- publish (Azure only) ----------------------------------------------------
if [[ -n "${CFD_STORAGE_CONTAINER_URL:-}" ]]; then
  if [[ "$CFD_STORAGE_CONTAINER_URL" != https://* ]]; then
    echo "CFD_STORAGE_CONTAINER_URL must use https" >&2
    exit 2
  fi
  export AZCOPY_AUTO_LOGIN_TYPE=MSI
  export AZCOPY_LOG_LOCATION=/tmp/azcopy AZCOPY_JOB_PLAN_LOCATION=/tmp/azcopy
  # Immutable per-run copy first, then refresh "latest" (blob versioning keeps prior versions).
  azcopy copy "$out_dir/*" "$CFD_STORAGE_CONTAINER_URL/runs/$CFD_RUN_ID/" \
    --recursive --log-level=WARNING --output-level=essential \
    || { log error publish_failed ",\"target\":\"runs\""; exit 3; }
  azcopy copy "$out_dir/*" "$CFD_STORAGE_CONTAINER_URL/latest/" \
    --recursive --overwrite=true --log-level=WARNING --output-level=essential \
    || { log error publish_failed ",\"target\":\"latest\""; exit 3; }
  log info outputs_published ",\"destination\":\"runs/$CFD_RUN_ID\""
fi
