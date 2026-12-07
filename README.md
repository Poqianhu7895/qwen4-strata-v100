# Qwen4-35B-A3B 部署在 Strata — 2× V100-16GB（IBM POWER9 AC922）

> Qwen4-35B-A3B (35B total / 3B active MoE, 256 experts) on
> [Strata](https://github.com/Niko1221/Strata) v0.2.27, served on 2× V100-SXM2-16GB
> (IBM POWER9 AC922, ppc64le, CUDA 12.4). 150 tok/s single-stream decode,
> 3,800 tok/s prefill, 4 slots × 512K context. Deployed 2026-12-05.

**Qwen4-35B-A3B**（35B 总参 / 3B 激活 MoE，256 专家）跑在
[Strata](https://github.com/Niko1221/Strata) v0.2.27 引擎上，双卡
**V100-SXM2-16GB**（IBM POWER9 AC922，ppc64le，CUDA 12.4），
OpenAI + Anthropic 双协议对外服务。

实测：**单流 decode 150 tok/s**（expert 驻留 98%）、**prefill 3,800 tok/s**、
**4 路并发 × 512K 上下文**，满载聚合 98 tok/s。2026-12-05 部署上线。

> 📜 **2026-12-05 ~ 12-07 三天探索全记录见 [EXPLORATION-LOG.md](EXPLORATION-LOG.md)**：
> 选型（fork vs 官方）、并发甜点、视觉上线、NUMA 提速 +65%、
> 上游 0.1.75.1 跟踪、性能演进总表与待办。仅限 Qwen4-35B-A3B Q4 + Strata 线。

---

## 1. 实测性能（引擎日志口径，权威数字）

| 场景 | 数字 | expert 驻留 |
|---|---|---|
| 单流 decode（短上下文） | **150.1 tok/s** | 98% |
| 单流 decode @ 166K 深度 | 95.8 tok/s | 96.3% |
| 单流 decode @ 350K 深度 | 80.2 tok/s | 95.8% |
| 200K 级 prefill | **3,802 tok/s**（139K prompt / 36.6s） | — |
| Code Edit / Code Gen / Prose decode | 154.2 / 165.9 / 121.5 tok/s | 99.2–99.6% |
| **4 路并发 @512K/slot（定案配置）** | **聚合 98.0 tok/s，每流 24.5** | 92–98% |
| 上下文 | **每 slot 512K**（4 slot），int8 KV，resident 20,480 | — |
| API | `http://<host>:8081/v1`（OpenAI）+ `/v1/messages`（Anthropic） | — |

对照（官方 3× V100-16GB 报告 `docs/QWEN4_35B.md`）：decode 101–104 tok/s、
prefill 5.2–5.8K tok/s。我们 2 卡反而单流更快：35B/3B 的专家集合在 Q4_K_M 下
2×16G 能装到 98–99.6% 驻留，CPU 专家池基本空转。

## 2. 硬件环境（实测机器）

- IBM POWER9 AC922（ppc64le），RHEL 8，驱动 550.54.15 + CUDA 12.4，gcc-toolset-12
- **6 张** V100-SXM2-16GB：GPU 0–2 在 NUMA node 0（NVLink2 成对），GPU 3–5 在
  NUMA node 8（NVLink2 成对）。跨 socket 走 PCIe/SYS —— **务必选同 socket 的一对**。
- 内存 341 GB。本部署用 **GPU 4 + GPU 5**（node 8）。
- 模型文件放 NVMe（`/mnt/hp-ex900`），Q4_K_M 全套约 77 GB。

## 3. 构建引擎

克隆 Strata **v0.2.27**（引擎自报 `0.1.74.2`，与 app 版本号不同，正常）：

```bash
git clone https://github.com/Niko1221/Strata.git Strata-q4
cd Strata-q4
source /opt/rh/gcc-toolset-12/enable   # ppc64le/RHEL8；x86 用系统 gcc 即可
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

关键 flag：
- `STRATA_GEOMETRY=q4_lite` —— Qwen4 专家几何（本模型族必需）
- `STRATA_EXPERIMENTAL_SM60=ON` + arch 70 —— 21 个 bit-exact sm_70 kernel 开关
- `STRATA_NATIVE_EXPERTS=ON` —— 原生专家张量路径

完整脚本：`scripts/build.sh`（实测跑通的那条命令）。

## 4. 模型流水线（Unsloth GGUF → Strata pack）

源模型：[`unsloth/Qwen4-35B-A3B-GGUF`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)
（`UD-Q4_K_M`，2 个 shard，共 ~35 GB）。

```
UD-Q4_K_M shard1 (23.7 GB) ─► trunk40 GGUF (29 GB, 1021 张量, 320 splits)
UD-Q4_K_M shard2 (11.5 GB) ─► 作 --ple-gguf 用
trunk40 ─► iq_pack.py --compat-bf16 ─► pack（arena 0.75 GiB + tokenizer/ 目录）
trunk40/shard2 ─► mtp_qwen4_rt.py ─► mtp-rt（dense 1.15G + 256×Q8_0 experts 856MB）
profile  ─► make_profile.py --no-base --n-layer 40 --n-expert 256 ─► expert-profile.bin
```

实测转换输出（照这个对）：
- `index.txt: 901 tensors, 252 served natively, 0 in extra.bin, arena 0.75 GiB`
- `conversions.json: 382 tensors converted (80 exact, 302 rounded; max |err| 0.00781)`
- `compat-bf16: 302 tensors, 0.65 GiB; expert and PLE table bytes unchanged`
- `mtp-rt: dense.bin 1148401664 B (28 tensors), experts.bin 855638016 B (256 x Q8_0)`
- `expert-profile.bin: 10240 ranked pairs`

完整脚本：`scripts/convert-model.sh`（路径为 AC922 实测值）。

## 5. 服务配置

`config/qwen4-35b-a3b.json` 就是**生产机上正在跑的那份**（AC922 路径，照抄可用）。
两个最常踩的坑：

1. **`"tokenizer"` 键必填** —— 指向 pack 里的 tokenizer 目录（默认找
   `terminal/pack/full/tokenizer`，我们的 pack 在别处）。
2. **`--native` 必须配 `--native-dense-gguf`** —— 否则引擎把 ple GGUF 又当 dense
   加载一遍，显存翻倍。

启动（`scripts/run-server.sh`，ppc64le 要绑 NUMA）：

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

健康检查：
```bash
curl -s http://<host>:8081/health   # {"loaded": true, "family": "qwen4", ...}
curl -s http://<host>:8081/props    # total_slots: 4, n_ctx: 524288
```

## 6. 并发怎么选（本次部署最重要的结论）

> **每个 slot 的固定状态（KV 页表、QSA indexer 池、MTP draft 状态）按
> `--max-context` 逐 slot 预分配，会挤掉 expert cache。** cache 一缩水，miss
> 全砸到 CPU 专家池上（POWER9 上只有 ~0.9 GB/s），decode 直接崩。
> 同款故障 = 上游 issue #7920（3090 上 `--parallel 4` 从 304 → 55 tok/s）；
> 双卡 + CPU 专家池的修法在 #5863（`STRATA_BATCH_SLOT_RUNS` 等，待合入）。

4 路并发 decode 实测矩阵（Q4_K_M，GPU 4+5）：

| per-slot 上下文 | 聚合 decode | 每流 | expert 驻留 | 结论 |
|---|---|---|---|---|
| 1M | 5.1 tok/s | 1.3 | 63–79% | ❌ cache 被挤死 |
| 128K | 36.3 | 9.1 | 86–90% | 可用 |
| 64K（4 写+4 读混压） | 写 11–16/流 | 10–16 | 84–99% | 可用 |
| 32K | 87.5 | 21.9 | 88–97% | 单流最快 |
| 8 slot × 128K | 8.0 ❌ | 2.0 | 76–95% | slot 太多 |
| **512K × 4 路满载（定案）** | **98.0** | **24.5** | **92–98%** | ✅ 上线配置 |
| 512K 单流 @350K 深度 | — | 80.2 | 95.8% | ✅ |
| 256K 单流 @166K 深度 | — | 95.8 | 96.3% | ✅ |

反直觉但实测为真：**4×512K 比 4×64K 在短对话场景还快** —— 因为真实对话占用
远小于 max-context，而 1M 崩溃的根因是 4×1M 的页表/indexer 预留总和 + 真 1M
深度下驻留率本身下滑。512K/slot ≈ 12–16 万字中文，基本全覆盖；超限请求报
干净的 HTTP 400（`request exceeds the context window`），**不会静默变慢**。

**推荐配置：`--parallel 4` + `--max-context 524288`（本仓库默认）。**
需要单条超长对话时：重启为 `--parallel 1 --max-context 1048576`，回到 150 tok/s 档。

定案配置下显存：GPU4 14.9G / GPU5 15.3G（16G 卡），余量 ~1 GB。

## 7. 踩坑清单（全部生产命中、全部已修）

1. **`pkill -f` 会杀掉自己的 SSH 会话** —— 模式匹配到了你在 SSH 里敲的命令串
   （exit 255）。按精确 pid 杀，或用 bracket：`pkill -9 -f "build-q4lite/[s]trata"`。
2. **`--parallel` 是 server 命令行参数**（`serve.server --parallel N`），
   不在 config 的 `args`（那是引擎参数）。放错地方 → ValueError。
3. **AC922 直连 HuggingFace 下载必死**（SYN-SENT；hf-mirror 302 后 CDN 掉线
   exit 7）。可行链路：网关（hf-mirror，~37 MB/s）下到本地盘 → scp 到 AC922 NVMe。
4. **根分区只有 70 GB**，29 GB 的 trunk GGUF 直接占满 —— pack 输出必须放 NVMe。
5. **RHEL 8 的 python3.12** 来自 ComfyUI 的 conda（PATH 顺序），没有 `pip3`
   alias —— 用 `python3 -m pip`。
6. **别和渲染进程共卡而不加 `--vram-reserve-mib`** —— ComfyUI 占 GPU4 的 8 GB
   把 expert 驻留从 98% 砍到 40%，decode 从 150 掉到 25 tok/s。看起来像量化
   问题，其实是显存。
7. **`STRATA_NO_ARENA_THP=1`** —— 本机没配 THP/hugepages，arena 靠这个 flag 干净回退。
8. **fork 文档说 AC922 有 4 张 V100，实际是 6 张。**

## 8. 目录结构

```
README.md                      本文件（中文为主）
EXPLORATION-LOG.md             12-05~12-07 探索纪要（选型/调优/视觉/NUMA/扩展/上游跟踪）
config/qwen4-35b-a3b.json      生产 serve config（AC922 路径，原文件）
scripts/build.sh               引擎构建（v0.2.27, q4_lite, sm_70）
scripts/convert-model.sh       GGUF → trunk40 → pack → MTP → profile 流水线
scripts/run-server.sh          生产启动（NUMA node 8, --parallel 4）
BENCHMARKS.md                  完整基准表 + 复现方法
TROUBLESHOOTING.md             故障模式、日志特征、修法
```

## 9. 出处 / Provenance

- 2026-12-05 由 OpenClaw（大敢蟹）为梁辉书部署于 `192.168.8.201`（IBM POWER9 AC922）；2026-12-07 归整三天探索纪要（EXPLORATION-LOG.md）
- 引擎：Strata v0.2.27 clone，自报 `strata 0.1.74.2`
- 模型：unsloth `UD-Q4_K_M`；官方 3×V100 参照：Strata `docs/QWEN4_35B.md`
- 完整会话记录：作者 Obsidian 库 `排查记录/2026-12-05-Strata-AC922对比与Qwen4-35B部署.md`
