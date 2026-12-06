# Alloy — Local Coding Models on Apple Silicon (`oMLX` + `Alloy.app` + MCP)

Run **Qwen 4 35B**, **Qwen 3.5 35B**, and **Inkling 2 Mini** locally on Apple Silicon with **1M native context**, **DFlash2 block-diffusion speculative decoding (up to 135.6 tok/s)**, a native **macOS 26/27 Liquid Glass app (`Alloy.app`)**, a **9-tool stdio MCP server (`uv run alloy mcp`)**, and safe one-command **`uv`** setup for **T3 Code + Pi**, **Codex CLI**, **OpenCode**, and **Claude Code**.

Tested on an **Apple M5 Pro (64 GiB unified memory, macOS 27.2.1)** with pinned `oMLX` (`9d090f1`, MLX `0.32.5`, all five native Metal custom kernels verified) and includes a dedicated **36 GB MacBook Pro** profile (`oQ5e-mtp` at `25.1 GiB` RAM and `oQ4e-mtp` at `21.4 GiB` RAM via SSD PLE offload).

## Quickstart (macOS Apple Silicon)

Requires Apple Silicon macOS and Xcode Command Line Tools (`xcode-select --install`). Both `alloy` and the backwards-compatible `codex-mlx` CLI alias are installed, and all local checkpoints share one library folder at **`~/.omlx/models`**.

### 1. Clean One-Command Install (`/Applications/Alloy.app`)

On any Apple Silicon Mac, install **Alloy.app** into `/Applications`, sync the Python bridge with `uv`, and register the global `alloy` CLI in one command:

```bash
curl -fsSL https://raw.githubusercontent.com/xdanny/codex-mlx-bench/main/scripts/install-alloy.sh | bash
```

Or from an existing git clone:

```bash
git clone https://github.com/xdanny/codex-mlx-bench.git
cd codex-mlx-bench
./scripts/install-alloy.sh --open
```

To package a drag-to-Applications `.dmg` for sharing or GitHub Releases:

```bash
uv run alloy gui --rebuild --install --dmg --build-only
# Produces apps/CodexMLXStudio/.build/Alloy.dmg
```

Then download a model and start serving (or do everything directly inside `/Applications/Alloy.app`):

```bash
alloy setup --models qwen4-6bit
alloy serve --profile codex-64gb   # or --profile codex-36gb on 36 GB Macs
open -a Alloy                      # or Spotlight -> Alloy
```

`Alloy.app` follows the [Machined Copper & Silicon Design Doc](docs/DESIGN.md) across three focused destinations (**Models**, **Chat**, **Connect**):
- **Models:** Hardware-aware one-click optimal specs (`Load model` / `Load with Suggested Settings`), honest PLE RAM vs. SSD telemetry, non-destructive Speed Check, easy reversible deletion to macOS Trash, and an LM Studio-style **Hardware-Fit Hugging Face Discover (`⌘⇧A`)** that accounts for Qwen4 PLE SSD offload.
- **Chat:** Streaming code scratchpad with rendered Markdown, syntax-highlighted fenced code blocks with per-block Copy, KV prefix cache hit badges, `⌘↩` cold-load-and-send, and prompt template parity inspection.
- **Connect:** Safe, diff-previewed setup (with `.bak` backups and zero clobbering of unrelated defaults) for **T3 Code (via Pi)**, **Pi** (including `xhigh` thinking + `preserve_thinking: true`), **Codex CLI**, **OpenCode**, and **Claude Code**, plus an interactive **9-tool Alloy MCP explorer** and live stdio verifier.

### 2. Connect T3 Code + Pi (Step-by-Step)

1. Install **T3 Code** for macOS (desktop app or `t3` CLI).
2. Install the **Pi** coding agent harness:
   ```bash
   npm install -g @earendil-works/pi-coding-agent
   ```
3. Register local oMLX models in `~/.pi/agent/models.json` and enable T3 Code's Pi provider in `~/.t3/userdata/settings.json` (preserving existing T3 fields like `usageAccess`):
   ```bash
   uv run alloy pi --model qwen4-6bit --thinking high --configure-t3
   ```
   *(Or open **Connect → T3 Code** inside `Alloy.app` to preview the exact diff before writing.)*
