# Alloy

Run local MLX coding models on Apple Silicon and connect them to **T3 Code**, **Pi**, **Codex CLI**, **OpenCode**, and **Claude Code** without breaking your cloud configs.

Alloy ships three pieces that share one local model library at `~/.omlx/models`:

- **Alloy.app:** A native macOS app for starting `oMLX`, downloading hardware-fitting MLX models from Hugging Face, inspecting RAM vs. SSD offload, testing prompts, and syncing connected coding harnesses.
- **The `alloy` CLI:** Starts `omlx serve` directly with a RAM-scaled memory limit, tunes per-model settings, runs deterministic speed checks, and syncs connected harnesses.
- **A 13-tool stdio MCP server (`alloy mcp`):** Lets any MCP-capable coding agent inspect, load, tune, benchmark, and sync local models on its own.

![Alloy + T3 Code with Pi Demo](assets/alloy-t3-demo.gif)

*[Watch the full 60fps 1080p demo video (`assets/alloy-t3-demo.mp4`)](assets/alloy-t3-demo.mp4)*

---

## Install (Apple Silicon macOS)

You need an Apple Silicon Mac (macOS 15+) and Xcode Command Line Tools (`xcode-select --install`).

Install `/Applications/Alloy.app`, the Python bridge via `uv`, and the global `alloy` CLI (plus the `codex-mlx` alias) in one command:

```bash
curl -fsSL https://raw.githubusercontent.com/xdanny/alloy/main/scripts/install-alloy.sh | bash
```

Or install from a local clone:

```bash
git clone https://github.com/xdanny/alloy.git
cd alloy
./scripts/install-alloy.sh --open
```

To build a drag-to-Applications `.dmg` for sharing:

```bash
uv run alloy gui --rebuild --install --dmg --build-only
# Output: apps/CodexMLXStudio/.build/Alloy.dmg
```

---

## Start Serving & Use in T3 Code with Pi

You can do the whole flow from the GUI or from the terminal.

### In Alloy.app

1. Open **Alloy** from `/Applications` or Spotlight and click **Start Server**. Alloy launches `omlx serve` directly with an automatic memory limit (`floor(RAM * 0.75)`: `48 GB` on a 64 GB Mac, `27 GB` on a 36 GB Mac) and preserves your `~/.omlx/model_settings.json`.
2. Download a model with **Add Model (`⌘⇧A`)** or click **Load Model** on an existing model in your library. Loading never overwrites custom model settings; hardware-aware recommendations live explicitly in **Settings → Stage Recommended**.
3. Open **Connect (`⌘3`) → T3 Code**. Because T3 Code is a metaharness that orchestrates multiple drivers (Pi, Codex, Claude Code, Antigravity), Alloy exposes your local models through T3 Code's **Pi** bridge and leaves your cloud Codex and Claude accounts untouched.
4. Click **Enable Pi Bridge & Sync…** (or **Review & Sync All…** whenever models change on disk) to inspect the exact diff before writing `~/.pi/agent/models.json` and enabling `providerInstances.pi` in `~/.t3/userdata/settings.json`.
5. Reload T3 Code and pick **`Pi → omlx/qwen4-35b-oq6e-mtp`** (`1M` context, `high` thinking).

### From the CLI

```bash
# 1. Install pinned oMLX + Metal kernels and download a starter model + DFlash2 draft
alloy setup --models qwen4-6bit          # or qwen4-5bit / qwen4 on a 36 GB Mac

# 2. Start oMLX directly (auto RAM guard, preserves ~/.omlx/model_settings.json)
alloy serve

# 3. Install Pi, sync local models to Pi, and enable T3 Code's Pi provider
npm install -g @earendil-works/pi-coding-agent
alloy pi --model qwen4-6bit --thinking high --configure-t3
```

---

## How Harness Sync Works

Alloy discovers what is actually installed from live `/admin/api/models` (or `~/.omlx/models/*/config.json` when oMLX is stopped) instead of hardcoding a static list:

- **Adds new models with real capabilities:** reads each checkpoint's real `context_window`, `max_tokens`, vision support, and reasoning support so non-reasoning Hugging Face models do not inherit Qwen4 thinking flags.
- **Prunes deleted models safely:** tracks Alloy-managed IDs in `~/.omlx/alloy-sync-state.json`. When you move a model to Trash, Alloy removes that entry from connected `omlx` catalogs while keeping your hand-authored custom entries and cloud providers intact.
- **Bounded backups:** saves one `.pre-alloy.bak` on first edit plus one rolling `.alloy.bak` instead of creating timestamped backup clutter.
- **Never hijacks defaults:** syncing updates model lists only; your default provider and default model stay untouched unless you opt in.

---

## Control Alloy from the CLI or MCP

Any MCP-compatible agent (T3 Code, Claude Code, Codex CLI, OpenCode, Cursor) can inspect, tune, benchmark, and sync local models directly over stdio:

```bash
# Run the stdio MCP server
alloy mcp

# Verify initialize + tools/list + live alloy_status handshake
alloy studio verify-mcp

# Register Alloy MCP in a harness (preview diff first with --dry-run)
alloy studio configure-mcp opencode --dry-run
alloy studio configure-mcp claude --dry-run
alloy studio configure-mcp codex --dry-run
```

