"""S3 storage helpers for the Lambda deployment.

All functions are safe to call when S3 is not configured (local development):
if the ``UPLOAD_BUCKET`` environment variable is missing they silently do
nothing, and any boto3 error is swallowed so a storage failure can never break
a prediction.
"""

import io
import json
import os

# Bucket name comes from the Lambda environment. When unset (local dev) every
# helper becomes a no-op so ``uvicorn api.main:app`` keeps working with no AWS
# configuration.
UPLOAD_BUCKET = os.getenv("UPLOAD_BUCKET")

# Lazily-created boto3 client (creating it at import time would require AWS
# credentials even for local runs).
_s3_client = None


def _enabled():
    """Return True only when a bucket is configured."""
    return bool(UPLOAD_BUCKET)


def _client():
    """Return a cached boto3 S3 client, creating it on first use."""
    global _s3_client
    if _s3_client is None:
        import boto3  # imported lazily so local runs don't require boto3 config
        _s3_client = boto3.client("s3")
    return _s3_client


def save_image(image_bytes, filename):
    """Store an uploaded image under ``uploads/<filename>``.

    Returns the object key on success, or ``None`` when S3 is disabled or the
    upload fails.
    """
    if not _enabled():
        return None
    key = f"uploads/{filename}"
    try:
        _client().put_object(
            Bucket=UPLOAD_BUCKET,
            Key=key,
            Body=image_bytes,
            ContentType="image/jpeg",
        )
        return key
    except Exception as error:  # never break the prediction on storage errors
        print(f"S3 save_image failed: {error}")
        return None


def save_result(scan_id, result):
    """Store a result JSON under ``results/<scan_id>.json``.

    Returns the object key on success, or ``None`` when S3 is disabled or the
    upload fails.
    """
    if not _enabled():
        return None
    key = f"results/{scan_id}.json"
    try:
        _client().put_object(
            Bucket=UPLOAD_BUCKET,
            Key=key,
            Body=json.dumps(result).encode("utf-8"),
            ContentType="application/json",
        )
        return key
    except Exception as error:
        print(f"S3 save_result failed: {error}")
        return None


def list_results(limit=10):
    """Return the ``limit`` most recent result summaries from S3.

    Each summary is a dict with ``scan_id``, ``timestamp``, ``status`` and
    ``medicine_name``. Returns an empty list when S3 is disabled or on error.
    """
    if not _enabled():
        return []
    try:
        client = _client()
        paginator = client.get_paginator("list_objects_v2")
        objects = []
        for page in paginator.paginate(Bucket=UPLOAD_BUCKET, Prefix="results/"):
            for obj in page.get("Contents", []):
                objects.append(obj)

        # Newest first based on the object's last-modified timestamp.
        objects.sort(key=lambda o: o.get("LastModified"), reverse=True)

        history = []
        for obj in objects[: max(0, int(limit))]:
            key = obj["Key"]
            try:
                body = client.get_object(Bucket=UPLOAD_BUCKET, Key=key)["Body"].read()
                data = json.loads(body.decode("utf-8"))
            except Exception as read_error:
                print(f"S3 read {key} failed: {read_error}")
                continue

            api_result = data.get("api_verification") or {}
            medicine_name = (
                api_result.get("medicine_name")
                or data.get("detected_medicine")
                or (data.get("detected_text") or "").strip()
            )
            history.append({
                "scan_id": data.get("scan_id") or key.split("/")[-1].replace(".json", ""),
                "timestamp": data.get("timestamp") or obj.get("LastModified"),
                "status": data.get("status"),
                "medicine_name": medicine_name,
            })
        return history
    except Exception as error:
        print(f"S3 list_results failed: {error}")
        return []