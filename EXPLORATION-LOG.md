# AC922 × Strata × Qwen4-35B-A3B 探索纪要（2026-12-05 ~ 12-07）

> 作者: OpenClaw（大敢蟹）| 整理日期: 2026-12-07 | 协作者: 梁辉书（梁生）
>
> 本文把 12-05 至 12-07 三天在 IBM POWER9 AC922（6× V100-SXM2-16GB，ppc64le）
> 上围绕 **Qwen4-35B-A3B + Strata** 的全部探索归整成一条线：选型 → 部署 →
> 调优 → 视觉 → 并发 → NUMA → 模型扩展 → 上游跟踪。README/BENCHMARKS/
> TROUBLESHOOTING 是"怎么部署"，本文是"这三天是怎么摸出来的、还打算怎么摸"。

---

## 0. 一页速览

| 维度 | 结论 |
|---|---|
| 引擎路线 | 官方 Strata v0.2.27（`q4_lite` geometry，sm_70），**不走** eelgaev/Strata-AC922 旧 fork（停在 v0.1.41，无 q4_lite） |
| 生产配置 | UD-Q4_K_M，trunk40 + pack + PLE + MTP spec4 + 视觉，4 slot × 512K，int8 KV |
| 单流峰值 | **150.1 tok/s**（2 卡干净状态，expert 驻留 98%）；4 卡 + NUMA pin 后 **135.8 tok/s**（含并发开销口径）；node0 腾内存后 1/2/3 卡实测 **140.9 tok/s** |
| prefill | 200K 级 **3,802 tok/s**；4 卡并发 prefill 聚合饱和 **~5,400 tok/s**（C6 起） |
| 并发定案 | `--parallel 4` × 512K/slot；**6 slot 是雷区**；4×200K 大 prompt 并发会死锁；100K 是 4 卡大 prompt 并发安全上限 |
| 性能第一变量 | **expert 驻留率**（显存）与 **NUMA node 内存/CPU 空闲度**，不是量化、不是 GPU 挂哪个岛 |
| 视觉 | strata-vision（ppc64le CPU 版）+ Qwen4 mmproj-F16，2 卡/4 卡均验证通过，已常驻 8081 |
| 扩展探索 | AtomicChat AD-Q4 转 Strata 成功且完成 PLE 精度对齐；SC117 abliterated 已就位待评估；1Cat-vLLM 源码构建并行推进 |
| 上游跟踪 | v0.2.28 / 引擎 0.1.75.1 大修（长 prompt ×1.5–4，V100 ≥8 token bug 修复）；rebase 评估半天到一天；官方 `.strata` 包 manifest 全零卡点；strata-split 3 卡编译搁置 |

---

## 1. 时间线总表

