#!/bin/bash
# Strata engine build for Qwen4-35B-A3B on V100 (sm_70), as run on the AC922 (RHEL 8, ppc64le).
# On x86: drop the gcc-toolset line.
set -euo pipefail

STRATA_DIR="${STRATA_DIR:-/root/Strata-q4}"
JOBS="${JOBS:-32}"

# RHEL 8 / gcc-toolset (ppc64le AC922). Adjust or remove for your distro.
source /opt/rh/gcc-toolset-12/enable

cd "$STRATA_DIR"

cmake -S engine -B build-q4lite -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_ENABLE_CUDA=ON \
  -DSTRATA_NATIVE_EXPERTS=ON \
  -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_EXPERIMENTAL_SM60=ON \
  -DCMAKE_CUDA_ARCHITECTURES=70 \
  -DSTRATA_GEOMETRY=q4_lite \
  -DCMAKE_CUDA_COMPILER=/usr/local/cuda-12.4/bin/nvcc

cmake --build build-q4lite --target strata -j "$JOBS"

./build-q4lite/strata --version
# expected: strata 0.1.74.2 (v0.2.27 app tree)
