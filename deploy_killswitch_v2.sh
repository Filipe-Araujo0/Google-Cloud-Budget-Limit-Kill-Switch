#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID=""
REGION="us-central1"
BILLING_ACCOUNT=""
TOPIC="billing-alerts"
FUNCTION_NAME="billing_kill_switch_v2"
SERVICE_ACCOUNT_NAME="billing-killswitch"
BUDGET_DISPLAY_NAME="HARD_STOP_ALL"
BUDGET_AMOUNT_UNITS=""

usage() {
  echo "Usage: $0 --project-id=PROJECT --billing-account=AAAAAA-BBBBBB-CCCCCC --budget-amount-units=NUMBER [--region=REGION] [--topic=TOPIC] [--function-name=NAME] [--service-account-name=NAME] [--budget-display-name=NAME]"
}

for arg in "$@"; do
  case "$arg" in
    --project-id=*) PROJECT_ID="${arg#*=}";;
    --billing-account=*) BILLING_ACCOUNT="${arg#*=}";;
    --budget-amount-units=*) BUDGET_AMOUNT_UNITS="${arg#*=}";;
    --region=*) REGION="${arg#*=}";;
    --topic=*) TOPIC="${arg#*=}";;
    --function-name=*) FUNCTION_NAME="${arg#*=}";;
    --service-account-name=*) SERVICE_ACCOUNT_NAME="${arg#*=}";;
    --budget-display-name=*) BUDGET_DISPLAY_NAME="${arg#*=}";;
    --help) usage; exit 0;;
    *) echo "Unknown argument: $arg"; usage; exit 1;;
  esac
done

[ -n "$PROJECT_ID" ] || { echo "Missing --project-id"; exit 2; }
[ -n "$BILLING_ACCOUNT" ] || { echo "Missing --billing-account"; exit 2; }
[ -n "$BUDGET_AMOUNT_UNITS" ] || { echo "Missing --budget-amount-units"; exit 2; }

echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!! WARNING !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
echo "This script will deploy a system to automatically disable billing for"
echo "ALL projects associated with the billing account '${BILLING_ACCOUNT}'"
echo "when the budget '${BUDGET_DISPLAY_NAME}' is exceeded."
echo "This is a DESTRUCTIVE action that can bring down production services."
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
read -p "Are you sure you want to proceed? (y/N): " -r
echo
if [[ ! "$REPLY" =~ ^[yY]$ ]]; then
  echo "Aborted."
  exit 1
fi

SA_EMAIL="${SERVICE_ACCOUNT_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "Missing required command: $1"; exit 3; }; }
require_cmd gcloud

gcloud config set project "$PROJECT_ID" >/dev/null

ensure_api_enabled() { gcloud services enable "$1" --project "$PROJECT_ID" >/dev/null; }
ensure_all_apis() {
  ensure_api_enabled billingbudgets.googleapis.com
  ensure_api_enabled cloudbilling.googleapis.com
  ensure_api_enabled pubsub.googleapis.com
  ensure_api_enabled run.googleapis.com
  ensure_api_enabled eventarc.googleapis.com
  ensure_api_enabled cloudbuild.googleapis.com
  ensure_api_enabled artifactregistry.googleapis.com
  ensure_api_enabled iam.googleapis.com
  ensure_api_enabled serviceusage.googleapis.com
  ensure_api_enabled cloudfunctions.googleapis.com
}

ensure_service_account() {
  if ! gcloud iam service-accounts list --format="value(email)" --filter="email=${SA_EMAIL}" | grep -qx "${SA_EMAIL}"; then
    gcloud iam service-accounts create "$SERVICE_ACCOUNT_NAME" --display-name="Billing Kill Switch" >/dev/null
  fi
}

ensure_billing_admin_binding() {
  gcloud billing accounts add-iam-policy-binding "$BILLING_ACCOUNT" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/billing.admin" >/dev/null
}

ensure_pubsub_topic() {
  if ! gcloud pubsub topics list --format="value(name)" --filter="name:projects/${PROJECT_ID}/topics/${TOPIC}" | grep -q "/topics/${TOPIC}$"; then
    gcloud pubsub topics create "$TOPIC" >/dev/null
  fi
}