Matching CLI commands for scripts or terminal workflows:

```bash
alloy model settings qwen4-6bit
alloy model tune qwen4-6bit --set temperature=1.0 --set dflash_block_size=6 --reload
alloy speed-check qwen4-6bit --prompt-tokens 1024 --max-tokens 128
alloy sync --dry-run
```

### Exposed MCP Tools (`13`)

| Tool | What it does |
| --- | --- |
| `alloy_status` | Returns oMLX health, memory usage vs. guard, loaded models, and throughput stats. |
| `alloy_list_models` | Lists local models with load state, size, context window, and speculative settings. |
| `alloy_load_model` | Loads a local model into unified memory. |
| `alloy_unload_model` | Unloads a model from unified memory. |
| `alloy_set_default_model` | Updates the server default model. |
| `alloy_apply_suggested_specs` | Applies hardware-aware DFlash2, PLE residency, context, and sampling specs. |
| `alloy_get_model_settings` | Returns full per-model oMLX settings, hardware capabilities, and suggested specs. |
| `alloy_update_model_settings` | Patches any per-model oMLX setting, with optional unload/reload. |
| `alloy_speed_check` | Runs a streaming prefill + decode throughput check and returns TTFT and tok/s. |
| `alloy_sync_clients` | Syncs live local models across connected harnesses without changing defaults. |
| `alloy_search_hf_models` | Searches Hugging Face for MLX checkpoints filtered by your Mac's memory limit. |
| `alloy_download_hf_model` | Downloads and mounts a Hugging Face MLX repo into `~/.omlx/models`. |
| `alloy_quick_test` | Sends a quick chat prompt and returns content, reasoning, elapsed time, and usage. |

### Launch Codex CLI or Claude Code Against Local Models

Both launch scoped to a single session so your `~/.codex/config.toml` and Claude Code defaults stay untouched:

```bash
# Codex CLI (uses /v1/responses)
alloy codex qwen4-6bit -- exec --sandbox workspace-write \
  -C bench/codex/fixtures/py-pagination \
  'Fix catalog pagination so it yields items on the final page, then run python3 -m unittest discover -s tests.'

# Or generate launch commands for any harness
alloy studio command claude --model qwen4-6bit
```

---

## M5 Pro (64 GiB) Benchmark Results

Tested on an **Apple M5 Pro (64 GiB unified memory, macOS 27.2.1)** running pinned `oMLX` (`9d090f1`, MLX `0.32.5`, all five native Metal custom kernels verified).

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

RAM is the measured or estimated model load delta with zero swap across all runs. Decode is the median of three solo 128-token runs. LCB is LiveCodeBench Lite (`test6.jsonl`, 12 stratified problems) with thinking enabled and a 16,384-token cap. Codex counts multi-file Python, TypeScript, and Rust worktrees passing external graders. [Full report](results/m5pro-64gb/SUMMARY.md) · [Raw data](results/m5pro-64gb/summary.json)

### 2. Wave 2 Speed + Quality Tuning (`temperature=1.0` + DFlash2 Q4)

Sweeping 19 DFlash2 configurations and testing Qwen4's official Thinking sampling (`temperature=1.0, top_p=0.95, top_k=20, min_p=0.0, presence_penalty=0.0, repetition_penalty=1.0, preserve_thinking=true`):

- **`oQ6e` reached 9/12 on LiveCodeBench (0 wrong answers):** on the 4 problems that previously truncated at greedy 16K, `oQ6e` showed `0.0%–0.8%` repetition at `80.5–88.1 tok/s`, and raising the cap to 32K (`xhigh`) solved problem `3794` (`18,099` tokens at `89.4 tok/s`).
- **DFlash2 Q4 beats MTP and Q8 draft across every Qwen4 and Inkling model** (`+18%` to `+92%` vs. baseline, `+18%` over Q8 draft) for `~0.7–0.9 GiB` draft overhead. Using `adaptive` verification with block size `4–6` beat block size `8` on every Qwen4 model (`block 8` regressed Qwen4 by `10%–20%`).

| Checkpoint | Target Mac | PLE Mode | Optimal DFlash2 Q4 Knob | RAM (GiB) | Sampled (`temp=1.0`) | Peak Greedy Burst |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `qwen4-35b-oq6e-mtp` | **64 GB** | SSD `mmap` | `adaptive` · block 6 | 29.93 | **106.5 tok/s** | 112.1 tok/s |
| `qwen4-35b-oq5e-mtp` | **36 GB** | SSD `mmap` | `full` / `adaptive` · block 6 | 25.99 | **101.7 tok/s** | 118.3 tok/s |
| `qwen4-35b-oq4e-mtp` | **36 GB** | SSD `mmap` | `adaptive` · block 4 | 22.22 | **117.9 tok/s** | 119.3 tok/s |
| `qwen4-35b-unsloth-4bit` | **64 GB** | Resident | `full` (`dflash`) · block 4 | 34.66 | **124.6 tok/s** | 135.6 tok/s |
| `inkling-2-mini-oq4e-mtp` | **24–32 GB** | n/a | `adaptive` · block 8 | 17.73 | **50.2 tok/s** | 60.8 tok/s |

