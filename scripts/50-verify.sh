#!/usr/bin/env bash
# Stage 50: prove the hand-off. Compares the sha256 the rollout actor recorded
# for its trajectories with the sha256 the TrainJob recorded after reading them,
# which is only equal if the same bytes crossed the storage boundary.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

export RL_S3_ENDPOINT="http://127.0.0.1:19000"
export RL_S3_ACCESS_KEY="rustfsadmin"
export RL_S3_SECRET_KEY="rustfsadmin"
export RL_S3_BUCKET="rl-trajectories"

kubectl -n rl port-forward svc/trajstore 19000:9000 > "${OUT}/50-store-pf.log" 2>&1 &
PF_PID=$!
sleep 5

python3 scripts/s3.py list "rl/" > "${OUT}/50-s3-list.json" 2>&1
cat "${OUT}/50-s3-list.json" | tee -a "${OUT}/50-verify.log"

FAILED=0
for N in 1 2 3; do
  ACTOR_SHA=$(python3 scripts/s3.py cat "rl/iter-${N}/_DONE" 2>/dev/null | jq -r '.trajectory_sha256' 2>/dev/null); ACTOR_SHA=${ACTOR_SHA:-missing}
  ROLLOUTS=$(python3 scripts/s3.py cat "rl/iter-${N}/_DONE" 2>/dev/null | jq -r '.rollouts // 0')
  TRAINER_SHA=$(python3 scripts/s3.py cat "rl/policies/policy-$((N+1)).json" 2>/dev/null | jq -r '.trajectory_sha256' 2>/dev/null); TRAINER_SHA=${TRAINER_SHA:-missing}
  LINES=$(python3 scripts/s3.py cat "rl/iter-${N}/trajectories.jsonl" 2>/dev/null | grep -c . ); LINES=${LINES:-0}
  COND=$(kubectl -n default get trainjob "rl-train-iter-${N}" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
  ACTOR_STATE=$(kubectl ate get actor "rl-actor-${N}" -a ate-rl 2>/dev/null | tail -1 || true)

  {
    echo "---- iteration ${N}"
    echo "rollouts_reported: ${ROLLOUTS}"
    echo "trajectory_lines:  ${LINES}"
    echo "actor_sha256:      ${ACTOR_SHA}"
    echo "trainer_sha256:    ${TRAINER_SHA}"
    echo "trainjob_complete: ${COND}"
    echo "actor_row:         ${ACTOR_STATE}"
  } | tee -a "${OUT}/50-verify.log"

  if [ "${ACTOR_SHA}" = "missing" ] || [ "${TRAINER_SHA}" = "missing" ] || [ "${LINES}" -lt 1 ]; then
    status "50-iter${N}" FAIL "missing object: actor=${ACTOR_SHA} trainer=${TRAINER_SHA}"
    FAILED=1; continue
  fi
  if [ "${ACTOR_SHA}" = "${TRAINER_SHA}" ]; then
    status "50-iter${N}" PASS "identical sha256 across the hand-off (${ACTOR_SHA:0:16}…), ${LINES} trajectories"
  else
    status "50-iter${N}" FAIL "sha256 mismatch actor=${ACTOR_SHA} trainer=${TRAINER_SHA}"
    FAILED=1
  fi
  if [ "${COND}" != "True" ]; then
    status "50-iter${N}-trainjob" FAIL "TrainJob not Complete (${COND})"
    FAILED=1
  fi
done

kill "${PF_PID}" 2>/dev/null || true
if [ "${FAILED}" != "0" ]; then exit 1; fi
