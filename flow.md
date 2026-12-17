# Gemini Enterprise Analytics — End-to-End Data Flow

This document details how telemetry flows from **Google Gemini Enterprise** and **Gemini Notebook for business** (formerly NotebookLM Enterprise) into a **two-dataset BigQuery warehouse** (`ge_metrics_raw` → `ge_metrics`) and out to the conversational analytics assistant via the **native BigQuery connector in federated query mode (Preview)** (or an optional **BigQuery Data Agent**).

---

## 1. Visual Architecture Flow Diagram

```mermaid
flowchart TD
    subgraph SOURCES["1. Telemetry & Metadata Sources"]
        S_CHAT["Core Assistant Chat & Custom Agents<br/>(AssistantService.StreamAssist / Assist)"]
        S_NBLM["Gemini Notebook for business<br/>(project-scoped telemetry)"]
        S_ADMIN["Admin Activity Audit Logs<br/>(CreateAgent / CreateEngine)"]
        S_API["Discovery Engine REST API<br/>(agents.list / get + analytics:exportMetrics)"]
    end

    subgraph INGEST["2. Real-Time Sinks & Nightly Sync"]
        SINK1["Sink 1: gemini_agent_creators<br/>(Admin Activity: v1/v1alpha/v1beta/v1main)"]
        SINK2["Sink 2: gemini_usage_activity_sink<br/>(user_activity + Data Access + optional gen_ai.*)"]
        CF["Cloud Function (2nd gen, python312)<br/>ge-analytics-nightly-sync<br/>(00:00 UTC via Cloud Scheduler)"]
    end

    subgraph RAW["3. Restricted Raw Dataset: ge_metrics_raw (Admins & Pipeline Only)"]
        T_GE["discoveryengine_..._gemini_enterprise_user_activity<br/>(STRUCT jsonPayload, partitioned by DATE)"]
        T_NB["discoveryengine_..._notebooklm_enterprise_user_activity<br/>(STRUCT jsonPayload, partitioned by DATE)"]
        T_ACT["cloudaudit_googleapis_com_activity<br/>(STRUCT protopayload_auditlog, partitioned)"]
        T_DA["cloudaudit_googleapis_com_data_access<br/>(STRUCT protopayload_auditlog, partitioned)"]
        T_NAMES["agent_names<br/>(MERGE — deleted agents preserved)"]
        T_HIST["historical_creators<br/>(backfilled CreateAgent audit events)"]
        T_MET["agent_session_metrics<br/>(per-engine staging -> MERGE on date, agent_name)"]
    end

    subgraph CONSUMER["4. Consumer Dataset: ge_metrics (5 Authorized Views — No Raw Prompts)"]
        V_USER["vw_user_feature_adoption<br/>(user_email, flags, agent_ids_used,<br/>engine_ids_used, models_used)"]
        V_SUM["vw_feature_adoption_summary<br/>(project-wide daily DAU & overlaps)"]
        V_UNI["vw_unified_metrics<br/>(cumulative agent leaderboard)"]
        V_DAY["vw_agent_daily_metrics<br/>(daily agent time series)"]
        V_CRE["vw_agent_creators<br/>(creators + state + connectors + prompts)"]
    end

    subgraph CONSUME["5. Conversational Consumption"]
        BQ_CONN["Native BigQuery Connector<br/>Federated Query Mode (Preview)<br/>+ Auto-Enabled Knowledge Catalog"]
        AGENT["Workflow Builder Chat Agent (designer mode)<br/>or Shared Custom Skill (SKILL.md)"]
        BQ_AGENT["Option B: BigQuery Data Agent (GA)<br/>via Agent Registry + Agent Gateway"]
    end

    S_CHAT --> SINK2
    S_NBLM --> SINK2
    S_ADMIN --> SINK1
    S_API --> CF

    SINK1 --> T_ACT
    SINK2 --> T_GE
    SINK2 --> T_NB
    SINK2 --> T_DA
    CF -->|MERGE| T_NAMES
    CF -->|Staging -> MERGE| T_MET
    T_GE -.->|Reconcile names| T_NAMES

    T_GE --> V_USER
    T_NB --> V_USER
    T_DA --> V_USER
    V_USER --> V_SUM
    T_MET --> V_UNI
    T_MET --> V_DAY
    T_NAMES --> V_UNI
    T_NAMES --> V_DAY
    T_HIST --> V_CRE
    T_ACT --> V_CRE
    T_NAMES --> V_CRE

    CONSUMER --> BQ_CONN --> AGENT
    CONSUMER --> BQ_AGENT
```

