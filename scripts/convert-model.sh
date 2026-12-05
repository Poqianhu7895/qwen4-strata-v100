#!/bin/bash
# Qwen4-35B-A3B (unsloth UD-Q4_K_M) -> Strata runtime artifacts.
# As run on the AC922, 2026-12-05. Paths are the production ones; adjust for your box.
#
# Pipeline (verified outputs in comments):
#   UD-Q4_K_M (2 shards, 35.2 GB)
#     -> qwen4_split_gguf.py   trunk40 GGUF (1021 tensors, 320 splits)
#     -> iq_pack.py            pack-trunk40 (arena 0.75 GiB, tokenizer/)
#     -> mtp_qwen4_rt.py       mtp-rt (dense.bin 1.15 GB + experts.bin 856 MB, 256 x Q8_0)
#     -> make_profile.py       expert-profile.bin (10240 ranked pairs)
set -euo pipefail

STRATA_DIR="${STRATA_DIR:-/root/Strata-q4}"
MODEL_DIR="${MODEL_DIR:-/mnt/hp-ex900/models}"      # GGUF shards live here (fast NVMe)
OUT_DIR="${OUT_DIR:-/root/strata-q4-models}"         # pack/mtp/profile live here
QUANT="${QUANT:-q4km}"                                # q4km | q4xl | iq4xs ...
export PYTHONPATH="$STRATA_DIR/terminal"
PY="${PY:-python3}"

cd "$STRATA_DIR"

SHARD1="$MODEL_DIR/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"   # 23.7 GB
SHARD2="$MODEL_DIR/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf"   # 11.5 GB (ple)
TRUNK="$OUT_DIR/qwen4-35b-a3b-trunk40-$QUANT.gguf"
PACK="$MODEL_DIR/pack-trunk40-$QUANT"

echo "=== step 1: trunk40 split ==="
$PY terminal/tools/qwen4_split_gguf.py --src "$SHARD1" --out "$TRUNK"
# expected: "wrote ...trunk40...gguf: 1021 tensors, trunk 40 (+1 MTP left out), 320 splits"

echo "=== step 2: iq_pack (compat-bf16) ==="
$PY terminal/tools/iq_pack.py --src "$TRUNK" --out "$PACK" --compat-bf16
# expected:
#   tokenizer/: vocab 248320, merges 247587, pre qwen4
#   index.txt: 901 tensors, 252 served natively, 0 in extra.bin, arena 0.75 GiB
#   conversions.json: 382 tensors converted (80 exact, 302 rounded; max |err| 0.00781)
#   compat-bf16: 302 tensors, 0.65 GiB

echo "=== step 3: mtp runtime sidecar ==="
$PY terminal/tools/mtp_qwen4_rt.py --src "$SHARD2" --out "$OUT_DIR/mtp-rt"
# expected: dense.bin 1148401664 B (28 tensors), experts.bin 855638016 B (256 x 3342336 B Q8_0)

echo "=== step 4: expert profile (no base / no traces: uniform ranking) ==="
$PY terminal/tools/make_profile.py --no-base --n-layer 40 --n-expert 256 \
  --out "$OUT_DIR/expert-profile.bin"
# expected: "10240 ranked pairs (0 from the base, 0 from the traces, 10240 filled in)"

echo "ALL_DONE"
