#!/usr/bin/env bash
# Stage 40: the training phase. One TrainJob per iteration, because
# spec.trainer.env is immutable on an existing TrainJob.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

IMAGE_TAG="localhost:5001/rl-harness:dev"
FAILED=0

for N in 1 2 3; do
  NAME="rl-train-iter-${N}"
  say "iteration ${N}: applying TrainJob ${NAME}"
  sed -e "s|__ITER__|${N}|g" -e "s|__IMAGE__|${IMAGE_TAG}|g" \
    manifests/trainjob.yaml.tmpl > "${OUT}/trainjob-${N}.yaml"

  APPLY_START=$(date +%s)
  kubectl apply -f "${OUT}/trainjob-${N}.yaml" 2>&1 | tee -a "${OUT}/40-trainjob-${N}.log"
  APPLY_RC=${PIPESTATUS[0]}
  if [ "${APPLY_RC}" != "0" ]; then
    status "40-iter${N}" FAIL "TrainJob apply failed"
    FAILED=1; break
  fi

  # Confirm what the API server actually stored for the hand-off variables.
  kubectl -n default get trainjob "${NAME}" -o yaml 2>&1 | tee -a "${OUT}/40-trainjob-${N}-applied.yaml"

  DONE=0
  for i in $(seq 1 60); do
    COND=$(kubectl -n default get trainjob "${NAME}" \
      -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
    if [ "${COND}" = "True" ]; then DONE=1; break; fi
    FAILC=$(kubectl -n default get trainjob "${NAME}" \
      -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)
    if [ "${FAILC}" = "True" ]; then break; fi
    if [ "${i}" = "12" ] || [ "${i}" = "24" ]; then
      echo "--- ${NAME} still not complete after $((i*5))s" | tee -a "${OUT}/40-train.log"
      kubectl -n default get pods -o wide 2>&1 | tee -a "${OUT}/40-train.log"
      kubectl -n default get jobsets,jobs -o wide 2>&1 | tee -a "${OUT}/40-train.log"
      kubectl -n default logs -l "jobset.sigs.k8s.io/jobset-name=${NAME}" --tail=40 2>&1 | tee -a "${OUT}/40-train.log" || true
    fi
    sleep 5
  done
  ELAPSED=$(( $(date +%s) - APPLY_START ))

  kubectl -n default get trainjob "${NAME}" -o yaml 2>&1 | tee -a "${OUT}/40-trainjob-${N}-final.yaml"
  kubectl -n default logs -l "jobset.sigs.k8s.io/jobset-name=${NAME}" --tail=200 2>&1 | tee -a "${OUT}/40-trainjob-${N}-logs.txt" || true

  if [ "${DONE}" = "1" ]; then
    echo "iteration ${N}: TrainJob Complete after ${ELAPSED}s" | tee -a "${OUT}/40-train.log"
    status "40-iter${N}" PASS "TrainJob completed in ${ELAPSED}s"
  else
    echo "iteration ${N}: TrainJob did not complete (${ELAPSED}s)" | tee -a "${OUT}/40-train.log"
    status "40-iter${N}" FAIL "TrainJob did not reach Complete"
    kubectl -n default describe trainjob "${NAME}" 2>&1 | tee -a "${OUT}/40-trainjob-${N}-describe.txt" || true
    FAILED=1; break
  fi
done

if [ "${FAILED}" != "0" ]; then exit 1; fi
