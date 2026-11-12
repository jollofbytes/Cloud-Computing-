#!/usr/bin/env bash
# Run the HW7 Beam pipeline and time it.
#   ./run_hw7.sh local      -> runs on this laptop (DirectRunner)
#   ./run_hw7.sh dataflow   -> runs on Google Cloud Dataflow
# Results are printed and saved to out/<mode>-results.txt (and, for
# Dataflow, to gs://$BUCKET/hw7/out/dataflow-results.txt).
set -euo pipefail
cd "$(dirname "$0")"

PROJECT="solar-attic-508721-n0"
REGION="us-central1"
BUCKET="cs528hww2"
INPUT="gs://$BUCKET/CS528-HW_2-output-x2Yenv/*.html"
PY=".venv/bin/python"
MODE="${1:-local}"
mkdir -p out

# Beam uses "application default" credentials, separate from gcloud's login.
if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
  echo "Please run: gcloud auth application-default login"; exit 1
fi

LOG="out/$MODE-log.txt"   # full Beam log, in case something goes wrong
start=$(date +%s)
case "$MODE" in
  local)
    rm -f out/local-results.txt
    # FnApiRunner = Beam's built-in local runner. 32 threads, because reading
    # from GCS is mostly waiting on the network. (Beam's default local runner,
    # Prism, read the pages one at a time and timed out after 5 minutes.)
    $PY hw7_beam.py --input "$INPUT" --output out/local \
      --runner FnApiRunner --direct_num_workers 32 --direct_running_mode multi_threading \
      > "$LOG" 2>&1 \
      || { echo "Local run FAILED - last lines of $LOG:"; tail -20 "$LOG"; exit 1; }
    ;;
  dataflow)
    gsutil -q rm -f "gs://$BUCKET/hw7/out/dataflow-results.txt" 2>/dev/null || true
    $PY hw7_beam.py --input "$INPUT" --output "gs://$BUCKET/hw7/out/dataflow" \
      --runner DataflowRunner --project "$PROJECT" --region "$REGION" \
      --temp_location "gs://$BUCKET/hw7/tmp" --staging_location "gs://$BUCKET/hw7/staging" \
      --job_name "hw7-$(date +%Y%m%d-%H%M%S)" > "$LOG" 2>&1 \
      || { echo "Dataflow run FAILED - last lines of $LOG:"; tail -20 "$LOG"; exit 1; }
    echo "Job: $(gcloud dataflow jobs list --region "$REGION" --limit 1 --format='value(id,name,state)')"
    gsutil cp -q "gs://$BUCKET/hw7/out/dataflow-results.txt" out/dataflow-results.txt
    ;;
  *) echo "usage: $0 local|dataflow"; exit 1 ;;
esac
end=$(date +%s)
cat "out/$MODE-results.txt"
echo
echo "Wall-clock time ($MODE): $((end - start)) s" | tee "out/$MODE-time.txt"
