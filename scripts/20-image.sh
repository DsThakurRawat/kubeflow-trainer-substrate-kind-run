#!/usr/bin/env bash
# Stage 20: build the rollout/trainer image, push it to the kind registry, and
# stand up the stub policy server the actor calls over HTTP.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

say "building and pushing localhost:5001/rl-harness:dev"
docker buildx build --push \
  --tag localhost:5001/rl-harness:dev \
  --file rollout/Dockerfile rollout 2>&1 | tail -25 | tee -a "${OUT}/20-image.log"
RC=${PIPESTATUS[0]}
if [ "${RC}" != "0" ]; then
  status "20-image" FAIL "buildx build exited ${RC}"
  exit 1
fi

DIGEST=$(docker buildx imagetools inspect localhost:5001/rl-harness:dev \
  --format '{{json .Manifest}}' | jq -r '.digest')
if [ -z "${DIGEST}" ] || [ "${DIGEST}" = "null" ]; then
  status "20-image" FAIL "could not resolve the pushed digest"
  exit 1
fi
# Substrate requires image references pinned by digest.
echo "localhost:5001/rl-harness@${DIGEST}" | tee "${OUT}/image-ref.txt"
status "20-image" PASS "pushed localhost:5001/rl-harness@${DIGEST}"

say "deploying the trajectory store (own rustfs, same pinned image Substrate uses)"
kubectl create namespace rl --dry-run=client -o yaml | kubectl apply -f - 2>&1 | tee -a "${OUT}/20-store.log"
sed "s|__IMAGE__|localhost:5001/rl-harness:dev|g" manifests/trajectory-store.yaml \
  | kubectl apply -f - 2>&1 | tee -a "${OUT}/20-store.log"
kubectl -n rl rollout status deploy/trajstore --timeout=240s 2>&1 | tee -a "${OUT}/20-store.log"
STORE_RC=$?
kubectl -n rl wait --for=condition=complete job/trajstore-bucket-init --timeout=240s 2>&1 | tee -a "${OUT}/20-store.log"
BUCKET_RC=$?
kubectl -n rl get pods,deploy,svc 2>&1 | tee -a "${OUT}/20-store.log"
kubectl -n rl logs job/trajstore-bucket-init 2>&1 | tail -5 | tee -a "${OUT}/20-store.log" || true
if [ "${STORE_RC}" != "0" ] || [ "${BUCKET_RC}" != "0" ]; then
  status "20-store" FAIL "trajectory store did not come up (rollout=${STORE_RC} bucket=${BUCKET_RC})"
  dump_logs_ns rl 20-logs-store
  exit 1
fi
status "20-store" PASS "trajectory store up, bucket rl-trajectories created"

say "deploying the stub policy server"
sed "s|__IMAGE__|localhost:5001/rl-harness:dev|g" manifests/policy-server.yaml \
  | kubectl apply -f - 2>&1 | tee -a "${OUT}/20-policy-server.log"
kubectl -n rl rollout status deploy/policy-server --timeout=180s 2>&1 | tee -a "${OUT}/20-policy-server.log"
PS_RC=$?
kubectl -n rl get pods -o wide 2>&1 | tee -a "${OUT}/20-policy-server.log"
if [ "${PS_RC}" != "0" ]; then
  status "20-policy-server" FAIL "policy server did not become ready"
  dump_logs_ns rl 20-logs-policy-server
  exit 1
fi
status "20-policy-server" PASS "stub policy server ready in namespace rl"

say "applying the plain ClusterTrainingRuntime"
kubectl apply -f manifests/cluster-training-runtime.yaml 2>&1 | tee -a "${OUT}/20-runtime.log"
kubectl get clustertrainingruntime rl-plain -o name 2>&1 | tee -a "${OUT}/20-runtime.log"
status "20-runtime" PASS "rl-plain ClusterTrainingRuntime applied"
