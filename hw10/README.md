# CS528 HW10 — HW2 + HW4 + HW5 + HW8 rebuilt with Terraform

One `terraform apply` creates the whole system; one `terraform destroy` removes it.
Builds on HW2 (pages in Cloud Storage), HW4 (file server + Pub/Sub second app),
HW5 (request logging in Cloud SQL) and HW8 (two web servers behind a load balancer).

## Architecture

```
                                        ┌─ hw10-web-a (us-central1-a) ─┐   read pages ──▶ gs://cs528hww2 (HW2, existing)
 client / curl ──HTTP:80──▶ hw10-lb-ip ─┤   passthrough Network LB     ├── rows ───────▶ Cloud SQL hw10-db-xxxx (database hw10)
 (http-client on hw10-listener)         └─ hw10-web-b (us-central1-b) ─┘   400s ───────▶ Pub/Sub hw10-forbidden-requests
                                              ▲ health check /healthz                         │
                                                                                               ▼
                                                                         hw10-listener VM (us-central1-c): listener.py prints them
                                                                         (the same VM also runs the course http-client)
```

| Status | When | Cloud Logging (log `hw10-file-server`) | Database |
|---|---|---|---|
| 200 | GET/POST of a file that exists | — | `requests` |
| 404 | file not in the bucket | WARNING | `requests` + `failed_requests` |
| 501 | PUT, DELETE, HEAD, CONNECT, OPTIONS, TRACE, PATCH | ERROR | `requests` + `failed_requests` |
| 400 | `X-country` is a forbidden country | CRITICAL + Pub/Sub message | `requests` + `failed_requests` |
| — | `GET /healthz` (load balancer probe) | — | **not stored** |

Every response has an `X-Backend: <vm> (<zone>)` header and every row a `served_by`
column, so you can see which web server answered.

## Files

| File | What it is |
|---|---|
| `terraform/versions.tf` | Terraform + provider versions, Google provider |
| `terraform/variables.tf` | Settings (project, region, zones, machine types, HW2 bucket, …) with defaults |
| `terraform/main.tf` | All resources (APIs, service accounts + IAM, buckets, Pub/Sub, Cloud SQL, firewall, VMs, load balancer) |
| `terraform/outputs.tf` | LB IP, VM names, DB instance, … |
| `terraform/terraform.tfvars.example` | Configuration example (copy to `terraform.tfvars`; optional) |
| `terraform/.terraform.lock.hcl` | Exact provider versions used |
| `app/server.py` | Web server (HW5 server + `/healthz`, `X-Backend`, automatic table creation) |
| `app/listener.py` | Pub/Sub listener (HW4 second app) |
| `app/show_tables.py` | Prints both tables (run on a web VM by `test.sh tables`) |
| `app/requirements.txt` | Pinned Python packages |
| `app/http-client.pyc.b64` | The course http-client (Python 3.12 bytecode) |
| `scripts/startup-web.sh`, `scripts/startup-listener.sh` | VM startup scripts (install, download code, start systemd services) |
| `deploy.sh` / `test.sh` / `failover.sh` (+ `failover.py`) / `cleanup.sh` | Deploy, test, failover and cleanup commands |
| `common.sh` | Shared settings for the scripts |

## What Terraform creates (all named `hw10-*`)

| Kind | Resources |
|---|---|
| APIs | compute, sqladmin, pubsub, logging, iam, storage (left **on** at destroy: earlier homework uses them) |
| Service accounts | `hw10-web-sa`: read HW2 bucket + code bucket, publish to the topic, write logs, Cloud SQL client. `hw10-listener-sa`: read code bucket, subscribe, write logs |
| Cloud Storage | new bucket `<project>-hw10-code` with the app files; read-only grant on the **existing** HW2 bucket (the bucket itself is not managed, so destroy never touches it) |
| Pub/Sub | topic `hw10-forbidden-requests`, subscription `hw10-forbidden-requests-sub` |
| Cloud SQL | temporary MySQL 8.0 instance `hw10-db-<random>` (db-f1-micro), database `hw10`, user `hw10-user` with a random password |
| Compute | `hw10-web-a` (us-central1-a), `hw10-web-b` (us-central1-b), `hw10-listener` (us-central1-c); boot disks auto-delete with the VM |
| Load balancer | reserved IP `hw10-lb-ip`, 2 zonal instance groups, regional HTTP health check on `/healthz` (every 2 s, 2 fails = unhealthy), backend service, forwarding rule TCP 80 |
| Firewall | `hw10-allow-http` (80), `hw10-allow-health-checks` (Google probe ranges), `hw10-allow-ssh` (22, used by `test.sh`) |

