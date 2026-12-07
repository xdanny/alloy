# Alloy

Run local MLX coding models on Apple Silicon and connect them to **Pi**, **Codex CLI**, **OpenCode**, and **Claude Code** (plus **T3 Code** via Pi) without breaking your cloud configs.

Alloy ships three pieces that share a default local model library at `~/.omlx/models` (CLI serving honors `OMLX_MODEL_DIR`, and `Alloy.app` uses the library returned by its bridge when available):

- **Alloy.app:** A native macOS app for starting `oMLX`, downloading hardware-fitting MLX models from Hugging Face, inspecting RAM vs. SSD offload, testing prompts directly or through isolated CLI harnesses, and selectively onboarding coding harnesses.
- **The `alloy` CLI:** Starts `omlx serve` directly with a RAM-scaled memory limit, tunes per-model settings, runs greedy speed checks, checks harness CLI versions, and syncs selected or configured harnesses.
- **A 13-tool stdio MCP server (`alloy mcp`):** Lets any MCP-capable coding agent inspect, load, tune, benchmark, and sync local models on its own.

![Alloy + T3 Code with Pi Demo](assets/alloy-t3-demo.gif)

*[Watch the full 60fps 1080p demo video (`assets/alloy-t3-demo.mp4`)](assets/alloy-t3-demo.mp4)*

---

## Install (Apple Silicon macOS)

`Alloy.app` runs on Apple Silicon Macs running macOS 15+. Building from source requires a Swift 6.2+ toolchain and a macOS SDK with macOS 26 APIs (`xcode-select --install` or Xcode). Building the pinned `oMLX` runtime from source also requires Metal toolchain support (`xcrun metal --version`).

Install `/Applications/Alloy.app` (or `~/Applications/Alloy.app`), the Python bridge via `uv`, and the global `alloy` CLI in one command:

```bash
curl -fsSL https://raw.githubusercontent.com/xdanny/alloy/main/scripts/install-alloy.sh | bash
```

Or install from a local clone:

```bash
git clone https://github.com/xdanny/alloy.git
cd alloy
./scripts/install-alloy.sh --open
```

When run via `curl | bash` or from a clone inside `Documents`, `Downloads`, or `Desktop`, the installer stages the Python bridge into `~/.local/share/alloy` so `/Applications/Alloy.app` launches without macOS folder permission prompts (the staged mirror omits GUI build sources). The installer prepares empty `~/.omlx/models` and `~/.omlx/drafts` folders and installs the global `alloy` CLI on a best-effort basis; on a fresh Mac without an existing `oMLX` server, run `alloy setup --no-download` (or install `omlx` via Homebrew) and download a checkpoint before serving.

To build a drag-to-Applications `.dmg` for sharing (note that `--install` stops and replaces any running local `Alloy.app`, and the `.dmg` strips the machine-specific bridge path so recipients still need a local bridge/runtime):

```bash
uv run alloy gui --rebuild --install --dmg --build-only
# Output: apps/Alloy/.build/Alloy.dmg
```

---

## Start Serving & Connect Harnesses

You can run the full workflow from `Alloy.app` or from the terminal.

### In Alloy.app

1. Open **Alloy** from `/Applications` or Spotlight and click **Start Server**. Alloy attaches to an already-reachable `oMLX` server or launches `omlx serve` directly with an automatic memory limit (`max(8, floor(RAM * 0.75))` GB — `48 GB` on a 64 GB Mac, `27 GB` on a 36 GB Mac — or your custom limit in Settings `⌘,`) while preserving `~/.omlx/model_settings.json`. If an oMLX server on loopback returns HTTP 401, click **Configure Local Key & Restart** in Models, or enter your API key in Settings.
2. Download a model with **Add Model (`⇧⌘A`)** or click **Load Model** on an installed checkpoint. Loading never overwrites custom model settings; hardware-aware recipes live in **Model Settings → Stage Recommended** and **Speculative Decoding → Use Recommended Decoding**. If a checkpoint requires `trust_remote_code`, Models lists its top-level `.py` files with **Reveal in Finder** and a confirmed **Enable Trust Remote Code & Load** action.
3. Open **Chat (`⌘2`)** to test prompts directly or run multi-turn isolated sessions through **Pi**, **Codex**, **OpenCode**, or **Claude** against a Scratch or chosen workspace — or use **Compare Harnesses…** in the `•••` menu to run selected executors sequentially on the same prompt.
4. Open **Connect (`⌘3`)** to inspect all four coding harnesses (**Pi**, **Codex**, **OpenCode**, **Claude Code**) along with installed CLI versions and click-to-copy update pills when behind npm. Check only the harnesses you want to onboard or sync, then click **Review & Onboard Selected (N)…** (or **Review & Sync Selected (N)…**) to inspect one combined diff before writing.