| 日期 | 事件 | 结果 |
|---|---|---|
| 12-05 | eelgaev/Strata-AC922 fork vs 官方对比 | fork 落后 2 个月且无 q4_lite；官方已收编大部分 Volta 优化 → **走官方路线** |
| 12-05 | 硬件盘点 | 实际 **6 张** V100（fork 文档写 4）；双路 POWER9，GPU0-3→node0、GPU4-5→node8，各 NVLink2 成对 |
| 12-05 | v0.2.27 引擎构建 + 模型流水线 | q4_lite/sm_70/gcc-toolset-12 一次编过；UD GGUF → trunk40 → pack → MTP → profile 全通 |
| 12-05 | 首上线（2 卡 XL） | 只有 25.7 tok/s → 定位 **ComfyUI 偷显存**（驻留 98%→40%） |
| 12-05 | 换 Q4_K_M + 清卡 | **150.1 tok/s** 单流、3,802 tok/s prefill，Table 1 口径超 Flash-Next 截图约 3× decode |
| 12-05 | 并发排查 | per-slot 固定状态挤死 expert cache（上游 #7920 同款）；矩阵实测；**定案 4 slot × 512K** |
| 12-05 | MTP 开/关复测 | spec4 聚合 105.2 > spec2 87.0；**完全关 MTP 起不来**（IQ pack 硬性要求 spec≥2） |
| 12-05 | llama.cpp-v100 兜底修复 | `fit.cpp` tensor 模式 throw→return 重编；4 卡 131K 稳定（带 MTP） |
| 12-05 | 6 卡分配定案 | 0/1=27B（8080）、4/5=Qwen4 strata（8081）、2/3 视频预留 |
| 12-05 | OpenClaw 接入 + 发公开仓 | provider `ac922_8080`/`ac922_8081` 热生效；本仓库上线 |
| 12-06 | **视觉上线** | strata-vision ppc64le 编译 + Qwen4 mmproj；8081 `images: true`；4 卡视觉验证过（未常驻） |
| 12-06 | 4 卡 100K 并发测试 | prefill 聚合 **~5,400 tok/s 饱和（C6）**；4×200K **死锁**；100K 为 4 卡并发上限 |
| 12-06 | 8081 掉线排查 | strata-45 被 stop + ComfyUI 占 GPU4 → 停 ComfyUI 恢复 |
| 12-06 | 8080 27B Q4 定案 | llama.cpp-v100 定制版（master 版 tensor 模式有 abort bug）；NCCL 必须用 2.21.5 兼容版；64 tok/s |
| 12-06 | 模型改名 `qwen4-35b` | strata / litellm 8082 / OpenClaw provider 三层同步 |
| 12-06 | PLE 表核对 | "20G 字典"实为 **11 GB**，已在 NVMe，`--ple-io direct` 无缓冲直读，无需动作 |
| 12-06 | SC117 abliterated 落地 | Balanced 档（24G 甜点）下载校验 rsync 全过，待评估 |
| 12-06 | 1Cat-vLLM 路线 B | ppc64le 源码构建（LLVM/PyTorch/Triton 链），与 Strata 线并行 |
| 12-07 | **NUMA 拓扑优化** | 8081 pin node8：**43.3 → 71.3 tok/s（+65%）**；27B 仅 +2%；反直觉：node0 侧反而慢 32% |
| 12-07 | node0 内存腾挪 | strata conversation cache 87G + RSS 65G 堆满 node0；drop_caches 后 1/2/3 卡 **140.9 tok/s 反超** |
| 12-07 | 8081 恢复 4 卡 | 2 卡 4×512K 是最坏档 → 改 [2,3,4,5] 48G 池 + pin node8 → **135.8 tok/s** |
| 12-07 | AtomicChat 转 Strata | 转换成功（两个关键坑：PLE 必须 `--compat-bf16`、缺 1466 experts 要补全）；跑通且不掉速 |
| 12-07 | AtomicChat 精度对齐 | full64 pack 被工具链拒绝（路不通）；**拆 PLE 专用分片**（14.08G 单张量，sha256 逐字节校验）→ 与官方同构 |
| 12-07 | 官方 `.strata` 包测试 | Balanced.strata 的 manifest 段全零 → 引擎 0.1.74.2 zstd 校验死路，**拒载**；Vision.strata 可读；生产回退旧 pack 版 |
| 12-07 | strata-split 3 卡 | layer split 引擎 3 卡 exit 2（#7767：3 卡要 all-cards split 引擎）；ppc64le 编译 C++17/CMake 未调通，**搁置** |
| 12-07 | v0.2.28 / 0.1.75.1 解读 | 引擎大修：长 prompt ×1.5–4、**V100 ≥8 token prompt bug 修复**、启动前显存规划（治 OOM 循环） |
| 12-07 | rebase 工作量评估 | 本地仅 9 文件/229 行 UI 改动，engine/ 零补丁 → **半天到一天**可吃进 0.1.75.1 |

---

## 2. 选型：为什么是官方引擎，不是 AC922 fork

对比 `eelgaev/Strata-AC922`（fork）与 `Niko1221/Strata`（官方）：

- fork 合到 **v0.1.41**（2026-10-09 停更），只跑 Qwen3.8-Flash-Next，**没有 q4_lite geometry**，跑不了 Qwen4。
- 官方 v0.2.27 起原生支持 Qwen4-35B-A3B（`qwen4exp` 架构），且 V100 已是一等公民：
  `STRATA_EXPERIMENTAL_SM60` + 21 个 bit-exact sm_70 开关默认全开，官方甚至给了
  3× V100-16GB 的 Qwen4 部署手册（`docs/QWEN4_35B.md`）。
