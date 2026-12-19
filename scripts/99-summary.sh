#!/usr/bin/env bash
# Stage 99: everything a reader needs to judge the run, in one artifact.
source "$(dirname "$0")/lib.sh"
set -uo pipefail
cd "${REPO_ROOT}" || exit 1

{
  echo "# Run summary"
  echo
  echo "generated: $(date -u)"
  echo
  echo "## Versions"
  cat "${OUT}/versions.txt" 2>/dev/null || echo "none"
  echo
  echo "## Stage status"
  cat "${OUT}/status.txt" 2>/dev/null || echo "none"
} > "${OUT}/SUMMARY.md"

{
  echo
  echo "## Rollout"
  cat "${OUT}/30-rollout.log" 2>/dev/null || echo "rollout stage did not run"
  echo
  echo "## Training"
  cat "${OUT}/40-train.log" 2>/dev/null || echo "train stage did not run"
  echo
  echo "## Verification"
  cat "${OUT}/50-verify.log" 2>/dev/null || echo "verify stage did not run"
} >> "${OUT}/SUMMARY.md"

dump_cluster 99-cluster
dump_logs_ns ate-system 99-logs-ate-system
dump_logs_ns rl 99-logs-rl
dump_logs_ns kubeflow-system 99-logs-kubeflow
kubectl -n default logs -l 'jobset.sigs.k8s.io/jobset-name' --tail=100 >> "${OUT}/99-trainer-logs.txt" 2>&1 || true

cat "${OUT}/SUMMARY.md"
