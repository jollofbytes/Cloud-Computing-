#!/bin/bash
# HW10 step 5: show both backends answering, stop one web VM, keep sending requests,
# and report the failover time and errors. Output is also saved to results/failover.txt.
#
#   bash failover.sh            stops hw10-web-b
#   VM=hw10-web-a bash failover.sh
#   bash failover.sh start      start the stopped VM again (optional recovery test)
set -uo pipefail
source "$(dirname "$0")/common.sh"

VM=${VM:-hw10-web-b}
ZONE=$(gcloud compute instances list --filter="name=$VM" --format="value(zone.basename())")
URL="http://$(tf_out lb_ip)/$(tf_out web_dir)/1.html"

if [ "${1:-}" = "start" ]; then
  gcloud compute instances start "$VM" --zone="$ZONE"
  echo "Waiting for both backends to be HEALTHY again..."
  for i in $(seq 1 40); do [ "$(healthy_count)" = "2" ] && break; sleep 5; done
  backend_health
  exit 0
fi

{
  step "Before: load balancer health"
  backend_health
  step "Failover test: stop $VM ($ZONE) while sending requests to $URL"
  python3 "$HW10_DIR/failover.py" --url "$URL" --vm "$VM" --zone "$ZONE" \
    --before "${BEFORE:-15}" --after "${AFTER:-90}"
  step "After: load balancer health"
  backend_health
  gcloud compute instances list --filter="name~^hw10-web" --format="table(name,zone.basename(),status)"
} 2>&1 | tee "$RESULTS/failover.txt"