4. Reload or restart **T3 Code** and select **`Pi → omlx/qwen4-35b-oq6e-mtp`** (`1M` context, `high` thinking).

### 3. Connect Codex CLI, OpenCode, Claude Code & Alloy MCP

```bash
# Codex CLI (launch-scoped; leaves ~/.codex/config.toml default untouched)
uv run alloy codex qwen4-6bit -- exec --sandbox workspace-write \
  -C bench/codex/fixtures/py-pagination \
  'Fix catalog pagination so it yields items on the final page, then run python3 -m unittest discover -s tests.'

# Expose Alloy as a 9-tool stdio MCP server for any AI agent
uv run alloy mcp
uv run alloy studio verify-mcp            # verifies initialize + tools/list + live alloy_status

# Register Alloy MCP safely (preview with --dry-run first)
uv run alloy studio configure-mcp opencode --dry-run
uv run alloy studio configure-mcp claude --dry-run
uv run alloy studio configure-mcp codex --dry-run
```

### 36 GB MacBook Pro (`qwen4-5bit` · 102–118 tok/s · 25.1 GiB RAM, or `qwen4` · 118–119 tok/s · 21.4 GiB RAM)

```bash
uv run alloy setup --models qwen4-5bit
uv run alloy serve --profile codex-36gb
uv run alloy pi --model qwen4-5bit --thinking high --configure-t3
```

Both `qwen4-5bit` (`mlx-community/Qwen4-35B-A3B-oQ5e-mtp`, 5.71 bpw) and `qwen4` (`oQ4e-mtp`, 4.80 bpw) enable **SSD PLE N-gram offload**, **A8 prefill at >=4K**, **DFlash2 4-bit drafting**, **official Qwen4 Thinking sampling (`temperature=1.0, top_p=0.95, top_k=20, min_p=0.0, preserve_thinking=true`)**, and **1,048,576-token native context** under a `27 GB` memory guard.

## M5 Pro · 64 GiB Results

### 1. Core 3-Track Comparison (MTP Baseline Profile)

<!-- benchmark table start -->
| Checkpoint | Disk / RAM (GiB) | Decode (tok/s) | 32K prefill (tok/s) | Warm 8K TTFT (s) | LCB 16K | Codex | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `qwen3.5-35b-optiq-4bit` | 21.95 / 22.29 | 117.84 | 2,470 | 0.18 | 6/12 | 0/3 | Fastest solo decode |
| `qwen4-35b-unsloth-4bit` | 32.52 / 32.72 | 70.55 | 2,532 | 0.20 | 7/12 | 3/3 | 3/3 with no MTP head |
| `qwen4-35b-oq4e-mtp` | 32.80 / 32.85 | 97.33 | 2,820 | 0.25 | 7/12 | 2/3 | Fastest everyday edits |
| `qwen4-35b-oq6e-mtp` | 45.38 / 28.66 | 76.26 | 2,710 | 0.29 | 8/12 | 3/3 | Best overall on 64 GiB |
| `inkling-2-mini-oq4e-mtp` | 15.71 / 16.75 | 48.68 | 1,411 | 0.43 | 8/12 | 1/3 | Compact reasoning pick |
<!-- benchmark table end -->

RAM is the measured or estimated model load delta (zero swap across all runs). Decode is the median of three solo 128-token runs. LCB is LiveCodeBench Lite (`test6.jsonl`, 12 stratified problems) with thinking enabled and a 16,384-token cap. Codex counts multi-file Python, TypeScript, and Rust worktrees passing external graders. [Full report](results/m5pro-64gb/SUMMARY.md) · [Data](results/m5pro-64gb/summary.json)

### 2. Wave 2 Quality + Speed Tuning (`temperature=1.0` + DFlash2 Q4 Adaptive Verification)

