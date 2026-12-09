# CS528 HW10: HW2 files + HW4 services + HW5 database logging + HW8 load balancing,
# all declared in Terraform. Every resource name starts with "hw10-" so it is easy to
# tell apart from earlier homework (which Terraform never touches).

locals {
  prefix    = "hw10"
  web_tag   = "hw10-web"
  all_tag   = "hw10-vm"
  app_dir   = "${path.module}/../app"
  app_files = ["server.py", "listener.py", "show_tables.py", "requirements.txt", "http-client.pyc.b64"]
  # Changing any app file changes this hash, which is stored in VM metadata so a
  # `terraform apply` after a code change shows up in the plan.
  app_hash = sha1(join("", [for f in local.app_files : filesha1("${local.app_dir}/${f}")]))
}

# ------------------------------------------------------------------ APIs
# disable_on_destroy = false: earlier homework uses these APIs, so destroy must leave them on.
resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "sqladmin.googleapis.com",
    "pubsub.googleapis.com",
    "logging.googleapis.com",
    "iam.googleapis.com",
    "storage.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

data "google_compute_network" "default" {
  name       = "default"
  depends_on = [google_project_service.apis]
}

# ------------------------------------------------------------------ service accounts
resource "google_service_account" "web" {
  account_id   = "${local.prefix}-web-sa"
  display_name = "CS528 HW10 web servers"
  depends_on   = [google_project_service.apis]
}

resource "google_service_account" "listener" {
  account_id   = "${local.prefix}-listener-sa"
  display_name = "CS528 HW10 Pub/Sub listener + client VM"
  depends_on   = [google_project_service.apis]
}

# Project-level roles (google_project_iam_member only ADDS one member; it never
# rewrites the project's policy, so earlier homework bindings are safe).
resource "google_project_iam_member" "web_roles" {
  for_each = toset(["roles/logging.logWriter", "roles/cloudsql.client"])
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.web.email}"
}

resource "google_project_iam_member" "listener_log" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.listener.email}"
}

# ------------------------------------------------------------------ Cloud Storage
# The HW2 bucket already exists and is NOT managed here: we only give the web servers
# read access to it. Destroy removes just this one grant.
resource "google_storage_bucket_iam_member" "web_reads_hw2" {
  bucket = var.hw2_bucket
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.web.email}"
}

# New bucket for HW10's code. The VMs' startup scripts download the app from here.
resource "google_storage_bucket" "code" {
  name                        = "${var.project_id}-hw10-code"
  location                    = upper(var.region)
  uniform_bucket_level_access = true
  force_destroy               = true # it only holds files Terraform uploaded
  depends_on                  = [google_project_service.apis]
}

resource "google_storage_bucket_object" "app" {
  for_each = toset(local.app_files)
  bucket   = google_storage_bucket.code.name
  name     = "app/${each.value}"
  source   = "${local.app_dir}/${each.value}"
}

resource "google_storage_bucket_iam_member" "code_readers" {
  for_each = {
    web      = google_service_account.web.email
    listener = google_service_account.listener.email
  }
  bucket = google_storage_bucket.code.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${each.value}"
}

# ------------------------------------------------------------------ Pub/Sub (HW4)
resource "google_pubsub_topic" "forbidden" {
  name       = "${local.prefix}-forbidden-requests"
  depends_on = [google_project_service.apis]
}

resource "google_pubsub_subscription" "forbidden" {
  name                       = "${local.prefix}-forbidden-requests-sub"
  topic                      = google_pubsub_topic.forbidden.id
  ack_deadline_seconds       = 20
  message_retention_duration = "3600s"
}

resource "google_pubsub_topic_iam_member" "web_publishes" {
  topic  = google_pubsub_topic.forbidden.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${google_service_account.web.email}"
}

resource "google_pubsub_subscription_iam_member" "listener_subscribes" {
  subscription = google_pubsub_subscription.forbidden.id
  role         = "roles/pubsub.subscriber"
  member       = "serviceAccount:${google_service_account.listener.email}"
}

# ------------------------------------------------------------------ Cloud SQL (HW5)
# A new, temporary instance just for HW10 (hw5-db is left alone). Instance names
# cannot be reused for a while after deletion, so a short random suffix is added.
resource "random_id" "db_suffix" {
  byte_length = 2
}

resource "random_password" "db" {
  length  = 24
  special = false
}

resource "google_sql_database_instance" "db" {
  name                = "${local.prefix}-db-${random_id.db_suffix.hex}"
  database_version    = "MYSQL_8_0"
  region              = var.region
  deletion_protection = false # so `terraform destroy` can remove it

  settings {
    tier              = var.db_tier
    edition           = "ENTERPRISE"
    availability_type = "ZONAL"
    disk_size         = 10
    disk_autoresize   = false

    backup_configuration {
      enabled = false
    }
    # Public IP with NO authorized networks: nobody can connect directly. The web
    # servers use the Cloud SQL Python Connector, which authenticates with IAM.
    ip_configuration {
      ipv4_enabled = true
    }
  }
  depends_on = [google_project_service.apis]
}

# The database itself. Its TABLES are created by the web servers at start-up
# (CREATE TABLE IF NOT EXISTS under a MySQL lock), never dropped.
resource "google_sql_database" "hw10" {
  name     = "hw10"
  instance = google_sql_database_instance.db.name
}

resource "google_sql_user" "app" {
  name     = "hw10-user"
  instance = google_sql_database_instance.db.name
  host     = "%"
  password = random_password.db.result
}

