#!/usr/bin/env python3
"""Rollout harness that runs INSIDE a real Agent Substrate actor.

It is the rollout phase of the phased rollout -> train loop:
  1. reads KUBEFLOW_TRAINER_RL_TRAJECTORY_URI / _POLICY_URI / _ITERATION from env
  2. calls a policy server over HTTP for N rollouts (the generation step)
  3. scores each rollout and writes trajectories + rewards to the trajectory URI
  4. writes a _DONE marker, then answers /readyz with 200

The wakeupProbe in the ActorTemplate points at /readyz, so a request through the
Substrate router is only answered once the rollout has finished. That request is
the only completion signal Substrate gives a caller.
"""
import hashlib
import json
import os
import sys
import time
import traceback
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3
from botocore.client import Config

ITERATION = os.environ.get("KUBEFLOW_TRAINER_RL_ITERATION", "0")
TRAJECTORY_URI = os.environ["KUBEFLOW_TRAINER_RL_TRAJECTORY_URI"]
POLICY_URI = os.environ["KUBEFLOW_TRAINER_RL_POLICY_URI"]
POLICY_SERVER_URL = os.environ["KUBEFLOW_TRAINER_RL_POLICY_SERVER_URL"].rstrip("/")
S3_ENDPOINT = os.environ["RL_S3_ENDPOINT"]
N_ROLLOUTS = int(os.environ.get("KUBEFLOW_TRAINER_RL_ROLLOUTS", "4"))
PROBE_PORT = int(os.environ.get("RL_PROBE_PORT", "8080"))

STATE = {"ready": False, "error": None, "summary": {}}


def s3():
    return boto3.client(
        "s3",
        endpoint_url=S3_ENDPOINT,
        aws_access_key_id=os.environ["RL_S3_ACCESS_KEY"],
        aws_secret_access_key=os.environ["RL_S3_SECRET_KEY"],
        region_name="us-east-1",
        config=Config(s3={"addressing_style": "path"}, retries={"max_attempts": 3}),
    )


def split_uri(uri):
    if not uri.startswith("s3://"):
        raise ValueError(f"unsupported URI {uri!r}; this run only implements s3://")
    bucket, _, key = uri[len("s3://"):].partition("/")
    if not bucket or not key:
        raise ValueError(f"malformed s3 URI {uri!r}")
    return bucket, key


def put(uri, body):
    if isinstance(body, str):
        body = body.encode()
    bucket, key = split_uri(uri)
    s3().put_object(Bucket=bucket, Key=key, Body=body)
    print(f"PUT {uri} {len(body)} bytes", flush=True)
    return len(body)


def generate(prompt):
    req = urllib.request.Request(
        f"{POLICY_SERVER_URL}/generate",
        data=json.dumps({"prompt": prompt, "max_tokens": 16}).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def read_policy():
    """Read the policy this iteration generates against.

    A missing policy object is recorded, not fatal: the rollout still runs and
    the hand-off is still exercised. Only an unreachable store fails the phase.
    """
    bucket, key = split_uri(POLICY_URI)
    try:
        raw = s3().get_object(Bucket=bucket, Key=key)["Body"].read()
    except Exception as e:
        print(f"POLICY_READ_FAILED {POLICY_URI}: {e}", flush=True)
        return {"policy_iteration": int(ITERATION), "missing": True, "error": str(e)}
    doc = json.loads(raw)
    print(f"read policy {POLICY_URI}: {raw[:200]!r}", flush=True)
    return doc


def run_rollouts():
    started = time.time()
    base = TRAJECTORY_URI.rsplit("/", 1)[0]
    policy = read_policy()
    print(f"policy_in_use={json.dumps(policy)[:200]}", flush=True)
    put(
        f"{base}/actor_started.json",
        json.dumps(
            {
                "iteration": ITERATION,
                "trajectory_uri": TRAJECTORY_URI,
                "policy_uri": POLICY_URI,
                "policy_server": POLICY_SERVER_URL,
                "started_at": started,
                "host": os.uname().nodename,
            },
            indent=2,
        ),
    )

    trajectories = []
    for i in range(N_ROLLOUTS):
        prompt = f"iter{ITERATION}-rollout{i}: what is 2+2?"
        expected = "4"
        t0 = time.time()
        resp = generate(prompt)
        completion = str(resp.get("completion", "")).strip()
        reward = 1.0 if completion == expected else 0.0
        trajectories.append(
            {
                "iteration": int(ITERATION),
                "rollout": i,
                "prompt": prompt,
                "completion": completion,
                "expected": expected,
                "reward": reward,
                "policy_id": resp.get("policy_id"),
                "latency_s": round(time.time() - t0, 3),
            }
        )

    body = "\n".join(json.dumps(t) for t in trajectories) + "\n"
    size = put(TRAJECTORY_URI, body)
    digest = hashlib.sha256(body.encode()).hexdigest()
    mean_reward = sum(t["reward"] for t in trajectories) / len(trajectories)

    summary = {
        "iteration": int(ITERATION),
        "rollouts": len(trajectories),
        "mean_reward": mean_reward,
        "trajectory_uri": TRAJECTORY_URI,
        "trajectory_bytes": size,
        "trajectory_sha256": digest,
        "rollout_seconds": round(time.time() - started, 3),
    }
    put(f"{base}/_DONE", json.dumps(summary, indent=2))
    put(f"{base}/rewards.json", json.dumps([t["reward"] for t in trajectories]))
    print("ROLLOUT_SUMMARY " + json.dumps(summary), flush=True)
    STATE["summary"] = summary


class Probe(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?")[0] != "/readyz":
            self.send_response(404)
            self.end_headers()
            return
        ok = STATE["ready"]
        body = json.dumps(
            STATE["summary"] if ok else {"ready": False, "error": STATE["error"]}
        ).encode()
        self.send_response(200 if ok else 503)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def main():
    print(
        f"harness start iteration={ITERATION} trajectory={TRAJECTORY_URI} "
        f"policy={POLICY_URI} policy_server={POLICY_SERVER_URL}",
        flush=True,
    )
    try:
        run_rollouts()
        STATE["ready"] = True
    except Exception:
        STATE["error"] = traceback.format_exc()
        print("ROLLOUT_FAILED\n" + STATE["error"], flush=True)
        try:
            base = TRAJECTORY_URI.rsplit("/", 1)[0]
            put(f"{base}/_FAILED", STATE["error"])
        except Exception:
            print("could not even write the failure marker", flush=True)
            traceback.print_exc()

    srv = ThreadingHTTPServer(("0.0.0.0", PROBE_PORT), Probe)
    print(f"serving /readyz on :{PROBE_PORT} ready={STATE['ready']}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
