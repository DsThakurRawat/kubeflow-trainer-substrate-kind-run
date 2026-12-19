#!/usr/bin/env bash
# Stage 10: kind cluster with Agent Substrate on it, then Kubeflow Trainer v2.4.0.
# Both live in the same single-node kind cluster, which is the point: the
# hand-off is between a Substrate actor and a TrainJob pod on one cluster.
source "$(dirname "$0")/lib.sh"
set -uo pipefail

SUBSTRATE_REPO="https://github.com/agent-substrate/substrate.git"
TRAINER_REF="v2.4.0"

cd "${REPO_ROOT}" || exit 1

# --- Agent Substrate ------------------------------------------------------
say "cloning agent-substrate/substrate"
if [ ! -d "${SRC}/substrate" ]; then
  git clone --depth 1 "${SUBSTRATE_REPO}" "${SRC}/substrate" 2>&1 | tail -3 | tee -a "${OUT}/10-cluster.log"
fi
SUB_SHA=$(git -C "${SRC}/substrate" rev-parse HEAD)
echo "substrate_commit: ${SUB_SHA}" | tee -a "${OUT}/versions.txt"

say "creating kind cluster and local registry (substrate hack script)"
( cd "${SRC}/substrate" && bash hack/create-kind-cluster.sh ) 2>&1 | tee -a "${OUT}/10-kind.log"
KIND_RC=${PIPESTATUS[0]}
kubectl get nodes -o wide 2>&1 | tee -a "${OUT}/10-kind.log"
if [ "${KIND_RC}" != "0" ]; then
  status "10-kind" FAIL "create-kind-cluster.sh exited ${KIND_RC}"
  dump_cluster 10-dump
  exit 1
fi
status "10-kind" PASS "kind cluster up"

say "installing Agent Substrate control plane"
( cd "${SRC}/substrate" && \
  ATE_INSTALL_KIND=true go run ./cmd/ate-setup deploy ate-system \
    --credential-provider='{"name":"k8s.io"}' \
    --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client ) 2>&1 | tee -a "${OUT}/10-ate.log"
ATE_RC=${PIPESTATUS[0]}
if [ "${ATE_RC}" != "0" ]; then
  status "10-ate-system" FAIL "ate-setup deploy ate-system exited ${ATE_RC}"
  dump_cluster 10-dump
  dump_logs_ns ate-system 10-logs-ate-system
  exit 1
fi
status "10-ate-system" PASS "substrate control plane installed"

say "installing kubectl-ate"
( cd "${SRC}/substrate" && go install ./cmd/kubectl-ate ) 2>&1 | tail -3 | tee -a "${OUT}/10-ate.log"
export PATH="${PATH}:$(go env GOPATH)/bin"
kubectl ate get workerpools -A 2>&1 | tee -a "${OUT}/10-workers.log" || true

say "deploying the counter demo (gives a resolved gVisor WorkerPool to reuse)"
( cd "${SRC}/substrate" && ATE_INSTALL_KIND=true go run ./cmd/ate-setup deploy demo counter ) 2>&1 | tee -a "${OUT}/10-counter.log"
COUNTER_RC=${PIPESTATUS[0]}
if [ "${COUNTER_RC}" != "0" ]; then
  status "10-counter-demo" FAIL "deploy demo counter exited ${COUNTER_RC}"
else
  status "10-counter-demo" PASS "gvisor workerpool and sandbox stack proven by the counter demo"
fi
kubectl ate get workerpools -A 2>&1 | tee -a "${OUT}/10-workers.log"
kubectl get pods -A 2>&1 | tee -a "${OUT}/10-workers.log"

# --- Kubeflow Trainer ----------------------------------------------------
say "installing Kubeflow Trainer ${TRAINER_REF}"
if [ ! -d "${SRC}/trainer" ]; then
  git clone --depth 1 --branch "${TRAINER_REF}" https://github.com/kubeflow/trainer.git "${SRC}/trainer" 2>&1 | tail -3 | tee -a "${OUT}/10-trainer.log"
fi
echo "trainer_ref: $(git -C "${SRC}/trainer" rev-parse HEAD)" | tee -a "${OUT}/versions.txt"
( cd "${SRC}/trainer" && kubectl apply --server-side -k manifests/overlays/manager ) 2>&1 | tail -25 | tee -a "${OUT}/10-trainer.log"
( cd "${SRC}/trainer" && kubectl apply --server-side -k manifests/overlays/runtimes ) 2>&1 | tail -15 | tee -a "${OUT}/10-trainer.log"
kubectl -n kubeflow-system rollout status deploy --timeout=420s 2>&1 | tee -a "${OUT}/10-trainer.log"
TRAINER_RC=$?
kubectl get clustertrainingruntimes 2>&1 | tee -a "${OUT}/10-trainer.log"
if [ "${TRAINER_RC}" != "0" ]; then
  status "10-trainer" FAIL "trainer manager did not roll out"
  dump_cluster 10-dump
  dump_logs_ns kubeflow-system 10-logs-kubeflow
  exit 1
fi
status "10-trainer" PASS "trainer v2.4.0 installed"

say "cluster stage done"
