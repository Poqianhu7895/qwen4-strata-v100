# Troubleshooting — Qwen4-35B-A3B on Strata, 2× V100 (AC922)

> 中文速览：以下 12 条全部是 2026-12-05 生产部署中**真实命中并已修复**的坑。
> 最关键的三条：① 多并发慢 = per-slot 固定状态挤死 expert cache（§1，修：降 per-slot
> 上下文到 ≤512K）；② "突然变慢 6 倍" = 别的进程偷显存（§2，修：独占同 socket 卡对 +
> `--vram-reserve-mib`）；③ `pkill -f` 杀掉自己的 SSH 会话（§3，修：按 pid 杀或 bracket）。
> 上游要跟踪的 issue 在 §12。

Everything here was hit and fixed in production on 2026-12-05.

## 1. Decode collapsed but "single stream is fine"

**Signatures:** 4-way concurrent decode ~1–5 tok/s while single stream is 100+;
`done:` lines show `expert cache 63–79% hit` (healthy is ≥ 92%); GPU util pinned
at 100% with little throughput.

**Cause:** per-slot fixed state (KV page tables, QSA indexer pools, MTP draft
state) is pre-allocated **per slot × per max-context** and eats the expert cache.
Misses fall to the CPU expert pool (~0.9 GB/s on POWER9), so each miss costs
~300 ms. Upstream: issue #7920 (`--parallel 4` 304 → 55 tok/s on 3090),
#5863 (two-card + CPU-expert fix, pending).

**Fix:** pick per-slot context from the measured matrix (BENCHMARKS.md §3).
512K/slot × 4 is the shipped config. Do **not** use 4×1M.

## 2. "It was 150 tok/s, now it's 25" — VRAM theft

**Signature:** expert residency drops from ~98% to ~40% (`expert cache auto`
line at startup shows far fewer slots); decode falls ~6×.

**Cause:** another process on the same GPU (here: ComfyUI lowvram holding
~8 GB on GPU 4). Not a quantization problem — XL vs Q4_K_M difference is only
~15% of VRAM.

**Fix:** dedicated same-socket GPU pair, or `--vram-reserve-mib 512` plus
knowledge of who else is on the card. Check: `nvidia-smi --query-compute-apps=pid,used_memory --format=csv`.

## 3. Server won't start: "port 8081 is already in use"

Old engine process survived a kill (or a previous start raced the kill).
**Fix:** kill by exact pid, not by pattern:
```bash
ps -eo pid,args | grep "serve\.server --engine" | grep -v grep
kill -9 <pid>          # then the engine binary pid too
ss -tln | grep 8081    # confirm free, then start
```
**Why not `pkill -f "strata"`:** the SSH session's own command line contains
the pattern → pkill kills your shell (exit 255). Bracket trick if you must:
`pkill -9 -f "build-q4lite/[s]trata"`.

## 4. `--parallel` doesn't seem to do anything

`--parallel` is a **server** flag (`python3 -m serve.server --parallel N`),
not an engine arg. It does **not** belong in the config's `"args"` array
(engine will ValueError or ignore it). Config holds engine flags only.

## 5. Engine loads the model twice / OOM at load

`--native` without `--native-dense-gguf` makes the engine treat the ple GGUF as
dense a second time. Give both, pointing at the same trunk GGUF.

## 6. Server loads but no tokenizer / wrong tokens

Config needs `"tokenizer": "<pack>/tokenizer"` (directory, not file). Default
lookups assume `terminal/pack/full/tokenizer`.

## 7. Downloads from the AC922

- Direct `huggingface.co`: hangs in SYN-SENT (no egress route).
- `hf-mirror.com` from the box: 302 to CDN, then CDN connection drops
  (`curl` exit 7).
- **Working path:** download on the gateway (hf-mirror, ~37 MB/s) to local disk,
  `scp` to the AC922 NVMe. Shards: 23.7 GB + 11.5 GB.

## 8. Disk

AC922 root partition = 70 GB. The 29 GB trunk GGUF fills it by itself.
Pack output + MTP + profile → NVMe (`/mnt/hp-ex900`, 122 GB free at deploy).

## 9. Python on the AC922

RHEL 8 system python3 is old; `python3` on PATH is ComfyUI's conda python3.12
(`/mnt/nvme/comfy/miniconda3/envs/comfy`). No `pip3` alias —
use `python3 -m pip install ...`. Deps needed by the server: jinja2 regex
yaml pillow psutil zstandard (plus what `setup.sh` wants).

## 10. NUMA / hugepages

- GPUs 4+5 belong to NUMA node 8 (node 0 has GPUs 0–2). Bind CPU+memory to the
  GPU's node: `numactl --cpunodebind=8 --membind=8` — halves cross-socket traffic.
- `STRATA_NO_ARENA_THP=1` until THP is configured; `STRATA_NUMA_ARENA=1` for the
  per-socket expert arena.
- Known ceiling without fork's VSX kernels: CPU expert pool ~0.9 GB/s
  (154–299 ms/round). That's why 2-card 98–99.6% residency is the win condition.

