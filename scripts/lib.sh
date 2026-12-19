#!/usr/bin/env bash
# Shared helpers. Sourced by every stage script.
set -uo pipefail

REPO_ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
OUT="${REPO_ROOT}/_out"
SRC="${REPO_ROOT}/_src"
mkdir -p "$OUT" "$SRC"

say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "${OUT}/progress.log"; }

# status <stage> <PASS|FAIL> <note>
status() { echo "$1|$2|$3" >> "${OUT}/status.txt"; }

dump_cluster() {
  local tag="${1:-dump}"
  {
    echo "===== kubectl get nodes ====="; kubectl get nodes -o wide
    echo "===== kubectl get pods -A ====="; kubectl get pods -A -o wide
    echo "===== kubectl get events ====="; kubectl get events -A --sort-by=.lastTimestamp | tail -60
    echo "===== trainer objects ====="; kubectl get trainjobs,jobsets -A 2>&1
    echo "===== ate actors ====="; kubectl ate get actors -A 2>&1
    echo "===== ate templates ====="; kubectl ate get actor-templates -A 2>&1
    echo "===== workerpools ====="; kubectl ate get workerpools -A 2>&1
  } >> "${OUT}/${tag}.log" 2>&1
}

dump_logs_ns() {
  local ns="$1" tag="$2"
  {
    kubectl -n "$ns" describe pods 2>&1 | tail -120
    for p in $(kubectl -n "$ns" get pods -o name 2>/dev/null); do
      echo "===== $ns $p ====="
      kubectl -n "$ns" logs "$p" --all-containers --tail=200 2>&1
      echo "===== $ns $p (previous) ====="
      kubectl -n "$ns" logs "$p" --all-containers --previous --tail=100 2>&1
    done
  } >> "${OUT}/${tag}.log" 2>&1
}
