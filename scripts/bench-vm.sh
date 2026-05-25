#!/usr/bin/env bash
# Run the contest k6 load test against the otto stack inside an isolated
# banger (Firecracker) microVM — no host Docker images, containers, ports, or
# network state are touched.
#
# Resources mimic the contest grading machine (Mac Mini Late 2014: ~2 cores,
# 8 GB), so k6 and the stack contend for the same 2 vCPUs the way the on-box
# load generator does on the real machine. The docker-compose limits still pin
# the stack itself to the 1.0 CPU / 350 MB budget inside the VM.
#
# Usage:  ./scripts/bench-vm.sh          # create, bench, delete
#         KEEP=1 ./scripts/bench-vm.sh   # leave the VM running afterwards
#         VCPU=4 MEM=8192 ./scripts/bench-vm.sh
set -euo pipefail

VM="${VM:-otto-bench}"
VCPU="${VCPU:-2}"
MEM="${MEM:-8192}"
RINHA_REPO="https://github.com/zanfranceschi/rinha-de-backend-2026"

cd "$(dirname "$0")/.."

echo ">> (re)creating VM $VM (${VCPU} vCPU / ${MEM} MiB)"
banger vm delete "$VM" >/dev/null 2>&1 || true
banger vm create --name "$VM" --nat --vcpu "$VCPU" --memory "$MEM" --disk-size 20G

echo ">> shipping repo"
banger vm workspace prepare "$VM" . --guest-path /root/repo >/dev/null

echo ">> building + starting stack, then running k6 (this takes a few minutes)"
banger vm ssh "$VM" -- bash -lc '
  set -e
  [ -d /root/rinha ] || git clone --depth 1 '"$RINHA_REPO"' /root/rinha
  mkdir -p /root/repo/resources
  cp -n /root/rinha/resources/references.json.gz /root/repo/resources/
  cd /root/repo && docker compose up --build -d
  echo "waiting for /ready..."
  for i in $(seq 1 30); do curl -sf http://localhost:9999/ready >/dev/null && break; sleep 2; done
  chmod -R 777 /root/rinha/test
  cd /root/rinha
  docker run --rm --network host --user 0:0 -v /root/rinha:/work -w /work \
    grafana/k6:latest run test/test.js
'

echo ">> results:"
banger vm ssh "$VM" -- bash -lc 'cat /root/rinha/test/results.json'

if [ "${KEEP:-0}" = "1" ]; then
  echo ">> VM $VM left running (delete with: banger vm delete $VM)"
else
  echo ">> tearing down VM $VM"
  banger vm delete "$VM" >/dev/null 2>&1 || true
fi
