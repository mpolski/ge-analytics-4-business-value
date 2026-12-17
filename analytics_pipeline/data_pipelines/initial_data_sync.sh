#!/bin/bash
# ==============================================================================
# Script Name: initial_data_sync.sh
# Directory:   analytics_pipeline/data_pipelines/
#
# Overview:
#   Idempotent initial data ingestion and historical backfill pipeline for
#   Gemini Enterprise and Gemini Notebook for business analytics.
#   Writes all base/log tables into the restricted RAW dataset
#   (RAW_DATASET_ID, default <DATASET_ID>_raw).
#
# Stages (4 Sequential):
#   1. [Stage 1/4] Live Agent Metadata Extraction (`fetch_agent_names.py`)
#   2. [Stage 2/4] Historical Creator Attribution Backfill (Admin Activity logs)
#   3. [Stage 3/4] Historical User Activity Backfill (Data Access, Gemini
#                  Enterprise user activity, AND Gemini Notebook for business
#                  user activity — deduplicated via staging + MERGE)
#   4. [Stage 4/4] Agent Directory Reconciliation & Session Metrics Export
#                  (`metrics_to_bq.py`, up to 180-day `startDate` window)
#
# Prerequisites:
#   - `jq`, `gcloud` SDK, `bq` CLI, and `python3` installed and authenticated.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "=============================================================================="
echo "🌟 Gemini Enterprise Analytics - Initial Data Ingestion & Backfill"
echo "=============================================================================="

if ! command -v jq >/dev/null 2>&1; then
  echo "❌ Error: 'jq' is not installed (macOS: brew install jq | Debian/Ubuntu: sudo apt-get install -y jq)."
  exit 1
fi

if [ -f "$PARENT_DIR/.env" ]; then
  echo "🔍 Loading environment variables from .env..."
  set -a
  source "$PARENT_DIR/.env"
  set +a
elif [ -f .env ]; then
  echo "🔍 Loading environment variables from .env..."
  set -a
  source .env
  set +a
else
  echo "❌ Error: .env file not found. Create analytics_pipeline/.env from .env_template."
  exit 1
fi

if [ -z "${PROJECT_ID:-}" ] || [ -z "${ENGINE_ID:-}" ] || [ -z "${DATASET_ID:-}" ]; then
  echo "❌ Error: PROJECT_ID, ENGINE_ID, and DATASET_ID must be set in .env."
  exit 1
fi

RAW_DATASET_ID="${RAW_DATASET_ID:-${DATASET_ID}_raw}"
BQ_LOC_ARGS=()
if [ -n "${BQ_LOCATION:-}" ]; then
  BQ_LOC_ARGS+=("--location=${BQ_LOCATION}")
fi

LOG_LIMIT="${LOG_READ_LIMIT:-10000}"
CREATOR_LIMIT="${CREATOR_LOG_READ_LIMIT:-2500}"

if [ -f "$PARENT_DIR/.venv/bin/python" ]; then
  PYTHON_EXEC="$PARENT_DIR/.venv/bin/python"
elif [ -f "$PARENT_DIR/../.venv/bin/python" ]; then
  PYTHON_EXEC="$PARENT_DIR/../.venv/bin/python"
elif command -v uv >/dev/null 2>&1; then
  PYTHON_EXEC="uv run python"
else
  PYTHON_EXEC="python3"
fi

echo "Project ID:       $PROJECT_ID"
echo "Engine ID:        $ENGINE_ID"
echo "Consumer Dataset: $DATASET_ID"
echo "Raw Dataset:      $RAW_DATASET_ID"
echo "Python Exec:      $PYTHON_EXEC"
echo "=============================================================================="

# Pre-flight IAM check
echo "🔍 [Pre-flight] Verifying Google Cloud IAM permissions on '$PROJECT_ID'..."
REQUIRED_PERMS=(
  "serviceusage.services.use"
  "discoveryengine.engines.list"
  "logging.logEntries.list"
  "bigquery.tables.create"
  "bigquery.jobs.create"
)
PERM_CSV=$(IFS=,; echo "${REQUIRED_PERMS[*]}")
GRANTED_PERMS=$(gcloud projects test-iam-permissions "$PROJECT_ID" \
  --permissions="$PERM_CSV" \
  --format="value(permissions)" 2>/dev/null || true)

