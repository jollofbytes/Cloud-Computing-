#!/bin/bash
# HW10 step 1: create everything with Terraform, then wait until BOTH web servers
# pass the load balancer's health check.
#
#   bash deploy.sh          shows the plan and asks "yes" before creating anything
#   AUTO=1 bash deploy.sh   no question
#
# Takes about 15 minutes the first time (the Cloud SQL instance is most of it).
set -euo pipefail
source "$(dirname "$0")/common.sh"

step "terraform init"
tf init -input=false

step "terraform apply"
START=$(date +%s)
tf apply -input=false ${AUTO:+-auto-approve} 2>&1 | tee "$RESULTS/deploy_apply.txt"
echo "terraform apply took $(( $(date +%s) - START )) s"

step "terraform outputs"
tf output | tee "$RESULTS/deploy_outputs.txt"

step "Waiting for both web servers to be HEALTHY (startup scripts install Python packages)"
for i in $(seq 1 60); do
  n=$(healthy_count || true)
  echo "  $(date +%T)  healthy backends: ${n:-0}/2"
  [ "${n:-0}" = "2" ] && break
  sleep 10
done
backend_health | tee "$RESULTS/deploy_health.txt"
[ "$(healthy_count)" = "2" ] || { echo "Not both healthy yet. Check: bash test.sh serial"; exit 1; }

echo
echo "Ready: http://$(tf_out lb_ip)/$(tf_out web_dir)/1.html"
echo "Next:  bash test.sh all"
