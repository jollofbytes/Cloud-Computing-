"""CS528 HW10 Pub/Sub listener (the HW4 second app).

Prints every forbidden-country request the web servers publish. On the VM it runs
as a systemd service whose output goes to the serial console, so test.sh can show
it with `gcloud compute instances get-serial-port-output` (no SSH needed).
No key file: on a VM the Google libraries use the VM's service account.
"""
import datetime
import json
import os

from google.cloud import pubsub_v1

PROJECT_ID = os.environ.get("PROJECT_ID", "solar-attic-508721-n0")
SUBSCRIPTION_ID = os.environ.get("SUBSCRIPTION_ID", "hw10-forbidden-requests-sub")

subscriber = pubsub_v1.SubscriberClient()
subscription_path = subscriber.subscription_path(PROJECT_ID, SUBSCRIPTION_ID)


def callback(message):
    try:
        data = json.loads(message.data.decode("utf-8"))
        now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
        print(f"{now} FORBIDDEN: {data.get('method')} request from {data.get('country')} "
              f"for {data.get('filename')} was denied (served by {data.get('backend')})",
              flush=True)
    except Exception as e:
        print(f"Could not read message: {e}", flush=True)
    message.ack()


if __name__ == "__main__":
    print(f"Listening on {subscription_path}", flush=True)
    future = subscriber.subscribe(subscription_path, callback=callback)
    with subscriber:
        future.result()  # block forever, handling messages as they arrive
