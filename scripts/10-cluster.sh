#!/usr/bin/env bash
# Stage 10: kind cluster with Agent Substrate on it, then Kubeflow Trainer v2.4.0.
# Both live in the same single-node kind cluster, which is the point: the
# hand-off is between a Substrate actor and a TrainJob pod on one cluster.
source "$(dirname "$0")/lib.sh"
set -uo pipefail

SUBSTRATE_REPO="https://github.com/agent-substrate/substrate.git"
# Pinned so a repeat pulls the same bytes. Both commits are the ones run 1 used.
SUBSTRATE_SHA="e64c81dd0af0c754200a255daa5b87f73cd3600f"
TRAINER_REF="v2.4.0"
TRAINER_SHA="a7b05c24ff0f145368529b5d180c223baf965ef5"
# kind's default node image for kind v0.33, pinned by digest (Kubernetes 1.37.0).
export KIND_NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"

cd "${REPO_ROOT}" || exit 1

# --- Agent Substrate ------------------------------------------------------
say "cloning agent-substrate/substrate"
if [ ! -d "${SRC}/substrate" ]; then
  git init -q "${SRC}/substrate"
  git -C "${SRC}/substrate" remote add origin "${SUBSTRATE_REPO}"
  if git -C "${SRC}/substrate" fetch -q --depth 1 origin "${SUBSTRATE_SHA}"; then
    git -C "${SRC}/substrate" checkout -q FETCH_HEAD
    echo "substrate: fetched pinned ${SUBSTRATE_SHA}" | tee -a "${OUT}/10-cluster.log"
  else
    echo "WARN: could not fetch ${SUBSTRATE_SHA}, falling back to main" | tee -a "${OUT}/10-cluster.log"
    git clone --depth 1 "${SUBSTRATE_REPO}" "${SRC}/substrate" 2>&1 | tail -2 | tee -a "${OUT}/10-cluster.log"
  fi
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
  git init -q "${SRC}/trainer"
  git -C "${SRC}/trainer" remote add origin https://github.com/kubeflow/trainer.git
  if git -C "${SRC}/trainer" fetch -q --depth 1 origin "${TRAINER_SHA}"; then
    git -C "${SRC}/trainer" checkout -q FETCH_HEAD
    echo "trainer: fetched pinned ${TRAINER_SHA} (${TRAINER_REF})" | tee -a "${OUT}/10-trainer.log"
  else
    echo "WARN: could not fetch ${TRAINER_SHA}, falling back to ${TRAINER_REF}" | tee -a "${OUT}/10-trainer.log"
    git clone --depth 1 --branch "${TRAINER_REF}" https://github.com/kubeflow/trainer.git "${SRC}/trainer" 2>&1 | tail -2 | tee -a "${OUT}/10-trainer.log"
  fi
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
