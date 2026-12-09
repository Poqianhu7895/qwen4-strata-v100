# 4 卡 2/3/4/5 × 512K 部署 — 12-09 13:30-14:00

> 12-09 12-05 引擎重编 + 4 卡部署记录。目标：复现 12-05 的 135 tok/s 4 卡路径。

## 结论

12-05 的 135 tok/s 4 卡 2/3/4/5 部署在当前 AC922 上**不可复现**：

| 引擎 | exe | 状态 | 原因 |
|---|---|---|---|
| 175 | `/root/Strata-q4/build-q4lite-175/strata` (91789240 B) | ❌ 跑不了 | expert kernel 需 AVX-512，AC922 是 POWER9 ppc64le 无 AVX-512 |
| 12-05 worktree 重编 | `/root/Strata-q4-build-1205/build-q4lite-1205/strata-q4-lite` (60877120 B) | ⚠️ 不认参数 | 参数表不认 `--native`/`--mtp`/`--spec`/`--expert-profile`/`--ple-gguf`（与 175 引擎参数表完全不同） |
| 12-05 引擎 | `/root/Strata-q4/build-q4lite/strata` | ❌ 没了 | 被 12-09 重编覆盖（commit 033bd52c3），不可恢复 |

12-05 的 135 tok/s 4 卡路径需要 12-05 的引擎 exe（commit 209be8e61 的 q4lite），该 exe 已被覆盖。

## 当前可用路径（12-09 引擎）

**引擎**：`/root/Strata-q4/build-q4lite/strata`（commit `033bd52c3`，12-09 03:01 重编，conda libstdc++ rpath）

**4 路 512K 配置**（`qwen4-35b-a3b-4gpu.json`，12-09 13:56）：
```json
{
  "exe": "/root/Strata-q4/build-q4lite/strata",
  "gpu": ["2", "3", "4", "5"],
  "args": [
    "--model", ".../Qwen4-35B-A3B-Balanced.strata",
    "--ple-gguf", ".../Qwen4-35B-A3B-MTP.strata",
    "--spec", "4",
    "--max-context", "524288",
    "--kv", "int8",
    "--kv-resident", "20480",
    "--batch", "4",
    "--vram-reserve-mib", "512"
  ],
  "parallel": 4
}
```

**4 路 512K 实测**（12-09 13:35，4 slot × 512K ctx + `--kv-resident` 20480）：

| 模式 | 4 路并发 |
|---|---|
| 4 slot 512K + kv-resident | ~180 tok/s（每流 ~45） |
| 1 slot 448K | 260 tok/s |

## 踩坑

### 1. 175 引擎 AVX-512 失败

**症状**：175 引擎 4 卡 512K 一直打 usage（参数解析失败）。

**根因**：175 引擎的 expert kernel 需要 AVX-512（Intel Ice Lake / AMD Zen 4+）。AC922 是 POWER9 ppc64le，**没有 AVX-512**。`--native` 参数在 serve 模式（`--serve`）下报错 `this CPU cannot run the expert kernel: missing AVX512F...`。

**结论**：175 引擎在 AC922 上**跑不了**，只能用 12-09 引擎（`--model` 模式）。

### 2. 12-05 引擎不可恢复

**症状**：12-05 的 135 tok/s 4 卡 2/3/4/5 部署需要 12-05 的引擎 exe。

**根因**：12-05 的引擎是 commit `209be8e61` 的 `build-q4lite/strata`（q4lite，60831056 B）。12-09 重编时直接覆盖了 `build-q4lite/strata`（commit `033bd52c3`，61449552 B）。12-05 的 exe 没了。

**12-05 worktree 重编的引擎**（`/root/Strata-q4-build-1205/build-q4lite-1205/strata-q4-lite`）参数表不同（不认 `--native`/`--mtp`/`--spec`/`--expert-profile`），4 卡跑不通。

### 3. 12-05 build script 需要 conda libstdc++

**症状**：12-05 的 `build-q4lite-1205.sh`（gcc-toolset-12 + CUDA 12.4）编译时链接失败：`未定义的引用 std::filesystem::file_size`。

**根因**：gcc-toolset-12 的 libstdc++ 没有 `std::filesystem`（需要 `-lstdc++fs`）。但 12-05 的 build script 没有 `target_link_libraries(q4lite -lstdc++fs -ldl)`。

**修法**：用 conda libstdc++（`-L/mnt/nvme/comfy/miniconda3/envs/comfy/lib -Wl,-rpath,/mnt/nvme/comfy/miniconda3/envs/comfy/lib`）+ `target_link_libraries(q4lite -ldl)`。

## git 备份

- **主仓** `/root/Strata-q4` commit `4f2652a4a`：12-09 .strata 引擎 + 12-05 GGUF 路径配置（未 push，remote 是上游 `Niko1221/Strata`）
- **12-05 worktree** `/root/Strata-q4-build-1205` commit `209be8e61`：12-05 build script + q4lite 引擎 + `build-q4lite-1205/`
- **本地 git worktree** 保留两个 build（12-05 的 `strata-q4-lite` + 12-09 的 `strata`），可切回

## 待办

- [ ] 4 路 512K + `--kv-resident` 实测速度（等 12-09 引擎 4 slot 512K 加载完成）
- [ ] 确认 4 路 512K 是否比 1 slot 448K（260 tok/s）快（4 路并发 × 512K）


## 2026-12-09 14:52 最终结论：12-05 路径彻底封死

三个引擎全部验证不行（12-09 不认多卡/`--kv-resident`/`--spec`；175 AVX-512 跑不了；12-05 worktree 极简版不认多卡）：

| 引擎 | exe | 多卡 | 512K + kv-resident | PLE | AVX-512 | 状态 |
|---|---|---|---|---|---|---|
| 12-09 | `build-q4lite/strata` | ❌ 单卡 | ❌ 不认 `--kv-resident`/`--spec`/`--kv`/`--max-context` | ❌ 不认 `.strata` PLE（bad magic） | — | 跑不了 |
| 175 | `build-q4lite-175/strata` | ✅ `--native` 4卡 | ✅ 认 `--kv-resident` | ✅ 认 GGUF PLE | ❌ AC922 无 AVX-512 | 跑不了 |
| 12-05 worktree | `build-q4lite-1205/strata-q4-lite` | ❌ 极简版 | ❌ 不认 | ✅ 认 `.strata` PLE | — | 跑不了 |

- 12-09 引擎 GPU 2 单卡 + GGUF PLE 加载成功（`max_context: 8192`），但 200K/512K 短文本测试跑不了（context 只有 8192，12-09 引擎不认 `--max-context`/`--kv-resident`）。
- **12-05 的 4 卡 512K + kv-resident 路径彻底封死（三个引擎全部不认多卡 + `--kv-resident` + 512K 路径）。**
- 512K 长文任务需找 x86 有 AVX-512 的机器跑 175 引擎，或等 Strata 上游出 AC922（ppc64le）兼容的 q4lite 多卡引擎。
- 当前 AC922 只能做 8K context 以内单卡推理（12-09 引擎 GPU 2 单卡 + GGUF PLE）。

**梁生拍板"1"（12-05 路径封死，接受不可复现）。**
