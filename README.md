# Gemini Enterprise Analytics for Business Value

A privacy-preserving data pipeline and conversational analytics solution delivering executive visibility, adoption tracking, cross-feature synergies, model usage, and creator governance for **Google Gemini Enterprise** and **Gemini Notebook for business** (formerly NotebookLM Enterprise).

> **Native Analytics Alternative:** Before deploying custom pipelines, check the built-in **Gemini Enterprise → Analytics** console, which now includes an **Agent** tab (with Agent Name and Gemini Notebook for business metrics), a **Value** tab, **Latency / Error rate** views, a **Developer tools metrics** dashboard, and an allowlist-gated **User Level** tab (per-user message counts without exposing prompts).

---

## Key Business Value

| Focus Area | What You Get |
| :--- | :--- |
| **Daily Active Users & Growth** | Track project-wide DAU, active users per engine (`UNNEST(engine_ids_used)`), and adoption trends. |
| **Cross-Product Feature Adoption** | Quantify adoption and overlaps across **Core Chat**, **Gemini Notebook for business**, and **Custom Agents** (`all_three_pct`, etc.). |
| **Model Adoption** | Track which assistant models users run via `StreamAssist` `model_info.model` (`models_used`). |
| **Agent Leaderboards & Daily Trends** | Rank agents by `total_sessions` and `monthly_users`, plus daily time series via `vw_agent_daily_metrics` (up to 180-day `exportMetrics` backfill + ongoing nightly history). |
| **Governance & Connector Auditing** | Original `creator_email` (backfilled + real-time), `creation_time`, lifecycle `state`, `agent_type`, `system_instructions`, `connector_types` (`bigquery_mcp`, `custom_mcp`, `ms_365`, `sharepoint`, `outlook`, etc.), and `datastore_names`. *(Note: `creator_email` reflects the original creator, not a later owner after shared-agent ownership transfer.)* |
| **Natural Language Analytics** | Query 5 **authorized BigQuery views** directly from Gemini Enterprise via the **native BigQuery connector in federated query mode (Preview)** with auto-enabled **Knowledge Catalog** — no custom MCP server required. |

---

## Deployment Lifecycle

```mermaid
graph LR
    A["1. Two-Dataset Infra<br/>(Sinks & Authorized Views)"] --> B["2. Historical Sync<br/>(Idempotent Backfill)"]
    B --> C["3. Nightly Sync<br/>(Cloud Function + Scheduler)"]
    C --> D["4. End-User IAM<br/>(Dataset-Level Viewer)"]
    D --> E["5. BigQuery Connector<br/>(Federated + Knowledge Catalog)"]
    E --> F["6. Skill or Agent<br/>(Workflow Builder)"]
```

---

## Two-Dataset Privacy Architecture

To prevent end users from querying other employees' prompts and AI responses (especially because the native federated BigQuery connector allows `execute_sql_readonly` against everything a user can view), the pipeline separates data into two datasets:

- **`RAW_DATASET_ID` (default `ge_metrics_raw`):** Restricted to admins, Cloud Logging sink writer service accounts, and the pipeline SA. Stores **7 base/log tables** (including raw prompts/responses when `SENSITIVE_LOGGING_ENABLED="true"`).
- **`DATASET_ID` (default `ge_metrics`):** Consumer dataset containing **5 authorized views** (no raw prompt/response text):
  1. `vw_feature_adoption_summary` — project-wide daily DAU, adoption rates, and feature overlaps (1 row/date).
  2. `vw_user_feature_adoption` — daily user-level flags, `agent_ids_used`, `engine_ids_used`, and `models_used`.
  3. `vw_unified_metrics` — cumulative agent leaderboard with `engine_id` and `agent_type`.
  4. `vw_agent_daily_metrics` — daily agent session time series.
  5. `vw_agent_creators` — backfilled + real-time creators, `state`, timestamps, instructions, connectors, and data stores.

See [flow.md](flow.md) for the full schema breakdown and architecture diagram.

---

## Prerequisites & IAM Roles

### 1. Deployment / Admin Roles
- `roles/resourcemanager.projectIamAdmin` — bind runtime IAM roles.
- `roles/serviceusage.serviceUsageAdmin` — enable required APIs.
- `roles/bigquery.dataOwner` & `roles/bigquery.jobUser` — provision datasets, tables, and authorized views.
- `roles/logging.configWriter` — create Cloud Logging sinks.
- `roles/cloudfunctions.admin` & `roles/cloudscheduler.admin` — deploy the nightly sync.
- `roles/discoveryengine.agentspaceAdmin` (Gemini Enterprise Admin) — required to enable observability settings and create the BigQuery data store (or `roles/discoveryengine.admin`).