---

## 2. Two-Dataset Privacy Model

- **`RAW_DATASET_ID` (default `ge_metrics_raw`):** Restricted to admins, Cloud Logging sink writer service accounts (dataset-level `WRITER`), and the pipeline service account. Holds all **7 base/log tables**, including raw user prompts and responses when `SENSITIVE_LOGGING_ENABLED="true"`.
- **`DATASET_ID` (default `ge_metrics`):** Consumer-facing dataset containing **5 authorized views** (no raw prompt or response columns). End users receive **dataset-level** `roles/bigquery.dataViewer` on `ge_metrics` only — never on `ge_metrics_raw`.

---

## 3. Base Tables in `ge_metrics_raw` (7 Tables)

1. **`discoveryengine_googleapis_com_gemini_enterprise_user_activity`** *(Partitioned by `DATE(timestamp)`)*
   - Populated by `gemini_usage_activity_sink` and backfilled by `initial_data_sync.sh` (Stage 3B).
   - Stores `jsonPayload` as a `STRUCT` with lowercase field names matching Cloud Logging: `useriamprincipal`, `methodname`, `servicelabel`, `servicetextreply`, `request.{name, userquery, agentsspec}`, `response.{agentinfo.{agent, displayname, agentkind, spiffeid}, modelinfo.{model, requestedmodel, modelselectionmode}}`.
   - When `sensitiveLoggingEnabled=false`, `user_iam_principal` and `agent_info.display_name` are logged as `<elided>` (filtered out by `vw_user_feature_adoption`).
2. **`discoveryengine_googleapis_com_notebooklm_enterprise_user_activity`** *(Partitioned by `DATE(timestamp)`)*
   - **Gemini Notebook for business** real-time user activity (the Cloud Logging log name retains `notebooklm_enterprise_user_activity`). Backfilled by `initial_data_sync.sh` (Stage 3C). Project-scoped (no `engine_id`).
