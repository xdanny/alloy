# Local Coding Models on Apple Silicon (`oMLX` + `uv` + Codex + Pi/T3)

Run **Qwen 4 35B**, **Qwen 3.5 35B**, and **Inkling 2 Mini** locally on Apple Silicon with **1M native context**, **DFlash2 block-diffusion speculative decoding (up to 135.6 tok/s)**, and one-command **`uv`** setup for **Codex CLI** and **Pi / T3 Code**.

Tested on an **Apple M5 Pro (64 GiB unified memory, macOS 27.2.1)** with pinned `oMLX` (`9d090f1`, MLX `0.32.5`, all five native Metal custom kernels verified) and includes a dedicated **36 GB MacBook Pro** profile (`oQ5e-mtp` at `25.1 GiB` RAM and `oQ4e-mtp` at `21.4 GiB` RAM via SSD PLE offload).

## Quickstart (`uv`)

Requires Apple Silicon macOS, [uv](https://docs.astral.sh/uv/getting-started/installation/), Xcode with `xcrun metal --version`, and [Codex CLI](https://developers.openai.com/codex/cli/) (`>=0.148`) or [Pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent) (`npm i -g @earendil-works/pi-coding-agent`).

### 64 GB Mac (recommended flagship: `qwen4-6bit` · 112 tok/s · 1M context · 29 GiB RAM)

```bash
uv run codex-mlx setup --models qwen4-6bit
uv run codex-mlx serve --profile codex-64gb
```

In a second terminal, launch **Codex CLI** or wire up **Pi + T3 Code**:

```bash
# Codex CLI (real edit + verification on the bundled Python fixture)
uv run codex-mlx codex qwen4-6bit -- exec --sandbox workspace-write \
  -C bench/codex/fixtures/py-pagination \
  'Fix catalog pagination so it yields items on the final page, then run python3 -m unittest discover -s tests.'

# Local Pi + T3 Code provider (1M context, high thinking)
uv run codex-mlx pi --model qwen4-6bit --thinking high --configure-t3
```

### 36 GB MacBook Pro (`qwen4-5bit` · 118 tok/s · 25.1 GiB RAM, or `qwen4` · 119 tok/s · 21.4 GiB RAM)

```bash
uv run codex-mlx setup --models qwen4-5bit
uv run codex-mlx serve --profile codex-36gb
uv run codex-mlx pi --model qwen4-5bit --thinking high --configure-t3
```

Both `qwen4-5bit` (`mlx-community/Qwen4-35B-A3B-oQ5e-mtp`, 5.71 bpw) and `qwen4` (`oQ4e-mtp`, 4.80 bpw) enable **SSD PLE N-gram offload**, **`affine8` KV compression**, **A8 prefill at >=4K**, **DFlash2 4-bit drafting**, and **1,048,576-token native context** under a `27 GB` memory guard.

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

### 2. DFlash2 + Burst Decode + 1M Context Speedup Lab (+70% to +92% faster)

Adding **`RadixArk/Qwen4-35B-A3B-Dflash2`** (`0.74 GiB`) or **`incoai/Inkling-2-Mini-DFlash2`** (`0.92 GiB`) quantized to 4-bit with aggressive burst decode (`OMLX_DECODE_BURST_MAX_STEPS=64`, `budget=0.2s`), `affine8` KV cache, and full **1M context** (512-token Python code generation, greedy):

| Checkpoint | Target Mac | PLE Mode | RAM (GiB) | Baseline (MTP off) | MTP depth 2 | **DFlash2 Q4** | Gain vs Baseline |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| `qwen4-35b-oq6e-mtp` | **64 GB** | SSD `mmap` | 29.00 | 64.6 tok/s | 89.3 tok/s | **112.1 tok/s** | **+73.5%** |
| `qwen4-35b-oq5e-mtp` | **36 GB** | SSD `mmap` | 25.06 | — | 96.2 tok/s | **118.3 tok/s** | — |
| `qwen4-35b-oq4e-mtp` | **36 GB** | SSD `mmap` | 21.37 | 70.6 tok/s | — | **119.3 tok/s** | **+69.0%** |
| `qwen4-35b-oq4e-mtp` | **64 GB** | Resident | 33.22 | 75.9 tok/s | 109.4 tok/s | **130.4 tok/s** | **+71.8%** |
| `qwen4-35b-unsloth-4bit` | **64 GB** | Resident | 33.72 | 70.5 tok/s | *n/a* | **135.6 tok/s** | **+92.3%** |
| `inkling-2-mini-oq4e-mtp` | **24–32 GB** | n/a | 16.40 | 51.5 tok/s | 56.1 tok/s | **60.8 tok/s** | **+18.1%** |

Full speedup data: [dflash2_speedup.json](results/m5pro-64gb/dflash2_speedup.json). Both `qwen4-35b-oq6e-mtp` and `qwen4-35b-oq5e-mtp` were verified end-to-end with `pi` v1.8.0 (`--thinking high`, 1M context) and T3 Code's local `pi` provider.

## Which model to use

- **Best overall on 64 GB (`qwen4-6bit`):** `qwen4-35b-oq6e-mtp` with SSD PLE + DFlash2 + `affine8` KV + 1M context. Scored **8/12** on LCB-16K (0 wrong answers) and **3/3** on Codex CLI, running at **112.1 tok/s** in **29.0 GiB RAM**.
- **Best on 36 GB MacBook Pro (`qwen4-5bit` or `qwen4`):** `qwen4-35b-oq5e-mtp` (`25.1 GiB` RAM, **118.3 tok/s**, 5.71 bpw) for max quality, or `qwen4-35b-oq4e-mtp` with SSD PLE (`21.4 GiB` RAM, **119.3 tok/s**) for extra IDE/browser headroom.
- **Verdict on Unsloth (`qwen4-unsloth`):** `unsloth/Qwen4-35B-A3B-MLX-4bit` matched `oQ6e` at **3/3** on Codex CLI (fewest median turns: `8`) and tied `oQ4e` at **7/12** on LCB-16K. It omits embedded MTP weights (`70.5 tok/s` standalone), **but pairing it with `RadixArk/Qwen4-35B-A3B-Dflash2` jumps it to 135.6 tok/s (+92.3%)** — making Unsloth + DFlash2 the fastest 4-bit Qwen4 setup on a 64 GB Mac!
- **Compact reasoning (`inkling`):** `inkling-2-mini-oq4e-mtp` tied #1 on LCB-16K at **8/12** (exact same 8 problems as `oQ6e`, 0 wrong answers) in just **16.4 GiB RAM**. For tight interactive Codex timeouts, setting `thinking_budget_tokens=2048` per turn lifted Codex CLI from `1/3` to `2/3` (Python `71.4s`, TypeScript `94.7s`).

## Why oMLX (`oMLX` vs `vllm-metal` vs `basalt`)

- **`oMLX` (`9d090f1`)** was chosen on demonstrated end-to-end compatibility: it ran all six pinned checkpoints, Qwen4 SSD PLE offload, native Metal custom kernels, Lightning MTP, DFlash2 block-diffusion drafting, tiered RAM+SSD KV caching (11–16x warm 8K TTFT speedup), `/v1/responses` Codex catalog launching, and Pi integration. Only `oMLX` was benchmarked here.
- **`vLLM Metal`** documents Apple Silicon MTP and experimental hybrid GDN prefix caching, but its supported-model matrix does not list these Qwen4 or Inkling checkpoints.
- **`Basalt`** refers to two distinct projects: `jesdga95/basalt` targets **NVIDIA Blackwell CUDA** (not Apple Silicon); `goodmai/basalt` is a Swift MLX server documenting Inkling MTP and `/v1/responses`, without the tested Qwen4 SSD PLE and Codex catalog workflow.

## Optimization Sweep Takeaways

- **DFlash2 Q4 beats MTP on every Qwen4 and Inkling model** (`+18%` to `+92%` vs baseline) with ~0.7–0.9 GiB draft overhead. Without drafts downloaded, `scripts/configure-models.py` automatically falls back to `mtp_fixed_depth=2`.
- **A8 prefill flips with prompt length:** `-25%` (oQ4e) / `-13%` (oQ6e) at 2K, switching to **`+17%` / `+15%` at 8K** — so our profiles set `a8_prefill_min_tokens=4096` to get the long-prompt win without hurting short turns.
- **`affine8` KV compression** is essentially free on Qwen4 (halving 1M KV memory), while regressing prefill on Qwen3.5 (`3,301 -> 1,370 tok/s` at 2K) and Inkling — so it stays enabled only on Qwen4.
- **Use SSD PLE on `oQ6e` (64 GB) and `oQ5e`/`oQ4e` (36 GB):** resident `oQ6e` was refused with HTTP 507 (`49.45 GB > 48.00 GB` guard).

## Reproduce Benchmarks & Checks

```bash
uv run codex-mlx download --all
uv run codex-mlx configure --model-profile 64gb
uv run codex-mlx bench --full
uv run codex-mlx bench --full --track coding --thinking on --max-tokens 16384
uv run python -m unittest discover -s tests -v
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
