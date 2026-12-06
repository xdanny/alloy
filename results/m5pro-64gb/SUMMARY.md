# Apple M5 Pro benchmark results

Apple M5 Pro with 64 GiB unified memory · macOS 27.2.1 · oMLX `9d090f1` · MLX 0.32.5. The oMLX guard was 48 GB and the reported Metal cap was 51.84 GiB.

| Checkpoint | Disk / RAM (GiB) | Decode (tok/s) | 32K prefill (tok/s) | Warm 8K TTFT (s) | LCB 16K | Codex | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `qwen3.5-35b-optiq-4bit` | 21.95 / 22.29 | 117.84 | 2,470 | 0.18 | 6/12 | 0/3 | Fastest solo decode |
| `qwen4-35b-unsloth-4bit` | 32.52 / 32.72 | 70.55 | 2,532 | 0.20 | 7/12 | 3/3 | 3/3 with no MTP head |
| `qwen4-35b-oq4e-mtp` | 32.80 / 32.85 | 97.33 | 2,820 | 0.25 | 7/12 | 2/3 | Fastest everyday edits |
| `qwen4-35b-oq6e-mtp` | 45.38 / 28.66 | 76.26 | 2,710 | 0.29 | 8/12 | 3/3 | Best overall on 64 GiB |
| `inkling-2-mini-oq4e-mtp` | 15.71 / 16.75 | 48.68 | 1,411 | 0.43 | 8/12 | 1/3 | Compact reasoning pick |

RAM is the measured or estimated load delta. The Codex column uses external grader results from the baseline.

## Track A · Serving

Cold prefill cells show tok/s / server time to first token (TTFT) in seconds. Each length used one request after model load with zero cached prompt tokens. macOS file cache state was uncontrolled. The warm hit is the median of three repeats and the miss changes the prompt near the start. Concurrency is total completion tokens divided by wall time from earliest request start to latest finish for every model, including queueing and prefill.

| Model | 2K cold | 8K cold | 32K cold | Warm hit / miss (s) | Solo tok/s | MTP acceptance | 2× wall tok/s | 4× wall tok/s | Smoke |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| qwen3.5-35b-optiq-4bit | 2,848 / 0.72 | 3,242 / 2.53 | 2,470 / 13.26 | 0.18 / 2.71 | 117.84 | 69.7% (202/290) | 49.05 | 70.82 | 0/2 |
| qwen4-35b-unsloth-4bit | 2,684 / 0.76 | 3,158 / 2.59 | 2,532 / 12.94 | 0.20 / 3.30 | 70.55 | — | 53.05 | 66.97 | 2/2 |
| qwen4-35b-oq4e-mtp | 2,491 / 0.82 | 3,039 / 2.70 | 2,820 / 11.62 | 0.25 / 3.01 | 97.33 | 69.6% (211/303) | 58.25 | 68.93 | 2/2 |
| qwen4-35b-oq6e-mtp | 1,707 / 1.20 | 2,877 / 2.85 | 2,710 / 12.09 | 0.29 / 3.25 | 76.26 | 64.1% (200/312) | 54.29 | 57.31 | 2/2 |
| inkling-2-mini-oq4e-mtp | 1,787 / 1.15 | 1,859 / 4.41 | 1,411 / 23.22 | 0.43 / 6.26 | 48.68 | 56.7% (174/307) | 30.24 | 34.60 | 2/2 |

| Model | Load delta (GiB) | Sampled peak RSS (GiB) | Swap delta (MiB) | PLE mode |
| --- | --- | --- | --- | --- |
| qwen3.5-35b-optiq-4bit | 22.29 | 23.83 | +0 | — |
| qwen4-35b-unsloth-4bit | 32.72 | 33.40 | +0 | resident |
| qwen4-35b-oq4e-mtp | 32.85 | 34.75 | +0 | resident |
| qwen4-35b-oq6e-mtp | 28.66 | 30.77 | +0 | mmap |
| inkling-2-mini-oq4e-mtp | 16.75 | 23.10 | -8 | — |

