#!/bin/bash
# HW10 web-server VM startup script (Terraform puts it in the VM's metadata).
# Runs as root at EVERY boot and is safe to rerun:
#   - installs Python + the pinned packages only if they are missing,
#   - downloads the latest app code from the HW10 code bucket,
#   - writes the settings to /etc/hw10/web.env (readable by root only),
#   - (re)starts the systemd service, which is also enabled to start on its own at boot.
set -euo pipefail

MD=http://metadata.google.internal/computeMetadata/v1
md()   { curl -sf -H "Metadata-Flavor: Google" "$MD/$1"; }
attr() { md "instance/attributes/$1"; }

APP=/opt/hw10
CODE_BUCKET=$(attr code-bucket)
echo "HW10 web startup on $(hostname): code from gs://$CODE_BUCKET"

# 1. Python virtual environment (first boot only)
if [ ! -x "$APP/venv/bin/python" ]; then
  APT="apt-get -o DPkg::Lock::Timeout=300"   # wait if another installer is running at boot
  $APT update -y
  $APT install -y python3-venv
  mkdir -p "$APP"
  python3 -m venv "$APP/venv"
fi

# 2. App code + pinned dependencies (pip skips anything already installed)
for f in server.py show_tables.py requirements.txt; do
  gcloud storage cp --quiet "gs://$CODE_BUCKET/app/$f" "$APP/$f"
done
"$APP/venv/bin/pip" install -q --disable-pip-version-check -r "$APP/requirements.txt"

# 3. Settings (the DB password stays out of the unit file and the code)
mkdir -p /etc/hw10
umask 077
cat > /etc/hw10/web.env <<EOF
PROJECT_ID=$(md project/project-id)
BUCKET_NAME=$(attr bucket-name)
TOPIC_ID=$(attr topic-id)
DB_CONNECTION=$(attr db-connection)
DB_NAME=$(attr db-name)
DB_USER=$(attr db-user)
DB_PASS=$(attr db-pass)
PORT=80
PYTHONUNBUFFERED=1
EOF
umask 022

# 4. systemd service: starts at boot, restarts if it ever crashes
cat > /etc/systemd/system/hw10-web.service <<EOF
[Unit]
Description=CS528 HW10 file server
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$APP
EnvironmentFile=/etc/hw10/web.env
ExecStart=$APP/venv/bin/python $APP/server.py
StandardOutput=journal+console
StandardError=journal+console
Restart=always
RestartSec=2
# server.py drains for 30 s after SIGTERM before exiting
TimeoutStopSec=45

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable hw10-web
systemctl restart hw10-web
echo "HW10 web startup finished: hw10-web is $(systemctl is-active hw10-web)"
