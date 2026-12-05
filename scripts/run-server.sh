#!/bin/bash
# Production start: Strata server, Qwen4-35B-A3B, 2x V100 (same NUMA socket), 4 parallel slots.
# As run on the AC922 (NUMA node 8 = GPUs 4+5). On x86: drop the numactl line.
set -euo pipefail

source /opt/rh/gcc-toolset-12/enable        # RHEL 8 toolchain (ppc64le); adjust for your distro
cd /root/Strata-q4
export PYTHONPATH=/root/Strata-q4/terminal
export STRATA_NUMA_ARENA=1                   # per-socket expert arena (AC922)
export CUDA_DEVICE_ORDER=PCI_BUS_ID

# --parallel is a SERVER flag (not an engine arg in the config).
LOG="${LOG:-/var/log/strata-build/server.log}"
mkdir -p "$(dirname "$LOG")"

numactl --cpunodebind=8 --membind=8 setsid nohup \
  python3 -m serve.server --engine strata --parallel 4 \
  --config /root/strata-q4-models/qwen4-35b-a3b.json \
  --host 0.0.0.0 --port 8081 \
  > "$LOG" 2>&1 < /dev/null &

echo "started, log: $LOG"
echo "health:  curl -s localhost:8081/health"
echo "slots:   curl -s localhost:8081/props"
