# CS528 HW9 — the HW4 web server in a container on GKE

The HW4 file server now runs as a container on Google Kubernetes Engine (GKE).
The second app (banned countries) and the course http-client each run on a VM.

## Files

| File | What it is |
|---|---|
| `server/main.py` | Web server (HW4 code; port 8080, clean SIGTERM stop, pod name in logs) |
| `server/Dockerfile`, `server/requirements.txt` | Container image for the web server |
| `forbidden/forbidden_service.py` | Second app (same as HW4): prints forbidden requests it gets from Pub/Sub |
| `deploy.sh` | **Creates and starts everything** (`bash deploy.sh`), or deletes it (`bash deploy.sh cleanup`) |
| `demo.sh` | Demos: `client`, `curl`, `logs`, `forbidden`, `k8s`, `browser` |
| `startup-forbidden.sh`, `startup-client.sh` | VM startup scripts |
| `http-client.pyc.b64` | The course http-client (Python 3.12 bytecode) for the client VM |

## Architecture

```
hw9-client VM --HTTP:80--> LoadBalancer Service hw9-server --> 2 pods (Deployment hw9-server)
 (http-client)                                                   |  read files --> Cloud Storage (cs528hww2)
                                                                 |  404/501/400 --> Cloud Logging (hw9-file-server)
                                                                 |  banned country --> Pub/Sub --> hw9-forbidden VM
                                                                                                   (prints to stdout)
```

| Status | When | Logged to Cloud Logging |
|---|---|---|
| 200 | GET/POST for a file that exists | no |
| 404 | file not in the bucket | WARNING |
| 501 | PUT, DELETE, HEAD, CONNECT, OPTIONS, TRACE, PATCH | ERROR |
| 400 | `X-country` is a banned country | CRITICAL, and sent to the second app |

## Identity and permissions (no keys anywhere)

| Who | Identity | Permissions |
|---|---|---|
| GKE nodes | `hw9-node-sa` | `container.defaultNodeServiceAccount` + read the image repo |
| Web server pods | Kubernetes SA `hw9-ksa` → Google SA `hw9-server-sa` (Workload Identity) | read bucket, publish to topic, write logs |
| Second-app VM | `hw9-forbidden-sa` | read its subscription |
| Client VM | none | none (only sends HTTP) |

`kubectl create deployment` has no option for the pod's service account. `deploy.sh`
pipes its output through `sed` to add `serviceAccountName: hw9-ksa`, then straight into
`kubectl apply -f -`. No YAML file is written or edited by hand.

## How to run

Needs: `gcloud` logged in as project Owner/Editor, `kubectl`, and
`gcloud components install gke-gcloud-auth-plugin`. No Docker needed (Cloud Build builds the image).

```bash
bash deploy.sh             # ~10 min the first time
bash demo.sh client        # step 5: 300 requests from the client VM (N=500 for more)
bash demo.sh curl          # step 6: 200, 404, all 501 methods, banned country
bash demo.sh logs          # the 404/501/400 entries in Cloud Logging
bash demo.sh forbidden     # step 8: what the second app printed
bash demo.sh k8s           # nodes, deployment, pods, service
bash demo.sh browser       # URLs for step 7
bash deploy.sh cleanup     # delete cluster, load balancer, VMs, image repo
```