Solo decode uses three 128-token runs. MTP acceptance pools accepted / drafted tokens. Inkling ignored `enable_thinking: false` and spent a median of 126 of 128 output tokens on reasoning in solo decode. Disable its reasoning with `reasoning_effort: "none"` and verify token usage in a fresh run. The `/v1/responses` smoke checks two tool rounds using full history and continuation. Qwen3.5 failed both flows at the patch-format check.

## Track B · LiveCodeBench Lite

Each setting uses the same 12 Python problems and greedy sampling. Each mode cell shows passes (easy/medium/hard passes out of 4/6/2), then truncated / wrong or error outcomes, then median latency in seconds. The JSON distinguishes grader-truncated responses from all length finishes. One problem moves the score by 8.3 percentage points. The larger thinking run also raises the token cap, and hitting the cap establishes budget exhaustion. Inkling's off request did not disable reasoning. Effective tok/s divides reported output tokens by end-to-end response latency per problem, including prefill and reasoning.

| Model | Off · 1,024 | On · 16,384 | 16K effective tok/s median / peak |
| --- | --- | --- | --- |
| qwen3.5-35b-optiq-4bit | 6/12 (4/2/0) · 3 / 3 · 6.54 | 6/12 (4/2/0) · 6 / 0 · 103.81 | 135.85 / 156.02 |
| qwen4-35b-unsloth-4bit | 4/12 (3/1/0) · 2 / 6 · 9.97 | 7/12 (3/3/1) · 3 / 2 · 16.83 | 69.05 / 73.35 |
| qwen4-35b-oq4e-mtp | 5/12 (3/2/0) · 2 / 5 · 5.41 | 7/12 (4/3/0) · 3 / 2 · 7.86 | 106.14 / 123.21 |
| qwen4-35b-oq6e-mtp | 5/12 (2/3/0) · 0 / 7 · 6.53 | 8/12 (4/3/1) · 4 / 0 · 14.94 | 86.14 / 98.38 |
| inkling-2-mini-oq4e-mtp | 4/12 (3/1/0) · 8 / 0 · 17.61 | 8/12 (4/3/1) · 4 / 0 · 21.92 | 62.36 / 81.70 |

Paired outcomes count problems passed by only the first model (wins), only the second (losses), and by both or neither (ties). Each comparison uses all 12 prompts.

| Mode | First model | Second model | Wins | Losses | Ties |
| --- | --- | --- | --- | --- | --- |
| off | qwen3.5-35b-optiq-4bit | qwen4-35b-unsloth-4bit | 2 | 0 | 10 |
| off | qwen3.5-35b-optiq-4bit | qwen4-35b-oq4e-mtp | 1 | 0 | 11 |
| off | qwen3.5-35b-optiq-4bit | qwen4-35b-oq6e-mtp | 2 | 1 | 9 |
| off | qwen3.5-35b-optiq-4bit | inkling-2-mini-oq4e-mtp | 2 | 0 | 10 |
| off | qwen4-35b-unsloth-4bit | qwen4-35b-oq4e-mtp | 1 | 2 | 9 |
| off | qwen4-35b-unsloth-4bit | qwen4-35b-oq6e-mtp | 1 | 2 | 9 |
| off | qwen4-35b-unsloth-4bit | inkling-2-mini-oq4e-mtp | 1 | 1 | 10 |
| off | qwen4-35b-oq4e-mtp | qwen4-35b-oq6e-mtp | 1 | 1 | 10 |
| off | qwen4-35b-oq4e-mtp | inkling-2-mini-oq4e-mtp | 2 | 1 | 9 |
| off | qwen4-35b-oq6e-mtp | inkling-2-mini-oq4e-mtp | 2 | 1 | 9 |
| on | qwen3.5-35b-optiq-4bit | qwen4-35b-unsloth-4bit | 1 | 2 | 9 |
| on | qwen3.5-35b-optiq-4bit | qwen4-35b-oq4e-mtp | 0 | 1 | 11 |
| on | qwen3.5-35b-optiq-4bit | qwen4-35b-oq6e-mtp | 0 | 2 | 10 |
| on | qwen3.5-35b-optiq-4bit | inkling-2-mini-oq4e-mtp | 0 | 2 | 10 |
| on | qwen4-35b-unsloth-4bit | qwen4-35b-oq4e-mtp | 2 | 2 | 8 |
| on | qwen4-35b-unsloth-4bit | qwen4-35b-oq6e-mtp | 1 | 2 | 9 |
| on | qwen4-35b-unsloth-4bit | inkling-2-mini-oq4e-mtp | 1 | 2 | 9 |
| on | qwen4-35b-oq4e-mtp | qwen4-35b-oq6e-mtp | 0 | 1 | 11 |
| on | qwen4-35b-oq4e-mtp | inkling-2-mini-oq4e-mtp | 0 | 1 | 11 |
| on | qwen4-35b-oq6e-mtp | inkling-2-mini-oq4e-mtp | 0 | 0 | 12 |
| on vs off | qwen3.5-35b-optiq-4bit | qwen3.5-35b-optiq-4bit | 0 | 0 | 12 |
| on vs off | qwen4-35b-unsloth-4bit | qwen4-35b-unsloth-4bit | 4 | 1 | 7 |
| on vs off | qwen4-35b-oq4e-mtp | qwen4-35b-oq4e-mtp | 2 | 0 | 10 |
| on vs off | qwen4-35b-oq6e-mtp | qwen4-35b-oq6e-mtp | 4 | 1 | 7 |
| on vs off | inkling-2-mini-oq4e-mtp | inkling-2-mini-oq4e-mtp | 4 | 0 | 8 |