Sweeping 19 DFlash2 knob points (`results/wave2_dflash_sweep.json`) and verifying **Qwen4's official Thinking sampling (`temperature=1.0, top_p=0.95, top_k=20, min_p=0.0, presence_penalty=0.0, repetition_penalty=1.0, preserve_thinking=true`)** (`results/wave2_quality_sweep.json`):

- **Quality at `temperature=1.0` + `preserve_thinking=true`:** DFlash2's fast sparse verifier supports sampled decoding when `min_p=0.0` and penalties are neutral. On the 4 LiveCodeBench problems that previously truncated at greedy 16K, `oQ6e` showed **0.0%–0.8% repetition** at **80.5–88.1 tok/s**, and raising the thinking cap to 32K (`xhigh`) solved `3794` (`18,099` tokens @ `89.4 tok/s`), lifting **`qwen4-35b-oq6e-mtp` to 9/12** with **0 wrong answers**.
- **`adaptive` verification wins across SSD PLE and Inkling** (and block size 8 regresses every Qwen4 checkpoint by 10%–20%; Q4 draft beats Q8 draft by +18%):

| Checkpoint | Target Mac | PLE Mode | Optimal DFlash2 Q4 Knob | RAM (GiB) | Wave 2 Sampled (`temp=1.0`) | Peak Greedy Burst |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `qwen4-35b-oq6e-mtp` | **64 GB** | SSD `mmap` | `adaptive` · block 6 | 29.93 | **106.5 tok/s** | 112.1 tok/s |
| `qwen4-35b-oq5e-mtp` | **36 GB** | SSD `mmap` | `full` / `adaptive` · block 6 | 25.99 | **101.7 tok/s** | 118.3 tok/s |
| `qwen4-35b-oq4e-mtp` | **36 GB** | SSD `mmap` | `adaptive` · block 4 | 22.22 | **117.9 tok/s** | 119.3 tok/s |
| `qwen4-35b-unsloth-4bit` | **64 GB** | Resident | `full` (`dflash`) · block 4 | 34.66 | **124.6 tok/s** | 135.6 tok/s |
| `inkling-2-mini-oq4e-mtp` | **24–32 GB** | n/a | `adaptive` · block 8 | 17.73 | **50.2 tok/s** | 60.8 tok/s |

