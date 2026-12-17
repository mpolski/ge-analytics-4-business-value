#!/bin/bash
# ==============================================================================
# Script Name: setup_infra.sh
# Description:
#   One-stop infrastructure provisioning script for Gemini Enterprise Analytics.
#   Provisions a two-dataset, privacy-preserving architecture:
#     1. Restricted RAW dataset (RAW_DATASET_ID, default <DATASET_ID>_raw) for
#        Cloud Logging sinks, base tables, and raw prompts/responses.
#     2. Consumer dataset (DATASET_ID, default ge_metrics) containing ONLY
#        5 authorized views safe to expose to end users via BigQuery Federated
#        Query mode or a BigQuery Data Agent.
#     3. Observability configuration (Gemini Notebook for business, Gemini
#        Enterprise apps, and optional per-agent observabilityConfig).
#     4. Cloud Logging Sinks (Admin Activity agent/engine creation & User
#        Activity / Data Access telemetry) with dataset-level IAM.
#
# Requirements:
#   - gcloud SDK, bq CLI, curl, and python3 installed and authenticated.
#   - .env file in analytics_pipeline/ with PROJECT_ID and DATASET_ID.
#   - Caller should have roles/discoveryengine.agentspaceAdmin (for observability)
#     plus BigQuery/Logging/IAM admin permissions.
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# Section 1: Environment & Validation
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

if [ -f "$PARENT_DIR/.env" ]; then
  echo "🔍 Loading environment variables from analytics_pipeline/.env..."
  set -a
  source "$PARENT_DIR/.env"
  set +a
elif [ -f "$ROOT_DIR/.env" ]; then
  echo "🔍 Loading environment variables from .env..."
  set -a
  source "$ROOT_DIR/.env"
  set +a
elif [ -f .env ]; then
  echo "🔍 Loading environment variables from .env..."
  set -a
  source .env
  set +a
else
  echo "⚠️ Note: .env file not found. Falling back to active environment variables."
fi

if [ -z "${PROJECT_ID:-}" ]; then
  echo "❌ Error: PROJECT_ID is not set. Please define PROJECT_ID in analytics_pipeline/.env."
  exit 1
fi

if [ -z "${DATASET_ID:-}" ]; then
  echo "❌ Error: DATASET_ID is not set. Please define DATASET_ID in analytics_pipeline/.env."
  exit 1
fi

RAW_DATASET_ID="${RAW_DATASET_ID:-${DATASET_ID}_raw}"
LOCATION="${BQ_LOCATION:-US}"
GE_LOC="${GE_LOCATION:-global}"
SINK_NAME="${SINK_NAME:-gemini_agent_creators}"
USAGE_SINK_NAME="${USAGE_SINK_NAME:-gemini_usage_activity_sink}"
SENSITIVE_LOGGING="${SENSITIVE_LOGGING_ENABLED:-true}"
ENABLE_AGENT_OBS="${ENABLE_AGENT_OBSERVABILITY:-false}"
ENABLE_OTEL_LOGS="${ENABLE_GENAI_OTEL_LOGS:-false}"

case "$SENSITIVE_LOGGING" in
  true|false) ;;
  *)
    echo "❌ Error: SENSITIVE_LOGGING_ENABLED must be 'true' or 'false' (got '$SENSITIVE_LOGGING')."
    exit 1
    ;;
esac

# Regional Discovery Engine API endpoint
if [ "$GE_LOC" = "global" ]; then
  DE_BASE_URL="https://discoveryengine.googleapis.com"
else
  DE_BASE_URL="https://${GE_LOC}-discoveryengine.googleapis.com"
fi

# Validate GE_LOCATION <-> BQ_LOCATION alignment for analytics:exportMetrics
if { [ "$GE_LOC" = "eu" ] && [ "$LOCATION" != "EU" ]; } || { { [ "$GE_LOC" = "global" ] || [ "$GE_LOC" = "us" ]; } && [ "$LOCATION" != "US" ]; }; then
  echo "⚠️ Warning: GE_LOCATION='${GE_LOC}' with BQ_LOCATION='${LOCATION}'. Discovery Engine exportMetrics maps global/us -> US and eu -> EU."
fi

TABLE_ID="agent_session_metrics"
UNIFIED_VIEW_ID="vw_unified_metrics"
DAILY_METRICS_VIEW_ID="vw_agent_daily_metrics"
USER_VIEW_ID="vw_user_feature_adoption"
SUMMARY_VIEW_ID="vw_feature_adoption_summary"
CREATORS_VIEW_ID="vw_agent_creators"

echo "=============================================================================="
echo "🚀 Provisioning Infrastructure for Gemini Enterprise Analytics"
echo "Project ID:         $PROJECT_ID"
echo "Consumer Dataset:   $DATASET_ID ($LOCATION) [Authorized Views]"
echo "Raw Dataset:        $RAW_DATASET_ID ($LOCATION) [Restricted Logs & Base Tables]"
echo "GE Location / API:  $GE_LOC ($DE_BASE_URL)"
echo "Sensitive Logging:  $SENSITIVE_LOGGING"
echo "Agent-level Obs:    $ENABLE_AGENT_OBS"
echo "GenAI OTel Logs:    $ENABLE_OTEL_LOGS"
echo "=============================================================================="

if [ "$RAW_DATASET_ID" = "$DATASET_ID" ]; then
  echo "⚠️ WARNING: RAW_DATASET_ID equals DATASET_ID. End users with dataset viewer access would be able to read raw user_activity logs (including prompts/responses if sensitiveLoggingEnabled=true)."
fi

# Helper: idempotently grant a dataset-level BigQuery role to a service account email
grant_dataset_writer_sa() {
  local target_dataset="$1"
  local writer_identity="$2"
  local sa_email="${writer_identity#serviceAccount:}"
  local tmp_acl
  tmp_acl=$(mktemp /tmp/bq_acl.XXXXXX.json)

  if bq show --format=prettyjson "${PROJECT_ID}:${target_dataset}" > "$tmp_acl" 2>/dev/null; then
    python3 - "$tmp_acl" "$sa_email" <<'PY'
import json, sys
path, email = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
access = data.setdefault("access", [])
exists = any(
    entry.get("userByEmail") == email and entry.get("role") in ("WRITER", "OWNER", "roles/bigquery.dataEditor")
    for entry in access
)
if not exists:
    access.append({"role": "WRITER", "userByEmail": email})
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f)
    print("UPDATED")
else:
    print("UNCHANGED")
