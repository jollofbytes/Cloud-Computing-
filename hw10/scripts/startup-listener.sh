#!/bin/bash
# HW10 listener VM startup script (Terraform puts it in the VM's metadata).
# Runs as root at every boot and is safe to rerun. This VM does two jobs:
#   1. the Pub/Sub listener (systemd service hw10-listener, starts at boot), and
#   2. the course http-client (command `http-client`), so the client runs on a VM
#      that is separate from both web servers.
set -euo pipefail

MD=http://metadata.google.internal/computeMetadata/v1
md()   { curl -sf -H "Metadata-Flavor: Google" "$MD/$1"; }
attr() { md "instance/attributes/$1"; }

APP=/opt/hw10
CODE_BUCKET=$(attr code-bucket)
echo "HW10 listener startup on $(hostname): code from gs://$CODE_BUCKET"

if [ ! -x "$APP/venv/bin/python" ]; then
  APT="apt-get -o DPkg::Lock::Timeout=300"
  $APT update -y
  $APT install -y python3-venv python3-certifi   # certifi: the course client's only extra need
  mkdir -p "$APP"
  python3 -m venv "$APP/venv"
fi

for f in listener.py requirements.txt http-client.pyc.b64; do
  gcloud storage cp --quiet "gs://$CODE_BUCKET/app/$f" "$APP/$f"
done
# same pinned version as the web servers
"$APP/venv/bin/pip" install -q --disable-pip-version-check \
  "$(grep '^google-cloud-pubsub==' "$APP/requirements.txt")"

# The course client is Python 3.12 bytecode; Ubuntu 24.04's python3 is 3.12.
base64 -d "$APP/http-client.pyc.b64" > "$APP/http-client.pyc"
cat > /usr/local/bin/http-client <<EOF
#!/bin/bash
exec python3 $APP/http-client.pyc "\$@"
EOF
chmod +x /usr/local/bin/http-client

cat > /etc/systemd/system/hw10-listener.service <<EOF
[Unit]
Description=CS528 HW10 Pub/Sub listener (forbidden-country requests)
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$APP
Environment=PROJECT_ID=$(md project/project-id)
Environment=SUBSCRIPTION_ID=$(attr subscription-id)
Environment=PYTHONUNBUFFERED=1
ExecStart=$APP/venv/bin/python $APP/listener.py
StandardOutput=journal+console
StandardError=journal+console
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable hw10-listener
systemctl restart hw10-listener
echo "HW10 listener startup finished: hw10-listener is $(systemctl is-active hw10-listener)"