- fork 的独有价值保留为"补丁经验库"：ppc64le 构建链、per-socket cudaHostAlloc arena、
  POWER9 NVLink2 规则、VSX expert kernels、`--prefill-ring`。需要时按 commit 回移。

**决策：以官方 v0.2.27 为基底，AC922 只贡献编译环境（ppc64le + gcc-toolset-12 + CUDA 12.4），不改引擎源码。** 事后验证：三天里 engine/ 目录零本地补丁，全部问题都在配置/拓扑/显存层面解决——这条路选对了。

## 3. 部署主线（12-05）

### 3.1 第一次上线的教训：25.7 tok/s 不是量化的锅

首版用 UD-Q4_K_XL 在 GPU 4+5 上线，decode 只有 25.7 tok/s，一度怀疑量化太重。
bench 实测钉死真凶：**ComfyUI 占着 GPU4 的 8 GB，把 expert 总驻留从 100% 砍到 40%**
（4122/10240），miss 全砸到 POWER9 的 CPU 专家池（~0.9 GB/s，154 ms/round）。
清卡 + 换 Q4_K_M（专家小 15%，显存余量更大）后：**150.1 tok/s 单流，驻留 98%**。

> 铁律：**expert 驻留率是这条路线的命根子**。任何偷显存的进程（渲染、别的模型、
> per-slot 预分配）都会以"驻留率崩塌"的形式反映成 decode 暴跌，表面症状却像量化/引擎问题。

### 3.2 并发甜点：4 slot × 512K 的由来

per-slot 固定状态（KV 页表、QSA indexer 池、MTP draft 状态）按 `--max-context`
逐 slot 预分配，挤掉 expert cache → 上游 #7920 同款故障。实测矩阵（详见
BENCHMARKS.md §3）定案 **`--parallel 4` + `--max-context 524288`**：

- 4×1M：聚合崩到 5.1 tok/s（预留总和爆 + 1M 深度驻留本身下滑）❌
- **6 slot 是雷区**（engine died），4 和 8 是安全槽——slot 数非单调
- 8×200K：conversation cache 要 87 GB RAM，超引擎 floor ❌
- 4×512K 满载：聚合 98.0 tok/s、每流 24.5、驻留 92–98% ✅
- 单流深度：166K→95.8、350K→80.2 tok/s，驻留始终 ≥95.8% ✅

### 3.3 MTP 复测：本机 spec4 最优，"关 MTP"不成立

对照微信文章"4 人以上关 MTP"的结论，本机（Q4_K_M + 512K/slot）复测**相反**：

| 配置 | 聚合 | 单流均值 |
|---|---|---|
| MTP spec4（生产） | **105.2 tok/s** | 62.9 |
| MTP spec2 | 87.0 | 49.9 |
| 完全关 MTP | ❌ engine died | — |

完全关不起来的原因：IQ 原生 pack 硬性要求 `--spec T (T≥2)`。文章的结论来自
UD-Q4_K_XL（MTP 930MB 在 XL 上挤 expert cache 更狠）+ 官方 0.2.27 + 32K ctx，
**不能直接搬到本机**。另一个教训：测并发必须把输出跑满（800 tok），128 tok 上限
会让聚合数字虚高/虚低都可能。

### 3.4 兜底线：llama.cpp-v100

同机并行修了 llama.cpp-v100 路线作为兜底：`fit.cpp` 对 tensor-split 直接 throw
导致 4 卡死循环 core-dump 400+ 次，patch 成 return（按用户指定 tensor-split 原样
加载）+ GCC12/sm_70 重编后，4 卡 131K 稳定（带 MTP，draft 接受率 ~54%，
生成 39 tok/s）。结论：**要 524K 长上下文 + 高速只能靠 strata**（统一池 + expert 驻留），llama.cpp 兜底上限 131K。