Qwen4 models use 30 recurrent + 10 QSA cache layers where oMLX disables KV quantization, so Qwen4 recipes keep `turboquant_kv_enabled=false`.

### Which Model to Pick

- **Best overall on 64 GB (`qwen4-6bit`):** `qwen4-35b-oq6e-mtp` with SSD PLE, DFlash2 Q4 `adaptive` b6, `temperature=1.0`, `preserve_thinking=true`, and `1M` context (`9/12` LCB 32K, `3/3` Codex, `106.5–112.1 tok/s` in `~29–30 GiB` RAM).
- **Best on 36 GB (`qwen4-5bit` or `qwen4`):** `qwen4-35b-oq5e-mtp` (`25–26 GiB` RAM, `101.7–118.3 tok/s`) for quality, or `qwen4-35b-oq4e-mtp` with SSD PLE (`21–22 GiB` RAM, `117.9–119.3 tok/s`) for more headroom alongside an IDE and browser.
- **Fastest 4-bit resident on 64 GB (`qwen4-unsloth`):** `unsloth/Qwen4-35B-A3B-MLX-4bit` paired with `RadixArk/Qwen4-35B-A3B-Dflash2` (`3/3` Codex, `124.6–135.6 tok/s` in `34.7 GiB` RAM).
- **Compact reasoning on 24–32 GB (`inkling`):** `inkling-2-mini-oq4e-mtp` (`8/12` LCB-16K, `0` wrong answers, `50.2–60.8 tok/s` in `16–18 GiB` RAM with DFlash2 Q4 `adaptive` b8).

---

## Why oMLX

We chose `oMLX` (`9d090f1`) because it ran all six pinned checkpoints end to end with Qwen4 SSD PLE offload, native Metal custom kernels, Lightning MTP, DFlash2 drafting, tiered RAM+SSD KV caching (`11–16x` warm 8K TTFT speedup), `/v1/responses` Codex launching, and Pi support. Only `oMLX` was benchmarked here.

- `vllm-metal` documents Apple Silicon MTP and experimental hybrid GDN prefix caching, but its supported-model matrix did not list these Qwen4 or Inkling checkpoints.
- `basalt` refers to two separate projects: `jesdga95/basalt` targets NVIDIA Blackwell CUDA (not Apple Silicon), and `goodmai/basalt` is a Swift MLX server without the tested Qwen4 SSD PLE and Codex catalog workflow.

---

## Run Benchmarks and Tests

```bash
# Reproducible benchmark server profiles (scripts/serve.sh)
alloy serve --profile codex-64gb     # or --profile codex-36gb

# Download all pinned checkpoints and run benchmarks
alloy download --all
alloy configure --model-profile 64gb
alloy bench --full
alloy bench --full --track coding --thinking on --max-tokens 16384

# Run all automated test suites
uv run python -m unittest discover -s tests -v
(cd apps/CodexMLXStudio && swift test)
uv run python scripts/export_results.py --check
swift scripts/ui_e2e_test.swift
```

---

## Limits of the Measurements

- **Small coding sample:** each of the 12 LiveCodeBench problems is `8.3` percentage points; paired outcomes are in [SUMMARY.md](results/m5pro-64gb/SUMMARY.md). Unsloth and oQ ship different tokenizers and templates, so the table compares shipped checkpoints rather than isolated quantizers.
- **Cold prefill & concurrency:** cold means zero prompt-cache hit; macOS OS file cache state was not flushed between runs. Concurrency uses wall time across models.
- **Runtime quirks observed during benchmarks:** Inkling ignored `enable_thinking: false` and required `reasoning_effort: "none"`. Both `3/3` Codex Rust passes hit the 12-request turn cap (`codex_exit_code=1`) while leaving worktrees that passed external grading. Zero malformed tool calls or markup leaks occurred in 15 `/v1/responses` trials.
- **A8 prefill threshold:** A8 prefill slowed short 2K prompts (`-25%` on `oQ4e`, `-13%` on `oQ6e`) and sped up 8K prompts (`+17%` / `+15%`), so Alloy's recipes set `a8_prefill_min_tokens=4096`.

---

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| HTTP 409 mentioning `xgrammar` | Run `alloy setup --no-download` to install `xgrammar` and `tiktoken` in the oMLX venv, then restart. |
| HTTP 507 at the memory limit | Enable **PLE SSD Offload** in Model Settings (or apply Recommended Settings), or raise the **Memory Limit** in Alloy Settings (`⌘,`). |
| Inkling times out in Codex | Enable `thinking_budget_enabled=true` and `thinking_budget_tokens=2048` in Model Settings (or via `alloy model tune`). |
| Qwen3.5 has no MTP head | Run `alloy configure --model qwen3.5` on an idle server to trigger `import-mtplx`. |
| Unknown model serves a fallback | Restart through `Alloy.app` (which enforces `model_fallback=false`) or run `alloy configure`. |

---

## License

[MIT](LICENSE)
