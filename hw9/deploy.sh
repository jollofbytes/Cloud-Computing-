#!/bin/bash
# CS528 HW9 - create and start everything with one command.
#
#   bash deploy.sh            build the image, create the GKE cluster, deploy the web server,
#                             create the second-app VM and the client VM
#   bash deploy.sh cleanup    delete the cluster, load balancer, VMs and image repository
#                             (keeps the Pub/Sub topic and service accounts; they cost nothing)
#
# Settings can be changed without editing the file, e.g.
#   PROJECT_ID=my-project BUCKET=my-bucket bash deploy.sh
#
# Needs: gcloud logged in (`gcloud auth login`) as project Owner/Editor, kubectl, and
# gke-gcloud-auth-plugin (`gcloud components install gke-gcloud-auth-plugin`).
# No Docker needed: the image is built in the cloud by Cloud Build.
# No Kubernetes YAML files: every Kubernetes object is made with kubectl/gcloud commands.
set -e

PROJECT_ID=${PROJECT_ID:-solar-attic-508721-n0}
BUCKET=${BUCKET:-cs528hww2}
TOPIC=${TOPIC:-forbidden-requests}
SUBSCRIPTION=${SUBSCRIPTION:-forbidden-requests-sub}
REGION=${REGION:-us-central1}
ZONE=${ZONE:-us-central1-a}
CLUSTER=${CLUSTER:-hw9-cluster}
REPO=${REPO:-hw9}
APP=hw9-server                                   # deployment + service name
KSA=hw9-ksa                                      # Kubernetes service account the pods run as
TAG=${TAG:-$(date +%Y%m%d-%H%M%S)}               # new tag each build, so a redeploy rolls out
IMAGE=$REGION-docker.pkg.dev/$PROJECT_ID/$REPO/$APP:$TAG

NODE_SA=hw9-node-sa@$PROJECT_ID.iam.gserviceaccount.com           # GKE nodes
SERVER_SA=hw9-server-sa@$PROJECT_ID.iam.gserviceaccount.com       # web server pods
FORBIDDEN_SA=hw9-forbidden-sa@$PROJECT_ID.iam.gserviceaccount.com # second-app VM

cd "$(dirname "$0")"                      # so the files next to this script are found
exists() { "$@" >/dev/null 2>&1; }        # true if a `describe` command succeeds
step()   { echo; echo "== $* =="; }

gcloud auth print-access-token >/dev/null 2>&1 || { echo "Please run: gcloud auth login"; exit 1; }
gcloud config set project "$PROJECT_ID" --quiet

# ------------------------------------------------------------------ cleanup
if [ "${1:-deploy}" = cleanup ]; then
  step "Deleting the Kubernetes Service first (this removes its load balancer)"
  if exists gcloud container clusters describe $CLUSTER --zone=$ZONE; then
    gcloud container clusters get-credentials $CLUSTER --zone=$ZONE
    kubectl delete service $APP --ignore-not-found --wait=true
    step "Deleting GKE cluster (~5 min)"
    gcloud container clusters delete $CLUSTER --zone=$ZONE --quiet
  fi
  step "Deleting VMs"
  for vm in hw9-forbidden hw9-client; do
    exists gcloud compute instances describe $vm --zone=$ZONE && \
      gcloud compute instances delete $vm --zone=$ZONE --quiet
  done
  step "Deleting image repository"
  exists gcloud artifacts repositories describe $REPO --location=$REGION && \
    gcloud artifacts repositories delete $REPO --location=$REGION --quiet
  echo "Cleanup done."
  exit 0
fi
[ "${1:-deploy}" = deploy ] || { echo "Use: bash deploy.sh [deploy|cleanup]"; exit 1; }

# ------------------------------------------------------------------ 1. APIs
step "1. Enabling APIs"
gcloud services enable container.googleapis.com artifactregistry.googleapis.com \
  cloudbuild.googleapis.com compute.googleapis.com pubsub.googleapis.com \
  logging.googleapis.com iam.googleapis.com

# ------------------------------------------------------------------ 2. Pub/Sub
step "2. Pub/Sub topic + subscription (web server -> second app)"
exists gcloud pubsub topics describe $TOPIC || gcloud pubsub topics create $TOPIC
exists gcloud pubsub subscriptions describe $SUBSCRIPTION || \
  gcloud pubsub subscriptions create $SUBSCRIPTION --topic=$TOPIC

# ------------------------------------------------------------------ 3. identities
step "3. Service accounts (one per component, least privilege)"
for name in hw9-node-sa hw9-server-sa hw9-forbidden-sa; do
  exists gcloud iam service-accounts describe $name@$PROJECT_ID.iam.gserviceaccount.com || {
    gcloud iam service-accounts create $name
    sleep 10   # a new account takes a moment before it can be granted roles
  }
done
# GKE nodes: only what a node needs (write logs/metrics) + pull our image.
gcloud projects add-iam-policy-binding $PROJECT_ID --condition=None \
  --member=serviceAccount:$NODE_SA --role=roles/container.defaultNodeServiceAccount >/dev/null
# Web server pods: read the bucket, publish forbidden requests, write logs. Nothing else.
gcloud storage buckets add-iam-policy-binding gs://$BUCKET \
  --member=serviceAccount:$SERVER_SA --role=roles/storage.objectViewer >/dev/null
gcloud pubsub topics add-iam-policy-binding $TOPIC \
  --member=serviceAccount:$SERVER_SA --role=roles/pubsub.publisher >/dev/null
