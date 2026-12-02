# HW9 web server image. Built in the cloud by deploy.sh with `gcloud builds submit`
# (no Docker needed on your own computer) and stored in Artifact Registry.
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 PORT=8080
WORKDIR /app

# Libraries first, so this layer is cached when only main.py changes
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .

# No credentials in the image: on GKE, Workload Identity gives the pod its identity.
USER nobody
EXPOSE 8080
CMD ["python", "main.py"]
