# MonitorIt: Production Monitoring for an Azure Web App

**Author:** Rahimah Sulayman · [GitHub](https://github.com/rahimahisah17) · [dev.to](https://dev.to/rahimah_dev/monitoring-an-azure-web-app-end-to-end-log-analytics-kql-golden-signal-dashboards-and-a-startup-5hii)

A live Node.js web app on Azure App Service, instrumented end to end with **Azure Monitor** and **Log Analytics**: platform logs and metrics are collected into a workspace, analysed with **KQL**, visualised on a shared **Azure dashboard** built around the four golden signals, and guarded by a **metric alert** on server errors. The monitoring layer is fully scripted, so anyone can rebuild it with a single command.

> The full walkthrough, with every portal screenshot and the step-by-step troubleshooting, is on dev.to: **[MonitorIt on dev.to](https://dev.to/rahimah_dev)**

---

## Dashboard

![App health dashboard](docs/dashboard.png)

| Row | Tiles | Golden signal |
|-----|-------|---------------|
| 1 | Requests & errors over time (KQL), Requests (metric) | Traffic, Errors |
| 2 | Slowest pages by p95 (KQL), Response Time (metric) | Latency |
| 3 | Http Server Errors (metric), CPU Percentage (plan metric) | Errors, Saturation |

The dashboard definition is exported to [`dashboards/app-health.json`](dashboards/app-health.json) and can be imported into any subscription via **Dashboard → Upload**.

---

## Architecture

```mermaid
flowchart LR
    U[Users / curl traffic] --> W[Web App<br/>monitorit-rahimah<br/>Node 22 LTS]
    P[App Service Plan<br/>plan-monitorit · Linux B1] --- W
    W -- Diagnostic setting 'to-law'<br/>HTTP logs, console logs, AllMetrics --> L[(Log Analytics<br/>law-monitorit)]
    L -- KQL --> D[Azure Dashboard<br/>app-health]
    W -- Platform metrics --> D
    P -- CPU Percentage --> D
    W -- Http5xx metric --> A[Metric Alert<br/>http-5xx]
```

### Resources

| Resource | Name | Purpose |
|----------|------|---------|
| Resource group | `rg-monitorit` (West Europe) | Single lifecycle boundary for everything below |
| App Service plan | `plan-monitorit` (Linux, B1) | Compute the app runs on; source of CPU saturation metrics |
| Web App | `monitorit-rahimah` (Node 22 LTS) | The monitored workload (Express sample app) |
| Log Analytics workspace | `law-monitorit` | Central store for logs and metrics, queried with KQL |
| Diagnostic setting | `to-law` | Routes the app's logs and metrics into the workspace |
| Metric alert | `http-5xx` | Fires on more than 5 server errors in 5 minutes |
| Shared dashboard | `app-health` | Single view of the four golden signals |

---

## Repository structure

```
monitorit/
├── app/                      # Web app source (index.js, package.json)
├── infra/
│   └── setup.sh              # Idempotent script: workspace, diagnostic settings, alert
├── queries/
│   ├── requests-errors.kql   # Traffic and errors over time
│   └── slowest-pages.kql     # p95 latency per path
├── dashboards/
│   └── app-health.json       # Exported Azure dashboard definition
├── docs/                     # Dashboard screenshots
└── README.md
```

---

## What is collected

The diagnostic setting `to-law` sends three data streams from the web app to the workspace:

| Stream | Table / source | What it gives you |
|--------|----------------|-------------------|
| `AppServiceHTTPLogs` | Log category | One row per HTTP request: path, status code, time taken, client IP |
| `AppServiceConsoleLogs` | Log category | Everything the app writes to stdout/stderr, which is essential for startup crashes |
| `AllMetrics` | Platform metrics | Requests, response time, Http5xx, CPU time and more, at one-minute granularity |

Without a diagnostic setting, App Service logs never reach Log Analytics, and the workspace stays empty no matter how much traffic the app receives.

---

## The four golden signals

| Signal | How it is measured | Source |
|--------|--------------------|--------|
| **Latency** | p95 of `TimeTaken` per path; average Response Time | KQL + platform metric |
| **Traffic** | Request count per 15-minute bucket; Requests (Sum) | KQL + platform metric |
| **Errors** | Responses with status ≥ 400 (KQL); Http Server Errors / 5xx (metric) | KQL + platform metric |
| **Saturation** | CPU Percentage (Avg) of the App Service plan | Plan metric |

Two aggregation rules apply throughout: **Sum** for counts (requests, errors) and **Avg** for rates and percentages (response time, CPU). Summing a percentage produces a meaningless number.

---

## Queries

### 1. Requests and errors over time: [`queries/requests-errors.kql`](queries/requests-errors.kql)

```kql
AppServiceHTTPLogs
| where TimeGenerated > ago(24h)
| summarize requests = count(), errors = countif(ScStatus >= 400) by bin(TimeGenerated, 15m)
| render timechart
```

Counts all requests and all 4xx/5xx responses in 15-minute buckets and plots them together, so a rise in errors can be read against the traffic that caused it.

### 2. Slowest pages: [`queries/slowest-pages.kql`](queries/slowest-pages.kql)

```kql
AppServiceHTTPLogs
| where TimeGenerated > ago(24h)
| summarize p95_ms = percentile(TimeTaken, 95), hits = count() by CsUriStem
| top 10 by p95_ms desc
```

Uses the **95th percentile** rather than the average: 95% of requests were faster than this value, so it exposes the slow tail that an average hides.

### Results from the test run

Traffic was generated with 30 iterations of a healthy request (`/`) and a request to a missing page (`/does-not-exist`):

```bash
for i in $(seq 1 30); do
  curl -s -o /dev/null https://monitorit-rahimah.azurewebsites.net
  curl -s -o /dev/null https://monitorit-rahimah.azurewebsites.net/does-not-exist
done
```

| Path | p95 (ms) | Hits | Note |
|------|---------:|-----:|------|
| `/api/deployments/` | 4,647 | 1 | Deployment API call, not user traffic |
| `/does-not-exist` | 295 | 28 | 404 responses |
| `/` | 219 | 25 | 200 responses |

**Observations**

- **404s are slower than successful requests.** Express walks its full routing chain before falling back to "not found", so missing pages cost more than real ones. A flood of bad URLs (scanners, broken links) adds measurable load.
- **Platform operations appear in HTTP logs.** The deployment call shows up as the "slowest page" at 4.6 s. In a production query, filter out `/api/*` platform paths, or the top of the list will be dominated by deployments rather than user-facing latency.
- **Ingestion is not instant.** 53 of the 60 requests appeared in the first query; the rest arrived minutes later. Dashboards and log alerts always lag reality by a few minutes.

---

## Alerting

```bash
az monitor metrics alert create -g $RG -n http-5xx --scopes $APP_ID \
  --condition "total Http5xx > 5" --window-size 5m --evaluation-frequency 1m \
  --description "More than 5 server errors in 5 minutes"
```

| Setting | Value | Why |
|---------|-------|-----|
| Signal | `Http5xx` (total) | Server-side failures are the ones the team owns |
| Threshold | > 5 | Tolerates an isolated error without paging anyone |
| Window | 5 minutes | Long enough to smooth noise, short enough to catch an outage |
| Frequency | Every 1 minute | Detection within roughly a minute of the threshold being crossed |

**Scope of this alert:** the test traffic produced **4xx** responses (404s), which are client errors and correctly do **not** trigger a 5xx alert. The sample app has no route that returns a 500, so the rule is active and evaluating but did not fire during this run. Validating it end to end requires an endpoint that deliberately returns 5xx (for example, an `/error` route).

---

## Incident: resolving a deployment that would not start

Getting the workload running surfaced a chain of three distinct failures. Each one is a common trap on App Service.

### 1. `Error 403 - This web app is stopped`

The app was first deployed on the **F1 (Free)** tier. The deployment hung on *"Starting the site..."*, and the site then returned 403.

```bash
az webapp show -g rg-monitorit -n monitorit-rahimah --query state -o tsv
# QuotaExceeded
```

F1 has a daily CPU quota. Once it is exhausted, Azure stops the app until the quota resets. Moving region would not have helped, because the limit belongs to the tier, not the location.

**Fix:** scale the plan to B1, then start the app.

```bash
az appservice plan update -g rg-monitorit -n plan-monitorit --sku B1
az webapp start -g rg-monitorit -n monitorit-rahimah
```

### 2. `503 Service Unavailable` and `ContainerStartupFailure`

On B1 the site still returned 503. The runtime status showed the real cause:

```bash
az webapp troubleshoot status --name monitorit-rahimah --resource-group rg-monitorit
```

```
"lastError": "ContainerStartupFailure",
"lastErrorDetails": "Container exited with exit code 1 during startup after 48.2s.",
"details": "Site is blocked due to multiple, consecutive cold start failures."
```

The sample's `package.json` declares runtime dependencies (`express`, `body-parser`, `cors`), but the zip contained only `index.js` and `package.json`. `az webapp deploy` **does not run a build by default** on Linux, so `npm install` never ran, `require('express')` failed, and Node exited with code 1. After five failed cold starts, App Service temporarily blocked the site.

### 3. Build automation setting ignored

Setting `SCM_DO_BUILD_DURING_DEPLOYMENT=true` and redeploying changed nothing: the log still showed `Build successful. Time: 2(s)`, far too fast for a real `npm install`. `az webapp deploy` uses the OneDeploy path, which did not apply the setting here. The older `az webapp deployment source config-zip` is deprecated and failed with an internal CLI error.

**Fix:** vendor the dependencies into the deployment package, so the app no longer depends on a remote build.

```bash
npm install --omit=dev --prefix /tmp/hello
(cd /tmp/hello && zip -qr ~/app.zip index.js package.json node_modules)
az webapp deploy -g rg-monitorit -n monitorit-rahimah --src-path ~/app.zip --type zip
```

Dependencies were installed outside the repository, so `node_modules` never enters version control. The deployment succeeded and the app served traffic immediately.

---

## How to reproduce

**Prerequisites:** Azure CLI (logged in), Node.js/npm, `zip`, `git`.

```bash
# 1. Infrastructure for the app
az group create -n rg-monitorit -l westeurope
az appservice plan create -n plan-monitorit -g rg-monitorit -l westeurope --is-linux --sku B1
az webapp create -n monitorit-<unique> -g rg-monitorit -p plan-monitorit --runtime NODE:22-lts

# 2. Package the app with its dependencies and deploy
git clone --depth 1 https://github.com/Azure-Samples/nodejs-docs-hello-world.git /tmp/hello
npm install --omit=dev --prefix /tmp/hello
(cd /tmp/hello && zip -qr ~/app.zip index.js package.json node_modules)
az webapp deploy -g rg-monitorit -n monitorit-<unique> --src-path ~/app.zip --type zip

# 3. Monitoring: workspace, diagnostic settings, alert (set APP in the script first)
bash infra/setup.sh
```

Then generate traffic, wait 5–10 minutes for ingestion, run the queries in `queries/`, and import `dashboards/app-health.json`.

`infra/setup.sh` is **idempotent**: re-running it confirms existing resources and only creates what is missing.

---

## Lessons for anyone building this

1. **Diagnostic settings are the foundation.** A workspace receives nothing until a diagnostic setting routes data into it. Check this first whenever a workspace looks empty.
2. **Read the runtime status before changing infrastructure.** `QuotaExceeded` and `ContainerStartupFailure` look the same from the outside (the site is down), but they need completely different fixes. One status command saves recreating resources in another region.
3. **Treat build output as a signal.** A 2-second "build" for a Node app with dependencies means no build happened. Packaging dependencies with the artifact makes deployments deterministic and independent of remote build behaviour.
4. **Use percentiles for latency.** Averages hide the slow tail that users actually feel. p95 surfaces it.
5. **Separate client errors from server errors.** Alerting on all 4xx would page on every broken link and bot scan. Alert on 5xx; track 4xx as a trend.
6. **Filter platform noise from user metrics.** Deployment and management calls appear in HTTP logs and can distort "slowest page" results.
7. **Match the aggregation to the metric.** Use Sum for counts and Avg for rates and percentages.
8. **Choose tiers deliberately.** F1 is fine for a static demo, but its CPU quota makes it unreliable for anything that must stay up while being observed.

---

## Next steps

- **Action group:** attach email/SMS/webhook notifications to `http-5xx`. The rule currently evaluates but notifies no one.
- **Availability test:** an Application Insights standard test hitting the app from multiple regions, to catch outages even when there is no traffic.
- **4xx rate log alert:** a KQL-based alert on the *ratio* of 4xx to total requests, to detect broken releases or scanning activity.
- **Application Insights instrumentation:** request tracing and dependency tracking from inside the app.
- **Dashboard as code:** deploy `app-health.json` from `setup.sh` so the full monitoring stack is reproducible from one command.

---

## Cleanup

```bash
az group delete -n rg-monitorit --yes --no-wait
```

The shared dashboard was saved to the portal's default dashboards resource group, not `rg-monitorit`, so delete it separately: **Dashboard → app-health → Delete**.
