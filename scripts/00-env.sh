#!/usr/bin/env bash
# Stage 00: record what the runner actually is. Everything later is read against this.
source "$(dirname "$0")/lib.sh"
set -uo pipefail

{
  echo "date_utc: $(date -u)"
  echo "runner: ${RUNNER_NAME:-local} image=${ImageOS:-unknown}"
  echo "cpu: $(nproc)"
  echo "memory_mib: $(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)"
  echo "disk: $(df -h / | tail -1)"
  echo "kvm: $(ls -l /dev/kvm 2>&1 || true)"
  echo "docker: $(docker version --format '{{.Server.Version}}' 2>&1)"
  echo "docker_buildx: $(docker buildx version 2>&1)"
  echo "kubectl: $(kubectl version --client -o yaml 2>/dev/null | grep gitVersion | head -1)"
  echo "go: $(go version)"
  echo "python: $(python3 --version)"
} | tee "${OUT}/00-env.log"

status "00-env" PASS "runner recorded"