gcloud projects add-iam-policy-binding $PROJECT_ID --condition=None \
  --member=serviceAccount:$SERVER_SA --role=roles/logging.logWriter >/dev/null
# Second app: only read its subscription.
gcloud pubsub subscriptions add-iam-policy-binding $SUBSCRIPTION \
  --member=serviceAccount:$FORBIDDEN_SA --role=roles/pubsub.subscriber >/dev/null
echo "done"

# ------------------------------------------------------------------ 4. container image
step "4. Building the container image in the cloud: $IMAGE"
exists gcloud artifacts repositories describe $REPO --location=$REGION || \
  gcloud artifacts repositories create $REPO --repository-format=docker --location=$REGION \
    --description="CS528 HW9 web server images"
gcloud artifacts repositories add-iam-policy-binding $REPO --location=$REGION \
  --member=serviceAccount:$NODE_SA --role=roles/artifactregistry.reader >/dev/null
gcloud builds submit server --tag=$IMAGE --region=$REGION

# ------------------------------------------------------------------ 5. GKE cluster
step "5. GKE cluster $CLUSTER (~6 min the first time)"
if exists gcloud container clusters describe $CLUSTER --zone=$ZONE; then
  echo "$CLUSTER already exists"
else
  # --workload-pool turns on Workload Identity: pods get a Google identity through their
  # Kubernetes service account, so no key files and no broad node permissions are needed.
  gcloud container clusters create $CLUSTER --zone=$ZONE \
    --num-nodes=2 --machine-type=e2-medium --disk-type=pd-standard --disk-size=30 \
    --service-account=$NODE_SA --workload-pool=$PROJECT_ID.svc.id.goog \
    --release-channel=regular
fi
gcloud container clusters get-credentials $CLUSTER --zone=$ZONE

# ------------------------------------------------------------------ 6. pod identity
step "6. Pod identity: Kubernetes SA $KSA -> Google SA hw9-server-sa (Workload Identity)"
kubectl create serviceaccount $KSA --dry-run=client -o yaml | kubectl apply -f -
kubectl annotate serviceaccount $KSA --overwrite iam.gke.io/gcp-service-account=$SERVER_SA
gcloud iam service-accounts add-iam-policy-binding $SERVER_SA --role=roles/iam.workloadIdentityUser \
  --member="serviceAccount:$PROJECT_ID.svc.id.goog[default/$KSA]" >/dev/null
echo "done"

# ------------------------------------------------------------------ 7. deployment
step "7. Deployment $APP (2 replicas)"
# `kubectl create deployment` has no option for the pod's service account, so its output is
# piped through sed to add `serviceAccountName: $KSA` under the pod spec. This fixes the
# pods' identity/permissions with no manual editing and no YAML file on disk.
kubectl create deployment $APP --image=$IMAGE --replicas=2 --port=8080 \
    --dry-run=client -o yaml \
  | sed -e '/^    spec:$/a\
\      serviceAccountName: '"$KSA"'
' \
  | kubectl set env --local -f - -o yaml \
      BUCKET_NAME=$BUCKET PROJECT_ID=$PROJECT_ID TOPIC_ID=$TOPIC \
  | kubectl set resources --local -f - -o yaml \
      --requests=cpu=100m,memory=128Mi --limits=memory=256Mi \
  | kubectl apply -f -
kubectl rollout status deployment/$APP --timeout=300s

# ------------------------------------------------------------------ 8. load balancer
step "8. Service: external load balancer, port 80 -> container port 8080"
exists kubectl get service $APP || \
  kubectl expose deployment $APP --type=LoadBalancer --port=80 --target-port=8080
echo -n "Waiting for the external IP"
IP=""
while [ -z "$IP" ]; do
  sleep 5; echo -n "."
  IP=$(kubectl get service $APP -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
done
echo " $IP"

# ------------------------------------------------------------------ 9. VMs
step "9. Second app VM (prints forbidden requests) + client VM"
if exists gcloud compute instances describe hw9-forbidden --zone=$ZONE; then
  echo "hw9-forbidden already exists"
else
  gcloud compute instances create hw9-forbidden --zone=$ZONE \
    --machine-type=e2-micro --image-family=debian-12 --image-project=debian-cloud \
    --service-account=$FORBIDDEN_SA --scopes=cloud-platform \
    --metadata=subscription-id=$SUBSCRIPTION \
    --metadata-from-file=startup-script=startup-forbidden.sh,forbidden-code=forbidden/forbidden_service.py
fi
if exists gcloud compute instances describe hw9-client --zone=$ZONE; then
  echo "hw9-client already exists"
else
  # Ubuntu 24.04 ships Python 3.12, the version the course client was built with.
  # No service account: the client only sends HTTP requests.
  gcloud compute instances create hw9-client --zone=$ZONE \
    --machine-type=e2-small --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
    --no-service-account --no-scopes \
    --metadata-from-file=startup-script=startup-client.sh,client-code=http-client.pyc.b64
fi

step "Kubernetes objects"
kubectl get deployment,pods,service -o wide

cat <<EOF

Done. Web server: http://$IP/   (the VMs finish installing in ~2 min)
  Step 5  (client VM, 300 files):  bash demo.sh client
  Step 6  (curl 404 + 501):        bash demo.sh curl
  Logs    (404/501 in Cloud Logging): bash demo.sh logs
  Step 8  (second app output):     bash demo.sh forbidden
  Clean up when finished:          bash deploy.sh cleanup
EOF