MISSING_PERMS=()
for perm in "${REQUIRED_PERMS[@]}"; do
  if ! echo "$GRANTED_PERMS" | grep -qw "$perm"; then
    MISSING_PERMS+=("$perm")
  fi
done

if [ ${#MISSING_PERMS[@]} -gt 0 ]; then
  echo "⚠️ Warning: Caller may be missing IAM permissions on '$PROJECT_ID':"
  for mp in "${MISSING_PERMS[@]+"${MISSING_PERMS[@]}"}"; do echo "   - $mp"; done
  echo "   Recommended roles: serviceUsageConsumer, discoveryengine.viewer (or agentspaceAdmin), logging.viewer, bigquery.dataEditor, bigquery.jobUser."
else
  echo "✅ IAM permissions verified."
fi
echo ""

# Helper: run a command with spinner
run_stage() {
  local stage_num="$1"
  local stage_title="$2"
  shift 2

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "🚀 [$stage_num] $stage_title"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local log_file
  log_file=$(mktemp /tmp/ge_sync_stage.XXXXXX.log)
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0
  local start_time
  start_time=$(date +%s)

  ( "$@" ) > "$log_file" 2>&1 &
  local pid=$!

  while kill -0 "$pid" 2>/dev/null; do
    local elapsed=$(( $(date +%s) - start_time ))
    local idx=$(( i % 10 ))
    printf "\r  ⏳ [%s] %s (${elapsed}s elapsed)..." "${spin:$idx:1}" "$stage_title"
    i=$((i + 1))
    sleep 0.15
  done

  local exit_code=0
  wait "$pid" || exit_code=$?
  local total_time=$(( $(date +%s) - start_time ))

  if [ $exit_code -eq 0 ]; then
    printf "\r  ✅ [%s] %s (Finished in %ds)               \n" "✓" "$stage_title" "$total_time"
    grep -E "✅|🎉|ℹ️|⚠️|Found|Loading|Success|Triggering|Destination|Loaded|Export|Scanning|Fetching|Merged" "$log_file" | sed 's/^/     /' || true
    rm -f "$log_file"
    echo ""
  else
    printf "\r  ❌ [%s] %s (Failed after %ds)              \n" "✗" "$stage_title" "$total_time"
    echo ""
    echo "--- Stage Output Log ---"
    cat "$log_file"
    echo "------------------------"
    rm -f "$log_file"
    exit $exit_code
  fi
}

# Helper: idempotently MERGE a staged log table into a partitioned log table using (timestamp, insertId)
merge_log_table() {
  local target_tbl="$1"
  local staging_tbl="$2"
  local payload_col="$3"
  local jsonl_file="$4"

  # Clone target table schema (empty) into staging via LIKE so STRUCT types always match
  bq query --project_id="${PROJECT_ID}" "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" --use_legacy_sql=false "
  CREATE OR REPLACE TABLE \`${PROJECT_ID}.${RAW_DATASET_ID}.${staging_tbl}\`
  LIKE \`${PROJECT_ID}.${RAW_DATASET_ID}.${target_tbl}\`;
  "

  bq load \
    --project_id="${PROJECT_ID}" \
    "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" \
    --source_format=NEWLINE_DELIMITED_JSON \
    --ignore_unknown_values \
    --max_bad_records=1000 \
    --replace \
    "${PROJECT_ID}:${RAW_DATASET_ID}.${staging_tbl}" \
    "${jsonl_file}"

  bq query --project_id="${PROJECT_ID}" "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" --use_legacy_sql=false "
  MERGE INTO \`${PROJECT_ID}.${RAW_DATASET_ID}.${target_tbl}\` T
  USING (
    SELECT timestamp, logName, insertId, severity, ${payload_col}
    FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.${staging_tbl}\`
    WHERE timestamp IS NOT NULL
    QUALIFY ROW_NUMBER() OVER (PARTITION BY timestamp, COALESCE(insertId, '') ORDER BY timestamp) = 1
  ) S
  ON T.timestamp = S.timestamp AND COALESCE(T.insertId, '') = COALESCE(S.insertId, '')
  WHEN NOT MATCHED THEN
    INSERT (timestamp, logName, insertId, severity, ${payload_col})
    VALUES (S.timestamp, S.logName, S.insertId, S.severity, S.${payload_col});
  "

  bq rm -f -t "${PROJECT_ID}:${RAW_DATASET_ID}.${staging_tbl}" >/dev/null 2>&1 || true
}

# Stage 1: API Metadata Fetch
stage_fetch_api_metadata() {
  cd "$PARENT_DIR"
  $PYTHON_EXEC data_pipelines/fetch_agent_names.py
}

# Stage 2: Historical Creators Backfill (idempotent MERGE)
stage_backfill_creators() {
  local raw_file="/tmp/raw_creator_logs_$$.json"
  local output_file="/tmp/historical_creators_$$.jsonl"
  local freshness="${BACKFILL_DAYS:-${CREATOR_BACKFILL_DAYS:-90d}}"
  if [[ "$freshness" =~ ^[0-9]+$ ]]; then freshness="${freshness}d"; fi

  local cmd_timeout=()
  if command -v timeout >/dev/null 2>&1; then
    cmd_timeout=(timeout 180s)
  fi

  echo "Scanning Cloud Audit Admin Activity logs for agent creations (past ${freshness}, limit ${CREATOR_LIMIT})..."
  local err_file="/tmp/gcloud_creator_err_$$.log"
  if ! "${cmd_timeout[@]+"${cmd_timeout[@]}"}" gcloud logging read \
    "logName=\"projects/${PROJECT_ID}/logs/cloudaudit.googleapis.com%2Factivity\" AND protoPayload.serviceName=\"discoveryengine.googleapis.com\" AND protoPayload.methodName:(\"AgentService.CreateAgent\" OR \"EngineService.CreateEngine\")" \
    --project="${PROJECT_ID}" \
    --freshness="${freshness}" \
    --format="json" \
    --limit="${CREATOR_LIMIT}" > "${raw_file}" 2> "${err_file}"; then
      echo "⚠️ Notice: Cloud Logging read timed out or returned warnings. Continuing..."
      grep -E "ERROR|Deadline|quota" "${err_file}" 2>/dev/null || true
  fi
  rm -f "${err_file}"

  if [ -s "${raw_file}" ] && [ "$(cat "${raw_file}")" != "[]" ]; then
    local raw_count
    raw_count=$(jq 'length' "${raw_file}" 2>/dev/null || echo "0")
    if [ "$raw_count" -ge "$CREATOR_LIMIT" ]; then
      echo "⚠️ Warning: Returned ${raw_count} creator log entries (hit CREATOR_LOG_READ_LIMIT=${CREATOR_LIMIT}). Older entries may be truncated."
    fi

    $PYTHON_EXEC - "${raw_file}" "${output_file}" <<'PY'
import json, sys

raw_path, out_path = sys.argv[1], sys.argv[2]
with open(raw_path, "r", encoding="utf-8") as f:
    entries = json.load(f)

records = []
for item in entries:
    proto = item.get("protoPayload", {})
    method = proto.get("methodName", "")
    if "CreateAgent" not in method:
        continue
    auth = proto.get("authenticationInfo", {})
    email = auth.get("principalEmail")
    subj = auth.get("principalSubject", "")
    if not email:
        if subj.startswith("user:"):
            email = subj[5:]
        elif "/" in subj:
            email = subj.split("/")[-1]
        else:
            email = subj or "unknown_email"

    req = proto.get("request", {}) or {}
    resp = proto.get("response", {}) or {}
    res_name = proto.get("resourceName", "")

    agent_id = ""
    if isinstance(req.get("agent"), dict) and req["agent"].get("name"):
        agent_id = req["agent"]["name"].split("/")[-1]
    elif req.get("agentId"):
        agent_id = str(req["agentId"])
    elif req.get("agent_id"):
        agent_id = str(req["agent_id"])
    elif resp.get("name") and "/agents/" in resp.get("name"):
        agent_id = resp["name"].split("/agents/")[-1].split("/")[0]
    elif "/agents/" in res_name:
        agent_id = res_name.split("/agents/")[-1].split("/")[0]

    full_path = (
        (req.get("agent") or {}).get("name")
        or req.get("parent")
        or resp.get("name")
        or res_name
        or ""
    )
    engine_id = "default_engine"
    if "/engines/" in full_path:
        engine_id = full_path.split("/engines/")[1].split("/")[0]

    disp_name = (
        (req.get("agent") or {}).get("displayName")
        or resp.get("displayName")
        or (resp.get("agent") or {}).get("displayName")
        or ""
    )
    def_case = (
        (req.get("agent") or {}).get("definitionCase")
        or resp.get("definitionCase")
        or ""
    )

    if agent_id and agent_id != "default_assistant":
        records.append({
            "timestamp": item.get("timestamp"),
            "creator_email": str(email).lower(),
            "agent_id": str(agent_id),
            "engine_id": str(engine_id),
            "display_name": str(disp_name),
            "definition_case": str(def_case),
        })

with open(out_path, "w", encoding="utf-8") as f:
    for r in records:
        f.write(json.dumps(r) + "\n")
PY

    local count
    count=$(wc -l < "${output_file}" | xargs)
    if [ "$count" -gt 0 ]; then
      local staging_id="_staging_creators_$$"
      echo "Staging & merging ${count} historical creator records into ${RAW_DATASET_ID}.historical_creators..."
      bq load \
        --project_id="${PROJECT_ID}" \
        "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" \
        --source_format=NEWLINE_DELIMITED_JSON \
        --schema="timestamp:TIMESTAMP,creator_email:STRING,agent_id:STRING,engine_id:STRING,display_name:STRING,definition_case:STRING" \
        --replace \
        --ignore_unknown_values \
        "${PROJECT_ID}:${RAW_DATASET_ID}.${staging_id}" \
        "${output_file}"

      bq query --project_id="${PROJECT_ID}" "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" --use_legacy_sql=false "
      MERGE INTO \`${PROJECT_ID}.${RAW_DATASET_ID}.historical_creators\` T
      USING (
        SELECT *
        FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.${staging_id}\`
        QUALIFY ROW_NUMBER() OVER (PARTITION BY agent_id ORDER BY timestamp ASC) = 1
      ) S
      ON T.agent_id = S.agent_id
      WHEN MATCHED AND (T.definition_case IS NULL OR T.display_name IS NULL OR T.display_name = '') THEN
        UPDATE SET
          display_name = COALESCE(NULLIF(T.display_name, ''), S.display_name),
          definition_case = COALESCE(NULLIF(T.definition_case, ''), S.definition_case)
      WHEN NOT MATCHED THEN
        INSERT (timestamp, creator_email, agent_id, engine_id, display_name, definition_case)
        VALUES (S.timestamp, S.creator_email, S.agent_id, S.engine_id, S.display_name, S.definition_case);
      "
      bq rm -f -t "${PROJECT_ID}:${RAW_DATASET_ID}.${staging_id}" >/dev/null 2>&1 || true
      echo "✅ Merged ${count} creator records."
    else
      echo "ℹ️ No CreateAgent entries matched in the scanned window."
    fi
  else
    echo "ℹ️ No historical agent creation logs found in past ${freshness}."
  fi

  rm -f "${raw_file}" "${output_file}"
}

# Stage 3: Historical User Activity Backfill (Data Access + GE + Gemini Notebook for business)
stage_backfill_user_activity() {
  local raw_file="/tmp/raw_user_activity_$$.json"
  local output_file="/tmp/historical_user_activity_$$.jsonl"
  local freshness="${BACKFILL_DAYS:-${ACTIVITY_BACKFILL_DAYS:-90d}}"
  if [[ "$freshness" =~ ^[0-9]+$ ]]; then freshness="${freshness}d"; fi

  local cmd_timeout=()
  if command -v timeout >/dev/null 2>&1; then
    cmd_timeout=(timeout 180s)
  fi

  # Part A: Data Access Logs
  echo "Fetching historical Data Access audit logs (past ${freshness}, limit ${LOG_LIMIT})..."
  local err_file_a="/tmp/gcloud_data_access_err_$$.log"
  if ! "${cmd_timeout[@]+"${cmd_timeout[@]}"}" gcloud logging read \
    "logName=\"projects/${PROJECT_ID}/logs/cloudaudit.googleapis.com%2Fdata_access\" AND protoPayload.serviceName=\"discoveryengine.googleapis.com\"" \
    --project="${PROJECT_ID}" \
    --freshness="${freshness}" \
    --format="json" \
    --limit="${LOG_LIMIT}" > "${raw_file}" 2> "${err_file_a}"; then
      echo "⚠️ Notice: Data Access log read timed out or encountered warnings. Continuing..."
      grep -E "ERROR|Deadline|quota" "${err_file_a}" 2>/dev/null || true
  fi
  rm -f "${err_file_a}"

  if [ -s "${raw_file}" ] && [ "$(cat "${raw_file}")" != "[]" ]; then
    jq -c '.[]? | {
      timestamp: .timestamp,
      logName: .logName,
      insertId: .insertId,
      severity: .severity,
      protopayload_auditlog: {
        serviceName: .protoPayload.serviceName,
        methodName: .protoPayload.methodName,
        resourceName: .protoPayload.resourceName,
        authenticationInfo: {
          principalEmail: .protoPayload.authenticationInfo.principalEmail,
          principalSubject: .protoPayload.authenticationInfo.principalSubject
        },
        requestJson: (if .protoPayload.request then (.protoPayload.request | tojson) else null end),
        responseJson: null
      }
    }' "${raw_file}" > "${output_file}"

    local count
    count=$(wc -l < "${output_file}" | xargs)
    [ "$count" -ge "$LOG_LIMIT" ] && echo "⚠️ Warning: Data Access backfill hit LOG_READ_LIMIT=${LOG_LIMIT}; older entries may be truncated."
    if [ "$count" -gt 0 ]; then
      merge_log_table "cloudaudit_googleapis_com_data_access" "_staging_da_$$" "protopayload_auditlog" "${output_file}"
      echo "✅ Merged ${count} Data Access records (deduplicated)."
    fi
  fi
  rm -f "${raw_file}" "${output_file}"

  # Part B: Gemini Enterprise User Activity Logs
  echo "Fetching historical Gemini Enterprise user activity logs (past ${freshness}, limit ${LOG_LIMIT})..."
  local err_file_b="/tmp/gcloud_user_activity_err_$$.log"
  if ! "${cmd_timeout[@]+"${cmd_timeout[@]}"}" gcloud logging read \
    "logName=\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fgemini_enterprise_user_activity\"" \
    --project="${PROJECT_ID}" \
    --freshness="${freshness}" \
    --format="json" \
    --limit="${LOG_LIMIT}" > "${raw_file}" 2> "${err_file_b}"; then
      echo "⚠️ Notice: Gemini Enterprise log read timed out or encountered warnings. Continuing..."
      grep -E "ERROR|Deadline|quota" "${err_file_b}" 2>/dev/null || true
  fi
  rm -f "${err_file_b}"

  if [ -s "${raw_file}" ] && [ "$(cat "${raw_file}")" != "[]" ]; then
    jq -c '.[]? | {
      timestamp: .timestamp,
      insertId: .insertId,
      logName: .logName,
      severity: .severity,
      jsonPayload: {
        useriamprincipal: (.jsonPayload.userIamPrincipal // .jsonPayload.useriamprincipal),
        methodname: (.jsonPayload.methodName // .jsonPayload.methodname),
        servicelabel: (.jsonPayload.serviceLabel // .jsonPayload.servicelabel),
        servicetextreply: (.jsonPayload.serviceTextReply // .jsonPayload.servicetextreply),
        request: {
          name: .jsonPayload.request.name,
          userquery: (.jsonPayload.request.userQuery // .jsonPayload.request.userquery),
          agentsspec: (if .jsonPayload.request.agentsSpec then { agentspecs: [.jsonPayload.request.agentsSpec.agentSpecs[]? | { agentid: .agentId }] } else null end)
        },
        response: {
          agentinfo: (if .jsonPayload.response.agentInfo then {
            agent: .jsonPayload.response.agentInfo.agent,
            displayname: .jsonPayload.response.agentInfo.displayName,
            agentkind: .jsonPayload.response.agentInfo.agentKind,
            spiffeid: .jsonPayload.response.agentInfo.spiffeId
          } else null end),
          modelinfo: (if .jsonPayload.response.modelInfo then {
            model: .jsonPayload.response.modelInfo.model,
            requestedmodel: .jsonPayload.response.modelInfo.requestedModel,
            modelselectionmode: .jsonPayload.response.modelInfo.modelSelectionMode
          } else null end)
        }
      }
    }' "${raw_file}" > "${output_file}"

    local count
    count=$(wc -l < "${output_file}" | xargs)
    [ "$count" -ge "$LOG_LIMIT" ] && echo "⚠️ Warning: GE activity backfill hit LOG_READ_LIMIT=${LOG_LIMIT}; older entries may be truncated."
    if [ "$count" -gt 0 ]; then
      merge_log_table "discoveryengine_googleapis_com_gemini_enterprise_user_activity" "_staging_ge_act_$$" "jsonPayload" "${output_file}"
      echo "✅ Merged ${count} Gemini Enterprise user activity records (deduplicated)."
    fi
  fi
  rm -f "${raw_file}" "${output_file}"

  # Part C: Gemini Notebook for business User Activity Logs
  local nblm_raw="/tmp/raw_nblm_activity_$$.json"
  local nblm_out="/tmp/historical_nblm_activity_$$.jsonl"
  echo "Fetching historical Gemini Notebook for business activity logs (past ${freshness}, limit ${LOG_LIMIT})..."
  local err_file_c="/tmp/gcloud_nblm_activity_err_$$.log"
  if ! "${cmd_timeout[@]+"${cmd_timeout[@]}"}" gcloud logging read \
    "logName=\"projects/${PROJECT_ID}/logs/discoveryengine.googleapis.com%2Fnotebooklm_enterprise_user_activity\"" \
    --project="${PROJECT_ID}" \
    --freshness="${freshness}" \
    --format="json" \
    --limit="${LOG_LIMIT}" > "${nblm_raw}" 2> "${err_file_c}"; then
      echo "⚠️ Notice: Gemini Notebook log read timed out or encountered warnings. Continuing..."
      grep -E "ERROR|Deadline|quota" "${err_file_c}" 2>/dev/null || true
  fi
  rm -f "${err_file_c}"

  if [ -s "${nblm_raw}" ] && [ "$(cat "${nblm_raw}")" != "[]" ]; then
    jq -c '.[]? | {
      timestamp: .timestamp,
      insertId: .insertId,
      logName: .logName,
      severity: .severity,
      jsonPayload: {
        useriamprincipal: (.jsonPayload.userIamPrincipal // .jsonPayload.useriamprincipal),
        methodname: (.jsonPayload.methodName // .jsonPayload.methodname),
        servicelabel: (.jsonPayload.serviceLabel // .jsonPayload.servicelabel),
        servicetextreply: (.jsonPayload.serviceTextReply // .jsonPayload.servicetextreply),
        request: {
          userquery: (.jsonPayload.request.userQuery // .jsonPayload.request.userquery),
          name: .jsonPayload.request.name,
          parent: .jsonPayload.request.parent
        },
        response: {
          name: .jsonPayload.response.name,
          title: .jsonPayload.response.title
        }
      }
    }' "${nblm_raw}" > "${nblm_out}"

    local count
    count=$(wc -l < "${nblm_out}" | xargs)
    [ "$count" -ge "$LOG_LIMIT" ] && echo "⚠️ Warning: Notebook activity backfill hit LOG_READ_LIMIT=${LOG_LIMIT}; older entries may be truncated."
    if [ "$count" -gt 0 ]; then
      merge_log_table "discoveryengine_googleapis_com_notebooklm_enterprise_user_activity" "_staging_nblm_act_$$" "jsonPayload" "${nblm_out}"
      echo "✅ Merged ${count} Gemini Notebook for business activity records (deduplicated)."
    fi
  fi
  rm -f "${nblm_raw}" "${nblm_out}"
}

# Stage 4: Sync Names & Export Metrics
stage_sync_names_and_metrics() {
  cd "$PARENT_DIR"

  echo "Synchronizing agent names from user activity logs (deduplicated by latest timestamp)..."
  bq query --project_id="${PROJECT_ID}" "${BQ_LOC_ARGS[@]+"${BQ_LOC_ARGS[@]}"}" --use_legacy_sql=false "
  MERGE INTO \`${PROJECT_ID}.${RAW_DATASET_ID}.agent_names\` T
  USING (
    SELECT
      agent_id,
      display_name,
      engine_id,
      'Agent Designer' AS agent_type
    FROM (
      SELECT
        timestamp,
        REGEXP_EXTRACT(
          COALESCE(
            JSON_VALUE(jp_str, '$.request.agentsSpec.agentSpecs[0].agentId'),
            JSON_VALUE(jp_str, '$.request.agentsspec.agentspecs[0].agentid')
          ),
          r'([^/]+)$'
        ) AS agent_id,
        COALESCE(
          JSON_VALUE(jp_str, '$.response.agentInfo.displayName'),
          JSON_VALUE(jp_str, '$.response.agentinfo.displayname')
        ) AS display_name,
        REGEXP_EXTRACT(
          COALESCE(
            JSON_VALUE(jp_str, '$.request.name'),
            JSON_VALUE(jp_str, '$.response.agentInfo.spiffeId'),
            JSON_VALUE(jp_str, '$.response.agentinfo.spiffeid')
          ),
          r'engines/([^/]+)'
        ) AS engine_id
      FROM (
        SELECT timestamp, TO_JSON_STRING(jsonPayload) AS jp_str
        FROM \`${PROJECT_ID}.${RAW_DATASET_ID}.discoveryengine_googleapis_com_gemini_enterprise_user_activity\`
      )
    )
    WHERE display_name IS NOT NULL
      AND display_name != ''
      AND display_name != '<elided>'
      AND agent_id IS NOT NULL
      AND agent_id NOT IN ('workflow_summary_agent', 'default_assistant')
    QUALIFY ROW_NUMBER() OVER (PARTITION BY agent_id ORDER BY timestamp DESC) = 1
  ) S
  ON T.agent_id = S.agent_id
  WHEN MATCHED AND (T.display_name IS NULL OR T.display_name = '' OR T.display_name = 'My Agent' OR T.display_name = 'Unknown Name') THEN
    UPDATE SET
      T.display_name = S.display_name,
      T.agent_type = COALESCE(NULLIF(T.agent_type, 'Unknown'), S.agent_type),
      T.engine_id = COALESCE(NULLIF(T.engine_id, ''), S.engine_id)
  WHEN NOT MATCHED THEN
    INSERT (agent_id, display_name, engine_id, agent_type)
    VALUES (S.agent_id, S.display_name, S.engine_id, S.agent_type);
  "
  echo "✅ Display names synchronized."

  echo "Triggering Discovery Engine metrics export to BigQuery..."
  local metrics_args=()
  if [ -n "${METRICS_START_DATE:-}" ]; then
    metrics_args+=(--start-date "${METRICS_START_DATE}")
  else
    metrics_args+=(--days "${BACKFILL_DAYS:-90d}")
  fi
  $PYTHON_EXEC data_pipelines/metrics_to_bq.py "${metrics_args[@]}"
}

TOTAL_START=$(date +%s)
BACKFILL_WINDOW="${BACKFILL_DAYS:-90d}"
if [[ "$BACKFILL_WINDOW" =~ ^[0-9]+$ ]]; then BACKFILL_WINDOW="${BACKFILL_WINDOW}d"; fi

run_stage "1/4" "Fetching Live Agent Metadata from Discovery Engine API" stage_fetch_api_metadata
run_stage "2/4" "Backfilling Historical Creators from Admin Activity Logs (${BACKFILL_WINDOW})" stage_backfill_creators
run_stage "3/4" "Backfilling Historical User Activity Logs (${BACKFILL_WINDOW})" stage_backfill_user_activity
run_stage "4/4" "Synchronizing Agent Directory & Triggering BigQuery Metrics Export" stage_sync_names_and_metrics

TOTAL_ELAPSED=$(( $(date +%s) - TOTAL_START ))
echo "=============================================================================="
echo "🎉 Initial Data Ingestion & Backfill completed in ${TOTAL_ELAPSED}s!"
echo "Raw tables: '${RAW_DATASET_ID}' | Consumer views: '${DATASET_ID}'"
echo "=============================================================================="
