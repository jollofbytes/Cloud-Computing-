#!/bin/bash
# HW10 steps 2-4. Run after `bash deploy.sh`. Output is also saved in results/.
#
#   bash test.sh health     both backends in the load balancer's health check
#   bash test.sh backends   10 requests: the X-Backend header shows both web VMs answer
#   bash test.sh client     step 2: course http-client on the listener VM (N=15 requests)
#   bash test.sh curl       step 3: GET/POST 200, 404, every 501 method, forbidden 400
#   bash test.sh logs       step 3: the WARNING/ERROR/CRITICAL entries in Cloud Logging
#   bash test.sh listener   step 3: what the Pub/Sub listener printed
#   bash test.sh tables     step 4: both database tables
#   bash test.sh all        all of the above, in order
#   bash test.sh serial     startup-script output of every VM (for debugging)
set -uo pipefail
source "$(dirname "$0")/common.sh"

IP=$(tf_out lb_ip); WEB_DIR=$(tf_out web_dir)
URL="http://$IP"
F="$WEB_DIR/1.html"
N=${N:-15}
LISTENER=hw10-listener; LISTENER_ZONE=$(gcloud compute instances list \
  --filter="name=$LISTENER" --format="value(zone.basename())")
ssh_vm() { gcloud compute ssh "$1" --zone="$2" --quiet --command "$3" 2>/dev/null; }

# HW5 client headers, so curl requests fill every column like the course client does
H() { echo "-H 'X-country: $1' -H 'X-client-IP: $2' -H 'X-gender: $3' -H 'X-age: $4' -H 'X-income: $5' -H 'X-time: $(date -u +%F) $6'"; }

do_health() { step "Load balancer backend health"; backend_health; }

do_backends() {
  step "10 requests through the load balancer: which web VM answered"
  for i in $(seq 1 10); do
    curl -s -o /dev/null --max-time 5 -w "request $i: HTTP %{http_code}  X-Backend: %header{x-backend}\n" "$URL/$F"
  done
}

do_client() {
  step "Course http-client on $LISTENER (separate from the web servers): $N requests"
  ssh_vm $LISTENER "$LISTENER_ZONE" "
    echo \"\$ http-client -d $IP -p 80 -b none -w $WEB_DIR -n $N -i 10000 -r 528 -v\"
    http-client -d $IP -p 80 -b none -w $WEB_DIR -n $N -i 10000 -r 528 -v 2>&1 \
      | grep -aE '^[0-9]{3} |Timeout|Error|Traceback' > client.log
    cat client.log
    echo; echo 'Responses by status code:'; cut -c1-3 client.log | sort | uniq -c
    echo Total: \$(grep -caE '^[0-9]{3} ' client.log) responses"
}

do_curl() {
  step "curl through the load balancer ($URL)"
  show "curl -si $(H Nigeria 102.89.12.34 Female 26-35 60k-100k 14:00:00) $URL/$F | head -8; echo '   ...'"
  show "curl -si -X POST $(H Canada 24.48.1.9 Male 17-25 20k-40k 09:00:00) -H 'Content-Type: application/json' -d '{\"filename\": \"$F\"}' $URL/ | head -8; echo '   ...'"
  show "curl -si $(H Brazil 177.10.2.3 Female 46-55 100k-150k 10:30:00) $URL/$WEB_DIR/no-such-file.html"
  for m in PUT DELETE CONNECT OPTIONS TRACE PATCH; do
    show "curl -si -X $m --max-time 10 $(H Japan 126.1.2.3 Male 36-45 40k-60k 11:00:00) $URL/$F"
  done
  show "curl -sI $(H Japan 126.1.2.3 Male 36-45 40k-60k 11:00:00) $URL/$F   # HEAD"
  show "curl -si $(H Iran 5.160.1.1 Male 36-45 10k-20k 21:00:00) $URL/$F"
  show "curl -si -X POST $(H Cuba 152.206.0.1 Female 26-35 0-10k 22:00:00) -d '{\"filename\": \"$F\"}' $URL/"
}

do_logs() {
  step "Cloud Logging: log hw10-file-server, last hour (404=WARNING, 501=ERROR, 400=CRITICAL)"
  sleep 5   # the logging handler sends entries in the background, in batches
  gcloud logging read "logName=\"projects/$PROJECT_ID/logs/hw10-file-server\"" \
    --freshness=1h --limit="${LIMIT:-40}" --order=asc \
    --format="table(timestamp.date('%H:%M:%S'):label=TIME,severity,jsonPayload.status:label=STATUS,jsonPayload.backend:label=BACKEND,jsonPayload.message:label=MESSAGE)"
}

do_listener() {
  step "Pub/Sub listener output on $LISTENER (serial console)"
  sleep 3
  gcloud compute instances get-serial-port-output $LISTENER --zone="$LISTENER_ZONE" 2>/dev/null \
    | grep -aE "Listening on projects/|FORBIDDEN" | sed 's/^.*python[0-9.]*\[[0-9]*\]: //' | uniq | tail -"${LIMIT:-20}"
}

do_tables() {
  step "Database tables (Cloud SQL $(tf_out db_instance), database hw10)"
  local cmd="sudo bash -c 'set -a; . /etc/hw10/web.env; cd /opt/hw10; venv/bin/python show_tables.py'"
  for vm in hw10-web-a hw10-web-b; do   # use whichever web VM is running
    z=$(gcloud compute instances list --filter="name=$vm AND status=RUNNING" --format="value(zone.basename())")
    [ -n "$z" ] && { ssh_vm $vm "$z" "$cmd"; return; }
  done
  echo "No web VM is running."
}

do_serial() {
  for vm in hw10-web-a hw10-web-b hw10-listener; do
    z=$(gcloud compute instances list --filter="name=$vm" --format="value(zone.basename())")
    step "$vm ($z): startup + app output"
    gcloud compute instances get-serial-port-output $vm --zone="$z" 2>/dev/null \
      | grep -aE "startup-script|HW10|Schema|serving|Listening|Traceback|Error" | tail -15
  done
}

run() { "do_$1" 2>&1 | tee "$RESULTS/test_$1.txt"; }

case "${1:-}" in
  health|backends|client|curl|logs|listener|tables|serial) run "$1" ;;
  all) for s in health backends client curl logs listener tables; do run $s; done ;;
  *) sed -n '2,13p' "$0"; exit 1 ;;
esac
