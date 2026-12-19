#!/usr/bin/env python3
"""Tiny S3 helper for the runner: list / cat / stat objects in the in-cluster store."""
import json
import os
import sys

import boto3
from botocore.client import Config

cli = boto3.client(
    "s3",
    endpoint_url=os.environ["RL_S3_ENDPOINT"],
    aws_access_key_id=os.environ["RL_S3_ACCESS_KEY"],
    aws_secret_access_key=os.environ["RL_S3_SECRET_KEY"],
    region_name="us-east-1",
    config=Config(s3={"addressing_style": "path"}),
)
BUCKET = os.environ.get("RL_S3_BUCKET", "ate-snapshots")


def main():
    cmd = sys.argv[1]
    if cmd == "list":
        prefix = sys.argv[2] if len(sys.argv) > 2 else ""
        out = []
        for page in cli.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=prefix):
            for o in page.get("Contents", []):
                out.append({"key": o["Key"], "bytes": o["Size"], "modified": o["LastModified"].isoformat()})
        print(json.dumps(out, indent=2))
    elif cmd == "cat":
        obj = cli.get_object(Bucket=BUCKET, Key=sys.argv[2])
        sys.stdout.write(obj["Body"].read().decode())
    elif cmd == "stat":
        obj = cli.head_object(Bucket=BUCKET, Key=sys.argv[2])
        print(json.dumps({"key": sys.argv[2], "bytes": obj["ContentLength"]}))
    else:
        raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
