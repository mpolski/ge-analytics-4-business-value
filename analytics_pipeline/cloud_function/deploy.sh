#!/bin/bash
# ==============================================================================
# Script Name: deploy.sh
# Description:
#   Deploys the 2nd-gen Cloud Function (`ge-analytics-nightly-sync`) and
#   schedules it to run nightly at 00:00 UTC via Cloud Scheduler.
#   Grants least-privilege dataset-level WRITER on RAW_DATASET_ID (instead of
#   project-level BigQuery Data Editor) and uses a custom `--set-env-vars`
#   delimiter (`^:^`) so comma-separated ENGINE_ID values deploy cleanly.
#
# Usage:
#   ./cloud_function/deploy.sh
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

if [ -z "${PROJECT_ID:-}" ] || [ -z "${DATASET_ID:-}" ] || [ -z "${ENGINE_ID:-}" ]; then
  echo "❌ Error: PROJECT_ID, DATASET_ID, and ENGINE_ID must be set in analytics_pipeline/.env."
  exit 1
fi

RAW_DATASET_ID="${RAW_DATASET_ID:-${DATASET_ID}_raw}"
GE_LOC="${GE_LOCATION:-global}"
BQ_LOC="${BQ_LOCATION:-US}"
DE_ROLE="${DISCOVERY_ENGINE_ROLE:-roles/discoveryengine.viewer}"

FUNCTION_NAME="ge-analytics-nightly-sync"
REGION="${BQ_LOC}"
if [ "$REGION" = "US" ] || [ "$REGION" = "us" ]; then
  REGION="us-central1"
elif [ "$REGION" = "EU" ] || [ "$REGION" = "eu" ]; then
  REGION="europe-west1"
fi

SCHEDULER_JOB_NAME="ge-analytics-nightly-trigger"
CRON_SCHEDULE="0 0 * * *"

echo "=============================================================================="
echo "🚀 DEPLOYING SERVERLESS ANALYTICS SYNC (Cloud Functions 2nd Gen)"
echo "=============================================================================="
echo "Project:          $PROJECT_ID"
echo "Consumer Dataset: $DATASET_ID"
echo "Raw Dataset:      $RAW_DATASET_ID ($BQ_LOC)"
echo "Engine ID:        $ENGINE_ID ($GE_LOC)"
echo "Function:         $FUNCTION_NAME ($REGION, python312)"
echo "Schedule:         $CRON_SCHEDULE ($SCHEDULER_JOB_NAME)"
echo "DE Role:          $DE_ROLE"
echo "=============================================================================="

echo "Checking required Google Cloud APIs..."
gcloud services enable \
  cloudfunctions.googleapis.com \
  cloudscheduler.googleapis.com \
  run.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  --project="$PROJECT_ID" --quiet

PROJECT_NUM=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')
SERVICE_ACCOUNT="${CUSTOM_SERVICE_ACCOUNT:-${PROJECT_NUM}-compute@developer.gserviceaccount.com}"

echo "Configuring IAM permissions for service account: ${SERVICE_ACCOUNT}..."
for ROLE in "roles/cloudbuild.builds.builder" "${DE_ROLE}" "roles/bigquery.jobUser"; do
  echo "  Granting ${ROLE} (project-level)..."
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SERVICE_ACCOUNT}" \
    --role="${ROLE}" \
    --condition=None --quiet >/dev/null 2>&1 || echo "  ⚠️ Could not auto-grant ${ROLE}. Ensure caller has roles/resourcemanager.projectIamAdmin."
done

# Dataset-level WRITER on RAW_DATASET_ID only
TMP_ACL=$(mktemp /tmp/bq_acl.XXXXXX.json)
if bq show --format=prettyjson "${PROJECT_ID}:${RAW_DATASET_ID}" > "$TMP_ACL" 2>/dev/null; then
  python3 - "$TMP_ACL" "$SERVICE_ACCOUNT" <<'PY'