### 2. Nightly Cloud Function Service Account (Least Privilege)
Automatically configured by `setup_infra.sh` / `deploy.sh` for `CUSTOM_SERVICE_ACCOUNT` (or `<PROJECT_NUMBER>-compute@developer.gserviceaccount.com`):
- `roles/discoveryengine.viewer` (override via `DISCOVERY_ENGINE_ROLE=roles/discoveryengine.agentspaceAdmin` if you need `agents.list` to enumerate **private** employee agents).
- `roles/bigquery.jobUser` (project-level).
- **Dataset-level `WRITER`** (`roles/bigquery.dataEditor`) on `RAW_DATASET_ID` only.
- `roles/cloudbuild.builds.builder` (project-level, for building the 2nd-gen function).

### 3. End-User Permissions (Native BigQuery Federated Connector)
Federated queries run under the **end user's own credentials** (preserving BigQuery row-level security):
- `roles/bigquery.jobUser` on the **billing/compute project** (also provides `bigquery.jobs.list` for optional Data Cloud query-history personalization).
- **Dataset-level** `roles/bigquery.dataViewer` on **`DATASET_ID` (`ge_metrics`) only** — **do not** grant project-level `roles/bigquery.dataViewer` or access to `ge_metrics_raw`. Knowledge Catalog inherits BigQuery metadata permissions automatically.
- *(Optional)* `roles/dataplex.dataDomainEntryReader` or `roles/dataplex.catalogViewer` **only** if you curate custom metadata, business glossaries, or third-party assets in Knowledge Catalog.
- **Not required:** `roles/mcp.toolUser` is **not** required for the native Gemini Enterprise BigQuery federated connector (per [Connect to BigQuery](https://docs.cloud.google.com/gemini/enterprise/docs/connectors/connect-bigquery)).

### 4. Organization Policy Requirements (VPC Service Controls / Enforced Projects)
Because this solution uses the **first-party** BigQuery connector instead of a Custom MCP server, you do **not** need to disable `constraints/discoveryengine.managed.disableCustomMcpServerConnector` or add entries to `allowedEgressFqdns`.

If your project is inside a **VPC Service Controls** perimeter or listed in `enforcedProjects`:
- Add **`bigquery_mcp`** to the `allowedDataSources` parameter in **`constraints/discoveryengine.managed.allowedDataSources`** (*Restrict allowed data sources for data connectors*).

---

## Step-by-Step Implementation

### Step 1: Configure Environment & Enable APIs

```bash
git clone https://github.com/mpolski/ge-analytics-4-business-value.git
cd ge-analytics-4-business-value/analytics_pipeline
cp .env_template .env
```

Edit `analytics_pipeline/.env` (key settings — see [.env_template](analytics_pipeline/.env_template) for all options):

```bash
PROJECT_ID="your-gcp-project-id"
GE_LOCATION="global"              # 'global', 'us', or 'eu' (regional endpoints are prefixed automatically)
ENGINE_ID="ALL"                   # Single ID, comma-separated list, or "ALL"
BQ_LOCATION="US"                  # Must match GE_LOCATION: 'US' for global/us, 'EU' for eu
DATASET_ID="ge_metrics"           # Consumer dataset (authorized views)
RAW_DATASET_ID="ge_metrics_raw"   # Restricted raw dataset (logs & base tables)
SENSITIVE_LOGGING_ENABLED="true"  # See privacy note below
BACKFILL_DAYS="90d"
```

> **Privacy Note (`SENSITIVE_LOGGING_ENABLED`):** By default, `user_iam_principal` and `agent_info.display_name` in `*_user_activity` logs are `<elided>` when `sensitiveLoggingEnabled` is `false`. Set `true` to capture them (full prompts/responses are stored strictly inside `ge_metrics_raw`), or set `false` and enable **Data Read** / **Data Write** Data Access audit logs for `discoveryengine.googleapis.com` in **IAM & Admin → Audit Logs** for prompt-free per-user counts.

Enable required APIs, install dependencies, and authenticate:

```bash
gcloud services enable \
  bigquery.googleapis.com \
  discoveryengine.googleapis.com \
  logging.googleapis.com \
  --project=PROJECT_ID

cd ..
uv sync --no-dev
gcloud auth application-default login
cd analytics_pipeline
```

---

### Step 2: Provision Datasets, Observability, Sinks & Authorized Views

```bash
chmod +x infra_setup/setup_infra.sh
./infra_setup/setup_infra.sh
```

What `setup_infra.sh` does:
1. Creates `RAW_DATASET_ID` and `DATASET_ID` in `BQ_LOCATION` and initializes 7 base/log tables using Cloud Logging-compatible `STRUCT` schemas (partitioned by `DATE(timestamp)`).
2. Calls the regional Discovery Engine endpoint (`https://discoveryengine.googleapis.com` for `global`, `https://{GE_LOCATION}-discoveryengine.googleapis.com` for `us`/`eu`/in-country) to enable:
   - Project-level **Gemini Notebook for business** observability (`notebooklmConfig.observabilityConfig`).
   - Engine-level **Core Assistant** observability (`observabilityConfig`).
   - *(Optional)* Individual agent-level observability for Workflow Builder / Deep Research agents when `ENABLE_AGENT_OBSERVABILITY="true"`. *(Engine-level observability applies to the Core Assistant only.)*
3. Creates Cloud Logging sinks routed into `RAW_DATASET_ID` with **dataset-level** `WRITER` IAM:
   - `gemini_agent_creators` — Admin Activity logs (`AgentService.CreateAgent`, `EngineService.CreateEngine` across `v1`/`v1alpha`/`v1beta`/`v1main`).
   - `gemini_usage_activity_sink` — `gemini_enterprise_user_activity`, `notebooklm_enterprise_user_activity`, `connector_activity`, Data Access logs (`AssistantService.*`, `google.cloud.notebooklm.v1alpha.{NotebookService,SourceService,AudioOverviewService}.*`), and optionally `gen_ai.*` when `ENABLE_GENAI_OTEL_LOGS="true"`.
4. Creates the **5 views** in `DATASET_ID` and registers them as **authorized views** on `RAW_DATASET_ID`.

---

### Step 3: Initial Data Sync & Historical Backfill

```bash
chmod +x data_pipelines/initial_data_sync.sh
./data_pipelines/initial_data_sync.sh
```

Idempotent 4-stage sync (safe to re-run; all loads use staging + `MERGE`):
1. **Live Agent Metadata:** Fetches engines/assistants/agents (with per-agent `GET` details and explicit schema) and `MERGE`s into `agent_names` (preserving deleted agents).
2. **Historical Creators:** Backfills Admin Activity `CreateAgent` logs over `BACKFILL_DAYS` (default `90d`).
3. **Historical User Activity:** Backfills Data Access, `gemini_enterprise_user_activity`, **and** `notebooklm_enterprise_user_activity` (deduplicated on `(timestamp, insertId)`). Warns if `LOG_READ_LIMIT` (default `10000`) is hit.
4. **Directory Reconciliation & Metrics Export:** Reconciles latest display names (`QUALIFY ROW_NUMBER()`) and runs `analytics:exportMetrics` per engine into fresh empty staging tables, polling all operations before `MERGE`ing on `(date, agent_name)`. Uses `METRICS_START_DATE` or `BACKFILL_DAYS` (clamped to the API's **180-day** retention max; defaults to 30 days on incremental runs).

> **Quota & Schema Note:** `analytics:exportMetrics` is limited to **5 calls/day per project** and **25 calls/day per org**. Each engine uses one call per run.

*(For on-demand incremental refreshes later, run `./data_pipelines/sync_data.sh` or `make sync-data`.)*

---

### Step 4: Deploy Nightly Serverless Sync

```bash
chmod +x cloud_function/deploy.sh
./cloud_function/deploy.sh
```

Deploys a 2nd-gen Cloud Function (`ge-analytics-nightly-sync`, `python312`, 360s timeout) and Cloud Scheduler job (`0 0 * * *` UTC) with OIDC auth, dataset-level `WRITER` IAM on `RAW_DATASET_ID`, `--gen2` invoker binding, and a `^:^` env-var delimiter supporting comma-separated `ENGINE_ID` values.

---

### Step 5: Grant End-User Permissions (Least Privilege)

Set `PROJECT_ID`, `DATASET_ID`, and your target principal:

```bash
# 1. Project-level BigQuery Job User (compute/billing project)
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="group:gemini-users@yourcompany.com" \
  --role="roles/bigquery.jobUser"
```

```bash
# 2. Dataset-level BigQuery Data Viewer on DATASET_ID (ge_metrics) ONLY — never ge_metrics_raw!
# Replace MEMBER with user:..., group:..., domain:..., or principalSet://iam.googleapis.com/locations/global/workforcePools/<POOL_ID>/*
MEMBER="group:gemini-users@yourcompany.com"
bq show --format=prettyjson "${PROJECT_ID}:${DATASET_ID}" > /tmp/bq_consumer_acl.json
python3 - /tmp/bq_consumer_acl.json "$MEMBER" <<'PY'
import json, sys
path, member = sys.argv[1], sys.argv[2]
with open(path) as f: data = json.load(f)
access = data.setdefault("access", [])
entry = {"role": "roles/bigquery.dataViewer", "iamMember": member}
if entry not in access: access.append(entry)
with open(path, "w") as f: json.dump(data, f)
PY
bq update --source /tmp/bq_consumer_acl.json "${PROJECT_ID}:${DATASET_ID}"
rm -f /tmp/bq_consumer_acl.json
```

*(You can also grant **BigQuery Data Viewer** on `ge_metrics` directly via BigQuery Console → Dataset → **Sharing → Permissions**.)*

---

### Step 6: Connect Native BigQuery Connector in Federated Mode (Preview)

> **Launch Stage & Knowledge Catalog:** Both BigQuery **Federated query** mode and **Knowledge Catalog** integration are in **Preview** (launched Oct 2, 2026). Knowledge Catalog is **automatically enabled** on your app's **Configurations → Assistant** tab when you attach the federated BigQuery data store — you do **not** need to enable the Dataplex API or create a separate Knowledge Catalog data store (and you can toggle it off anytime).

1. In Google Cloud Console, go to **Gemini Enterprise → Data stores → Create data store**.
2. Search for and select **BigQuery** under **First-party data sources** → **Add data source**.
3. On **Data**, select **Federated query (recommended) [Preview]**:
   - Note: Federated mode is **not** scoped to a single dataset — it can query any BigQuery resource the end user has IAM permission to access.
   - Under **Advanced options**, set **Billing Project ID** to your `PROJECT_ID` (recommended so users aren't prompted for a billing project).
   - Click **Continue**.
4. On **Actions**, enable read-only tools (**do not** enable `execute_sql`, which allows DDL/DML):
   - `execute_sql_readonly`
   - `get_table_info`
   - `list_table_ids`
   - `get_dataset_info`
   - `list_dataset_ids`
   - `get_query_results` *(required to poll queries exceeding 20s or paginate >3,000 rows)*
   - *(Optional)* `get_job`, `cancel_job`
5. On **Configuration**:
   - **Location of your data connector:** Choose your **Gemini Enterprise** metadata location matching **`GE_LOCATION`** (`global`, `us`, or `eu`) — **not** `BQ_LOCATION`.
   - **Data connector name:** e.g., `bigquery-federated` (associate **at most one** BigQuery action data store per app).
   - Click **Create**, then attach the data store to your Gemini Enterprise app.
6. Confirm **Knowledge Catalog** is enabled under your app's **Configurations → Assistant → Enable Knowledge Catalog**.

#### Cost Monitoring & Reservation Routing (Federated Mode)
Gemini Enterprise automatically tags every federated query with `goog-mcp-client=gemini-enterprise` (and `goog-mcp-server=true`). Query `region-<us|eu>.INFORMATION_SCHEMA.JOBS_BY_PROJECT` filtering on `labels` for attribution, or route that label to a dedicated BigQuery reservation with a max autoscaling cap.

---

### Step 7: Deploy the Conversational Assistant

- **Option A — Native Federated Connector + Custom Skill or Workflow Builder Chat Agent (Preview):**
  ```bash
  python3 agent_designer/generate_prompt.py
  ```
  Generates both `agent_designer/SKILL.md` (shared custom skill for core chat — recommended to deterministically scope queries to `ge_metrics.vw_*`) and `agent_designer/prompt.md` (paste into a **Workflow Builder** chat agent created in **designer mode**). See [agent_designer/README.md](agent_designer/README.md).
- **Option B — BigQuery Data Agent via Agent Registry (GA, Deterministic Scoping):**
  See [bq_agent/README.md](bq_agent/README.md) if you need GA status or strict platform-enforced scoping to the 5 authorized views (incurs conversational analytics data token charges; uses Agent Registry + Default Google-managed credentials).

---

## Teardown & Clean-Up

Removes both Cloud Logging sinks, the Cloud Function & Scheduler job, **both** BigQuery datasets (`DATASET_ID` and `RAW_DATASET_ID`), and local `/tmp` staging files:

```bash
./analytics_pipeline/infra_setup/teardown_infra.sh --force
```