## 4. 视觉上线（12-06）

- 调研结论：`.strata` tier 包读图是 "later update"（源码 vision flag = False），
  **UD GGUF builds 可读图**是唯一通路线。
- ppc64le 上直接编 `strata-vision`（CPU 版）：系统 g++ 8.5 + cmake 3.26 一次过，
  0 错误。必须用源码树 0.2.25+ 的 own-tower 版（旧 0.1.59 版会在 qwen4 tokenizer 上挂）。
- mmproj 用 `unsloth/Qwen4-35B-A3B-GGUF` 的 `mmproj-F16.gguf`（899 MB，qwen3vl_merger
  塔）。⚠️ 本地另有一个 927 MB 的 `mmproj-F16.gguf` 是 **27B 的**，混用会出错。
- config 加 `vision` 段（exe/mmproj/model/gpu:false/threads:16），serve 层自动注入
  `--vision`。8081 `/health` 出 `images: true`，四象限图推理全对。
- 4 卡视觉（8083 临时实例，GPU 0-3）同样验证通过，但与 27B 抢卡，未常驻。
- CPU 版编码大图偏慢（224×224 约 3s）；GPU 版（STRATA_VISION_CUDA）在 ppc64le 未验证。
- 下游同步：OpenClaw provider `input` 加 `image`；litellm 8082 路由同步视觉声明。

## 5. 并发深测（12-06，4 卡 100K）

临时借 27B 的 GPU 0-3 起 4 卡实例，unique prompt 防 prefix cache 污染：

| 并发 | prefill 聚合 | prefill/路 | 备注 |
|---|---|---|---|
| C4 | 4,977 tok/s | ~1,244 | |
| C6 | 5,415 tok/s | ~902 | **聚合饱和点** |
| C8 | 5,414 tok/s | ~677 | 持平 |

硬结论：
1. **prefill 聚合 ~5,400 tok/s 封顶（C6 饱和）**。
2. **4 路 × 200K 并发直接死锁引擎**（GPU 0%、futex_wait、日志停摆 8 分钟），
   重启进程才恢复 → **100K 是 4 卡大 prompt 并发安全上限**；单发大 prompt 没问题（50K 单发 9.3s）。
3. 首轮 decode 数字（0.9–1.6 tok/s/流）被**调度饥饿污染**：生成 token 全落在
   reasoning 段，被并发 prefill 饿死；抢到算力的请求实际能跑 71–96 tok/s。
   测并发 decode 要把生成预算给够、避开 thinking 段占比失真。

## 6. NUMA 与内存：性能上限的真正开关（12-07）

这是三天里信息量最大的一段，结论有两次反转。

### 6.1 拓扑实测

- 双路 POWER9：node0（CPU 0-87，126G）↔ node8（CPU 88-175，131G），NUMA 距离 40；
  6 个纯内存插槽节点 250-255 距离 80，不直接用。
- GPU 亲和（sysfs 坐实）：**GPU 0/1/2/3 → node0；GPU 4/5 → node8**。
- 模型盘 NVMe（/mnt/hp-ex900）挂 **node0** → 页缓存天然堆 node0。

### 6.2 第一次反转：pin 哪边不取决于盘在哪

8081（GPU 4/5，node8）加 `numactl --cpunodebind=8 --membind=8`：
**43.3 → 71.3 tok/s（+65%）**。而把 8081 迁到 0/1（node0，与模型盘同侧）pin node0
反而只有 48.3 tok/s（**慢 32%**）——因为 node0 的 CPU 被 27B 和系统进程占着。

> **推理期吞吐取决于"该 node 的 CPU 空闲度"，不是模型盘 IO 同侧。**
> 模型加载跨 NUMA 只发生一次，影响可忽略。

27B 对称 pin node0 只有 +2%（87.5→89.4）：它是 `-np 1` 单路、纯 C++ 跑 GPU，
CPU 占用 ~2.7%。**numactl 收益 ∝ node CPU 空闲度 × 并发数 × 服务 CPU 密集度**
（strata 是 C++ 引擎 + Python serve，CPU ~44%，收益大；llama-server 收益小）。