## 11. Log locations (AC922)

```
/var/log/strata-build/build.log     cmake + ninja build
/var/log/strata-build/server.log    live server (engine lines: "done:", "expert cache ...")
/root/strata-q4-models/convert.log  conversion pipeline output
```

Quick health:
```bash
curl -s localhost:8081/health   # {"loaded": true, "family": "qwen4", ...}
curl -s localhost:8081/props    # total_slots, n_ctx
```

## 12. Upstream issues to watch

- **#7920** — `--parallel 4` starves expert cache (our 4×1M collapse)
- **#5863** — two-card + CPU-expert batch slots: `STRATA_BATCH_SLOT_RUNS`,
  `STRATA_KV_COPY_RESIDENT`, `STRATA_SLOT_CKPT_KV_DIRECT` (measured +12–53% in
  its setup; merge would raise our multi-user numbers directly)
- **#6301** — `--batch 4 --batch-mtp` VRAM compaction / multiplicity-aware PCIe
  fetch (5-part patch series, for CPU-pool-heavy boxes)

## 13. 12-06/12-07 追加坑（视觉、并发、NUMA、模型转换）

> 中文速览：① 2 卡塞 4×512K slot 是最坏档（改 4 卡或降 per-slot ctx）；
> ② 4 路 × 200K 大 prompt 并发会死锁引擎（100K 是 4 卡安全上限）；
> ③ conversation cache 默认 ~87G 堆在模型盘所在 node，node 内存满了吞吐腰斩；
> ④ strata-vision 的 mmproj 别拿 27B 那个同名文件混用；
> ⑤ 第三方 GGUF 转 pack：PLE/hc 投影是 Q8_0 时必须 `iq_pack.py --compat-bf16`；
> ⑥ 官方 `.strata` 包 manifest 段可能全零，旧引擎（0.1.74.2）会拒载；
> ⑦ ssh 里起常驻服务必须 `setsid ... </dev/null`，否则被 SIGHUP 带走。

- **2-card pool is the worst case for 4×512K slots.** If throughput collapses to
  20–50 tok/s on 2 cards with `--parallel 4 --max-context 524288`, the per-slot
  fixed state is squeezing the expert cache (same mechanism as §1). Fix: move to
  a 4-card pool (`gpu: [2,3,4,5]`, 48G) or drop per-slot context. Measured:
  2-card unpinned 98.7–107.3 → 4-card pinned node8 132.6–135.8 tok/s.
- **4-way × 200K concurrent big prompts deadlocks the engine** (GPU 0%, futex_wait,
  log silent for minutes; only a full process restart recovers). 100K is the
  measured safe ceiling for 4-card concurrent large prompts; single big prompts
  (50K+) are fine. Prefill aggregate saturates at ~5,400 tok/s from C6 up.
- **Conversation cache floods the model-disk NUMA node.** strata allocates a
  conversation cache (~87G default) plus ~65G host RSS on the node where the model
  NVMe lives (page cache lands there too). When that node's free memory drops to
  ~1.5G, throughput halves regardless of which GPU island you run on. Fixes:
  `--conversation-cache-mib 32768`, or `sync; echo 3 > /proc/sys/vm/drop_caches`
  (temporary), or move the service to the idle node. `membind` cannot migrate
  already-allocated memory.
- **numactl gains depend on node CPU headroom, not disk locality.** Pinning to the
  GPU's node helped +65% on the idle node (43.3 → 71.3 tok/s) but *hurt* -32% on
  the busy node. Pick the node whose CPUs are least contested. See
  EXPLORATION-LOG.md §6 for the full matrix and the deployment checklist.
- **Vision mmproj mix-up:** `mmproj-F16.gguf` exists for both Qwen4-35B-A3B (899 MB,
  qwen3vl_merger tower) and the 27B model (927 MB). Using the 27B file breaks Qwen4
  vision. strata-vision must be the 0.2.25+ own-tower build (0.1.59-era binaries die
  on the qwen4 tokenizer).
- **Third-party GGUF → pack:** if the source's PLE/hc projections are Q8_0, strata
  rejects the pack unless converted with `iq_pack.py --compat-bf16`. Also verify the
  expert count — some upstream repos publish trunk-only weights, leaving ~1.5K
  experts missing from the pack.
- **Official `.strata` packages with an all-zero manifest section** (observed on
  `Balanced.strata`, SHA256-verified against official sums) are rejected by engine
  0.1.74.2 (`Section 0 manifest is not valid ZSTD`). The reader has no empty-manifest
  fallback. Use the pack-directory format, or a newer engine with the fallback.
- **Long-running servers over SSH:** always `setsid numactl ... nohup python3 -m
  serve.server ... </dev/null &`. Plain `nohup ... &` dies with SIGHUP when the ssh
  channel closes; without `</dev/null` the ssh session itself can hang.
- **`pkill -f` suicide applies to every pattern you type**, including config names
  (`pkill -f "pack-atomicchat-q4km"` killed the ssh session, exit 255). Use bracket
  syntax or exact PIDs (`ss -ltnp | grep :8081`).