PY
    if bq update --source "$tmp_acl" "${PROJECT_ID}:${target_dataset}" >/dev/null 2>&1; then
      echo "  ✅ Granted dataset-level WRITER (BigQuery Data Editor) on ${target_dataset} to ${sa_email}"
    else
      echo "  ⚠️ Could not auto-grant dataset-level WRITER on ${target_dataset} to ${sa_email}. Please grant roles/bigquery.dataEditor on ${PROJECT_ID}:${target_dataset}."
    fi
  else
    echo "  ⚠️ Could not read ACL for ${PROJECT_ID}:${target_dataset}."
  fi
  rm -f "$tmp_acl"
}

# Helper: PATCH JSON with real HTTP status checking (no silent false-positive success)
patch_json() {
  local url="$1"
  local body="$2"
  local label="$3"
  local resp_file http_code
  resp_file=$(mktemp /tmp/de_patch.XXXXXX.json)
  http_code=$(curl -sS -o "$resp_file" -w "%{http_code}" -X PATCH \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "X-Goog-User-Project: ${PROJECT_ID}" \
    "$url" \
    -d "$body" 2>/dev/null || echo "000")

  if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
    echo "  ✅ ${label}"
  else
    echo "  ⚠️ Failed to configure ${label} (HTTP ${http_code}): $(head -c 300 "$resp_file" | tr '\n' ' ')"
  fi
  rm -f "$resp_file"
}

# ------------------------------------------------------------------------------
# Section 2: BigQuery Datasets & Base Tables
# ------------------------------------------------------------------------------
echo ""
echo "🚀 [1/4] Setting up BigQuery Datasets and Base Tables..."

for DS in "$RAW_DATASET_ID" "$DATASET_ID"; do
  if ! bq show "${PROJECT_ID}:${DS}" > /dev/null 2>&1; then
    echo "Creating dataset '${DS}' in location '${LOCATION}'..."
    if [ "$DS" = "$RAW_DATASET_ID" ] && [ "$RAW_DATASET_ID" != "$DATASET_ID" ]; then
      bq mk --location="${LOCATION}" \
        --description="Restricted raw Gemini Enterprise analytics logs and base tables (do not grant end users access)." \
        --dataset "${PROJECT_ID}:${DS}"
    else
      bq mk --location="${LOCATION}" \
        --description="Gemini Enterprise business value analytics authorized views (safe for end-user viewer access)." \
        --dataset "${PROJECT_ID}:${DS}"
    fi
    echo "  ✅ Dataset '${DS}' created."
  else
    echo "  ℹ️ Dataset '${DS}' already exists."
  fi
done

echo "🔍 Initializing base table schemas in '${RAW_DATASET_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.${TABLE_ID}\` (
  date DATE,
  agent_name STRING,
  agent_session_count INT64,
  monthly_agent_active_user_count INT64
);

CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\` (
  agent_id STRING,
  display_name STRING,
  engine_id STRING,
  description STRING,
  system_instructions STRING,
  datastore_ids STRING,
  datastore_names STRING,
  connector_ids STRING,
  connector_types STRING,
  agent_type STRING,
  state STRING,
  create_time TIMESTAMP,
  update_time TIMESTAMP,
  sub_agents STRING
);

CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.historical_creators\` (
  timestamp TIMESTAMP,
  creator_email STRING,
  agent_id STRING,
  engine_id STRING,
  display_name STRING,
  definition_case STRING
);

-- Auto-migrate existing tables if missing columns
ALTER TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.historical_creators\`
  ADD COLUMN IF NOT EXISTS display_name STRING,
  ADD COLUMN IF NOT EXISTS engine_id STRING,
  ADD COLUMN IF NOT EXISTS definition_case STRING;

ALTER TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\`
  ADD COLUMN IF NOT EXISTS engine_id STRING,
  ADD COLUMN IF NOT EXISTS system_instructions STRING,
  ADD COLUMN IF NOT EXISTS datastore_ids STRING,
  ADD COLUMN IF NOT EXISTS datastore_names STRING,
  ADD COLUMN IF NOT EXISTS sub_agents STRING,
  ADD COLUMN IF NOT EXISTS connector_ids STRING,
  ADD COLUMN IF NOT EXISTS connector_types STRING,
  ADD COLUMN IF NOT EXISTS state STRING,
  ADD COLUMN IF NOT EXISTS create_time TIMESTAMP,
  ADD COLUMN IF NOT EXISTS update_time TIMESTAMP;

-- Admin Activity audit logs (Sink 1: AgentService.CreateAgent & EngineService.CreateEngine)
-- Uses STRUCT schema matching Cloud Logging BigQuery sink (requestJson/responseJson are JSON-encoded STRINGs)
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_activity\` (
  timestamp TIMESTAMP,
  logName STRING,
  insertId STRING,
  severity STRING,
  protopayload_auditlog STRUCT<
    serviceName STRING,
    methodName STRING,
    resourceName STRING,
    authenticationInfo STRUCT<
      principalEmail STRING,
      principalSubject STRING
    >,
    requestJson STRING,
    responseJson STRING
  >
)
PARTITION BY DATE(timestamp);

-- Data Access audit logs (Sink 2: AssistantService & NotebookService/SourceService/AudioOverviewService)
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_data_access\` (
  timestamp TIMESTAMP,
  logName STRING,
  insertId STRING,
  severity STRING,
  protopayload_auditlog STRUCT<
    serviceName STRING,
    methodName STRING,
    resourceName STRING,
    authenticationInfo STRUCT<
      principalEmail STRING,
      principalSubject STRING
    >,
    requestJson STRING,
    responseJson STRING
  >
)
PARTITION BY DATE(timestamp);

-- Gemini Enterprise usage audit logs (STRUCT schema with lowercase field names matching Cloud Logging sink)
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\` (
  timestamp TIMESTAMP,
  logName STRING,
  insertId STRING,
  severity STRING,
  jsonPayload STRUCT<
    useriamprincipal STRING,
    methodname STRING,
    servicelabel STRING,
    servicetextreply STRING,
    request STRUCT<
      name STRING,
      userquery STRING,
      agentsspec STRUCT<
        agentspecs ARRAY<STRUCT<
          agentid STRING
        >>
      >
    >,
    response STRUCT<
      agentinfo STRUCT<
        agent STRING,
        displayname STRING,
        agentkind STRING,
        spiffeid STRING
      >,
      modelinfo STRUCT<
        model STRING,
        requestedmodel STRING,
        modelselectionmode STRING
      >
    >
  >
)
PARTITION BY DATE(timestamp);

-- Gemini Notebook for business (formerly NotebookLM Enterprise) usage audit logs
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_notebooklm_enterprise_user_activity\` (
  timestamp TIMESTAMP,
  logName STRING,
  insertId STRING,
  severity STRING,
  jsonPayload STRUCT<
    useriamprincipal STRING,
    methodname STRING,
    servicelabel STRING,
    servicetextreply STRING,
    request STRUCT<
      userquery STRING,
      name STRING,
      parent STRING
    >,
    response STRUCT<
      name STRING,
      title STRING
    >
  >
)
PARTITION BY DATE(timestamp);

-- Migrate legacy cloudaudit_googleapis_com_data_access if protopayload_auditlog was JSON
IF EXISTS (
  SELECT 1 FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.INFORMATION_SCHEMA.COLUMNS\`
  WHERE table_name = 'cloudaudit_googleapis_com_data_access'
    AND column_name = 'protopayload_auditlog' AND data_type = 'JSON'
) THEN
  CREATE TEMP TABLE _mig_data_access AS
  SELECT
    timestamp,
    logName,
    insertId,
    severity,
    STRUCT(
      JSON_VALUE(pa_str, '$.serviceName') AS serviceName,
      JSON_VALUE(pa_str, '$.methodName') AS methodName,
      JSON_VALUE(pa_str, '$.resourceName') AS resourceName,
      STRUCT(
        JSON_VALUE(pa_str, '$.authenticationInfo.principalEmail') AS principalEmail,
        JSON_VALUE(pa_str, '$.authenticationInfo.principalSubject') AS principalSubject
      ) AS authenticationInfo,
      COALESCE(JSON_VALUE(pa_str, '$.requestJson'), TO_JSON_STRING(JSON_QUERY(pa_str, '$.request'))) AS requestJson,
      COALESCE(JSON_VALUE(pa_str, '$.responseJson'), TO_JSON_STRING(JSON_QUERY(pa_str, '$.response'))) AS responseJson
    ) AS protopayload_auditlog
  FROM (
    SELECT timestamp, logName, insertId, severity, TO_JSON_STRING(protopayload_auditlog) AS pa_str
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_data_access\`
  );

  DROP TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_data_access\`;

  CREATE TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_data_access\`
  PARTITION BY DATE(timestamp) AS
  SELECT * FROM _mig_data_access;
END IF;

-- Migrate legacy gemini_enterprise_user_activity if jsonPayload was JSON
IF EXISTS (
  SELECT 1 FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.INFORMATION_SCHEMA.COLUMNS\`
  WHERE table_name = 'discoveryengine_googleapis_com_gemini_enterprise_user_activity'
    AND column_name = 'jsonPayload' AND data_type = 'JSON'
) THEN
  CREATE TEMP TABLE _mig_ge_activity AS
  SELECT
    timestamp,
    logName,
    insertId,
    severity,
    STRUCT(
      COALESCE(JSON_VALUE(jp_str, '$.userIamPrincipal'), JSON_VALUE(jp_str, '$.useriamprincipal')) AS useriamprincipal,
      COALESCE(JSON_VALUE(jp_str, '$.methodName'), JSON_VALUE(jp_str, '$.methodname')) AS methodname,
      COALESCE(JSON_VALUE(jp_str, '$.serviceLabel'), JSON_VALUE(jp_str, '$.servicelabel')) AS servicelabel,
      COALESCE(JSON_VALUE(jp_str, '$.serviceTextReply'), JSON_VALUE(jp_str, '$.servicetextreply')) AS servicetextreply,
      STRUCT(
        JSON_VALUE(jp_str, '$.request.name') AS name,
        COALESCE(JSON_VALUE(jp_str, '$.request.userQuery'), JSON_VALUE(jp_str, '$.request.userquery')) AS userquery,
        STRUCT(
          IF(
            raw_aid IS NOT NULL,
            [STRUCT(raw_aid AS agentid)],
            ARRAY<STRUCT<agentid STRING>>[]
          ) AS agentspecs
        ) AS agentsspec
      ) AS request,
      STRUCT(
        STRUCT(
          COALESCE(JSON_VALUE(jp_str, '$.response.agentInfo.agent'), JSON_VALUE(jp_str, '$.response.agentinfo.agent')) AS agent,
          COALESCE(JSON_VALUE(jp_str, '$.response.agentInfo.displayName'), JSON_VALUE(jp_str, '$.response.agentinfo.displayname')) AS displayname,
          COALESCE(JSON_VALUE(jp_str, '$.response.agentInfo.agentKind'), JSON_VALUE(jp_str, '$.response.agentinfo.agentkind')) AS agentkind,
          COALESCE(JSON_VALUE(jp_str, '$.response.agentInfo.spiffeId'), JSON_VALUE(jp_str, '$.response.agentinfo.spiffeid')) AS spiffeid
        ) AS agentinfo,
        STRUCT(
          COALESCE(JSON_VALUE(jp_str, '$.response.modelInfo.model'), JSON_VALUE(jp_str, '$.response.modelinfo.model')) AS model,
          COALESCE(JSON_VALUE(jp_str, '$.response.modelInfo.requestedModel'), JSON_VALUE(jp_str, '$.response.modelinfo.requestedmodel')) AS requestedmodel,
          COALESCE(JSON_VALUE(jp_str, '$.response.modelInfo.modelSelectionMode'), JSON_VALUE(jp_str, '$.response.modelinfo.modelselectionmode')) AS modelselectionmode
        ) AS modelinfo
      ) AS response
    ) AS jsonPayload
  FROM (
    SELECT
      timestamp,
      logName,
      insertId,
      severity,
      TO_JSON_STRING(jsonPayload) AS jp_str,
      COALESCE(
        JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.request.agentsSpec.agentSpecs[0].agentId'),
        JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.request.agentsspec.agentspecs[0].agentid')
      ) AS raw_aid
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\`
  );

  DROP TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\`;

  CREATE TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\`
  PARTITION BY DATE(timestamp) AS
  SELECT * FROM _mig_ge_activity;
END IF;

-- Migrate legacy notebooklm_enterprise_user_activity if jsonPayload was JSON
IF EXISTS (
  SELECT 1 FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.INFORMATION_SCHEMA.COLUMNS\`
  WHERE table_name = 'discoveryengine_googleapis_com_notebooklm_enterprise_user_activity'
    AND column_name = 'jsonPayload' AND data_type = 'JSON'
) THEN
  CREATE TEMP TABLE _mig_nblm_activity AS
  SELECT
    timestamp,
    logName,
    insertId,
    severity,
    STRUCT(
      COALESCE(JSON_VALUE(jp_str, '$.userIamPrincipal'), JSON_VALUE(jp_str, '$.useriamprincipal')) AS useriamprincipal,
      COALESCE(JSON_VALUE(jp_str, '$.methodName'), JSON_VALUE(jp_str, '$.methodname')) AS methodname,
      COALESCE(JSON_VALUE(jp_str, '$.serviceLabel'), JSON_VALUE(jp_str, '$.servicelabel')) AS servicelabel,
      COALESCE(JSON_VALUE(jp_str, '$.serviceTextReply'), JSON_VALUE(jp_str, '$.servicetextreply')) AS servicetextreply,
      STRUCT(
        COALESCE(JSON_VALUE(jp_str, '$.request.userQuery'), JSON_VALUE(jp_str, '$.request.userquery')) AS userquery,
        JSON_VALUE(jp_str, '$.request.name') AS name,
        JSON_VALUE(jp_str, '$.request.parent') AS parent
      ) AS request,
      STRUCT(
        JSON_VALUE(jp_str, '$.response.name') AS name,
        JSON_VALUE(jp_str, '$.response.title') AS title
      ) AS response
    ) AS jsonPayload
  FROM (
    SELECT timestamp, logName, insertId, severity, TO_JSON_STRING(jsonPayload) AS jp_str
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_notebooklm_enterprise_user_activity\`
  );

  DROP TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_notebooklm_enterprise_user_activity\`;

  CREATE TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_notebooklm_enterprise_user_activity\`
  PARTITION BY DATE(timestamp) AS
  SELECT * FROM _mig_nblm_activity;
END IF;
"
echo "✅ Base tables initialized."

# ------------------------------------------------------------------------------
# Section 3: Observability & Cloud Logging Sinks (Dataset-Level IAM)
# ------------------------------------------------------------------------------
echo ""
echo "🚀 [2/4] Setting up Observability & Cloud Logging Sinks..."

TOKEN=$(gcloud auth print-access-token 2>/dev/null || true)
if [ -n "${TOKEN}" ]; then
  if [ "$SENSITIVE_LOGGING" = "true" ]; then
    echo "ℹ️ sensitiveLoggingEnabled=true: full prompts/responses and user_iam_principal will be logged into restricted dataset '${RAW_DATASET_ID}'."
  else
    echo "ℹ️ sensitiveLoggingEnabled=false: prompts/responses are NOT logged; user_iam_principal will be '<elided>' in usage audit logs. Enable Data Access audit logs for per-user counts."
  fi

  # 1. Project-level: Gemini Notebook for business observability
  patch_json \
    "${DE_BASE_URL}/v1alpha/projects/${PROJECT_ID}?updateMask=customerProvidedConfig.notebooklmConfig.observabilityConfig" \
    "{\"customerProvidedConfig\":{\"notebooklmConfig\":{\"observabilityConfig\":{\"observabilityEnabled\":true,\"sensitiveLoggingEnabled\":${SENSITIVE_LOGGING}}}}}" \
    "Gemini Notebook for business Observability (project-level)"

  # 2. Resolve target engines (Bash 3.2 compatible uppercase conversion)
  TARGET_ENGINES=()
  ENGINE_ID_UPPER=$(printf '%s' "${ENGINE_ID:-}" | tr '[:lower:]' '[:upper:]')
  if [ -n "${ENGINE_ID:-}" ] && [ "$ENGINE_ID_UPPER" != "ALL" ] && [ "$ENGINE_ID_UPPER" != "AUTO" ] && [ "${ENGINE_ID}" != "*" ]; then
    IFS=',' read -ra RAW_ENGINES <<< "${ENGINE_ID}"
    for eng in "${RAW_ENGINES[@]}"; do
      eng_trimmed="$(echo "${eng}" | xargs)"
      [ -n "${eng_trimmed}" ] && TARGET_ENGINES+=("${eng_trimmed}")
    done
  else
    ENGINES_JSON=$(curl -sf \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "X-Goog-User-Project: ${PROJECT_ID}" \
      "${DE_BASE_URL}/v1/projects/${PROJECT_ID}/locations/${GE_LOC}/collections/default_collection/engines" 2>/dev/null || true)
    if [ -n "$ENGINES_JSON" ]; then
      while IFS= read -r eng_id; do
        [ -n "${eng_id}" ] && TARGET_ENGINES+=("${eng_id}")
      done < <(printf '%s' "$ENGINES_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print('\n'.join(e['name'].split('/')[-1] for e in d.get('engines',[]) if e.get('name')))" 2>/dev/null || true)
    fi
  fi

  # 3. Engine-level: Core Assistant observability for each configured engine
  for ENG_ID in "${TARGET_ENGINES[@]+"${TARGET_ENGINES[@]}"}"; do
    patch_json \
      "${DE_BASE_URL}/v1alpha/projects/${PROJECT_ID}/locations/${GE_LOC}/collections/default_collection/engines/${ENG_ID}?updateMask=observabilityConfig" \
      "{\"observabilityConfig\":{\"observabilityEnabled\":true,\"sensitiveLoggingEnabled\":${SENSITIVE_LOGGING}}}" \
      "Gemini Enterprise Core Assistant Observability (engine: ${ENG_ID})"

    # 4. Optional: Individual agent-level observability (Workflow Builder & Deep Research agents)
    if [ "$ENABLE_AGENT_OBS" = "true" ]; then
      echo "  🔍 Enabling agent-level observability for engine '${ENG_ID}'..."
      AGENTS_JSON=$(curl -sf \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "X-Goog-User-Project: ${PROJECT_ID}" \
        "${DE_BASE_URL}/v1alpha/projects/${PROJECT_ID}/locations/${GE_LOC}/collections/default_collection/engines/${ENG_ID}/assistants/default_assistant/agents?pageSize=1000" 2>/dev/null || true)
      if [ -n "$AGENTS_JSON" ]; then
        while IFS= read -r agt_name; do
          [ -n "${agt_name}" ] || continue
          patch_json \
            "${DE_BASE_URL}/v1alpha/${agt_name}?updateMask=observabilityConfig" \
            "{\"observabilityConfig\":{\"observabilityEnabled\":true,\"sensitiveLoggingEnabled\":${SENSITIVE_LOGGING}}}" \
            "Agent Observability (${agt_name##*/})"
        done < <(printf '%s' "$AGENTS_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print('\n'.join(a['name'] for a in d.get('agents',[]) if a.get('name')))" 2>/dev/null || true)
      fi
    fi
  done
else
  echo "⚠️ Could not obtain gcloud access token; skipping observability API PATCH calls."
fi

# Sink 1: Admin Activity Agent & Engine Creation Events (matches v1, v1alpha, v1beta, v1main)
SINK_FILTER_1="logName=\"projects/${PROJECT_ID}/logs/cloudaudit.googleapis.com%2Factivity\" AND protoPayload.serviceName=\"discoveryengine.googleapis.com\" AND protoPayload.methodName:(\"AgentService.CreateAgent\" OR \"EngineService.CreateEngine\")"

if gcloud logging sinks describe "${SINK_NAME}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "Updating existing Log Sink '${SINK_NAME}' -> ${RAW_DATASET_ID}..."
  gcloud logging sinks update "${SINK_NAME}" \
    "bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET_ID}" \
    --log-filter="${SINK_FILTER_1}" \
    --project="${PROJECT_ID}" --quiet
else
  echo "Creating Log Sink '${SINK_NAME}' -> ${RAW_DATASET_ID}..."
  gcloud logging sinks create "${SINK_NAME}" \
    "bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET_ID}" \
    --log-filter="${SINK_FILTER_1}" \
    --use-partitioned-tables \
    --project="${PROJECT_ID}"
fi

SINK_SA_1=$(gcloud logging sinks describe "${SINK_NAME}" --project="${PROJECT_ID}" --format='value(writerIdentity)')
grant_dataset_writer_sa "${RAW_DATASET_ID}" "${SINK_SA_1}"

# Sink 2: Real-time User Activity & Data Access Logs
OTEL_CLAUSE=""
if [ "$ENABLE_OTEL_LOGS" = "true" ]; then
  OTEL_CLAUSE="
    OR logName=~\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fgen_ai.*\""
fi

SINK_FILTER_2="logName=\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fgemini_enterprise_user_activity\"
    OR logName=\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fnotebooklm_enterprise_user_activity\"
    OR logName=\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fconnector_activity\"${OTEL_CLAUSE}
    OR (logName=\"projects/${PROJECT_ID}/logs/cloudaudit.googleapis.com%2Fdata_access\" AND protoPayload.serviceName=\"discoveryengine.googleapis.com\" AND protoPayload.methodName:(
      \"AssistantService.Assist\"
      OR \"AssistantService.StreamAssist\"
      OR \"NotebookService.CreateNotebook\"
      OR \"NotebookService.GetNotebook\"
      OR \"NotebookService.InteractSources\"
      OR \"NotebookService.GenerateFreeFormStreamed\"
      OR \"AudioOverviewService.CreateAudioOverview\"
      OR \"SourceService.BatchCreateSources\"
      OR \"SourceService.UploadSourceFile\"
    ))"

if gcloud logging sinks describe "${USAGE_SINK_NAME}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "Updating existing Log Sink '${USAGE_SINK_NAME}' -> ${RAW_DATASET_ID}..."
  gcloud logging sinks update "${USAGE_SINK_NAME}" \
    "bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET_ID}" \
    --log-filter="${SINK_FILTER_2}" \
    --project="${PROJECT_ID}" --quiet
else
  echo "Creating Log Sink '${USAGE_SINK_NAME}' -> ${RAW_DATASET_ID}..."
  gcloud logging sinks create "${USAGE_SINK_NAME}" \
    "bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET_ID}" \
    --log-filter="${SINK_FILTER_2}" \
    --use-partitioned-tables \
    --project="${PROJECT_ID}"
fi

SINK_SA_2=$(gcloud logging sinks describe "${USAGE_SINK_NAME}" --project="${PROJECT_ID}" --format='value(writerIdentity)')
grant_dataset_writer_sa "${RAW_DATASET_ID}" "${SINK_SA_2}"

echo "ℹ️ Reminder: Data Access audit logs require enabling DATA_READ & DATA_WRITE for discoveryengine.googleapis.com in IAM & Admin > Audit Logs."
echo "✅ Log sinks configured."

# Pipeline Service Account IAM Roles (least privilege: dataset-level WRITER on RAW_DATASET_ID)
PROJECT_NUM=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)
if [ -n "$PROJECT_NUM" ]; then
  SVC_ACC="${CUSTOM_SERVICE_ACCOUNT:-${PROJECT_NUM}-compute@developer.gserviceaccount.com}"
  DE_ROLE="${DISCOVERY_ENGINE_ROLE:-roles/discoveryengine.viewer}"
  echo "Configuring pipeline service account IAM roles for: ${SVC_ACC}..."
  for R in "${DE_ROLE}" "roles/bigquery.jobUser"; do
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${SVC_ACC}" \
      --role="${R}" \
      --condition=None --quiet >/dev/null 2>&1 || echo "  ⚠️ Could not auto-grant ${R} to ${SVC_ACC} (requires Project IAM Admin)."
  done
  grant_dataset_writer_sa "${RAW_DATASET_ID}" "serviceAccount:${SVC_ACC}"
  echo "✅ Pipeline service account permissions configured."
fi

# ------------------------------------------------------------------------------
# Section 4: Enriched BigQuery Views (in Consumer Dataset)
# ------------------------------------------------------------------------------
echo ""
echo "🚀 [3/4] Creating 5 Enriched BigQuery Views in '${DATASET_ID}'..."

# View 1: Unified Metrics Leaderboard View
echo "Creating view '${UNIFIED_VIEW_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${DATASET_ID}.${UNIFIED_VIEW_ID}\` AS
SELECT
  SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)] AS agent_id,
  COALESCE(NULLIF(an.display_name, ''), SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)]) AS display_name,
  COALESCE(NULLIF(an.engine_id, ''), REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)'), 'default_engine') AS engine_id,
  an.agent_type,
  SUM(ml.agent_session_count) AS total_sessions,
  MAX(ml.monthly_agent_active_user_count) AS monthly_users,
  MIN(ml.date) AS first_active_date,
  MAX(ml.date) AS last_active_date
FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.${TABLE_ID}\` ml
LEFT JOIN \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\` an
  ON SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)] = an.agent_id
  AND (an.engine_id IS NULL OR REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)') IS NULL OR an.engine_id = REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)'))
GROUP BY agent_id, display_name, engine_id, an.agent_type;
"

# View 2: Daily Agent Session Metrics View (time-series)
echo "Creating view '${DAILY_METRICS_VIEW_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${DATASET_ID}.${DAILY_METRICS_VIEW_ID}\` AS
SELECT
  ml.date,
  SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)] AS agent_id,
  COALESCE(NULLIF(an.display_name, ''), SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)]) AS display_name,
  COALESCE(NULLIF(an.engine_id, ''), REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)'), 'default_engine') AS engine_id,
  an.agent_type,
  ml.agent_session_count,
  ml.monthly_agent_active_user_count
FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.${TABLE_ID}\` ml
LEFT JOIN \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\` an
  ON SPLIT(ml.agent_name, '/')[SAFE_OFFSET(ARRAY_LENGTH(SPLIT(ml.agent_name, '/')) - 1)] = an.agent_id
  AND (an.engine_id IS NULL OR REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)') IS NULL OR an.engine_id = REGEXP_EXTRACT(ml.agent_name, r'engines/([^/]+)'));
"

# View 3: Normalized Daily User Feature Adoption View
# Note: Excludes '<elided>' principals, supports WIF principalSubject fallback,
# normalizes emails to lowercase, fixes two-step requestJson extraction, filters
# non-assistant events from is_chat, and surfaces engine_ids_used & models_used.
echo "Creating view '${USER_VIEW_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${DATASET_ID}.${USER_VIEW_ID}\` AS
WITH data_access_parsed AS (
  SELECT
    timestamp,
    logName,
    LOWER(
      COALESCE(
        NULLIF(JSON_VALUE(pa_str, '$.authenticationInfo.principalEmail'), ''),
        REGEXP_EXTRACT(JSON_VALUE(pa_str, '$.authenticationInfo.principalSubject'), r'([^:/]+@[^/]+)$'),
        NULLIF(REGEXP_REPLACE(JSON_VALUE(pa_str, '$.authenticationInfo.principalSubject'), r'^user:', ''), '')
      )
    ) AS user_email,
    JSON_VALUE(pa_str, '$.serviceName') AS service_name,
    JSON_VALUE(pa_str, '$.methodName') AS method_name,
    JSON_VALUE(pa_str, '$.resourceName') AS resource_name,
    JSON_VALUE(pa_str, '$.requestJson') AS req_json
  FROM (
    SELECT timestamp, logName, TO_JSON_STRING(protopayload_auditlog) AS pa_str
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_data_access\`
  )
),
ge_activity_parsed AS (
  SELECT
    timestamp,
    logName,
    LOWER(
      NULLIF(
        COALESCE(
          JSON_VALUE(jp_str, '$.userIamPrincipal'),
          JSON_VALUE(jp_str, '$.useriamprincipal')
        ),
        ''
      )
    ) AS user_email,
    COALESCE(
      JSON_VALUE(jp_str, '$.methodName'),
      JSON_VALUE(jp_str, '$.methodname')
    ) AS method_name,
    COALESCE(
      JSON_VALUE(jp_str, '$.request.agentsSpec.agentSpecs[0].agentId'),
      JSON_VALUE(jp_str, '$.request.agentsspec.agentspecs[0].agentid'),
      JSON_VALUE(jp_str, '$.response.agentInfo.agent'),
      JSON_VALUE(jp_str, '$.response.agentinfo.agent'),
      JSON_VALUE(jp_str, '$.request.userEvent.agentspaceInfo.agentInfo.agentId'),
      JSON_VALUE(jp_str, '$.request.userevent.agentspaceinfo.agentinfo.agentid')
    ) AS raw_agent_id,
    LOWER(
      COALESCE(
        JSON_VALUE(jp_str, '$.response.agentInfo.coreAssistant'),
        JSON_VALUE(jp_str, '$.response.agentinfo.coreassistant'),
        JSON_VALUE(jp_str, '$.response.agent_info.core_assistant')
      )
    ) AS core_assistant_flag,
    COALESCE(
      REGEXP_EXTRACT(JSON_VALUE(jp_str, '$.request.name'), r'engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(jp_str, '$.response.agentInfo.agent'), r'engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(jp_str, '$.response.agentinfo.agent'), r'engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(jp_str, '$.response.agentInfo.spiffeId'), r'engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(jp_str, '$.response.agentinfo.spiffeid'), r'engines/([^/]+)')
    ) AS engine_id,
    NULLIF(
      COALESCE(
        JSON_VALUE(jp_str, '$.response.modelInfo.model'),
        JSON_VALUE(jp_str, '$.response.modelinfo.model'),
        JSON_VALUE(jp_str, '$.response.model_info.model')
      ),
      ''
    ) AS model_used
  FROM (
    SELECT timestamp, logName, TO_JSON_STRING(jsonPayload) AS jp_str
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\`
  )
),
normalized_logs AS (
  -- 1. Cloud Audit Data Access logs
  SELECT
    user_email,
    DATE(timestamp) AS activity_date,
    (
      service_name = 'discoveryengine.googleapis.com'
      AND method_name LIKE '%AssistantService%'
      AND (
        LOWER(COALESCE(
          JSON_VALUE(req_json, '$.agent_info.core_assistant'),
          JSON_VALUE(req_json, '$.agentInfo.coreAssistant')
        )) = 'true'
        OR (
          COALESCE(
            JSON_VALUE(req_json, '$.agent_info.agent'),
            JSON_VALUE(req_json, '$.agentInfo.agent'),
            JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
            JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
          ) IS NULL
          AND JSON_QUERY(req_json, '$.agents_spec') IS NULL
          AND JSON_QUERY(req_json, '$.agentsSpec') IS NULL
        )
        OR COALESCE(
          JSON_VALUE(req_json, '$.agent_info.agent'),
          JSON_VALUE(req_json, '$.agentInfo.agent'),
          JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
          JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
        ) IN ('workflow_summary_agent', 'default_assistant')
      )
    ) AS is_chat,
    (
      service_name = 'discoveryengine.googleapis.com'
      AND method_name LIKE '%AssistantService%'
      AND COALESCE(
        JSON_VALUE(req_json, '$.agent_info.agent'),
        JSON_VALUE(req_json, '$.agentInfo.agent'),
        JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
        JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
      ) IS NOT NULL
      AND REGEXP_EXTRACT(
        COALESCE(
          JSON_VALUE(req_json, '$.agent_info.agent'),
          JSON_VALUE(req_json, '$.agentInfo.agent'),
          JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
          JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
        ),
        r'([^/]+)$'
      ) NOT IN ('workflow_summary_agent', 'default_assistant')
    ) AS is_agent,
    (
      logName LIKE '%notebooklm%'
      OR method_name LIKE '%NotebookService%'
      OR method_name LIKE '%SourceService%'
      OR method_name LIKE '%AudioOverviewService%'
    ) AS is_nblm,
    IF(
      REGEXP_EXTRACT(
        COALESCE(
          JSON_VALUE(req_json, '$.agent_info.agent'),
          JSON_VALUE(req_json, '$.agentInfo.agent'),
          JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
          JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
        ),
        r'([^/]+)$'
      ) IN ('workflow_summary_agent', 'default_assistant'),
      NULL,
      REGEXP_EXTRACT(
        COALESCE(
          JSON_VALUE(req_json, '$.agent_info.agent'),
          JSON_VALUE(req_json, '$.agentInfo.agent'),
          JSON_VALUE(req_json, '$.agents_spec.agent_specs[0].agent_id'),
          JSON_VALUE(req_json, '$.agentsSpec.agentSpecs[0].agentId')
        ),
        r'([^/]+)$'
      )
    ) AS agent_id,
    COALESCE(
      REGEXP_EXTRACT(resource_name, r'engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(req_json, '$.name'), r'engines/([^/]+)')
    ) AS engine_id,
    CAST(NULL AS STRING) AS model_used
  FROM data_access_parsed
  WHERE user_email IS NOT NULL AND user_email != '<elided>'

  UNION ALL

  -- 2. Gemini Enterprise usage audit logs (filter to Assistant/agent events so Search/UserEvent/Admin ops don't inflate is_chat)
  SELECT
    user_email,
    DATE(timestamp) AS activity_date,
    (
      (method_name IS NULL OR method_name LIKE '%AssistantService%')
      AND (
        core_assistant_flag = 'true'
        OR raw_agent_id IS NULL
        OR REGEXP_EXTRACT(raw_agent_id, r'([^/]+)$') IN ('workflow_summary_agent', 'default_assistant')
      )
    ) AS is_chat,
    (
      raw_agent_id IS NOT NULL
      AND COALESCE(core_assistant_flag, 'false') != 'true'
      AND REGEXP_EXTRACT(raw_agent_id, r'([^/]+)$') NOT IN ('workflow_summary_agent', 'default_assistant')
    ) AS is_agent,
    (logName LIKE '%notebooklm%') AS is_nblm,
    IF(
      COALESCE(core_assistant_flag, 'false') = 'true'
        OR REGEXP_EXTRACT(raw_agent_id, r'([^/]+)$') IN ('workflow_summary_agent', 'default_assistant'),
      NULL,
      REGEXP_EXTRACT(raw_agent_id, r'([^/]+)$')
    ) AS agent_id,
    engine_id,
    model_used
  FROM ge_activity_parsed
  WHERE user_email IS NOT NULL
    AND user_email != '<elided>'
    AND (method_name IS NULL OR method_name LIKE '%AssistantService%' OR raw_agent_id IS NOT NULL)

  UNION ALL

  -- 3. Gemini Notebook for business usage audit logs (project-scoped, no engine_id)
  SELECT
    LOWER(
      NULLIF(
        COALESCE(
          JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.userIamPrincipal'),
          JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.useriamprincipal')
        ),
        ''
      )
    ) AS user_email,
    DATE(timestamp) AS activity_date,
    FALSE AS is_chat,
    FALSE AS is_agent,
    TRUE AS is_nblm,
    CAST(NULL AS STRING) AS agent_id,
    CAST(NULL AS STRING) AS engine_id,
    CAST(NULL AS STRING) AS model_used
  FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_notebooklm_enterprise_user_activity\`
  WHERE NULLIF(
    COALESCE(
      JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.userIamPrincipal'),
      JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.useriamprincipal')
    ),
    ''
  ) IS NOT NULL
    AND LOWER(
      COALESCE(
        JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.userIamPrincipal'),
        JSON_VALUE(TO_JSON_STRING(jsonPayload), '$.useriamprincipal')
      )
    ) != '<elided>'
)
SELECT
  user_email,
  activity_date,
  LOGICAL_OR(is_chat) AS used_chat,
  LOGICAL_OR(is_agent) AS used_agents,
  LOGICAL_OR(is_nblm) AS used_notebooklm,
  ARRAY_AGG(DISTINCT agent_id IGNORE NULLS) AS agent_ids_used,
  ARRAY_AGG(DISTINCT engine_id IGNORE NULLS) AS engine_ids_used,
  ARRAY_AGG(DISTINCT model_used IGNORE NULLS) AS models_used
FROM normalized_logs
WHERE is_chat OR is_agent OR is_nblm
GROUP BY user_email, activity_date;
"

# View 4: Master Feature Adoption Summary View (project-wide, 1 row per date)
echo "Creating view '${SUMMARY_VIEW_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${DATASET_ID}.${SUMMARY_VIEW_ID}\` AS
WITH daily_user_flags AS (
  SELECT
    activity_date,
    user_email,
    used_chat AS chat,
    used_notebooklm AS nblm,
    used_agents AS agents
  FROM \`${PROJECT_ID}.${DATASET_ID}.${USER_VIEW_ID}\`
),
daily_agent_counts AS (
  SELECT
    activity_date,
    COUNT(DISTINCT agent_id) AS distinct_agents_used
  FROM \`${PROJECT_ID}.${DATASET_ID}.${USER_VIEW_ID}\`,
  UNNEST(agent_ids_used) AS agent_id
  GROUP BY activity_date
),
daily_totals AS (
  SELECT
    u.activity_date,
    COUNT(DISTINCT u.user_email) AS total_active_users,
    COUNTIF(u.chat) AS chat_users,
    COUNTIF(u.nblm) AS notebooklm_users,
    COUNTIF(u.agents) AS agent_users,
    COALESCE(MAX(a.distinct_agents_used), 0) AS distinct_agents_used,
    COUNTIF(u.chat AND u.nblm) AS chat_and_notebooklm_users,
    COUNTIF(u.chat AND u.agents) AS chat_and_agents_users,
    COUNTIF(u.nblm AND u.agents) AS notebooklm_and_agents_users,
    COUNTIF(u.chat AND u.nblm AND u.agents) AS all_three_users
  FROM daily_user_flags u
  LEFT JOIN daily_agent_counts a ON u.activity_date = a.activity_date
  GROUP BY u.activity_date
)
SELECT
  activity_date AS time_period,
  total_active_users,
  chat_users,
  ROUND(chat_users * 100.0 / NULLIF(total_active_users, 0), 2) AS chat_pct,
  notebooklm_users,
  ROUND(notebooklm_users * 100.0 / NULLIF(total_active_users, 0), 2) AS notebooklm_pct,
  agent_users,
  ROUND(agent_users * 100.0 / NULLIF(total_active_users, 0), 2) AS agent_pct,
  distinct_agents_used,
  chat_and_notebooklm_users,
  ROUND(chat_and_notebooklm_users * 100.0 / NULLIF(total_active_users, 0), 2) AS chat_and_notebooklm_pct,
  chat_and_agents_users,
  ROUND(chat_and_agents_users * 100.0 / NULLIF(total_active_users, 0), 2) AS chat_and_agents_pct,
  notebooklm_and_agents_users,
  ROUND(notebooklm_and_agents_users * 100.0 / NULLIF(total_active_users, 0), 2) AS notebooklm_and_agents_pct,
  all_three_users,
  ROUND(all_three_users * 100.0 / NULLIF(total_active_users, 0), 2) AS all_three_pct
FROM daily_totals;
"

# View 5: Agent Creators & Governance View
# Unions backfilled historical_creators with real-time Sink 1 (cloudaudit_googleapis_com_activity)
# so newly created agents get creator attribution automatically.
echo "Creating view '${CREATORS_VIEW_ID}'..."
bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false "
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${DATASET_ID}.${CREATORS_VIEW_ID}\` AS
WITH realtime_creators AS (
  SELECT
    timestamp,
    LOWER(
      COALESCE(
        NULLIF(JSON_VALUE(pa_str, '$.authenticationInfo.principalEmail'), ''),
        REGEXP_EXTRACT(JSON_VALUE(pa_str, '$.authenticationInfo.principalSubject'), r'([^:/]+@[^/]+)$'),
        NULLIF(REGEXP_REPLACE(JSON_VALUE(pa_str, '$.authenticationInfo.principalSubject'), r'^user:', ''), '')
      )
    ) AS creator_email,
    COALESCE(
      REGEXP_EXTRACT(JSON_VALUE(req_json, '$.agent.name'), r'/agents/([^/]+)'),
      NULLIF(JSON_VALUE(req_json, '$.agentId'), ''),
      NULLIF(JSON_VALUE(req_json, '$.agent_id'), ''),
      REGEXP_EXTRACT(JSON_VALUE(resp_json, '$.name'), r'/agents/([^/]+)'),
      REGEXP_EXTRACT(resource_name, r'/agents/([^/]+)')
    ) AS agent_id,
    COALESCE(
      REGEXP_EXTRACT(JSON_VALUE(req_json, '$.agent.name'), r'/engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(req_json, '$.parent'), r'/engines/([^/]+)'),
      REGEXP_EXTRACT(JSON_VALUE(resp_json, '$.name'), r'/engines/([^/]+)'),
      REGEXP_EXTRACT(resource_name, r'/engines/([^/]+)'),
      'default_engine'
    ) AS engine_id,
    COALESCE(
      NULLIF(JSON_VALUE(req_json, '$.agent.displayName'), ''),
      NULLIF(JSON_VALUE(req_json, '$.agent.display_name'), ''),
      NULLIF(JSON_VALUE(resp_json, '$.displayName'), ''),
      NULLIF(JSON_VALUE(resp_json, '$.agent.displayName'), '')
    ) AS display_name,
    COALESCE(
      NULLIF(JSON_VALUE(req_json, '$.agent.definitionCase'), ''),
      NULLIF(JSON_VALUE(req_json, '$.agent.definition_case'), ''),
      NULLIF(JSON_VALUE(resp_json, '$.definitionCase'), ''),
      NULLIF(JSON_VALUE(resp_json, '$.definition_case'), '')
    ) AS definition_case
  FROM (
    SELECT
      timestamp,
      TO_JSON_STRING(protopayload_auditlog) AS pa_str,
      JSON_VALUE(TO_JSON_STRING(protopayload_auditlog), '$.methodName') AS method_name,
      JSON_VALUE(TO_JSON_STRING(protopayload_auditlog), '$.resourceName') AS resource_name,
      JSON_VALUE(TO_JSON_STRING(protopayload_auditlog), '$.requestJson') AS req_json,
      JSON_VALUE(TO_JSON_STRING(protopayload_auditlog), '$.responseJson') AS resp_json
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.cloudaudit_googleapis_com_activity\`
  )
  WHERE method_name LIKE '%CreateAgent%'
),
all_creators AS (
  SELECT
    timestamp,
    LOWER(creator_email) AS creator_email,
    agent_id,
    engine_id,
    display_name,
    definition_case
  FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.historical_creators\`
  UNION ALL
  SELECT
    timestamp,
    creator_email,
    agent_id,
    engine_id,
    display_name,
    definition_case
  FROM realtime_creators
  WHERE agent_id IS NOT NULL AND agent_id != 'default_assistant'
),
dedup_creators AS (
  SELECT *
  FROM all_creators
  WHERE agent_id IS NOT NULL
  QUALIFY ROW_NUMBER() OVER (PARTITION BY agent_id ORDER BY timestamp ASC) = 1
)
SELECT
  COALESCE(NULLIF(hc.creator_email, ''), 'Unknown') AS creator_email,
  COALESCE(an.create_time, hc.timestamp) AS creation_time,
  an.create_time,
  an.update_time,
  COALESCE(an.agent_id, hc.agent_id) AS agent_id,
  COALESCE(NULLIF(an.engine_id, ''), NULLIF(hc.engine_id, ''), 'default_engine') AS engine_id,
  COALESCE(NULLIF(an.display_name, ''), NULLIF(hc.display_name, ''), an.agent_id, hc.agent_id) AS display_name,
  an.agent_type,
  an.state,
  hc.definition_case,
  an.description,
  an.system_instructions,
  an.connector_ids,
  an.connector_types,
  an.datastore_ids,
  an.datastore_names,
  an.sub_agents
FROM dedup_creators hc
FULL OUTER JOIN \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\` an
  ON hc.agent_id = an.agent_id;
"

echo "✅ All 5 BigQuery views created in '${DATASET_ID}'."

# ------------------------------------------------------------------------------
# Section 5: Authorize Consumer Views on RAW Dataset
# ------------------------------------------------------------------------------
echo ""
echo "🚀 [4/4] Authorizing consumer views against '${RAW_DATASET_ID}'..."

if [ "$RAW_DATASET_ID" != "$DATASET_ID" ]; then
  TMP_RAW_ACL=$(mktemp /tmp/bq_raw_acl.XXXXXX.json)
  bq show --format=prettyjson "${PROJECT_ID}:${RAW_DATASET_ID}" > "$TMP_RAW_ACL"
  python3 - "$TMP_RAW_ACL" "$PROJECT_ID" "$DATASET_ID" \
    "$UNIFIED_VIEW_ID" "$DAILY_METRICS_VIEW_ID" "$USER_VIEW_ID" "$SUMMARY_VIEW_ID" "$CREATORS_VIEW_ID" <<'PY'
import json, sys
path, project, consumer_ds, *views = sys.argv[1:]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
access = data.setdefault("access", [])
for v in views:
    spec = {"projectId": project, "datasetId": consumer_ds, "tableId": v}
    if not any(entry.get("view") == spec for entry in access):
        access.append({"view": spec})
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f)
PY
  bq update --source "$TMP_RAW_ACL" "${PROJECT_ID}:${RAW_DATASET_ID}" >/dev/null
  rm -f "$TMP_RAW_ACL"
  echo "✅ Authorized 5 views in '${DATASET_ID}' to query '${RAW_DATASET_ID}'."
  echo "ℹ️ Grant end users roles/bigquery.dataViewer ONLY on '${DATASET_ID}' (never on '${RAW_DATASET_ID}')."
else
  echo "ℹ️ Skipping authorized view registration because RAW_DATASET_ID == DATASET_ID."
fi

echo ""
echo "🎉 Infrastructure provisioning complete! Consumer dataset: '${DATASET_ID}', Raw dataset: '${RAW_DATASET_ID}'."