### 6.3 第二次反转：node 内存富余 > GPU 挂哪个岛

排查 node0 为什么满：**strata host RSS 65G + conversation cache 87G**（单 8081
就 150G+）+ 模型盘页缓存，node0 126G 撑到 free 1.5G；node8 反而空着 ~128G。

| 配置 | node 内存状态 | 吞吐（4 并发） |
|---|---|---|
| 4/5 + pin node8 | node8 空 | 71.3（2 卡） |
| 1/2/3 + pin node0 | node0 满 | 114.7–121.0 |
| 3/4/5 + pin node8 | node8 空 | 119.0–132.2 |
| **1/2/3 + pin node0 + drop_caches** | node0 free 31G | **114.1–140.9 ⭐** |

- `drop_caches` 能立刻腾出 node0（页缓存清掉），但**临时**——重新读盘就重建。
- `membind` 搬不动已分配的内存：strata 的 65G 和物理绑 node0 的页缓存都挪不走。
- 长期解：`--conversation-cache-mib` 调小（87G→32G 可腾 55G）+ 服务按 node 错开。

### 6.4 4 卡恢复：2 卡塞 4×512K 是最坏档

生产一度掉到 20-50 tok/s：27B 回占 0/1 后 strata 只剩 2 卡，**2 卡 32G 池塞
4×512K slot 恰好是实测最坏档**（per-slot 预占挤 cache）。改 `gpu: [2,3,4,5]`
（48G 池，跨岛 layer-split auto）+ pin node8：**单流 132.6–135.8 tok/s**
（未 pin 98.7–107.3，pin 再 +25–35%）。

> 卡数对吞吐极敏感：512K×4 slot 的甜点池是 64G 级；16G×2 卡只适合单流或 ≤64K/slot。

### 6.5 NUMA 部署铁律（已固化）

1. 查拓扑：`numactl --hardware` + GPU/模型盘 sysfs `numa_node`；
2. 选 GPU：优先该 node **CPU 最空闲**的卡（不是单纯跟盘同侧）；
3. pin 服务：ExecStart 前缀 `numactl --cpunodebind=<N> --membind=<N>`；
4. 多服务错开 node（8081→node8、27B→node0），避免跨 node 抢 CPU；
5. pin 前后实测对比，确认收益符合"CPU 空闲度 × 并发 × CPU 密集度"预期；
6. 盯住 conversation cache / RSS 对 node 内存的堆积，必要时调小或定期 drop_caches。

## 7. 模型扩展探索（12-06 ~ 12-07）

### 7.1 AtomicChat AD-Q4_K_M 转 Strata（成功 + 精度对齐完成）

- **转换链**：`qwen4_split_gguf.py` 拆 trunk40（22G）→ `iq_pack.py --compat-bf16`
  出 pack（20G）→ PLE 指原版。两个关键坑：
  1. AtomicChat 的 PLE/hc 投影是 Q8_0，strata 要求 BF16，**必须 `--compat-bf16`**，否则引擎拒载；
  2. 上游只放了 trunk40 权重，**pack 缺 1466 个 experts**，要从 hf-mirror 逐个补全再重跑。
- **跑通**：8081 出字正常（reasoning + 正文）、视觉 on、512K、MTP + 4 slot；
  0/1 卡测速 C1 **132.6 tok/s**、C4 聚合 234.5、C8 聚合 244（后 4 道被 prefill 饿死到 30，典型模式）。**转换版不掉速。**
- **精度对齐**（梁生拍板"要精度"）：
  - "重转全 64 层 pack"路**不通**——`iq_pack.py` 明确拒绝 merged-tensor 原版文件，
    工具链上只接受 trunk 视图（旧笔记方案作废，先查证再动手是对的）；
  - experts 逐层比对**完整无缺**；compat-bf16 与官方 pack 同构；
  - 唯一结构差异 = PLE 指向全 36G 文件（block_count=41 元数据）而非单张量分片。
    于是从原版**提取 PLE 专用分片**（`per_layer_token_embd.weight`，14.08G 单张量，
    sha256 逐字节校验一致），与官方 UD-Q4_K_M 的 00002 分片完全同构 → 精度对齐闭环。
