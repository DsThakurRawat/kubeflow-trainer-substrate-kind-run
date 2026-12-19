#!/usr/bin/env bash
# Stage 30: the rollout phase, executed by a real Agent Substrate actor.
# For each iteration: new ActorTemplate (env is immutable) -> new actor ->
# egress policy -> resume through the router, which returns only when the
# rollout's wakeup probe answers.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

IMAGE_REF=$(cat "${OUT}/image-ref.txt")
export RL_S3_ENDPOINT="http://127.0.0.1:19000"
export RL_S3_ACCESS_KEY="rustfsadmin"
export RL_S3_SECRET_KEY="rustfsadmin"
export RL_S3_BUCKET="rl-trajectories"
export OUT_DIR="${OUT}"

say "port-forwarding the trajectory store for object checks"
kubectl -n rl port-forward svc/trajstore 19000:9000 > "${OUT}/30-store-pf.log" 2>&1 &
PF_PID=$!
sleep 5
python3 scripts/s3.py list "rl/" 2>&1 | tee -a "${OUT}/30-s3-before.log" || true

say "creating atespace ate-rl"
kubectl ate create atespace ate-rl 2>&1 | tee -a "${OUT}/30-atespace.log" || true
kubectl ate get atespace ate-rl 2>&1 | tee -a "${OUT}/30-atespace.log" || true

# Seed the policy the first rollout reads, so the policy URI is exercised on the
# read side too, not just handed over as a string.
echo '{"policy_iteration": 1, "parent_policy": null, "note": "seed policy, no training yet"}' > "${OUT}/policy-1.json"
python3 - <<'PY' 2>&1 | tee -a "${OUT}/30-seed.log"
import json, os, boto3
from botocore.client import Config
c = boto3.client("s3", endpoint_url=os.environ["RL_S3_ENDPOINT"],
                 aws_access_key_id=os.environ["RL_S3_ACCESS_KEY"],
                 aws_secret_access_key=os.environ["RL_S3_SECRET_KEY"],
                 region_name="us-east-1", config=Config(s3={"addressing_style": "path"}))
body = open(os.path.join(os.environ["OUT_DIR"], "policy-1.json"), "rb").read()
c.put_object(Bucket="rl-trajectories", Key="rl/policies/policy-1.json", Body=body)
print("seeded s3://rl-trajectories/rl/policies/policy-1.json")
PY

FAILED=0
for N in 1 2 3; do
  TRAJ_URI="s3://rl-trajectories/rl/iter-${N}/trajectories.jsonl"
  POLICY_URI="s3://rl-trajectories/rl/policies/policy-${N}.json"
  ACTOR="rl-actor-${N}"
  TEMPLATE="rl-rollout-iter-${N}"
  PORT=$((18000 + N))

  say "iteration ${N}: template ${TEMPLATE}, actor ${ACTOR}"
  sed -e "s|__ITER__|${N}|g" \
      -e "s|__TRAJ_URI__|${TRAJ_URI}|g" \
      -e "s|__POLICY_URI__|${POLICY_URI}|g" \
      -e "s|__IMAGE__|${IMAGE_REF}|g" \
      manifests/actor-template.yaml.tmpl > "${OUT}/template-${N}.yaml"
  kubectl ate create actor-template -f "${OUT}/template-${N}.yaml" 2>&1 | tee -a "${OUT}/30-template.log"
  TPL_RC=${PIPESTATUS[0]}
  kubectl ate get actor-template "${TEMPLATE}" -a ate-rl -o yaml 2>&1 | tee -a "${OUT}/30-template-${N}.yaml"
  if [ "${TPL_RC}" != "0" ]; then
    status "30-iter${N}" FAIL "actor template creation failed"
    FAILED=1; break
  fi

  kubectl ate create actor "${ACTOR}" -a ate-rl --template "${TEMPLATE}" 2>&1 | tee -a "${OUT}/30-actor.log"
  kubectl ate create egress-policy "${ACTOR}" -a ate-rl -f manifests/egress-policy.yaml 2>&1 | tee -a "${OUT}/30-egress-${N}.log"
  kubectl ate get actor "${ACTOR}" -a ate-rl 2>&1 | tee -a "${OUT}/30-actor-${N}-before.log"

  say "iteration ${N}: resuming through the router (blocks until the rollout finishes)"
  kubectl ate proxy actor "${ACTOR}" "${PORT}:8080" -a ate-rl > "${OUT}/30-proxy-${N}.log" 2>&1 &
  PROXY_PID=$!
  sleep 6
  START=$(date +%s)
  CODE=$(curl -s -o "${OUT}/30-readyz-${N}.json" -w '%{http_code}' --max-time 600 "http://127.0.0.1:${PORT}/readyz" || echo 000)
  ELAPSED=$(( $(date +%s) - START ))
  kill "${PROXY_PID}" 2>/dev/null || true
  echo "iteration ${N}: /readyz -> HTTP ${CODE} after ${ELAPSED}s" | tee -a "${OUT}/30-rollout.log"
  cat "${OUT}/30-readyz-${N}.json" | tee -a "${OUT}/30-rollout.log" || true

  kubectl ate get actor "${ACTOR}" -a ate-rl -o yaml 2>&1 | tee -a "${OUT}/30-actor-${N}-after.yaml"
  kubectl ate logs actor "${ACTOR}" -a ate-rl 2>&1 | tee -a "${OUT}/30-actor-${N}-logs.txt" || true

  if [ "${CODE}" != "200" ]; then
    status "30-iter${N}" FAIL "rollout did not complete (readyz HTTP ${CODE})"
    dump_cluster "30-dump-iter${N}"
    dump_logs_ns ate-system "30-logs-ate-system-iter${N}"
    FAILED=1; break
  fi

  # Evidence that the actor's bytes really are in the store.
  python3 scripts/s3.py list "rl/iter-${N}/" 2>&1 | tee -a "${OUT}/30-s3-iter${N}.json"
  python3 scripts/s3.py cat "rl/iter-${N}/_DONE" 2>&1 | tee -a "${OUT}/30-done-iter${N}.json"
  status "30-iter${N}" PASS "rollout completed in ${ELAPSED}s, trajectories at ${TRAJ_URI}"

  say "iteration ${N}: suspending the actor (frees the worker)"
  kubectl ate suspend actor "${ACTOR}" -a ate-rl --mode=sync 2>&1 | tee -a "${OUT}/30-suspend-${N}.log" || true
  kubectl ate get actor "${ACTOR}" -a ate-rl 2>&1 | tee -a "${OUT}/30-actor-${N}-suspended.log" || true
done

kill "${PF_PID}" 2>/dev/null || true
if [ "${FAILED}" != "0" ]; then
  exit 1
fi