import json, sys
path, email = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
access = data.setdefault("access", [])
if not any(e.get("userByEmail") == email and e.get("role") in ("WRITER", "OWNER", "roles/bigquery.dataEditor") for e in access):
    access.append({"role": "WRITER", "userByEmail": email})
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f)
PY
  if bq update --source "$TMP_ACL" "${PROJECT_ID}:${RAW_DATASET_ID}" >/dev/null 2>&1; then
    echo "  ✅ Granted dataset-level WRITER on ${RAW_DATASET_ID} to ${SERVICE_ACCOUNT}."
  else
    echo "  ⚠️ Could not auto-grant dataset-level WRITER on ${RAW_DATASET_ID}."
  fi
else
  echo "  ⚠️ Dataset ${PROJECT_ID}:${RAW_DATASET_ID} not found. Run setup_infra.sh first."
fi
rm -f "$TMP_ACL"

# 1. Deploy Cloud Function (2nd Gen) — use ^:^ delimiter so comma-separated ENGINE_ID works
ENV_VARS="^:^PROJECT_ID=${PROJECT_ID}:ENGINE_ID=${ENGINE_ID}:DATASET_ID=${DATASET_ID}:RAW_DATASET_ID=${RAW_DATASET_ID}:GE_LOCATION=${GE_LOC}:BQ_LOCATION=${BQ_LOC}"

echo ""
echo "🚀 [1/2] Deploying Cloud Function '$FUNCTION_NAME'..."
gcloud functions deploy "$FUNCTION_NAME" \
  --gen2 \
  --runtime="python312" \
  --region="$REGION" \
  --source="$SCRIPT_DIR" \
  --entry-point="sync_metrics" \
  --trigger-http \
  --no-allow-unauthenticated \
  --service-account="$SERVICE_ACCOUNT" \
  --set-env-vars="$ENV_VARS" \
  --project="$PROJECT_ID" \
  --memory=512MB \
  --timeout=360s \
  --quiet

FUNCTION_URL=$(gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" --format='value(serviceConfig.uri)')
echo "✅ Function deployed: $FUNCTION_URL"

# 2. Configure Cloud Scheduler Job
echo ""
echo "🚀 [2/2] Configuring Cloud Scheduler Job '$SCHEDULER_JOB_NAME'..."
if ! gcloud functions add-invoker-policy-binding "$FUNCTION_NAME" \
  --gen2 \
  --region="$REGION" \
  --member="serviceAccount:${SERVICE_ACCOUNT}" \
  --project="$PROJECT_ID" --quiet >/dev/null 2>&1; then
  echo "  ⚠️ Could not bind invoker role (roles/run.invoker) on ${FUNCTION_NAME} for ${SERVICE_ACCOUNT}. Grant it manually if Scheduler returns HTTP 403."
fi

if gcloud scheduler jobs describe "$SCHEDULER_JOB_NAME" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "ℹ️ Updating existing Cloud Scheduler job..."
  gcloud scheduler jobs update http "$SCHEDULER_JOB_NAME" \
    --location="$REGION" \
    --schedule="$CRON_SCHEDULE" \
    --uri="$FUNCTION_URL" \
    --http-method="POST" \
    --oidc-service-account-email="$SERVICE_ACCOUNT" \
    --oidc-token-audience="$FUNCTION_URL" \
    --project="$PROJECT_ID"
else
  echo "Creating new Cloud Scheduler job..."
  gcloud scheduler jobs create http "$SCHEDULER_JOB_NAME" \
    --location="$REGION" \
    --schedule="$CRON_SCHEDULE" \
    --uri="$FUNCTION_URL" \
    --http-method="POST" \
    --oidc-service-account-email="$SERVICE_ACCOUNT" \
    --oidc-token-audience="$FUNCTION_URL" \
    --project="$PROJECT_ID"
fi

echo ""
echo "=============================================================================="
echo "🎉 DEPLOYMENT COMPLETE!"
echo "Test manually with:"
echo "  gcloud scheduler jobs run $SCHEDULER_JOB_NAME --location=$REGION --project=$PROJECT_ID"
echo "Note: To inspect private employee agents, set DISCOVERY_ENGINE_ROLE=roles/discoveryengine.agentspaceAdmin."
echo "=============================================================================="