### From the CLI

```bash
# 1. Install pinned oMLX + Metal kernels and download a starter model + DFlash2 draft
alloy setup --models qwen4-6bit          # or qwen4-5bit / qwen4 on a 36 GB Mac

# 2. Start oMLX directly (auto RAM guard, preserves ~/.omlx/model_settings.json)
alloy serve

# 3. Install Pi, sync local models to Pi, and optionally enable T3 Code's Pi provider
npm install -g @earendil-works/pi-coding-agent
alloy pi --model qwen4-6bit --thinking high --configure-t3
```

On unconfigured loopback servers, Alloy saves a random API key to `~/.omlx/settings.json` with file mode `0600`. It keeps API key verification enabled and replaces wildcard CORS (`["*"]`) with an empty list. The CLI and MCP use `OMLX_API_KEY` when set and otherwise read the saved key for loopback URLs. Connect updates Pi and OpenCode when their saved key differs. The recovery button tries the saved key before restarting oMLX.

If you downloaded a different 36 GB checkpoint (`qwen4-5bit` or `qwen4`), pass that alias to `alloy pi --model …`. After reloading T3 Code, pick `Pi → omlx/<installed-slug>` (context window comes from discovered catalog metadata; thinking level comes from Pi's setting or launch choice).

---

## How Harness Sync Works

Alloy discovers installed checkpoints from live `/admin/api/models` (falling back to scanning `~/.omlx/models`, including nested downloads, saved `model_settings.json`, and tokenizer/template metadata, when the live request fails or returns an auth error):

- **Adds models with discovered metadata:** reads available context window, output limit, vision, and reasoning metadata (falling back to family/template heuristics and defaults when fields are absent) so non-reasoning checkpoints avoid Qwen4 thinking flags.
- **Prunes removed Alloy-managed models:** tracks Alloy-managed IDs in `~/.omlx/alloy-sync-state.json`. Moving a model to Trash hides it immediately in the app (oMLX's live catalog refreshes once idle if another model is loaded) and subsequent syncs prune removed Alloy-managed entries while keeping other providers intact. Sync updates any entry sharing a discovered local ID, and Codex profile sync ensures the profile's selected model stays listed.
- **Selective or automatic sync with preview hashing:** auto-sync runs only when enabled in Settings with a valid local bridge and loopback endpoint. Implicit `alloy sync` updates already-configured Pi, OpenCode, and Codex profiles; explicit `--clients` can onboard unconfigured harnesses too (including `t3` for T3 Code's Pi bridge). The GUI — and `alloy sync --expected-hash` — re-verify the preview hash under a file lock before writing.
- **Bounded backups & default safety:** existing modified files get one `.pre-alloy.bak` on first edit plus one rolling `.alloy.bak`. Syncing updates model lists without changing existing defaults unless you opt in (Pi populates an unset default when no default exists).

---

## Control Alloy from the CLI or MCP

Any MCP-compatible agent (T3 Code, Claude Code, Codex CLI, OpenCode, Cursor) can inspect, tune, benchmark, and sync local models directly over stdio:

```bash
# Start the stdio MCP server (runs in the foreground until stdin closes)
alloy mcp
```

```bash
# Verify initialize + tools/list + live alloy_status handshake
alloy studio verify-mcp

# Preview MCP registration diff (omit --dry-run to write)
alloy studio configure-mcp opencode --dry-run
alloy studio configure-mcp claude --dry-run
alloy studio configure-mcp codex --dry-run
```

Matching CLI commands for scripts or terminal workflows:

```bash
alloy model settings qwen4-6bit
alloy model tune qwen4-6bit --set temperature=1.0 --set dflash_block_size=6 --reload
alloy speed-check qwen4-6bit --prompt-tokens 1024 --max-tokens 128
alloy sync --dry-run                        # add --json for full diff plan + preview_hash
alloy studio check-updates --json           # check installed harness CLI versions against npm
```

Note that `alloy model tune` patches only the specified keys (setting `dflash_block_size` alone does not enable DFlash2), and `--reload` reloads a model only if it is already loaded.

### Exposed MCP Tools (`13`)

| Tool | Key arguments | What it does |
| --- | --- | --- |
| `alloy_status` | *(none)* | Returns oMLX health, memory usage vs. guard, loaded models, and throughput stats. |
| `alloy_list_models` | *(none)* | Lists local models with load state, size, context window, `dflash_enabled`, and `ple_ssd`. |
| `alloy_load_model` | `model_id` | Loads a local model into unified memory. |
| `alloy_unload_model` | `model_id` | Unloads a model from unified memory. |
| `alloy_set_default_model` | `model_id` | Updates the server default model. |
| `alloy_apply_suggested_specs` | `model_id`, `ram_profile?` (`64gb`\|`36gb`), `reload?` (`true`) | Applies hardware-aware DFlash2/PLE/context/sampling specs for supported families (uses local draft when present; may enable `trust_remote_code` on detected Qwen4 checkpoints). |
| `alloy_get_model_settings` | `model_id` | Returns full per-model oMLX settings, hardware capabilities, speculative guidance, and suggested specs. |
| `alloy_update_model_settings` | `model_id`, `settings`, `reload?` (`false`) | Patches per-model oMLX settings, with optional unload/reload if loaded. |
| `alloy_speed_check` | `model_id`, `prompt_tokens?` (`1024`), `max_tokens?` (`128`) | Runs a greedy streaming prefill + decode check (clamped to `64–32,768` / `16–1,024`) and returns TTFT and tok/s. |
| `alloy_sync_clients` | `clients?`, `dry_run?` (`false`) | Syncs live local models across selected or already-configured harnesses (`pi`, `opencode`, `codex-profile`, `t3`). |
| `alloy_search_hf_models` | `query`, `limit?` (`10`), `mlx_only?` (`true`), `fit_my_mac?` (`true`) | Searches Hugging Face for MLX checkpoints, optionally filtering by estimated fit against the server's memory limit (unknown-size entries are kept). |
| `alloy_download_hf_model` | `repo_id` | Starts an asynchronous download into the server's configured model library and returns the task. |
| `alloy_quick_test` | `model_id`, `prompt`, `max_tokens?` (`256`), `thinking?` (`false`) | Sends a chat prompt and returns response content, reasoning, token usage, and elapsed time. |

### Launch Codex CLI or Claude Code Against Local Models

Both launch scoped to a single session so your `~/.codex/config.toml` and Claude Code defaults stay untouched:

```bash
# Codex CLI (uses /v1/responses)
alloy codex qwen4-6bit -- exec --sandbox workspace-write \
  -C bench/codex/fixtures/py-pagination \
  'Fix catalog pagination so it yields items on the final page, then run python3 -m unittest discover -s tests.'

# Generate launch JSON (argv, env, shell, raw_shell) for codex, pi, opencode, or claude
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

RAM is the measured or estimated model load delta with no positive swap increase during model load (four checkpoints had `0 MiB` delta; Inkling had `−8 MiB`). Decode is the median of three solo 128-token runs. LCB is LiveCodeBench Lite (`test6.jsonl`, 12 stratified problems) with thinking enabled and a 16,384-token cap. Codex counts single-trial multi-file Python, TypeScript, and Rust worktrees passing external graders. [Full report](results/m5pro-64gb/SUMMARY.md) · [Sanitized export](results/m5pro-64gb/summary.json)

### 2. Wave 2 Speed + Quality Tuning (`temperature=1.0` + DFlash2 Q4)

Sweeping 19 DFlash2 configurations and testing Qwen4's official Thinking sampling (`temperature=1.0, top_p=0.95, top_k=20, min_p=0.0, presence_penalty=0.0, repetition_penalty=1.0, preserve_thinking=true`):

- **`oQ6e` reached 9/12 combined on LiveCodeBench (0 wrong answers):** combining 8 baseline 16K passes with a targeted rerun of truncated cases — all 4 cases rerun at 16K still truncated with `0.0%–0.8%` reasoning-tail repetition at `80.5–88.1` end-to-end tok/s, while raising the cap to 32K (`xhigh`) on 2 cases solved problem `3794` (`18,099` tokens at `89.4 tok/s`) and left `arc191_a` truncated.
- **DFlash2 Q4 beat MTP and Q8 draft across all five tested checkpoints** (`+8.4%` on Inkling warm pair `56.10 → 60.79 tok/s` up to `+92%` vs. baseline on Qwen4; `+14.4%` over Q8 draft on matched `oQ6e` Full b6 `103.07 vs. 90.13 tok/s`). Pinned draft weights take `0.7–0.9 GiB` on disk (`~1.6 GiB` RAM budget in the advisor). On Qwen4 checkpoints where `adaptive` was swept, block size `4–6` beat block size `8` (on Unsloth, which was swept with `full`, block size `8` trailed block size `4` by `8.1%`).

| Checkpoint | Target Mac | PLE Mode | Optimal DFlash2 Q4 Knob | RAM (GiB) | Sweep Median (greedy) | Peak Warm Burst (greedy) |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `qwen4-35b-oq6e-mtp` | **64 GB** | SSD `mmap` | `adaptive` · block 6 | 29.93 | **106.5 tok/s** | 112.1 tok/s |
| `qwen4-35b-oq5e-mtp` | **36 GB** | SSD `mmap` | `full` · block 6 | 25.99 | **101.7 tok/s** | 118.3 tok/s |
| `qwen4-35b-oq4e-mtp` | **36 GB** | SSD `mmap` | `adaptive` · block 4 | 22.22 | **117.9 tok/s** | 119.3 tok/s |
| `qwen4-35b-unsloth-4bit` | **64 GB** | Resident | `full` (`dflash`) · block 4 | 34.66 | **124.6 tok/s** | 135.6 tok/s |
| `inkling-2-mini-oq4e-mtp` | **24–32 GB** | n/a | `adaptive` · block 8 | 17.73 | **50.2 tok/s** | 60.8 tok/s |

Sweep medians come from `results/wave2_dflash_sweep.json`; peak warm bursts come from the separate warm greedy run set in `results/m5pro-64gb/dflash2_speedup.json`. Qwen4 models use 30 recurrent + 10 QSA cache layers where oMLX disables KV quantization, so Qwen4 recipes keep `turboquant_kv_enabled=false`.

### Which Model to Pick

- **Best overall on 64 GB (`qwen4-6bit`):** `qwen4-35b-oq6e-mtp` with SSD PLE, DFlash2 Q4 `adaptive` b6, `temperature=1.0`, `preserve_thinking=true`, and `1M` context (`8/12` baseline LCB-16K + 1 recovered at 32K `xhigh`, `3/3` baseline Codex, `106.5` sweep median / `112.1` warm burst tok/s in `~29–30 GiB` RAM).
- **Best on 36 GB (`qwen4-5bit` or `qwen4`):** `qwen4-35b-oq5e-mtp` (`25–26 GiB` RAM, `101.7` sweep median / `118.3` warm burst tok/s; speed-swept only, no comparative 3-track coding score yet) for higher quant precision, or `qwen4-35b-oq4e-mtp` with SSD PLE (`21–22 GiB` RAM, `117.9` sweep median / `119.3` warm burst tok/s) for more headroom alongside an IDE and browser.
- **Fastest 4-bit resident on 64 GB (`qwen4-unsloth`):** `unsloth/Qwen4-35B-A3B-MLX-4bit` paired with `RadixArk/Qwen4-35B-A3B-Dflash2` (`3/3` baseline Codex, `124.6` sweep median / `135.6` warm burst tok/s in `34.7 GiB` RAM).
- **Compact reasoning on 24–32 GB (`inkling`):** `inkling-2-mini-oq4e-mtp` (`8/12` LCB-16K, `0` wrong answers, `50.2` sweep median / `60.8` warm burst tok/s in `16–18 GiB` RAM with DFlash2 Q4 `adaptive` b8).

---

## Why oMLX

We chose `oMLX` (`9d090f1`) because it ran the five 3-track checkpoints plus `oQ5e` (Wave 2 speed sweep) with Qwen4 SSD PLE offload, native Metal custom kernels, Lightning MTP, DFlash2 drafting, tiered RAM+SSD KV caching (`11.2–16.5x` warm-hit vs. early-mutation 8K TTFT across the five 3-track models), `/v1/responses` Codex launching (note `qwen3.5` failed both protocol smoke flows and scored `0/3` on Codex), and Pi support. Only `oMLX` was benchmarked here.

- `vllm-metal` documents Apple Silicon MTP and experimental hybrid GDN prefix caching, but its supported-model matrix did not list these Qwen4 or Inkling checkpoints.
- `basalt` refers to two separate projects: `jesdga95/basalt` targets NVIDIA Blackwell CUDA (not Apple Silicon), and `goodmai/basalt` is a Swift MLX server without the tested Qwen4 SSD PLE and Codex catalog workflow.

---

## Run Benchmarks and Tests

Benchmarks require an installed `oMLX` runtime (`alloy setup --no-download`), a foreground server in a separate terminal (`alloy serve --profile …` writes profile settings offline, unlike plain `alloy serve`), an idle server for the serving track, and Codex CLI plus Node and Cargo for the Codex fixtures. Note that `alloy bench --full` runs all six current manifest models with coding thinking **off** by default (it does not reproduce the 5-model MTP baseline verbatim).

```bash
# Terminal 1: start reproducible benchmark server profile (scripts/serve.sh)
alloy serve --profile codex-64gb     # or --profile codex-36gb

# Terminal 2: download pinned checkpoints and run benchmarks
alloy download --all
alloy configure --model-profile 64gb
alloy bench --full
alloy bench --full --track coding --thinking on --max-tokens 16384

# Run all automated test suites (35 Python, 60 Swift, results check, 13 live AX steps)
uv run python -m unittest discover -s tests -v
(cd apps/Alloy && swift test)
uv run python scripts/export_results.py --check
swift scripts/ui_e2e_test.swift      # uses /Applications/Alloy.app or ALLOY_UI_TEST_APP; skips AX checks if Accessibility is denied
```

---

## Limits of the Measurements

- **Small coding sample:** each of the 12 LiveCodeBench problems is `8.3` percentage points; paired outcomes are in [SUMMARY.md](results/m5pro-64gb/SUMMARY.md). Unsloth and oQ ship different tokenizers and templates, so the table compares shipped checkpoints rather than isolated quantizers.
- **Cold prefill & concurrency:** cold means zero prompt-cache hit; macOS OS file cache state was not flushed between runs. Warm 8K TTFT comparisons do not isolate SSD caching from RAM caching. Concurrency uses wall time across models.
- **Runtime quirks observed during benchmarks:** Inkling left reasoning enabled when sent `enable_thinking: false` during the benchmark; its chat template supports `reasoning_effort: "none"` (verify token usage in your setup). Both `3/3` Codex Rust passes hit the 12-request turn cap (`codex_exit_code=1`) while leaving worktrees that passed external grading. Zero malformed tool calls or markup leaks occurred in 15 `/v1/responses` trials.
- **A8 prefill threshold:** A8 prefill slowed short 2K prompts (`-25%` on `oQ4e`, `-13%` on `oQ6e`) and sped up 8K prompts (`+17%` / `+15%`), so Alloy's recipes set `a8_prefill_min_tokens=4096`.

---

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| HTTP 401 from an unconfigured local or Homebrew `oMLX` server | Click **Configure Local Key & Restart** in Models (generates a `0600` loopback API key and narrows wildcard CORS) or enter your API key in Settings (`⌘,`). |
| Model refuses to load without `trust_remote_code` | Inspect the listed top-level `.py` files via **Reveal in Finder**, then confirm **Enable Trust Remote Code & Load** in Models. |
| HTTP 409 mentioning `xgrammar` | Run `alloy setup --no-download` to install `xgrammar` and `tiktoken` in the pinned oMLX venv, then restart (Homebrew/custom servers use their own environment). |
| HTTP 507 at the memory limit | On supported models, set **Model Settings → PLE Residency → SSD Offload** and apply (or apply Recommended Settings), or raise the **Memory Limit** in Alloy Settings (`⌘,`) and restart the managed server. |
| Inkling times out in Codex | Enable `thinking_budget_enabled=true` and `thinking_budget_tokens=2048` in Model Settings (or via `alloy model tune`). |
| Qwen3.5 has no MTP head | Run `alloy configure --model qwen3.5` on an idle server to trigger `import-mtplx`. |
| Unknown model serves a fallback | Run online `alloy configure` (which writes `model_fallback=false` for discovered pinned models) or set `model_fallback: false` in `~/.omlx/settings.json`. |

---

## License

[MIT](LICENSE)
