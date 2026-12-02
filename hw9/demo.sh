#!/bin/bash
# CS528 HW9 demos. Run after `bash deploy.sh`.
#
#   bash demo.sh client      step 5: course http-client on the client VM, N files (default 300)
#   bash demo.sh curl        step 6: curl 200, 404, every 501 method, and a forbidden country
#   bash demo.sh logs        404/501/forbidden entries in Cloud Logging (last hour)
#   bash demo.sh forbidden   step 8: what the second app printed on its VM
#   bash demo.sh k8s         the cluster's nodes, deployment, pods and service
#   bash demo.sh browser     the URLs to open for step 7

PROJECT_ID=${PROJECT_ID:-solar-attic-508721-n0}
ZONE=${ZONE:-us-central1-a}
CLUSTER=${CLUSTER:-hw9-cluster}
WEB_DIR=${WEB_DIR:-CS528-HW_2-output-x2Yenv}   # folder of HW2 pages in the bucket
N=${N:-300}

gcloud config set project "$PROJECT_ID" --quiet 2>/dev/null
gcloud container clusters get-credentials $CLUSTER --zone=$ZONE >/dev/null 2>&1
IP=$(kubectl get service hw9-server -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
URL=http://$IP
[ -n "$IP" ] || { echo "No server IP yet. Run: bash deploy.sh"; exit 1; }

# print a command (with its quotes), then run it, so a screenshot shows both
show() { echo; echo "\$ $1"; eval "$1"; echo; }

case "${1:-}" in
  client)
    echo "Client VM -> $URL : $N requests (seed 528)"
    gcloud compute ssh hw9-client --zone=$ZONE --command "
      http-client -d $IP -p 80 -b none -w $WEB_DIR -n $N -i 10000 -r 528 -v 2>&1 \
        | grep -aE '^[0-9]{3} |Timeout|Error|Traceback' > client.log
      echo; echo 'First 10 responses:'; head -10 client.log
      echo; echo 'Responses by status code:'; sort client.log | uniq -c | sort -rn
      echo; echo Total: \$(grep -caE '^[0-9]{3} ' client.log) responses"
    ;;
  curl)
    F=$WEB_DIR/1.html
    show "curl -s -o /dev/null -w 'HTTP %{http_code}  (%{size_download} bytes)\\n' $URL/$F"
    show "curl -si $URL/$WEB_DIR/no-such-file.html"
    for m in PUT DELETE CONNECT OPTIONS TRACE PATCH; do
      show "curl -si -X $m --max-time 10 $URL/$F"
    done
    show "curl -sI $URL/$F"      # HEAD (curl -I; a HEAD reply has no body)
    show "curl -si -H 'X-country: Iran' $URL/$F"
    ;;
  logs)
    gcloud logging read "logName=\"projects/$PROJECT_ID/logs/hw9-file-server\" AND jsonPayload.status:*" \
      --freshness=1h --limit=${LIMIT:-30} \
      --format="table(timestamp.date('%H:%M:%S'),severity,jsonPayload.status,jsonPayload.message,jsonPayload.pod)"
    ;;
  forbidden)
    gcloud compute instances get-serial-port-output hw9-forbidden --zone=$ZONE 2>/dev/null \
      | grep -aE "Listening on projects/|FORBIDDEN" | sed 's/^.*python3\[[0-9]*\]: //' | uniq | tail -${LIMIT:-30}
    ;;
  k8s)
    show "kubectl get nodes -o wide"
    show "kubectl get deployment,pods,service -o wide"
    show "kubectl get deployment hw9-server -o jsonpath='{.spec.template.spec.serviceAccountName}{\"\\n\"}'"
    show "kubectl get serviceaccount hw9-ksa -o jsonpath='{.metadata.annotations.iam\\.gke\\.io/gcp-service-account}{\"\\n\"}'"
    ;;
  browser)
    cat <<EOF
Open these in a browser (step 7):
  200  $URL/$WEB_DIR/1.html
  404  $URL/$WEB_DIR/no-such-file.html
  501  a browser address bar can only send GET, so open DevTools (Cmd+Option+J) on the
       200 page above and run:
         fetch(location.href, {method: "DELETE"}).then(r => console.log(r.status, r.statusText))
  400  (forbidden country) in the same DevTools console:
         fetch(location.href, {headers: {"X-country": "Iran"}}).then(r => console.log(r.status))
EOF
    ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