## Track C · Codex CLI

Baseline via `omlx launch codex -- exec` on `/v1/responses`. The external grader scored each workspace after up to 12 requests or 180 seconds. Both 3/3 models hit the 12-request cap on Rust and Codex exited with code 1. Their Rust worktrees passed the external grader. The detector counted 0 malformed tool calls and 0 raw markup leaks in 15 trials. That observation covers this endpoint and these fixtures.

| Model | Fixture | Grader | Seconds | Requests | Tools | Malformed | Markup | Cache hit | Request cap | Timeout | CLI exit | Diff lines |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| qwen3.5-35b-optiq-4bit (0/3) | py-pagination | Fail | 29.9 | 12 | 13 | 0 | 0 | 88.6% | Yes | — | 1 | 21 |
| qwen3.5-35b-optiq-4bit (0/3) | ts-ndjson-stream | Fail | 25.6 | 12 | 15 | 0 | 0 | 87.3% | Yes | — | 1 | 30 |
| qwen3.5-35b-optiq-4bit (0/3) | rs-utf8-offsets | Fail | 100.6 | 12 | 15 | 0 | 0 | 86.5% | Yes | — | 1 | 323 |
| qwen4-35b-unsloth-4bit (3/3) | py-pagination | Pass | 54.6 | 8 | 7 | 0 | 0 | 81.0% | — | — | 0 | 13 |
| qwen4-35b-unsloth-4bit (3/3) | ts-ndjson-stream | Pass | 52.0 | 7 | 7 | 0 | 0 | 78.4% | — | — | 0 | 24 |
| qwen4-35b-unsloth-4bit (3/3) | rs-utf8-offsets | Pass | 135.4 | 12 | 12 | 0 | 0 | 89.9% | Yes | — | 1 | 136 |
| qwen4-35b-oq4e-mtp (2/3) | py-pagination | Pass | 25.1 | 6 | 5 | 0 | 0 | 77.4% | — | — | 0 | 13 |
| qwen4-35b-oq4e-mtp (2/3) | ts-ndjson-stream | Pass | 46.5 | 9 | 8 | 0 | 0 | 82.9% | — | — | 0 | 14 |
| qwen4-35b-oq4e-mtp (2/3) | rs-utf8-offsets | Fail | 128.6 | 12 | 12 | 0 | 0 | 92.6% | Yes | — | 1 | 227 |
| qwen4-35b-oq6e-mtp (3/3) | py-pagination | Pass | 42.8 | 9 | 8 | 0 | 0 | 84.1% | — | — | 0 | 103 |
| qwen4-35b-oq6e-mtp (3/3) | ts-ndjson-stream | Pass | 54.6 | 11 | 10 | 0 | 0 | 86.6% | — | — | 0 | 14 |
| qwen4-35b-oq6e-mtp (3/3) | rs-utf8-offsets | Pass | 168.8 | 12 | 12 | 0 | 0 | 89.8% | Yes | — | 1 | 239 |
| inkling-2-mini-oq4e-mtp (1/3) | py-pagination | Pass | 61.7 | 7 | 6 | 0 | 0 | 82.2% | — | — | 0 | 18 |
| inkling-2-mini-oq4e-mtp (1/3) | ts-ndjson-stream | Fail | 180.0 | 4 | 3 | 0 | 0 | 61.5% | — | Yes | -9 | 0 |
| inkling-2-mini-oq4e-mtp (1/3) | rs-utf8-offsets | Fail | 180.0 | 5 | 4 | 0 | 0 | 82.9% | — | Yes | -9 | 0 |

