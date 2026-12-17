#!/bin/bash
# ==============================================================================
# Script Name: teardown_infra.sh
# Description:
#   Clean-up and teardown script for Gemini Enterprise Analytics.
#   Safely removes provisioned cloud infrastructure:
#     1. Cloud Logging Sinks (gemini_agent_creators, gemini_usage_activity_sink)
#     2. Cloud Function (2nd gen) & Cloud Scheduler Job
#     3. BigQuery Consumer Dataset (DATASET_ID) & Raw Dataset (RAW_DATASET_ID)
#     4. Local staging/temporary files
#
# Usage:
#   ./infra_setup/teardown_infra.sh          # Interactive mode (asks confirmation)
#   ./infra_setup/teardown_infra.sh --force  # Non-interactive mode
# ==============================================================================

set -euo pipefail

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
  echo "⚠️ Warning: .env file not found. Falling back to active environment variables."
fi

if [ -z "${PROJECT_ID:-}" ]; then
  echo "❌ Error: PROJECT_ID is not set in analytics_pipeline/.env."
  exit 1
fi

if [ -z "${DATASET_ID:-}" ]; then
  echo "❌ Error: DATASET_ID is not set in analytics_pipeline/.env."
  exit 1
fi

RAW_DATASET_ID="${RAW_DATASET_ID:-${DATASET_ID}_raw}"
SINK_NAME="${SINK_NAME:-gemini_agent_creators}"
USAGE_SINK_NAME="${USAGE_SINK_NAME:-gemini_usage_activity_sink}"
FUNCTION_NAME="ge-analytics-nightly-sync"
JOB_NAME="ge-analytics-nightly-trigger"

FN_REGION="${BQ_LOCATION:-us-central1}"
if [ "$FN_REGION" = "US" ] || [ "$FN_REGION" = "us" ]; then
  FN_REGION="us-central1"
elif [ "$FN_REGION" = "EU" ] || [ "$FN_REGION" = "eu" ]; then
  FN_REGION="europe-west1"
fi

echo "=============================================================================="
echo "⚠️  GEMINI ENTERPRISE ANALYTICS - INFRASTRUCTURE TEARDOWN"
echo "=============================================================================="
echo "Project ID:       $PROJECT_ID"
echo "Consumer Dataset: $DATASET_ID"
echo "Raw Dataset:      $RAW_DATASET_ID"
echo "Sinks:            $SINK_NAME, $USAGE_SINK_NAME"
echo "Cloud Function:   $FUNCTION_NAME ($FN_REGION)"
echo "Cloud Scheduler:  $JOB_NAME ($FN_REGION)"
echo "=============================================================================="
echo ""

if [ "${1:-}" != "--force" ] && [ "${1:-}" != "-f" ]; then
  read -r -p "⚠️  Are you sure you want to PERMANENTLY DELETE datasets '${DATASET_ID}', '${RAW_DATASET_ID}', sinks, function, and scheduler in '$PROJECT_ID'? (y/N): " CONFIRM
  if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "🛑 Teardown aborted by user. No resources were deleted."
    exit 0
  fi
  echo ""
fi

echo "🚀 Starting resource teardown..."
echo ""

echo "🗑️  [1/4] Removing Cloud Logging Sinks..."
for S in "$SINK_NAME" "$USAGE_SINK_NAME"; do
  if gcloud logging sinks describe "$S" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    gcloud logging sinks delete "$S" --project="${PROJECT_ID}" --quiet
    echo "  ✅ [Deleted] Cloud Logging Sink: $S"
  else
    echo "  ℹ️ [Not Found] Cloud Logging Sink '$S'."
  fi
done

echo ""
echo "🗑️  [2/4] Removing Cloud Function & Cloud Scheduler Job..."
if gcloud scheduler jobs describe "${JOB_NAME}" --location="${FN_REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud scheduler jobs delete "${JOB_NAME}" --location="${FN_REGION}" --project="${PROJECT_ID}" --quiet
  echo "  ✅ [Deleted] Cloud Scheduler Job: ${JOB_NAME} (${FN_REGION})"
else
  echo "  ℹ️ [Not Found] Cloud Scheduler Job '${JOB_NAME}'."
fi

if gcloud functions describe "${FUNCTION_NAME}" --region="${FN_REGION}" --project="${PROJECT_ID}" --gen2 >/dev/null 2>&1; then
  gcloud functions delete "${FUNCTION_NAME}" --region="${FN_REGION}" --project="${PROJECT_ID}" --gen2 --quiet
  echo "  ✅ [Deleted] Cloud Function: ${FUNCTION_NAME} (${FN_REGION})"
else
  echo "  ℹ️ [Not Found] Cloud Function '${FUNCTION_NAME}'."
fi

echo ""
echo "🗑️  [3/4] Removing BigQuery Datasets, Tables, and Views..."
for DS in "$DATASET_ID" "$RAW_DATASET_ID"; do
  if bq show "${PROJECT_ID}:${DS}" >/dev/null 2>&1; then
    bq rm -r -f -d "${PROJECT_ID}:${DS}"
    echo "  ✅ [Deleted] BigQuery Dataset: ${PROJECT_ID}:${DS}"
  else
    echo "  ℹ️ [Not Found] BigQuery Dataset '${PROJECT_ID}:${DS}'."
  fi
done

echo ""
echo "🧹 [4/4] Cleaning Local Temporary Staging Files..."
rm -f /tmp/raw_creator_logs_*.json /tmp/historical_creators_*.jsonl \
      /tmp/raw_user_activity_*.json /tmp/historical_user_activity_*.jsonl \
      /tmp/raw_nblm_activity_*.json /tmp/historical_nblm_activity_*.jsonl \
      /tmp/agent_names_*.jsonl /tmp/ge_sync_stage.*.log \
      /tmp/bq_acl.*.json /tmp/bq_raw_acl.*.json /tmp/de_patch.*.json 2>/dev/null || true
echo "  ✅ [Cleaned] Temporary local staging files removed."

echo ""
echo "=============================================================================="
echo "🎉 TEARDOWN COMPLETE!"
echo "=============================================================================="