### Design choices

* **Load balancer:** a regional *passthrough* Network Load Balancer, so packets reach the VMs
  unchanged: every HTTP method (including TRACE/CONNECT) gets the app's own 501, and the app
  sees the real client IP. New TCP connections are spread over both healthy VMs.
* **Failover:** health check every 2 s, unhealthy after 2 failures. When a VM is stopped, the
  server gets SIGTERM and *drains*: `/healthz` answers 503 but real requests are still served
  for 30 s, then it exits. The load balancer needed about 30 s to stop sending new connections
  to the VM, so the drain covers that gap. Measured: **0 failed requests out of 208**; all
  traffic was on the surviving VM 59.9 s after the stop command (the VM's OS took 32 s to
  send SIGTERM). Without the drain, the first run had 14 timeouts over a 34 s outage.
* **Tables:** created by the web servers at start-up with `CREATE TABLE IF NOT EXISTS`
  (never `DROP`/`TRUNCATE`, so existing data stays). Each server first takes the MySQL
  named lock `GET_LOCK('hw10_schema')`, so the two servers starting together cannot collide.
  If Cloud SQL is not ready yet, the server keeps serving files and retries in the background.
* **Health probes are not stored:** `/healthz` is answered before any logging or DB code runs.
* **Startup scripts run at every boot** and are safe to rerun: they install only what is
  missing, fetch the latest code from the code bucket, and restart the systemd services
  (which are also enabled to start on their own).
* **No credentials in the repo:** Terraform uses your `gcloud` login through a short-lived
  token; VMs use their service accounts; the DB password is generated by Terraform
  (`random_password`) and lives only in the Terraform state, which is git-ignored.

## Dependency versions

| Tool / package | Version |
|---|---|
| Terraform | 1.17.3 (needs ≥ 1.6) |
| hashicorp/google provider | 7.46.2 (`~> 7.46`) |
| hashicorp/random provider | 3.9.1 (`~> 3.9`) |
| VM image | Ubuntu 24.04 LTS (`ubuntu-os-cloud/ubuntu-2404-lts-amd64`), Python 3.12 |
| Cloud SQL | MySQL 8.0, Enterprise edition, db-f1-micro |
| Python packages | see `app/requirements.txt` (google-cloud-storage 3.18.0, google-cloud-pubsub 2.44.0, google-cloud-logging 3.17.2, cloud-sql-python-connector 1.24.2, SQLAlchemy 2.1.10, PyMySQL 1.2.4) |
| gcloud CLI | any recent version, logged in as a project Owner/Editor |

## How to run

Needs `terraform` (≥ 1.6), `gcloud` (logged in: `gcloud auth login`), `curl` ≥ 7.84 and
`python3`. All commands run from this `hw10/` folder.

```bash
bash deploy.sh              # 1. terraform init + apply, then waits until both backends are HEALTHY (~15 min)
bash test.sh health         #    both backends HEALTHY
bash test.sh client         # 2. course http-client, 15 requests, on hw10-listener (N=20 for more)
bash test.sh curl           # 3. GET/POST 200, 404, every 501 method, forbidden 400
bash test.sh logs           #    WARNING / ERROR / CRITICAL entries in Cloud Logging
bash test.sh listener       #    the Pub/Sub listener's output
bash test.sh tables         # 4. both database tables
bash failover.sh            # 5. both backends answer, stop hw10-web-b, report failover time + errors
bash failover.sh start      #    (optional) start it again and wait until both are HEALTHY
bash cleanup.sh             # 6. terraform destroy, then check nothing named hw10 is left
```

`bash test.sh all` runs every `test.sh` step in order. Output is also saved in `results/`.

Plain Terraform works too (the scripts just add the login token and the checks):

```bash
cd terraform
export GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token)
terraform init
terraform apply
terraform output
terraform destroy
```

To use another project: copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars`,
set `project_id` and `hw2_bucket`, and run the scripts with `PROJECT_ID=<id>`.
