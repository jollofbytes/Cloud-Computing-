#!/bin/bash
# HW10 step 6: `terraform destroy` everything HW10 created, then prove nothing
# named hw10-* is left and that earlier homework resources are still there.
#
#   bash cleanup.sh          shows the destroy plan and asks "yes"
#   AUTO=1 bash cleanup.sh   no question
#   bash cleanup.sh check    only the "what is left" checks
set -uo pipefail
source "$(dirname "$0")/common.sh"

if [ "${1:-}" != "check" ]; then
  step "terraform destroy"
  tf destroy -input=false ${AUTO:+-auto-approve} 2>&1 | tee "$RESULTS/cleanup_destroy.txt"
fi

# The checks below hide gcloud's error text to keep the lists short, so an expired
# login would look like "nothing left". Make sure gcloud can answer first.
if ! gcloud compute instances list --limit=1 --format="value(name)" >/dev/null 2>&1; then
  echo "gcloud cannot reach the project (login expired?). Run: gcloud auth login"
  echo "then: bash cleanup.sh check"
  exit 1
fi

{
  step "Terraform state (should be empty)"
  n=$(terraform -chdir="$TF_DIR" state list 2>/dev/null | wc -l | tr -d ' ')
  echo "resources in state: $n"

  step "Anything named hw10 left in the project? (each list should be empty)"
  F='name~^hw10'
  for kind in instances disks addresses forwarding-rules backend-services health-checks \
              instance-groups firewall-rules; do
    echo "-- compute $kind: $(gcloud compute $kind list --filter="$F" --format='value(name)' 2>/dev/null | tr '\n' ' ')"
  done
  echo "-- sql instances: $(gcloud sql instances list --filter="$F" --format='value(name)' 2>/dev/null | tr '\n' ' ')"
  echo "-- pubsub topics: $(gcloud pubsub topics list --filter='name~hw10' --format='value(name)' 2>/dev/null | tr '\n' ' ')"
  echo "-- pubsub subscriptions: $(gcloud pubsub subscriptions list --filter='name~hw10' --format='value(name)' 2>/dev/null | tr '\n' ' ')"
  echo "-- storage buckets: $(gcloud storage buckets list --filter='name~hw10' --format='value(name)' 2>/dev/null | tr '\n' ' ')"
  echo "-- service accounts: $(gcloud iam service-accounts list --filter='email~^hw10' --format='value(email)' 2>/dev/null | tr '\n' ' ')"

  step "Earlier homework resources are still there"
  gcloud sql instances list --format="table(name,databaseVersion,state,settings.activationPolicy)"
  echo; echo "HW2 bucket gs://cs528hww2: $(gcloud storage ls gs://cs528hww2/CS528-HW_2-output-x2Yenv/ 2>/dev/null | wc -l | tr -d ' ') pages"
  echo; gcloud pubsub topics list --format="value(name)"
} 2>&1 | tee "$RESULTS/cleanup_check.txt"

# HW10 made its own SQL instance, but if an earlier one (e.g. hw5-db) was started, stop it.
for db in $(gcloud sql instances list --filter="settings.activationPolicy=ALWAYS AND NOT name~^hw10" --format="value(name)" 2>/dev/null); do
  step "Stopping SQL instance $db (left running)"
  gcloud sql instances patch "$db" --activation-policy=NEVER --quiet
done
