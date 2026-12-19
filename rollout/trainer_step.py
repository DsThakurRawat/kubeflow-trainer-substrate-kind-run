#!/usr/bin/env python3
"""Training step that runs in a Kubeflow Trainer TrainJob pod.

Reads the trajectories a Substrate actor wrote to KUBEFLOW_TRAINER_RL_TRAJECTORY_URI
across the storage boundary, computes the advantage signal a real trainer would
consume, and writes the next policy descriptor to policy-<iteration+1>.json.

No model is trained here: the point is whether the bytes the actor wrote are the
bytes the trainer reads, and how the two phases are sequenced.
"""
import hashlib
import json
import os
import socket
import time

import boto3
from botocore.client import Config

ITERATION = int(os.environ.get("KUBEFLOW_TRAINER_RL_ITERATION", "0"))
TRAJECTORY_URI = os.environ["KUBEFLOW_TRAINER_RL_TRAJECTORY_URI"]
POLICY_URI = os.environ["KUBEFLOW_TRAINER_RL_POLICY_URI"]
S3_ENDPOINT = os.environ["RL_S3_ENDPOINT"]


def s3():
    return boto3.client(
        "s3",
        endpoint_url=S3_ENDPOINT,
        aws_access_key_id=os.environ["RL_S3_ACCESS_KEY"],
        aws_secret_access_key=os.environ["RL_S3_SECRET_KEY"],
        region_name="us-east-1",
        config=Config(s3={"addressing_style": "path"}),
    )


def split_uri(uri):
    bucket, _, key = uri[len("s3://"):].partition("/")
    return bucket, key


def main():
    started = time.time()
    bucket, key = split_uri(TRAJECTORY_URI)
    print(f"trainer reading {TRAJECTORY_URI}", flush=True)
    obj = s3().get_object(Bucket=bucket, Key=key)
    raw = obj["Body"].read()
    print(f"trainer read {len(raw)} bytes from {TRAJECTORY_URI}", flush=True)

    lines = [json.loads(l) for l in raw.decode().splitlines() if l.strip()]
    rewards = [t["reward"] for t in lines]
    mean_reward = sum(rewards) / len(rewards) if rewards else 0.0
    advantage = [round(r - mean_reward, 6) for r in rewards]

    next_policy = f"s3://{bucket}/{key.rsplit('/', 1)[0].rsplit('/', 1)[0]}/policies/policy-{ITERATION + 1}.json"
    doc = {
        "policy_iteration": ITERATION + 1,
        "parent_policy": POLICY_URI,
        "trained_on_trajectories": TRAJECTORY_URI,
        "trajectories": len(lines),
        "mean_reward": mean_reward,
        "advantages": advantage,
        "trajectory_sha256": hashlib.sha256(raw).hexdigest(),
        "trainer_pod": socket.gethostname(),
        "read_seconds": round(time.time() - started, 3),
        "written_at": time.time(),
    }
    nb, nk = split_uri(next_policy)
    s3().put_object(Bucket=nb, Key=nk, Body=json.dumps(doc, indent=2).encode())
    print("TRAINER_SUMMARY " + json.dumps(doc), flush=True)
    print(f"trainer wrote {next_policy}", flush=True)


if __name__ == "__main__":
    main()
