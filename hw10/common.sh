#!/bin/bash
# Shared settings for deploy.sh, test.sh, failover.sh and cleanup.sh (sourced, not run).

HW10_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$HW10_DIR/terraform"
RESULTS="$HW10_DIR/results"          # saved command output for the report (git-ignored)
mkdir -p "$RESULTS"

PROJECT_ID="${PROJECT_ID:-solar-attic-508721-n0}"
REGION="${REGION:-us-central1}"
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"
export PATH="$HOME/.local/bin:$PATH"   # where terraform was installed

# Terraform uses your normal `gcloud auth login` through a short-lived access token.
# No service-account key and no `gcloud auth application-default login` needed.
tf() {
  GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)" terraform -chdir="$TF_DIR" "$@"
}
tf_out() { terraform -chdir="$TF_DIR" output -raw "$1"; }

step() { echo; echo "======== $* ========"; }
# print a command (with its quotes) and then run it, so a screenshot shows both
show() { echo; echo "\$ $1"; eval "$1"; }

backend_health() {
  gcloud compute backend-services get-health hw10-web-backend --region="$REGION" \
    --flatten=status.healthStatus \
    --format="table[box](status.healthStatus.instance.basename():label=VM,status.healthStatus.instance.scope(zones).segment(0):label=ZONE,status.healthStatus.healthState:label=HEALTH)" 2>/dev/null
}
healthy_count() {
  gcloud compute backend-services get-health hw10-web-backend --region="$REGION" \
    --format="value(status.healthStatus[].healthState)" 2>/dev/null | tr ';' '\n' | grep -c '^HEALTHY$'
}