ensure_budget() {
  local existing_budget
  existing_budget=$(gcloud beta billing budgets list --billing-account="$BILLING_ACCOUNT" --format="value(name)" --filter="displayName=${BUDGET_DISPLAY_NAME}")

  if [ -z "$existing_budget" ]; then
    gcloud beta billing budgets create --billing-account="$BILLING_ACCOUNT" \
      --display-name="$BUDGET_DISPLAY_NAME" \
      --budget-amount="${BUDGET_AMOUNT_UNITS}" \
      --all-updates-rule-pubsub-topic="projects/${PROJECT_ID}/topics/${TOPIC}" \
      --threshold-rule=percent=1.0,basis=CURRENT_SPEND >/dev/null
  else
    gcloud beta billing budgets update "$existing_budget" \
      --budget-amount="${BUDGET_AMOUNT_UNITS}" \
      --all-updates-rule-pubsub-topic="projects/${PROJECT_ID}/topics/${TOPIC}" \
      --clear-threshold-rules \
      --add-threshold-rule=percent=1.0,basis=CURRENT_SPEND >/dev/null
  fi
}

ensure_topic_publisher_binding_for_budgets_if_missing() {
  local budgets_sa="billing-budget-alert@system.gserviceaccount.com"
  local has_binding
  has_binding="$(gcloud pubsub topics get-iam-policy "$TOPIC" --format=json | jq -r --arg m "serviceAccount:${budgets_sa}" '.bindings[]? | select(.role=="roles/pubsub.publisher") | .members[]?' | grep -x "serviceAccount:${budgets_sa}" || true)"
  if [ -z "$has_binding" ]; then
    gcloud pubsub topics add-iam-policy-binding "$TOPIC" --member="serviceAccount:${budgets_sa}" --role="roles/pubsub.publisher" >/dev/null
  fi
}

ensure_function_deployed() {
  local srcdir
  srcdir="$(mktemp -d)"
  # We need jq for the publisher binding check
  require_cmd jq
  cat > "${srcdir}/main.py" <<'PY'
import os, json, base64
from typing import Dict, Any
import functions_framework, google.auth
from googleapiclient.discovery import build

def _cloud_billing_client():
  creds, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
  return build("cloudbilling", "v1", credentials=creds, cache_discovery=False)

def _list_projects_on_billing(billing_account: str) -> list[str]:
  client = _cloud_billing_client()
  name = f"billingAccounts/{billing_account}"
  req = client.billingAccounts().projects().list(name=name)
  projects: list[str] = []
  while req is not None:
    resp = req.execute()
    for info in resp.get("projectBillingInfo", []):
      if info.get("billingEnabled") and "projectId" in info:
        projects.append(info["projectId"])
    req = client.billingAccounts().projects().list_next(previous_request=req, previous_response=resp)
  return projects

def _disable_billing_for_project(project_id: str) -> Dict[str, Any]:
  client = _cloud_billing_client()
  name = f"projects/{project_id}"
  body = {"billingAccountName": ""}
  return client.projects().updateBillingInfo(name=name, body=body).execute()

@functions_framework.cloud_event
def kill_switch(cloud_event):
  billing_account = os.environ.get("BILLING_ACCOUNT")
  assert isinstance(billing_account, str) and billing_account, "Missing env var BILLING_ACCOUNT"
  payload = {}
  try:
    message = cloud_event.data.get("message", {})
    data_b64 = message.get("data", "")
    if data_b64:
      payload = json.loads(base64.b64decode(data_b64).decode("utf-8"))
  except Exception:
    payload = {}
  
  # Check if the budget has been exceeded
  if payload.get("costAmount", 0) <= payload.get("budgetAmount", 0):
    print(f"Budget not exceeded. Cost: {payload.get('costAmount', 0)}, Budget: {payload.get('budgetAmount', 0)}. No action taken.")
    return "OK"

  target_projects = _list_projects_on_billing(billing_account)
  results = []
  for pid in target_projects:
    try:
      results.append(_disable_billing_for_project(pid))
    except Exception as e:
      print(f"Failed to disable billing for project {pid}: {e}")
  
  return json.dumps({"disabled": [r.get("projectId") for r in results], "payload": payload})
PY
  cat > "${srcdir}/requirements.txt" <<'REQ'
functions-framework==3.*
google-api-python-client==2.*
google-auth==2.*
REQ
  gcloud functions deploy "$FUNCTION_NAME" --gen2 --region="$REGION" --runtime=python312 --source="$srcdir" --entry-point=kill_switch --trigger-topic="$TOPIC" --service-account="$SA_EMAIL" --set-env-vars="BILLING_ACCOUNT=${BILLING_ACCOUNT}" --min-instances=0 --max-instances=1 >/dev/null
}

# -------- Order is important --------
ensure_all_apis
ensure_service_account
ensure_billing_admin_binding
ensure_pubsub_topic
ensure_budget
ensure_topic_publisher_binding_for_budgets_if_missing
ensure_function_deployed

echo "Done. Budget '${BUDGET_DISPLAY_NAME}' → Pub/Sub '${TOPIC}' → Function '${FUNCTION_NAME}'. Billing account: '${BILLING_ACCOUNT}'."
echo "Reminder: Budget alerts are delayed relative to real-time usage."