3. **`cloudaudit_googleapis_com_activity`** *(Partitioned by `DATE(timestamp)`)*
   - Populated in real time by `gemini_agent_creators` (Admin Activity audit logs for `AgentService.CreateAgent` and `EngineService.CreateEngine` across `v1`, `v1alpha`, `v1beta`, and `v1main`).
   - Uses a `STRUCT` schema for `protopayload_auditlog` where `requestJson` and `responseJson` are JSON-encoded `STRING`s (matching Cloud Logging's BigQuery sink).
4. **`cloudaudit_googleapis_com_data_access`** *(Partitioned by `DATE(timestamp)`)*
   - Populated by `gemini_usage_activity_sink` when **Data Read** and **Data Write** are enabled for `discoveryengine.googleapis.com` in **IAM & Admin → Audit Logs**. Captures `AssistantService.*` and `google.cloud.notebooklm.v1alpha.{NotebookService, SourceService, AudioOverviewService}.*`. Enables per-user counting without logging prompts/responses.
5. **`agent_names`** *(Persistent Agent Directory)*
   - Populated by `fetch_agent_names.py` and the nightly Cloud Function via unique staging tables with an **explicit schema** and `MERGE` (so **deleted agents are preserved**).
   - Columns: `agent_id`, `display_name`, `engine_id`, `description`, `system_instructions`, `datastore_ids`, `datastore_names`, `connector_ids`, `connector_types`, `agent_type`, `state`, `create_time`, `update_time`, `sub_agents`.
   - Extracts documented `v1alpha` definitions (`adkAgentDefinition`, `a2aAgentDefinition`, `dialogflowAgentDefinition`, `managedAgentDefinition`), top-level `dataStoreSpecs`, and undocumented `v1alpha` Workflow Builder/Skill fields (`lowCodeAgentDefinition`, `workflowAgentDefinition`, `skillAgentDefinition`).
6. **`historical_creators`**
   - Backfilled by `initial_data_sync.sh` (Stage 2) via idempotent `MERGE` from Admin Activity `CreateAgent` logs. Columns: `timestamp`, `creator_email`, `agent_id`, `engine_id`, `display_name`, `definition_case`.
7. **`agent_session_metrics`**
   - Populated by `metrics_to_bq.py` and the nightly Cloud Function calling `analytics:exportMetrics` (`v1alpha`).
   - Each engine exports into a **fresh empty staging table**, all operations are polled to completion, and rows are `MERGE`d into `agent_session_metrics` on `(date, agent_name)` (preventing cross-engine overwrites and double-counting).
   - Optional `startDate` supports up to **180 days** back (defaults to 30 days). API quota: **5 calls/day per project**, **25/day per org**.

*(When `ENABLE_GENAI_OTEL_LOGS="true"`, Cloud Logging also routes experimental `discoveryengine.googleapis.com/gen_ai.*` OpenTelemetry logs into `ge_metrics_raw`.)*

---

## 4. Authorized Views in `ge_metrics` (5 Views)

1. **`vw_user_feature_adoption`** *(1 row per `user_email`, `activity_date`)*
   - Lowercases `user_email`, falls back to `principalSubject` for WIF users, excludes `<elided>` principals, parses `requestJson` in two steps, and filters out non-assistant events (e.g., `SearchService`, `UserEventService`, admin ops) from `is_chat`.
   - Columns: `user_email`, `activity_date`, `used_chat`, `used_agents`, `used_notebooklm`, `agent_ids_used`, `engine_ids_used` *(for per-engine active users via `UNNEST`)*, `models_used` *(from `StreamAssist` `model_info.model`)*.
2. **`vw_feature_adoption_summary`** *(1 row per `time_period` — project-wide)*
   - Daily `total_active_users`, standalone counts/percentages (`chat_*`, `notebooklm_*`, `agent_*`), `distinct_agents_used`, and overlap counts/percentages (`chat_and_notebooklm_*`, `chat_and_agents_*`, `notebooklm_and_agents_*`, `all_three_*`).
3. **`vw_unified_metrics`** *(Cumulative agent leaderboard)*
   - `agent_id`, `display_name`, `engine_id`, `agent_type`, `total_sessions`, `monthly_users`, `first_active_date`, `last_active_date`.
4. **`vw_agent_daily_metrics`** *(Daily agent time series)*
   - `date`, `agent_id`, `display_name`, `engine_id`, `agent_type`, `agent_session_count`, `monthly_agent_active_user_count`.
5. **`vw_agent_creators`** *(Governance, creators & connectors)*
   - Unions `historical_creators` with real-time `cloudaudit_googleapis_com_activity` `CreateAgent` events (earliest timestamp per `agent_id`) and `FULL OUTER JOIN`s `agent_names`.
   - Columns: `creator_email` *(original creator; not updated after ownership transfer)*, `creation_time`, `create_time`, `update_time`, `agent_id`, `engine_id`, `display_name`, `agent_type`, `state`, `definition_case`, `description`, `system_instructions`, `connector_ids`, `connector_types`, `datastore_ids`, `datastore_names`, `sub_agents`.

*(Static legacy diagrams remain in `images/` for reference; the Mermaid diagram above is the authoritative architecture.)*