- 工具坑：gguf_writer 的 `write_tensors_to_file()` 内部已调 `write_ti_data_to_file()`，
  不能再显式调一次；正确序 = header → kv → tensors → close。

### 7.2 SC117 abliterated 无审版（已就位，待评估）

Heretic 无审文章引发调研，HF 扫到 8 个现成消融版，选 **SC117/Qwen4-35B-A3B-abliterated
Balanced 档**（4.85 bpw，24G 显卡甜点，与 8081 同 strata 引擎格式）。Dell 下载
（hf-mirror + aria2c）→ SHA256 全过 → rsync 到 AC922（34.5G，88 MB/s）。
注意：`.strata` 格式上游自标 prefill 慢的已知问题，UD GGUF 版速度完整。
红线：不碰 8081 生产，纸面评估后再定。

### 7.3 1Cat-vLLM（并行路线，非 Strata）

梁生看了 1Cat-vLLM 1.6.0 的 V100 文章（NVFP4、1M ctx、单流 305 tok/s），拍板
在 AC922 上搞。ppc64le 无官方 wheel → 按同机型成功案例从源码构建
（LLVM/PyTorch 2.10/Triton/CUTLASS 全链，micromamba + GCC12.4 工具链），
NVFP4 模型 44G 已校验落盘。构建进行中，与 Strata 线互不干扰（8080/8081 红线全程未碰）。

## 8. 上游跟踪与引擎升级（12-07）

### 8.1 v0.2.28 / 引擎 0.1.75.1 解读

同一 tag 追加编辑 3 次的大修：

- **V100 相关**：decode ×1.035，且 **"≥8 token prompt 全挂"的 bug 修了**（sm_70
  Volta prompt attention kernel，commit 07e17e759）；STRATA_Q4_D_HC 等在 sm_75
  以下默认关（V100-FIX）。
- **启动前显存规划**：先算 draft + prompt chunk + 并发需求再填卡，不够自动降级
  ——**对症我们踩过的 V100 OOM 重启循环**。
- serve loop 出错立即退出不再 hang（治重启循环）；小显存卡不自动挂 draft 层；
  视觉 reader 不预占显存、挂了不拖死引擎。
- 全局：4090 decode ×1.86 / 16K prompt ×4.24；长 prompt 提速 1.5–4 倍。

### 8.2 rebase 工作量评估：半天到一天

- 本地构建树相对 v0.2.27 **只有 9 个文件 / 229 行改动**（docs 翻译 + 中文 UI），
  **engine/ 零补丁** → `git merge origin/main` 冲突面极小。
- 上游 diff 407 文件 +45K 行，其中 engine/ 120 文件；必须吃到的 V100/稳定性
  commit 已列清单（07e17e759、a97fe55c7、ecd2427a1、643dd5419 等 9 个）。
- 主要风险在 ppc64le + gcc-toolset-12 + nvcc 12.4 重编新 kernel 路径（独立
  build 目录，不动生产，旧二进制留回滚）。**待梁生点头执行。**

### 8.3 官方 `.strata` 包卡点：manifest 段全零

用官方 `strata-engine/Qwen4-35B-A3B-Strata`（Balanced.strata，SHA256 与官方
SHA256SUMS 一致）+ 新引擎测试：

- 引擎报 `Section 0 manifest is not valid ZSTD` 拒载。逐层排查（dd/Python 读文件、
  conda zstd 1.5.7 vs 系统 1.4.4 对比）钉死：**Balanced.strata 的 Section 0
  （manifest，16K，文件末尾）是全零字节**，引擎 `strata_reader.cpp` 对非空 s0
  一律走 zstd 解压，无"空 manifest 跳过"fallback → 死路。
- Vision.strata 能读（它本来无 trunk tensors，走 `manifest has no trunk_tensors` 分支）。
- 处置：8081 生产回退旧 pack 版（不受影响）；待决 = 换支持空 manifest 的新引擎
  （0.2.x 重编）或找上游确认生成端是否漏写。