### Inkling budget comparison

A separate run set `thinking_budget_tokens=2048` per turn. Its score moved from 1/3 to 2/3. The Rust timeout left 83 added or deleted lines.

| Model | Fixture | Grader | Seconds | Requests | Tools | Malformed | Markup | Cache hit | Request cap | Timeout | CLI exit | Diff lines |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| inkling-2-mini-oq4e-mtp, budgeted (2/3) | py-pagination | Pass | 71.4 | 11 | 10 | 0 | 0 | 90.6% | — | — | 0 | 14 |
| inkling-2-mini-oq4e-mtp, budgeted (2/3) | ts-ndjson-stream | Pass | 94.7 | 8 | 7 | 0 | 0 | 86.0% | — | — | 0 | 19 |
| inkling-2-mini-oq4e-mtp, budgeted (2/3) | rs-utf8-offsets | Fail | 180.0 | 9 | 8 | 0 | 0 | 86.1% | — | Yes | -9 | 83 |

## Optimization sweep

Median decode uses three replicates per successful setting. Acceptance is total accepted divided by total drafted. The 2K and 8K prefill cells show tok/s / seconds to first token for one request at each length, run from shortest to longest.

### qwen3.5-35b-optiq-4bit

| Setting | Median decode tok/s | MTP acceptance | 2K cold | 8K cold | Capacity or availability |
| --- | --- | --- | --- | --- | --- |
| mtp_off | 86.30 | — | 3,290 / 0.62 | 3,368 / 2.43 | — |
| mtp_adaptive | 123.50 | 74.3% (225/303) | 2,822 / 0.73 | 3,246 / 2.52 | — |
| mtp_depth_2 | 121.18 | 72.9% (213/292) | 2,877 / 0.71 | 3,255 / 2.52 | — |
| mtp_depth_4 | 114.37 | 70.7% (248/351) | 2,864 / 0.72 | 3,252 / 2.52 | — |
| a8_off | 86.67 | — | 3,267 / 0.63 | 3,356 / 2.44 | — |
| a8_on | 86.70 | — | 3,549 / 0.58 | 3,642 / 2.25 | — |
| kv_native | 86.34 | — | 3,301 / 0.62 | 3,316 / 2.47 | — |
| kv_affine8 | 85.27 | — | 1,370 / 1.50 | 3,184 / 2.57 | — |
| ane_off | 85.18 | — | 3,296 / 0.62 | 3,281 / 2.50 | — |
| ane_on | 85.25 | — | 3,266 / 0.63 | 3,139 / 2.61 | — |

### qwen4-35b-unsloth-4bit

| Setting | Median decode tok/s | MTP acceptance | 2K cold | 8K cold | Capacity or availability |
| --- | --- | --- | --- | --- | --- |
| mtp | — | — | — | — | no compatible embedded MTP weights |
| a8_off | 72.80 | — | 2,730 / 0.75 | 3,131 / 2.62 | — |
| a8_on | 72.90 | — | 3,054 / 0.67 | 3,611 / 2.27 | — |
| ple_resident | 72.65 | — | 2,739 / 0.75 | 3,137 / 2.61 | — |
| ple_ssd | 68.52 | — | 2,036 / 1.01 | 3,003 / 2.73 | — |
| kv_native | 72.37 | — | 2,734 / 0.75 | 3,098 / 2.64 | — |
| kv_affine8 | 72.52 | — | 2,683 / 0.76 | 3,097 / 2.65 | — |

