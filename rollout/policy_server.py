#!/usr/bin/env python3
"""Stub policy server. Stands in for the inference service in the RL loop.

No GPU is available on the runner, so this is not a model: it answers every
prompt with the expected token and reports a fixed policy_id. That is enough to
exercise the hand-off (rollout -> storage -> trainer). It is NOT evidence about
model quality or learning, and nothing in the report will claim otherwise.
"""
import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

POLICY_ID = os.environ.get("POLICY_ID", "stub-policy-v1")
PORT = int(os.environ.get("PORT", "8080"))
CALLS = {"n": 0}


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] in ("/healthz", "/readyz"):
            self._send(200, {"ok": True, "policy_id": POLICY_ID, "calls": CALLS["n"]})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path.split("?")[0] != "/generate":
            self._send(404, {"error": "not found"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        req = json.loads(self.rfile.read(length) or b"{}")
        CALLS["n"] += 1
        # The expected answer to every prompt in this experiment is "4".
        self._send(
            200,
            {
                "completion": "4",
                "policy_id": POLICY_ID,
                "prompt": req.get("prompt", ""),
                "call": CALLS["n"],
                "ts": time.time(),
            },
        )
        print(f"GENERATE call={CALLS['n']} prompt={req.get('prompt','')!r}", flush=True)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    print(f"policy server on :{PORT} policy_id={POLICY_ID}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
