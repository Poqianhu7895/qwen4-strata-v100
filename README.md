# Qwen4-35B-A3B on Strata — 2× V100-16GB (IBM POWER9 AC922)

Production deployment of **Qwen4-35B-A3B** (35B total / 3B active MoE, 256 experts) on
[Strata](https://github.com/Niko1221/Strata) v0.2.27, serving OpenAI + Anthropic protocol
on **two V100-SXM2-16GB** GPUs on an IBM POWER9 AC922 (ppc64le, CUDA 12.4).

Measured: **150 tok/s single-stream decode** (98% expert-cache hit), **3,800 tok/s prefill**,
up to **4 concurrent slots × 512K context**, aggregate ~98 tok/s at 4-way saturation.

> Deployed 2026-12-05. Hardware: IBM POWER9 AC922, dual socket, V100-SXM2-16GB with
> NVLink2 (same-socket pairs only). The same recipe works on any 2× V100-16GB box;
> x86 just drops the NUMA/`numactl` steps.

---

## 1. What you get

| Endpoint | Value (measured, engine log) |
|---|---|
| Single-stream decode (short ctx) | **150.1 tok/s**, expert hit 98% |
| Single-stream decode @ 166K prompt depth | 95.8 tok/s, hit 96.3% |
| Single-stream decode @ 350K prompt depth | 80.2 tok/s, hit 95.8% |
| 200K-class prefill | **3,802 tok/s** (139K prompt in 36.6 s) |
| Code Edit / Code Gen / Prose decode | 154.2 / 165.9 / 121.5 tok/s (99.2–99.6% hit) |
| 4-way concurrent @ 512K/slot (saturated) | 98.0 tok/s aggregate, 24.5 per stream, 92–98% hit |
| Context | **512K per slot** (4 slots), int8 KV, resident 20,480 |
| API | `http://<host>:8081/v1` (OpenAI) + `/v1/messages` (Anthropic) |

Comparison point (official 3× V100-16GB report, `docs/QWEN4_35B.md`): 101–104 tok/s
decode / 5.2–5.8K tok/s prefill at 8×256K — we run 2 cards, Q4_K_M, no CPU-pool
kernels, and still get 150 tok/s single-stream because the 35B model's expert set
fits in 2×16G VRAM at 98–99.6% resident (Q4_K_M is ~15% smaller than Q4_K_XL).

## 2. Hardware & OS (the box we ran)

- IBM POWER9 AC922 (ppc64le), RHEL 8, driver 550.54.15 + CUDA 12.4, gcc-toolset-12
- 6× V100-SXM2-16GB: GPUs 0–2 on NUMA node 0 (NVLink2 pair), GPUs 3–5 on NUMA node 8
  (NVLink2 pair). Cross-socket traffic is PCIe/SYS — **pick a same-socket pair**.
- 341 GB RAM. We used **GPU 4 + GPU 5** (node 8).
- Model files on NVMe (`/mnt/hp-ex900`), ~77 GB total for the Q4_K_M pipeline.

## 3. Build the engine

Clone Strata at **v0.2.27** (or later; the engine self-reports `0.1.74.2` internally).

```bash
git clone https://github.com/Niko1221/Strata.git Strata-q4
cd Strata-q4
source /opt/rh/gcc-toolset-12/enable   # ppc64le/RHEL8; x86 can use system gcc
cmake -S engine -B build-q4lite -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_ENABLE_CUDA=ON \
  -DSTRATA_NATIVE_EXPERTS=ON \
  -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_EXPERIMENTAL_SM60=ON \
  -DCMAKE_CUDA_ARCHITECTURES=70 \
  -DSTRATA_GEOMETRY=q4_lite \
  -DCMAKE_CUDA_COMPILER=/usr/local/cuda-12.4/bin/nvcc
cmake --build build-q4lite --target strata -j 32
```

Key flags:
- `STRATA_GEOMETRY=q4_lite` — the Qwen4 expert geometry (required for this model family)
- `STRATA_EXPERIMENTAL_SM60=ON` + arch 70 — the 21 bit-exact sm_70 kernel switches
- `STRATA_NATIVE_EXPERTS=ON` — native expert tensors instead of compat path

See `scripts/build.sh` for the exact one-liner used.

## 4. Model pipeline (Unsloth GGUF → Strata pack)

Source: [`unsloth/Qwen4-35B-A3B-GGUF`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)
(`UD-Q4_K_M`, 2 shards, ~35 GB).

```
UD-Q4_K_M shard 1 (23.7 GB) ──► trunk40 GGUF (29 GB)
UD-Q4_K_M shard 2 (11.5 GB) ──► ple GGUF (used as --ple-gguf)
trunk40 ──► qwen4_split_gguf.py (trunk40, 320 splits)
trunk40 ──► iq_pack.py --compat-bf16  ──► pack-trunk40 (arena 0.75 GiB, tokenizer dir)
trunk40 ──► mtp_qwen4_rt.py           ──► mtp-rt sidecar (dense 1.1G + 256× Q8_0 experts)
profile   ──► make_profile.py --no-base --n-layer 40 --n-expert 256 ──► expert-profile.bin
```

Notes from the actual run:
- 382 tensors converted to the engine form (80 exact, 302 rounded; max |err| 0.00781);
  302 tensors in a 0.65 GiB compat-bf16 table; expert/PLE table bytes unchanged.
- `iq_pack` output must live on fast storage — on the AC922 the root partition is
  only 70 GB and the 29 GB trunk fills it.
- Full conversion script: `scripts/convert-model.sh` (paths are the ones used on the AC922).

## 5. Serve config

`config/qwen4-35b-a3b.json` is the **production file as deployed** (paths adjusted to
the AC922 layout). Two things people get wrong:

- **`"tokenizer"` key is required** in the new server — it must point at the pack's
  tokenizer directory (default looks for `terminal/pack/full/tokenizer`).
- **`--native` requires `--native-dense-gguf`** too, otherwise the engine loads the
  ple-gguf as dense a second time (double memory).

```json
{
  "exe": "/root/Strata-q4/build-q4lite/strata",
  "args": [
    "--pack", "/mnt/hp-ex900/models/pack-trunk40-q4km",
    "--native", "/mnt/hp-ex900/models/qwen4-35b-a3b-trunk40-q4km.gguf",
    "--native-dense-gguf", "/mnt/hp-ex900/models/qwen4-35b-a3b-trunk40-q4km.gguf",
    "--ple-gguf", "/mnt/hp-ex900/models/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf",
    "--expert-profile", "/root/strata-q4-models/expert-profile.bin",
    "--mtp", "/root/strata-q4-models/mtp-rt",
    "--spec", "4",
    "--expert-cache", "auto",
    "--prefill", "4096",
    "--max-context", "524288",
    "--kv", "int8",
    "--kv-resident", "20480",
    "--vram-reserve-mib", "512"
  ],
  "gpu": [4, 5],
  "layer_split": "auto",
  "host": "0.0.0.0",
  "port": 8081,
  "model_name": "Qwen4-35B-A3B",
  "env": { "CUDA_DEVICE_ORDER": "PCI_BUS_ID", "STRATA_NO_ARENA_THP": "1" },
  "tokenizer": "/mnt/hp-ex900/models/pack-trunk40-q4km/tokenizer"
}
```

Start (from `scripts/run-server.sh`, with NUMA binding for ppc64le):

```bash
source /opt/rh/gcc-toolset-12/enable
cd /root/Strata-q4
export PYTHONPATH=/root/Strata-q4/terminal
export STRATA_NUMA_ARENA=1
numactl --cpunodebind=8 --membind=8 setsid nohup \
  python3 -m serve.server --engine strata --parallel 4 \
  --config /root/strata-q4-models/qwen4-35b-a3b.json \
  --host 0.0.0.0 --port 8081 > /var/log/strata-build/server.log 2>&1 &
```

Health: `curl http://<host>:8081/health` → `{"loaded": true, "family": "qwen4", ...}`.
Slots: `curl http://<host>:8081/props` → `total_slots: 4, n_ctx: 524288`.

## 6. Concurrency: what to pick (measured matrix)

The single most important operational finding of this deployment:

> **Per-slot fixed state (KV page tables, QSA indexer pools, MTP draft state) is
> pre-allocated per `--max-context` per slot and eats the expert cache.** When the
> expert cache shrinks, misses fall onto the CPU expert pool, which on POWER9 runs
> ~0.9 GB/s — decode collapses. Same failure mode is upstream issue #7920
> (`--parallel 4` 304 → 55 tok/s on a 3090); #5863 has the two-card + CPU-expert
> fix (`STRATA_BATCH_SLOT_RUNS`, `STRATA_KV_COPY_RESIDENT`).

4-way concurrent decode, Q4_K_M, GPU 4+5:

| per-slot ctx | aggregate decode | per stream | expert hit |
|---|---|---|---|
| 1M | 5.1 tok/s | 1.3 | 63–79% ❌ |
| 128K | 36.3 | 9.1 | 86–90% |
| 64K | 10–16 /stream (mixed 4W+4R) | 10–16 | 84–99% |
| 32K | 87.5 | 21.9 | 88–97% |
| 8 slot × 128K | 8.0 ❌ | 2.0 | 76–95% |
| **512K, 4-way saturated (chosen)** | **98.0** | **24.5** | **92–98%** ✅ |
| 512K single stream, 350K depth | — | 80.2 | 95.8% ✅ |
| 256K single stream, 166K depth | — | 95.8 | 96.3% ✅ |

Counter-intuitive but real: 4×512K **beats** 4×64K in the short-conversation regime,
because real conversations use far less than `max-context`, and the 1M collapse is
driven by the 4×1M page-table/indexer reservation total plus hit-rate loss at true
1M depth. 512K/slot ≈ 120–160k Chinese characters — covers essentially everything;
over-limit requests get a clean HTTP 400 (`request exceeds the context window`),
never a silent slowdown.

**Recommended:** `--parallel 4` + `--max-context 524288` (this repo's default).
If you need one very long single conversation, restart with
`--parallel 1 --max-context 1048576` → 150 tok/s class.

VRAM at the chosen config: 14.9 GB / 15.3 GB of 16 GB per card (~1 GB headroom).

## 7. Pitfalls (all hit in production, all fixed)

1. **`pkill -f` kills your own SSH session** when the pattern matches the command
   line you're typing over SSH (exit 255). Kill by exact pid, or use a bracket:
   `pkill -9 -f "build-q4lite/[s]trata"`.
2. **`--parallel` lives in the server command line** (`serve.server --parallel N`),
   not in the config `args` (engine args). Editing the config for it → `ValueError`.
3. **AC922 direct HF downloads die** (SYN-SENT to `huggingface.co`; hf-mirror 302s
   then the CDN drops with exit 7). Working path: download on a gateway with good
   egress (hf-mirror, ~37 MB/s) to local disk, `scp` to the AC922 NVMe.
4. **Root partition is 70 GB.** The 29 GB trunk GGUF fills it; put pack outputs on NVMe.
5. **RHEL 8 python3.12** on this box comes from ComfyUI's conda via PATH; there is no
   `pip3` alias — use `python3 -m pip`.
6. **Don't share a card with a renderer without `--vram-reserve-mib`.** ComfyUI
   holding 8 GB on GPU 4 cut our expert residency from ~98% to 40% and decode from
   150 to 25 tok/s. It looked like a quantization problem; it was VRAM.
7. `STRATA_NO_ARENA_THP=1` — THP/hugepages not configured on this box; the arena
   falls back cleanly with the flag.
8. The fork's docs say the AC922 has 4 V100s. It has **6**.

## 8. Files

```
README.md                      this file
config/qwen4-35b-a3b.json      production serve config (AC922 paths)
scripts/build.sh               engine build one-liner (v0.2.27, q4_lite, sm_70)
scripts/convert-model.sh       GGUF → trunk40 → pack → MTP → profile pipeline
scripts/run-server.sh          production start (NUMA node 8, --parallel 4)
BENCHMARKS.md                  full benchmark tables + methodology
TROUBLESHOOTING.md             failure modes, log signatures, fixes
```

## 9. Provenance

- Deployed by OpenClaw (大敢蟹) for Liang Huishu, 2026-12-05, on `192.168.8.201`
  (IBM POWER9 AC922). Full session notes in the author's Obsidian vault
  (`排查记录/2026-12-05-Strata-AC922对比与Qwen4-35B部署.md`).
- Engine: Strata v0.2.27 clone, `strata 0.1.74.2` self-reported.
- Model: unsloth `UD-Q4_K_M`. Official 3×V100 reference: Strata `docs/QWEN4_35B.md`.