# ------------------------------------------------------------------ firewall
resource "google_compute_firewall" "http" {
  name          = "${local.prefix}-allow-http"
  network       = data.google_compute_network.default.name
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"] # passthrough LB keeps the client's own IP
  target_tags   = [local.web_tag]
  allow {
    protocol = "tcp"
    ports    = ["80"]
  }
}

resource "google_compute_firewall" "health_checks" {
  name    = "${local.prefix}-allow-health-checks"
  network = data.google_compute_network.default.name
  # Google's health-check probers for passthrough network load balancers
  source_ranges = ["35.191.0.0/16", "209.85.152.0/22", "209.85.204.0/22"]
  target_tags   = [local.web_tag]
  allow {
    protocol = "tcp"
    ports    = ["80"]
  }
}

resource "google_compute_firewall" "ssh" {
  name          = "${local.prefix}-allow-ssh"
  network       = data.google_compute_network.default.name
  source_ranges = var.ssh_source_ranges
  target_tags   = [local.all_tag]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# ------------------------------------------------------------------ web-server VMs (HW4/HW5)
resource "google_compute_instance" "web" {
  for_each     = var.web_zones
  name         = "${local.prefix}-web-${each.key}"
  zone         = each.value
  machine_type = var.web_machine_type
  tags         = [local.web_tag, local.all_tag]

  boot_disk {
    auto_delete = true # destroyed with the VM
    initialize_params {
      image = var.vm_image
      size  = 10
    }
  }

  network_interface {
    network = data.google_compute_network.default.name
    access_config {} # ephemeral public IP for apt/pip (released with the VM)
  }

  service_account {
    email  = google_service_account.web.email
    scopes = ["cloud-platform"] # what it may do is limited by its IAM roles above
  }

  metadata = {
    startup-script = file("${path.module}/../scripts/startup-web.sh")
    code-bucket    = google_storage_bucket.code.name
    app-hash       = local.app_hash
    bucket-name    = var.hw2_bucket
    topic-id       = google_pubsub_topic.forbidden.name
    db-connection  = google_sql_database_instance.db.connection_name
    db-name        = google_sql_database.hw10.name
    db-user        = google_sql_user.app.name
    db-pass        = random_password.db.result
  }

  # stop/start from the failover test must not make Terraform want to change the VM
  allow_stopping_for_update = true

  depends_on = [
    google_storage_bucket_object.app,
    google_storage_bucket_iam_member.code_readers,
    google_storage_bucket_iam_member.web_reads_hw2,
    google_project_iam_member.web_roles,
    google_pubsub_topic_iam_member.web_publishes,
  ]
}

# ------------------------------------------------------------------ Pub/Sub listener + client VM
resource "google_compute_instance" "listener" {
  name         = "${local.prefix}-listener"
  zone         = var.listener_zone
  machine_type = var.listener_machine_type
  tags         = [local.all_tag]

  boot_disk {
    auto_delete = true
    initialize_params {
      image = var.vm_image
      size  = 10
    }
  }

  network_interface {
    network = data.google_compute_network.default.name
    access_config {}
  }

  service_account {
    email  = google_service_account.listener.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    startup-script  = file("${path.module}/../scripts/startup-listener.sh")
    code-bucket     = google_storage_bucket.code.name
    app-hash        = local.app_hash
    subscription-id = google_pubsub_subscription.forbidden.name
  }

  allow_stopping_for_update = true

  depends_on = [
    google_storage_bucket_object.app,
    google_storage_bucket_iam_member.code_readers,
    google_pubsub_subscription_iam_member.listener_subscribes,
    google_project_iam_member.listener_log,
  ]
}

# ------------------------------------------------------------------ load balancer (HW8)
# Regional external passthrough Network Load Balancer: TCP 80 goes straight to the
# VMs, so every HTTP method (PUT, TRACE, CONNECT, ...) reaches the app unchanged and
# the app sees the real client IP.
resource "google_compute_address" "lb" {
  name       = "${local.prefix}-lb-ip"
  region     = var.region
  depends_on = [google_project_service.apis]
}

# One unmanaged instance group per zone, each holding that zone's web VM
resource "google_compute_instance_group" "web" {
  for_each  = var.web_zones
  name      = "${local.prefix}-web-${each.key}-group"
  zone      = each.value
  instances = [google_compute_instance.web[each.key].self_link]
}

resource "google_compute_region_health_check" "web" {
  name                = "${local.prefix}-web-health"
  region              = var.region
  check_interval_sec  = var.health_check_interval_sec
  timeout_sec         = var.health_check_interval_sec
  healthy_threshold   = 2
  unhealthy_threshold = var.unhealthy_threshold

  # /healthz answers 200 straight away and is never written to the database or logs
  http_health_check {
    port         = 80
    request_path = "/healthz"
  }
}

resource "google_compute_region_backend_service" "web" {
  name                            = "${local.prefix}-web-backend"
  region                          = var.region
  protocol                        = "TCP"
  load_balancing_scheme           = "EXTERNAL"
  health_checks                   = [google_compute_region_health_check.web.id]
  session_affinity                = "NONE" # spread new connections over both VMs
  connection_draining_timeout_sec = 0

  dynamic "backend" {
    for_each = google_compute_instance_group.web
    content {
      group          = backend.value.self_link
      balancing_mode = "CONNECTION"
    }
  }
}

resource "google_compute_forwarding_rule" "web" {
  name                  = "${local.prefix}-web-lb"
  region                = var.region
  ip_address            = google_compute_address.lb.address
  ip_protocol           = "TCP"
  port_range            = "80"
  load_balancing_scheme = "EXTERNAL"
  backend_service       = google_compute_region_backend_service.web.id
}