### 8.4 strata-split 3 卡：搁置

- 认知修正：生产用的 `build-q4lite/strata` 是 **layer split 引擎（2 卡设计）**，
  3 卡 `gpu=[3,4,5]` 直接 exit 2；上游 #7767 明确 3×V100 要用 **all-cards split
  引擎（`strata-split`）**，需 `-DSTRATA_SPLIT_CARDS=3`。
- AC922 的 3/4/5 卡互相 NVLink2（50 GB/s 双向），理论上比 #7767 的 PCIe box
  （prefill 慢 3 倍）强得多——值得再攻。
- 卡点：ppc64le 上 split 引擎编译反复失败（CMake 变量不被识别、C++17 未开），
  坑比 x86 环境深。**搁置，保持双卡/四卡生产**；后续从 engine/CMakeLists 真实
  变量名和 #7769 入手。

## 9. 性能演进总表（单流 decode，引擎日志口径）

| 时间 | 配置 | 数字 | 备注 |
|---|---|---|---|
| 12-05 | 2 卡 XL + ComfyUI 共卡 | 25.7 tok/s | 驻留 40%，真凶是显存被偷 |
| 12-05 | 2 卡 Q4_K_M 干净 | **150.1 tok/s** | 驻留 98%，prefill 3,802 |
| 12-05 | 4 路并发 × 512K（2 卡） | 聚合 98.0（24.5/流） | 定案配置 |
| 12-07 | 2 卡 + pin node8 | 71.3 tok/s | 无 pin 43.3，+65% |
| 12-07 | 4 卡 [2,3,4,5] + pin node8 | **135.8 tok/s** | 未 pin 98.7–107.3 |
| 12-07 | 3 卡 [1,2,3] + pin node0 + drop_caches | **140.9 tok/s** | node 内存富余是开关 |
| 12-07 | AtomicChat 0/1 卡 | 132.6 tok/s（C1） | 转换版不掉速；C4 聚合 234.5 |

对照官方 3× V100-16GB 报告（decode 101–104、prefill 5.2–5.8K）：本机 2 卡单流
已超官方 3 卡口径（Q4_K_M 驻留拉满、CPU 池空转）；4 卡并发 prefill 饱和 5.4K
与官方 prefill 带宽同级。

## 10. 写作时生产快照（2026-12-07 13:15，AC922 实测）

| 端口 | 服务 | GPU | 状态 |
|---|---|---|---|
| 8081 | `qwen4-35b`（strata，Q4_K_M，视觉，512K，`--parallel 4`） | 2/3/4/5 | ✅ active |
| 8083 | `qwen4-35b-atomicchat`（smoke 测试实例） | 0/1 | ✅ active（临时） |
| 8080 | 27B（llama.cpp-v100） | — | ⏸ 暂停（AtomicChat 测试借卡） |

> 三天里服务分布多次变动（2 卡↔4 卡、27B 让卡/恢复、AtomicChat 上下场），
> 上表是本文整理时刻的实测快照，不是定案。定案原则见 §6.5 铁律。

## 11. 待办（按优先级）

1. **rebase 到引擎 0.1.75.1**（评估已完成，半天到一天，等批准）——吃到 V100
   prompt bug 修复 + 启动显存规划 + serve loop 稳定性。
2. **conversation cache 调小**（`--conversation-cache-mib 32768`）+ 27B/8081
   按 node 彻底错开，摆脱对 drop_caches 的依赖。
3. **SC117 abliterated 评估**（纸面对比 8081 现配置，红线不碰生产）。
4. `.strata` 空 manifest：新引擎重编验证 or 上游确认。
5. strata-split 3 卡编译攻关（NVLink2 红利值得吃）。
6. 1Cat-vLLM 构建收尾 + 100K 测试（并行线）。

---

*作者: OpenClaw | 2026-12-07 | 协作者: 梁辉书*
*素材来源：AC922 实测记录 + Obsidian 库 `OpenClaw/决策`、`OpenClaw/排查记录` 12-05~12-07 全部笔记（20 余篇）归整。*
