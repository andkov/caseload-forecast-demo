# Azure Deployment and Operations Guide

This guide covers running the caseload forecast pipeline locally in Docker and on Azure. The pipeline is a **monthly batch job** (`flow.R`: Ferry → Ellis → Mint → Train → Forecast → Report) that produces static, self-contained HTML reports and forecast CSVs. It has no web server, user accounts, or database of its own.

> **Status:** The infrastructure and workflows in this folder compile and lint, but they **have not been deployed**. Nothing here is evidence of production readiness or compliance until it has been deployed to a non-production subscription and exercised end to end. Items that still need verification are listed under [Known Gaps and Risks](#known-gaps-and-risks).

## Architecture

The simplest design that fits a monthly batch job with authenticated report viewing:

| Component | Azure service | Why |
|-----------|---------------|-----|
| Pipeline run | Container Apps **scheduled job** (Consumption) | Runs to completion on a monthly schedule and bills only while running. No always-on compute [1]. |
| Image | Azure Container Registry (Basic, admin user disabled) | Pulled by the job's managed identity [2]. |
| Run outputs | Storage account, private container `pipeline-output` | `runs/<run_id>/` is immutable history and `latest/` is the current run. Versioning and soft delete are on, and shared keys are disabled. |
| Report viewing | Static Web Apps **Standard** with custom Microsoft Entra ID provider | Sign-in is restricted to your tenant. The preconfigured provider admits any Microsoft account [3], [4]. |
| Logs and alerts | Log Analytics + scheduled query alerts + action group | The pipeline's structured JSON logs are queryable. Failed runs, and scheduled runs that never succeed, raise alerts. |
| CI/CD | GitHub Actions with OIDC federation | No long-lived Azure credentials in GitHub [5]. |

Alternatives that were deliberately not chosen:

- **Azure ML pipelines:** too heavy for one `Rscript` call.
- **App Service:** always-on compute for a monthly job.
- **AKS:** operational overhead with no benefit at this scale.

```text
GitHub Actions --(OIDC)--> ARM deploy / az acr build
                                   |
   cron --> Container Apps Job --(MI: AcrPull)--> ACR image
                   |  flow.R + entrypoint.sh
                   +--(MI: Blob Data Contributor, container scope)--> Storage: runs/<id>/, latest/
                   +--> stdout JSON logs --> Log Analytics --> alert --> action group
publish-reports workflow (approval) --> latest/reports/*.html --> Static Web App (Entra sign-in)
```

## Application Code vs Infrastructure and Operations

| Area | Application code (this repo, done) | Infrastructure / operations (owner action) |
|------|------------------------------------|--------------------------------------------|
| Configuration | `config.yml` profiles `default`/`development`/`staging`/`production`, selected by `R_CONFIG_ACTIVE`. The source URL and timeouts are in config. | Choose region, schedule, and alert recipients in `main.<env>.bicepparam`. |
| Secrets | None needed. Ferry reads a public URL, and publishing uses managed identity. | Keep shared-key access disabled. Never add storage keys or SAS tokens. |
| Safety guards | The entrypoint refuses to start without `R_CONFIG_ACTIVE`. `CFD_EXPECTED_ENVIRONMENT` must match the profile. Strict mode fails the run on any step error. | Required reviewers on the `staging` and `production` GitHub environments. |
| Reliability | HTTP timeout plus bounded retry with backoff on transient errors (`fetch_with_retry`). Non-zero exit on failure. `run-status.json`. Outputs are published only after a fully successful run. SIGTERM is forwarded. | Job `replicaTimeout` and `replicaRetryLimit`, blob versioning, soft delete. |
| Observability | One JSON log line per event with `run_id`, `environment`, `event`, and `level`. URLs are redacted of query strings. | Log retention, alert routing, and who responds. |
| Access | Not applicable: the pipeline has no users. | Entra app registration, federated credential, and optional group restriction (see [Decisions Requiring an Owner](#decisions-requiring-an-owner)). |

## Environment Profiles

| Setting | `default` (local) | `development` | `staging` | `production` |
|---------|-------------------|---------------|-----------|--------------|
| `strict_mode` (stop on first failed step) | false | true | true | true |
| `log_format` | text | json | json | json |
| `ferry.snapshot_check` | fail | warn | warn | warn |
| `debug` | false | false (inherited) | false (inherited) | false (explicit) |
| Expected `CFD_EXPECTED_ENVIRONMENT` | `local` | `development` | `staging` | `production` |

There are no development credentials to fall back to, because no profile contains secrets. Production cannot run under the `default` profile: the environment guard exits non-zero.

### Environment Variables

| Variable | Where | Purpose |
|----------|-------|---------|
| `R_CONFIG_ACTIVE` | required | Selects the `config.yml` profile |
| `CFD_EXPECTED_ENVIRONMENT` | optional | Guard. The run fails if the profile's environment differs. |
| `CFD_RUN_ID` | optional | Correlation ID. Defaults to the Container Apps execution name or a timestamp. |
| `R_CONFIG_FILE` | optional | Alternate config file (used for offline testing) |
| `CFD_OUTPUT_DIR` | container | Where outputs are collected (default `/app/out`) |
| `CFD_STORAGE_CONTAINER_URL` | Azure | `https://` Blob container URL. Publishing happens only when this is set. |
| `AZCOPY_MSI_RESOURCE_STRING` | Azure | Resource ID of the job's user-assigned identity [6] |

## Run Locally

### Native R

```powershell
$env:R_CONFIG_ACTIVE = "development"   # or omit for the original default behaviour
Rscript flow.R
Rscript scripts/tests/run-tests.R      # unit tests for runtime helpers
```

> **Note:** If Quarto renders fail with locale errors on Windows, clear a stray `LC_CTYPE=C.UTF-8` user variable first (`$env:LC_CTYPE = $null`).

### Docker

```powershell
Copy-Item .env.example .env                       # no secrets; edit the profile if needed
docker compose --profile batch run --rm pipeline  # runs flow.R, writes ./out
docker compose up -d reports                      # http://127.0.0.1:8080 (localhost only)
docker compose down
```

- The pipeline service runs as non-root uid 10001 with all capabilities dropped. On Linux hosts, make `./out` writable by that uid (`sudo chown 10001 out`).
- The report viewer is a read-only, unprivileged nginx bound to `127.0.0.1`. It is for local viewing only and is not deployed to Azure.
- Pipeline intermediates persist in the `pipeline-data` named volume. Remove it with `docker compose down -v`.

## Deploy to Azure

All steps below create **billable** resources. Run them only with an owner's approval.

### One-Time Setup

1. Create a resource group per environment, for example `rg-cfd-production` in `canadacentral`.
2. Create an Entra app registration (or user-assigned identity) for GitHub. Add a **federated credential** for `repo:<org>/<repo>:environment:<env>` [5].
3. Grant that identity, at **resource-group scope only**:
   - **Contributor** for resources.
   - **Role Based Access Control Administrator**, constrained to assigning AcrPull and Storage Blob Data Contributor.
   - **Storage Blob Data Reader**, for `publish-reports`.
4. In each GitHub environment (`development`, `staging`, `production`), set these **variables** (identifiers, not secrets):
   - `AZURE_CLIENT_ID`
   - `AZURE_TENANT_ID`
   - `AZURE_SUBSCRIPTION_ID`
   - `AZURE_RESOURCE_GROUP`
   - `STORAGE_ACCOUNT`
   - `STATIC_WEB_APP_NAME`

   Add required reviewers on `staging` and `production`.
5. For report sign-in, create a second Entra app registration with redirect URI `https://<swa-host>/.auth/login/aad/callback`. Put its client ID in `entraClientId`. After the first deployment, add a federated credential that trusts the SWA's dedicated identity (`swaIdentityPrincipalId` output). This replaces a client secret [4].

### Deploy

1. Run the **deploy-infra** workflow with `apply=false` and review the what-if output.
2. Re-run it with `apply=true` and `build_image=true`. This:
   - deploys the base resources;
   - builds the image in ACR, tagged with the commit SHA;
   - redeploys with the job pointing at that immutable tag.
3. Trigger one run manually (`az containerapp job start -n <job> -g <rg>`). Confirm the `outputs_published` event in Log Analytics and the blobs under `runs/<run_id>/`.
4. Run **publish-reports** to promote `latest/` to the Static Web App.

## Monitoring and Alerts

Find a run's events:

```text
ContainerAppConsoleLogs_CL
| where Log_s has "\"run_id\":\"<run_id>\""
| project TimeGenerated, Log_s
```

- **Run failed:** fires on `step_failed`, `container_run_failed`, or `publish_failed` (severity 1 in production). Query: `alerts/run-failed.kql`.
- **Run missed:** fires when no `outputs_published` event has been logged since the scheduled start by the deadline. The deadline is `(replicaRetryLimit + 1) × replicaTimeoutSeconds + missedRunGraceMinutes` after the start, which is 3 hours with the defaults. Query: `alerts/run-missed.kql`. This covers failure modes that log no failure event:
  - the schedule never triggers;
  - the image pull fails or the container never starts;
  - `replicaTimeout` kills the replica;
  - every retry fails.

  How it works within Azure Monitor limits:
  - Log search alerts can look back at most two days and run at most once a day [7], so "no success in 35 days" cannot be expressed directly.
  - Instead, the query computes the expected start from the schedule parameters and is checked every 6 hours. It returns a row only during a 9-hour window after the deadline.
  - With the parameter caps (timeout ≤ 6 h, retries ≤ 3, grace ≤ 6 h), the whole check fits inside the two-day lookback.
  - A 12-hour mute stops the possible second evaluation from re-notifying [7].
  - The schedule is set by `scheduleDayOfMonth` (1–28), `scheduleHourUtc` and `scheduleMinuteUtc`, rather than a free-form cron expression, so the alert always knows when a run is due.
- Both queries union with an empty table, so they stay valid before the first run creates `ContainerAppConsoleLogs_CL`. This also lets the missed-run alert fire if the job has never run.
- `deploy/azure/alerts/tests` (run in CI) parses and binds both queries with Microsoft's `Kusto.Language`, with and without the table. It then runs scenarios with KustoLoco, a third-party in-process KQL engine. It covers deadline, window, month-boundary and evaluation-phase cases. KustoLoco cannot execute a fuzzy union over a missing table, so that case relies on the binder check and on documented `isfuzzy` semantics [11]. It is not Azure Monitor, so confirm the first real alert after deploying, for example by pausing the schedule in a development environment.

Logs never include tokens, credentials, or query strings. `redact()` strips URL query strings, and no profile contains secrets. The data itself is public, aggregated, and contains no personal information.

## Rollback

| What | How |
|------|-----|
| Pipeline code or image | Re-run **deploy-infra** with `image=<acr>/caseload-forecast:<previous-sha>`. Tags are immutable commit SHAs. |
| Published reports | Re-run **publish-reports** with `run_id=<previous run>`. Every successful run is kept under `runs/<run_id>/`. |
| Overwritten or deleted blobs | Restore a prior blob version or undelete within the soft-delete window (`softDeleteRetentionDays`). |
| Infrastructure | Redeploy the template from a previous commit. Deployments are incremental and do not delete resources. |

## Backup and Recovery

- **Source of truth:** the public Open Alberta CSV plus the committed snapshots in `data-public/raw/`. All derived data can be regenerated by re-running the job, which takes about 7 minutes locally (training dominates). The recovery point is effectively the last commit, and recovery time is one job run plus one publish.
- **Storage:** versioning, blob and container soft delete, and a lifecycle rule that expires old `latest/` versions. Production uses ZRS. GRS is available if regional recovery is required.
- **Not backed up:** Log Analytics beyond its retention, and ACR images. Images can be rebuilt from git, but reproducibility depends on the dated CRAN snapshot in the `Dockerfile`.

## Cost and Reliability Tradeoffs

| Choice | Cost impact | Reliability impact |
|--------|-------------|--------------------|
| Consumption jobs, about 1 run per month | Minimal compute charge; may fall within the free grant | No SLA difference for batch; retries are bounded |
| ACR Basic | Lowest tier | No geo-replication or private link |
| Storage LRS (dev/staging), ZRS (prod) | ZRS costs slightly more | Survives a zone outage |
| SWA Standard | Fixed monthly fee per app | Required for custom Entra auth and has an SLA [8] |
| Log Analytics 30–90 days | Pay per GB ingested; volume is tiny | Longer retention helps audit |
| No VNet or private endpoints | Avoids extra cost | Storage is still reachable publicly over Entra-authenticated HTTPS. Add private networking if policy requires it (needs a workload-profiles VNet environment). |

## Web Application Firewall Assessment

A **Web Application Firewall** (a network control) is different from the **Azure Well-Architected Framework** (a design guide). A WAF is **not recommended initially**, for three reasons:

- The site serves static files only, with no forms, APIs, or server-side code to inject into.
- Every route requires tenant sign-in.
- The data is already public.

If the reports become anonymous or public-facing, put the Static Web App behind **Azure Front Door Premium with WAF**. This adds cost, and the SWA must then accept traffic only from Front Door [9].

## Well-Architected Mapping

| Pillar | What this repo now does | What remains |
|--------|-------------------------|--------------|
| Reliability | Timeouts, bounded retries, strict failure exit codes, publish-after-success, blob versioning and soft delete, immutable image tags, failed-run and missed-run alerts | Verify alerts fire in Azure, restore drill |
| Security | Managed identities, no secrets, shared keys disabled, TLS 1.2, private container, tenant-restricted SWA, OIDC CI, SHA-pinned actions, non-root container, image scan | Group-based access, Defender for Cloud plans, private networking if mandated |
| Cost Optimization | Scale-to-zero jobs, Basic ACR, lifecycle expiry, short log retention outside prod | Budget alert (owner sets the amount) |
| Operational Excellence | IaC with per-environment parameters, what-if before apply, CI checks, structured logs with run ID, documented rollback | `renv.lock` for package-level reproducibility |
| Performance Efficiency | Right-sized 1 vCPU / 2 GiB, binary CRAN packages | Measure a real run and adjust CPU and memory |

## User Profiles, Sessions, CORS, and CSRF

The application has no users, profiles, sessions, forms, or APIs. Its only "users" are report readers, and identity is handled entirely by Static Web Apps and Entra ID. No profile data is stored, and the static reports display no identity information. As a result:

- Server-side profile ownership, editable fields, CSRF tokens, and CORS policy are **not applicable**.
- Adding them would invent requirements.

If an interactive app is added later, revisit this section.

## Known Gaps and Risks

- Docker image, Bicep, and workflows were validated statically (build, lint, actionlint) but **not executed in Azure**. The Docker image has not been built locally.
- The alert queries are checked by Microsoft's KQL parser and simulated with KustoLoco, a third-party engine. No alert has been fired or notified in Azure.
- The Quarto version in the image (1.11.9) is newer than the version used to develop the reports (1.3). Confirm the rendered HTML matches.
- Two Container Apps behaviours are assumed, not verified:
  - AzCopy's `AZCOPY_AUTO_LOGIN_TYPE=MSI` on the Container Apps identity endpoint (documented for VMs [6]).
  - The `CONTAINER_APP_JOB_EXECUTION_NAME` variable used for the run ID.
- The SWA Content-Security-Policy allows `'unsafe-inline'` and `'unsafe-eval'` because self-contained Quarto HTML embeds scripts. It has not been tested against the rendered reports.
- `focal_date` is fixed in `config.yml`. Scheduled runs re-forecast from the same date until someone updates it, and committed snapshots drift from upstream (logged as `ferry_snapshot_drift`).
- No `renv.lock`, so package versions are pinned only by the dated CRAN snapshot.
- `scripts/sql/` and some helper scripts reference person-level identifiers (for example SIN) from earlier templates. They are not used by this pipeline, but they need a privacy review before any real data is regrafted.

## Decisions Requiring an Owner

1. **Access scope:** whole tenant versus a security group. Group restriction needs role assignment via invitations or a roles function. This repo does not invent roles.
2. **Region and data residency:** Static Web Apps is not offered in Canadian regions.
3. **Schedule and `focal_date` process:** who advances the date, and when.
4. **Alert recipients** and on-call expectations.
5. **Publishing approver** for the `production` environment.
6. **Budget and cost ceiling:** SWA Standard, optional Front Door.
7. **Snapshot refresh policy** for `data-public/raw/`.
8. **Mission change:** this repo now hosts Azure-specific assets, which departs from its cloud-agnostic positioning.

## References

1. Jobs in Azure Container Apps — <https://learn.microsoft.com/azure/container-apps/jobs>
2. Managed identities in Azure Container Apps — <https://learn.microsoft.com/azure/container-apps/managed-identity>
3. Authentication and authorization for Azure Static Web Apps — <https://learn.microsoft.com/azure/static-web-apps/authentication-authorization>
4. Custom authentication in Azure Static Web Apps — <https://learn.microsoft.com/azure/static-web-apps/authentication-custom>
5. Use GitHub Actions to connect to Azure (OpenID Connect) — <https://learn.microsoft.com/azure/developer/github/connect-from-azure-openid-connect>
6. Authorize access to blobs with AzCopy and a managed identity — <https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-authorize-managed-identity>
7. Create or edit a log search alert rule — <https://learn.microsoft.com/azure/azure-monitor/alerts/alerts-create-log-alert-rule>
8. Azure Static Web Apps hosting plans — <https://learn.microsoft.com/azure/static-web-apps/plans>
9. Configure Azure Front Door for Static Web Apps — <https://learn.microsoft.com/azure/static-web-apps/front-door-manual>
10. Azure Well-Architected Framework — <https://learn.microsoft.com/azure/well-architected/>
11. union operator (`isfuzzy`) — <https://learn.microsoft.com/kusto/query/union-operator>
