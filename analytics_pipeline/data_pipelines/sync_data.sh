#!/bin/bash
# ==============================================================================
# Script Name: sync_data.sh
# Directory:   analytics_pipeline/data_pipelines/
#
# Overview:
#   Fast incremental synchronization script for Gemini Enterprise analytics.
#   Refreshes live agent metadata (via MERGE, preserving deleted agents),
#   reconciles display names (deduplicated by latest timestamp), and triggers
#   session metrics exports without re-scanning Cloud Logging.
#
# Usage:
#   cd analytics_pipeline
#   ./data_pipelines/sync_data.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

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
  echo "❌ Error: .env file not found."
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

if [ -f "$PARENT_DIR/.venv/bin/python" ]; then
  PYTHON_EXEC="$PARENT_DIR/.venv/bin/python"
elif [ -f "$PARENT_DIR/../.venv/bin/python" ]; then
  PYTHON_EXEC="$PARENT_DIR/../.venv/bin/python"
elif command -v uv >/dev/null 2>&1; then
  PYTHON_EXEC="uv run python"
else
  PYTHON_EXEC="python3"
fi

echo "=============================================================================="
echo "🚀 Running Periodic Gemini Enterprise Analytics Sync"
echo "Project: $PROJECT_ID | Raw Dataset: $RAW_DATASET_ID | Views: $DATASET_ID"
echo "=============================================================================="

echo ""
echo "🚀 [1/3] Fetching live agent metadata from Discovery Engine API..."
( cd "$PARENT_DIR" && $PYTHON_EXEC data_pipelines/fetch_agent_names.py )

echo ""
echo "🚀 [2/3] Synchronizing agent names from user activity logs in BigQuery..."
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
echo "✅ Agent names synchronized."

echo ""
echo "🚀 [3/3] Exporting session metrics to BigQuery..."
( cd "$PARENT_DIR" && $PYTHON_EXEC data_pipelines/metrics_to_bq.py )

echo ""
echo "🎉 Periodic data synchronization complete!"