*(Note: Qwen4 checkpoints use 30 recurrent + 10 QSA cache layers, where oMLX's scheduler disables KV quantization — `turboquant_kv_enabled` is therefore set to `false` in Qwen4 profiles to match runtime truth.)*

## Which model to use

- **Best overall on 64 GB (`qwen4-6bit`):** `qwen4-35b-oq6e-mtp` with SSD PLE + DFlash2 Q4 `adaptive` b6 + `temperature=1.0` + `preserve_thinking=true` + 1M context. Scored **9/12** on LiveCodeBench (32K `xhigh`, 0 wrong answers) and **3/3** on Codex CLI, running at **106.5–112.1 tok/s** in **~29–30 GiB RAM**.
- **Best on 36 GB MacBook Pro (`qwen4-5bit` or `qwen4`):** `qwen4-35b-oq5e-mtp` (`25–26 GiB` RAM, **101.7–118.3 tok/s**, 5.71 bpw) for max quality, or `qwen4-35b-oq4e-mtp` with SSD PLE (`21–22 GiB` RAM, **117.9–119.3 tok/s**) for extra IDE/browser headroom.
- **Fastest 4-bit resident on 64 GB (`qwen4-unsloth`):** `unsloth/Qwen4-35B-A3B-MLX-4bit` matched `oQ6e` at **3/3** on Codex CLI and paired with `RadixArk/Qwen4-35B-A3B-Dflash2` reaches **124.6–135.6 tok/s** in **34.7 GiB RAM**.
- **Compact reasoning (`inkling`):** `inkling-2-mini-oq4e-mtp` tied #1 on LCB-16K at **8/12** (0 wrong answers) in **16–18 GiB RAM** with DFlash2 Q4 `adaptive` b8 (**50.2–60.8 tok/s**).

## Why oMLX (`oMLX` vs `vllm-metal` vs `basalt`)

- **`oMLX` (`9d090f1`)** was chosen on demonstrated end-to-end compatibility: it ran all six pinned checkpoints, Qwen4 SSD PLE offload, native Metal custom kernels, Lightning MTP, DFlash2 block-diffusion drafting, tiered RAM+SSD KV caching (11–16x warm 8K TTFT speedup), `/v1/responses` Codex catalog launching, and Pi integration. Only `oMLX` was benchmarked here.
- **`vLLM Metal`** documents Apple Silicon MTP and experimental hybrid GDN prefix caching, but its supported-model matrix does not list these Qwen4 or Inkling checkpoints.
- **`Basalt`** refers to two distinct projects: `jesdga95/basalt` targets **NVIDIA Blackwell CUDA** (not Apple Silicon); `goodmai/basalt` is a Swift MLX server documenting Inkling MTP and `/v1/responses`, without the tested Qwen4 SSD PLE and Codex catalog workflow.

## Optimization Sweep Takeaways

- **DFlash2 Q4 beats MTP and Q8 draft on every Qwen4 and Inkling model** (`+18%` to `+92%` vs baseline, +18% over Q8 draft) with ~0.7–0.9 GiB draft overhead. Without drafts downloaded, `scripts/configure-models.py` automatically falls back to `mtp_fixed_depth=2`.
- **`adaptive` verification + block 4–6 beats block 8** across SSD PLE Qwen4 checkpoints (`block 8` regressed every Qwen4 model by 10%–20%).
- **A8 prefill flips with prompt length:** `-25%` (oQ4e) / `-13%` (oQ6e) at 2K, switching to **`+17%` / `+15%` at 8K** — so our profiles set `a8_prefill_min_tokens=4096` to get the long-prompt win without hurting short turns.
- **Use SSD PLE on `oQ6e` (64 GB) and `oQ5e`/`oQ4e` (36 GB):** resident `oQ6e` was refused with HTTP 507 (`49.45 GB > 48.00 GB` guard); Alloy automatically chooses PLE RAM on 128 GB+ Macs and PLE SSD on 36–64 GB Macs.

## Reproduce Benchmarks & Checks

```bash
uv run alloy download --all
uv run alloy configure --model-profile 64gb
uv run alloy bench --full
uv run alloy bench --full --track coding --thinking on --max-tokens 16384
uv run python -m unittest discover -s tests -v
(cd apps/CodexMLXStudio && swift test)
uv run python scripts/export_results.py --check
```

## Methodological Limits

- **Small paired coding sample:** One of 12 LiveCodeBench problems is `8.3` percentage points; paired wins/losses/ties are in [SUMMARY.md](results/m5pro-64gb/SUMMARY.md). Unsloth and oQ ship different tokenizers/templates, so results compare shipped checkpoints.
- **Cold prefill & concurrency:** Cold means zero prompt-cache hit; macOS OS file cache state was uncontrolled. Concurrency uses wall time across all models.
- **Thinking settings:** Inkling ignored `enable_thinking: false` (requires `reasoning_effort: "none"`). Both `3/3` Codex Rust passes hit the 12-request cap (`codex_exit_code=1`) while leaving worktrees that passed external grading. Zero malformed tool calls or markup leaks occurred in 15 `/v1/responses` trials (upstream `jundot/omlx#5972`/`#5927` target other endpoints).

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| HTTP 409 mentioning `xgrammar` | Run `uv run codex-mlx setup --no-download` to install `xgrammar` + `tiktoken` in the oMLX venv, then restart. |
| HTTP 507 at the memory guard | Use `codex-64gb` (SSD PLE for `oQ6e`) or `codex-36gb` (`oQ5e`/`oQ4e` with SSD PLE, `27 GB` guard). |
| Inkling times out in Codex | Enable `thinking_budget_enabled=true` and `thinking_budget_tokens=2048` in oMLX Inkling settings. |
| Qwen3.5 has no MTP head | Run `uv run codex-mlx configure --model qwen3.5` on an idle server to trigger `import-mtplx`. |
| Unknown model serves a fallback | Run `uv run codex-mlx configure` to enforce `model_fallback=false`. |