### qwen4-35b-oq4e-mtp

| Setting | Median decode tok/s | MTP acceptance | 2K cold | 8K cold | Capacity or availability |
| --- | --- | --- | --- | --- | --- |
| mtp_off | 75.94 | — | 2,707 / 0.76 | 3,191 / 2.57 | — |
| mtp_adaptive | 91.20 | 62.4% (186/298) | 2,506 / 0.82 | 3,036 / 2.70 | — |
| mtp_depth_2 | 94.32 | 64.9% (200/308) | 2,517 / 0.81 | 3,029 / 2.70 | — |
| mtp_depth_4 | 65.08 | 54.5% (204/374) | 2,506 / 0.82 | 2,920 / 2.81 | — |
| a8_off | 76.03 | — | 2,707 / 0.76 | 3,089 / 2.65 | — |
| a8_on | 76.16 | — | 2,027 / 1.01 | 3,606 / 2.27 | — |
| ple_resident | 76.07 | — | 2,710 / 0.76 | 3,100 / 2.64 | — |
| ple_ssd | 71.05 | — | 1,862 / 1.10 | 2,958 / 2.77 | — |
| kv_native | 75.93 | — | 2,694 / 0.76 | 3,081 / 2.66 | — |
| kv_affine8 | 76.32 | — | 2,712 / 0.76 | 3,182 / 2.57 | — |

### qwen4-35b-oq6e-mtp

| Setting | Median decode tok/s | MTP acceptance | 2K cold | 8K cold | Capacity or availability |
| --- | --- | --- | --- | --- | --- |
| mtp_off | 64.58 | — | 1,799 / 1.14 | 2,951 / 2.78 | — |
| mtp_adaptive | 81.47 | 74.2% (173/233) | 1,879 / 1.09 | 2,851 / 2.87 | — |
| mtp_depth_2 | 81.47 | 69.8% (206/295) | 1,825 / 1.12 | 2,836 / 2.89 | — |
| mtp_depth_4 | 62.51 | 56.8% (212/373) | 1,866 / 1.10 | 2,833 / 2.89 | — |
| a8_off | 65.12 | — | 1,958 / 1.05 | 2,926 / 2.80 | — |
| a8_on | 64.64 | — | 1,708 / 1.20 | 3,368 / 2.43 | — |
| ple_resident | — | — | — | — | HTTP 507 · 49.45 GB > 48.00 GB guard |
| ple_ssd | 64.89 | — | 1,986 / 1.03 | 2,979 / 2.75 | — |
| kv_native | 64.86 | — | 1,981 / 1.03 | 2,936 / 2.79 | — |
| kv_affine8 | 65.03 | — | 1,959 / 1.05 | 2,996 / 2.73 | — |

### inkling-2-mini-oq4e-mtp

| Setting | Median decode tok/s | MTP acceptance | 2K cold | 8K cold | Capacity or availability |
| --- | --- | --- | --- | --- | --- |
| mtp_off | 51.55 | — | 1,833 / 1.12 | 1,878 / 4.36 | — |
| mtp_adaptive | 46.57 | 41.4% (41/99) | 1,765 / 1.16 | 1,755 / 4.67 | — |
| mtp_depth_2 | 53.36 | 56.9% (178/313) | 1,735 / 1.18 | 1,719 / 4.76 | — |
| mtp_depth_4 | 43.38 | 56.0% (204/364) | 1,722 / 1.19 | 1,723 / 4.75 | — |
| a8_prefill | — | — | — | — | A8 prefill unavailable |
| kv_native | 51.62 | — | 1,768 / 1.16 | 1,764 / 4.64 | — |
| kv_affine8 | 48.09 | — | 1,299 / 1.58 | 1,824 / 4.49 | — |
