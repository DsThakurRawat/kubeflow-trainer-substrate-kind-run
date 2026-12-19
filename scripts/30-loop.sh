#!/usr/bin/env bash
# The phased loop, interleaved: for each iteration, roll out on a real Substrate
# actor, then train on a TrainJob, then the next iteration reads the policy the
# previous TrainJob wrote. This is the shape kubeflow/trainer#4475 describes.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

IMAGE_REF=$(cat "${OUT}/image-ref.txt")
export RL_S3_ENDPOINT="http://127.0.0.1:19000"
export RL_S3_ACCESS_KEY="rladmin"
export RL_S3_SECRET_KEY="rladmin123"
export RL_S3_BUCKET="rl-trajectories"
export OUT_DIR="${OUT}"

say "port-forwarding the trajectory store for object checks"
kubectl -n rl port-forward svc/trajstore 19000:9000 > "${OUT}/30-store-pf.log" 2>&1 &
PF_PID=$!
sleep 5

say "creating atespace ate-rl"
kubectl ate create atespace ate-rl 2>&1 | tee -a "${OUT}/30-atespace.log" || true
kubectl ate get atespace ate-rl 2>&1 | tee -a "${OUT}/30-atespace.log" || true

# Seed the policy the first rollout reads.
echo '{"policy_iteration": 1, "parent_policy": null, "note": "seed policy, no training yet"}' > "${OUT}/policy-1.json"
python3 - <<'PY' 2>&1 | tee -a "${OUT}/30-seed.log"
import os, boto3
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
  TRAINJOB="rl-train-iter-${N}"
  PORT=$((18000 + N))

  # ---------------- rollout phase ----------------
  say "iteration ${N}: rollout on a Substrate actor"
  sed -e "s|__ITER__|${N}|g" \
      -e "s|__TRAJ_URI__|${TRAJ_URI}|g" \
      -e "s|__POLICY_URI__|${POLICY_URI}|g" \
      -e "s|__IMAGE__|${IMAGE_REF}|g" \
      manifests/actor-template.yaml.tmpl > "${OUT}/template-${N}.yaml"
  kubectl ate create actor-template -f "${OUT}/template-${N}.yaml" 2>&1 | tee -a "${OUT}/30-template.log"
  if [ "${PIPESTATUS[0]}" != "0" ]; then status "30-iter${N}" FAIL "actor template creation failed"; FAILED=1; break; fi
  kubectl ate create actor "${ACTOR}" -a ate-rl --template "${TEMPLATE}" 2>&1 | tee -a "${OUT}/30-actor.log"
  kubectl ate create egress-policy "${ACTOR}" -a ate-rl -f manifests/egress-policy.yaml 2>&1 | tee -a "${OUT}/30-egress-${N}.log"
  kubectl ate get actor "${ACTOR}" -a ate-rl 2>&1 | tee -a "${OUT}/30-actor-${N}-before.log"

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
    dump_cluster "30-dump-iter${N}"; dump_logs_ns ate-system "30-logs-ate-system-iter${N}"
    FAILED=1; break
  fi
  python3 scripts/s3.py list "rl/iter-${N}/" 2>&1 | tee -a "${OUT}/30-s3-iter${N}.json"
  python3 scripts/s3.py cat "rl/iter-${N}/_DONE" 2>&1 | tee -a "${OUT}/30-done-iter${N}.json"
  status "30-iter${N}" PASS "rollout completed in ${ELAPSED}s, trajectories at ${TRAJ_URI}"

  say "iteration ${N}: suspending the actor"
  kubectl ate suspend actor "${ACTOR}" -a ate-rl --mode=sync 2>&1 | tee -a "${OUT}/30-suspend-${N}.log" || true

  # ---------------- training phase ----------------
  say "iteration ${N}: training on TrainJob ${TRAINJOB}"
  sed -e "s|__ITER__|${N}|g" -e "s|__IMAGE__|localhost:5001/rl-harness:dev|g" \
    manifests/trainjob.yaml.tmpl > "${OUT}/trainjob-${N}.yaml"
  TSTART=$(date +%s)
  kubectl apply -f "${OUT}/trainjob-${N}.yaml" 2>&1 | tee -a "${OUT}/40-trainjob-${N}.log"
  if [ "${PIPESTATUS[0]}" != "0" ]; then status "40-iter${N}" FAIL "TrainJob apply failed"; FAILED=1; break; fi
  kubectl -n default get trainjob "${TRAINJOB}" -o yaml 2>&1 | tee -a "${OUT}/40-trainjob-${N}-applied.yaml"

  DONE=0
  for i in $(seq 1 60); do
    COND=$(kubectl -n default get trainjob "${TRAINJOB}" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
    if [ "${COND}" = "True" ]; then DONE=1; break; fi
    FAILC=$(kubectl -n default get trainjob "${TRAINJOB}" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)
    if [ "${FAILC}" = "True" ]; then break; fi
    if [ "${i}" = "12" ] || [ "${i}" = "24" ]; then
      echo "--- ${TRAINJOB} still not complete after $((i*5))s" | tee -a "${OUT}/40-train.log"
      kubectl -n default get pods -o wide 2>&1 | tee -a "${OUT}/40-train.log"
      kubectl -n default logs -l "jobset.sigs.k8s.io/jobset-name=${TRAINJOB}" --tail=40 2>&1 | tee -a "${OUT}/40-train.log" || true
    fi
    sleep 5
  done
  TELAPSED=$(( $(date +%s) - TSTART ))
  kubectl -n default get trainjob "${TRAINJOB}" -o yaml 2>&1 | tee -a "${OUT}/40-trainjob-${N}-final.yaml"
  kubectl -n default logs -l "jobset.sigs.k8s.io/jobset-name=${TRAINJOB}" --tail=200 2>&1 | tee -a "${OUT}/40-trainjob-${N}-logs.txt" || true
  if [ "${DONE}" != "1" ]; then
    status "40-iter${N}" FAIL "TrainJob did not reach Complete"
    kubectl -n default describe trainjob "${TRAINJOB}" 2>&1 | tee -a "${OUT}/40-trainjob-${N}-describe.txt" || true
    FAILED=1; break
  fi
  echo "iteration ${N}: TrainJob Complete after ${TELAPSED}s" | tee -a "${OUT}/40-train.log"
  status "40-iter${N}" PASS "TrainJob completed in ${TELAPSED}s"

  # The next iteration must read the policy this TrainJob just wrote.
  NEXT_KEY="rl/policies/policy-$((N+1)).json"
  if python3 scripts/s3.py stat "${NEXT_KEY}" >/dev/null 2>&1; then
    status "45-iter${N}" PASS "trainer wrote ${NEXT_KEY}, next rollout can read it"
  else
    status "45-iter${N}" FAIL "trainer did not write ${NEXT_KEY}"
    FAILED=1; break
  fi
done

kill "${PF_PID}" 2>/dev/null || true
if [ "${FAILED}" != "0" ]; then exit 1; fi
