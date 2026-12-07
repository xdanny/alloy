# Alloy Design Document — Clean Native macOS Pro Interface

- **Status:** Active specification for `Alloy.app` (v0.3.0 build 7, native SwiftUI macOS app)
- **Benchmarks:** T3 Code · Linear · OrbStack · Raycast · LM Studio
- **Platform:** macOS 15.0 deployment target (`minos 15.0`) built with the active Xcode macOS SDK (macOS 26+ Liquid Glass on floating chrome, clean macOS 15 fallback).

---

## 1. Design Philosophy: Quiet Craft, Zero AI Clutter

Alloy is a precision local MLX workbench for Apple Silicon developers. It follows **macOS Pro / Linear / T3 Code / OrbStack restraint**:

- **No neon colors.** Never use electric cyan, neon mint, glowing lavender, or saturated rainbow pills.
- **No AI textures or glows.** Never paint ambient `RadialGradient` halos behind icons, colored corner glows on cards, `AngularGradient` neon rings, or glowing drop shadows under status dots.
- **Predominantly neutral monochrome.** Hierarchy comes from typography, spacing, hairline borders, and disciplined surface steps — not color soup.
- **Semantic color strictly with meaning.** Muted natural green (`#1F883D` / `#3FB950`) is reserved for live running/loaded/verified status dots and pass states; muted amber for tight memory warnings; muted red for errors and destructive actions.
- **High-contrast monochrome primary actions.** Primary buttons use crisp inverted ink (`#18181B` fill / `#FFFFFF` ink in Light Mode; `#F4F4F5` fill / `#111113` ink in Dark Mode), matching T3 Code and Linear.

---

## 2. Core Principles

1. **Three destinations only:** `Models` (`⌘1`), `Chat` (`⌘2`), and `Connect` (`⌘3`). Tuning, prompt inspection, and diagnostics live in secondary sheets that share the exact same card and control system.
2. **One workspace model selection:** Selecting a model in the sidebar targets that model across Models, Chat, and Connect without silently changing the server default.
3. **Truthful Apple Silicon memory telemetry:** Separate live unified RAM budget from PLE SSD offload bytes everywhere. The sidebar **oMLX RAM** bar reports current server usage while the 108 pt hero ring projects usage when the selected model is unloaded, both against the same memory cap.
4. **Liquid Glass strictly on floating chrome:** Reserve macOS 26+ `.glassEffect` / `GlassEffectContainer` for floating chrome (toolbar status & server controls, `⌘K` palette, toasts, **Jump to latest**, Model Settings change bar). Content panels and the Chat composer use flat elevated surfaces with crisp hairline outlines.
5. **Shared visual system across secondary sheets:** Secondary sheets (`Model Settings`, `HF Discover`, `Diagnostics`, `Template Inspector`, `Compare Harnesses`, `Settings ⌘,`) share `elevatedCard`, neutral `TactileSegmentedControl`, harmonized button styles, and hairline dividers (while adapting layout where needed, such as Template Inspector's split view).
6. **Testable by design:** Primary navigation items, controls, metric tiles, and sheets carry deterministic `AccessibilityID`s for live macOS AX E2E verification.

---

## 3. Color & Surface System

| Role | Light Mode | Dark Mode | Usage |
|---|---|---|---|
| **Canvas** (`Palette.surface`) | `#F7F7F8` | `#111214` | Main detail backdrop |
| **Sidebar** (`Palette.sidebarTint`) | `#F1F1F3` | `#0D0E10` | Left navigation rail |
| **Card Surface** (`Palette.cardFill`) | `#FFFFFF` | `#18191C` | Primary panels & sheets |
| **Elevated Control** (`Palette.cardElevated`) | `#F4F4F6` | `#23252A` | Active segmented pills, hover states, bubbles |
| **Recessed Well** (`Palette.codeSurface`) | `#F2F3F5` | `#121316` | Code blocks, metric tiles, segmented tracks |
| **Primary / Secondary / Muted Ink** | `#18181B` / `#52525B` / `#63636B` | `#F4F4F5` / `#A1A1AA` / `#868690` | Crisp editorial hierarchy (`#71717A` for syntax comments) |
| **Primary Action** (`Palette.accent` / `onAccent`) | `#18181B` / `#FFFFFF` | `#F4F4F5` / `#111113` | Primary CTA buttons, active filter chips |
| **Control Accent** (`Palette.compute`) | `#3B5B8A` | `#7C9AC4` | Muted steel blue for active RAM arc, sliders, switches |
| **Secondary Split** (`Palette.thinking`) | `#6B7280` | `#8E95A2` | Neutral slate for PLE SSD segment & reasoning disclosure |
| **Live / Healthy** (`Palette.live`) | `#1F883D` | `#3FB950` | Loaded/ready status dots, pass states, comfortable fit |
| **Warning / Tight** (`Palette.offload`) | `#9A6700` | `#D29922` | Near-limit warnings, tight fit bars |
| **Error / Destructive** (`Palette.Status.bad`) | `#CF222E` | `#F85149` | Errors, stop actions, destructive confirmations |

---

## 4. Screen & Submenu Specifications

- **Sidebar & Toolbar (`RootView.swift`):** Starts directly at `Models` (`⌘1`), `Chat` (`⌘2`), `Connect` (`⌘3`); `LIBRARY` header pins `+` (`⇧⌘A`, requires a running server); quiet model rows keep selection in place on Chat/Connect; pinned footer shows a slim live `oMLX RAM X / Y GiB` bar; toolbar consolidates into `🔍` (`⌘K` Command Palette) and one fixed-width `● Server ready ⌄` server status & lifecycle popover (Start/Restart/Stop, hardware-proportional Memory Limit, Diagnostics `⇧⌘D`, Logs; failures open Diagnostics directly).
- **Models (`ServeViews.swift`):** Clean cockpit card (title, copyable slug, `Load Model` when unloaded — never silently overwriting saved `model_settings.json` — and `Open in Chat` when loaded, plus `Settings` and `•••`, 108 pt unified memory ring projecting load delta when unloaded, inline recovery banners for `trust_remote_code` refusals with top-level `.py` preview + **Reveal in Finder** + **Enable Trust Remote Code & Load** and for loopback HTTP 401 servers with **Configure Local Key & Restart**, and one quiet disk/PLE footnote) + telemetry panel (`Diagnostics >`, 4 open typographic columns or `No speed check recorded yet`, and an automatic 60s decode sparkline when fresh telemetry qualifies).
- **Chat (`PlaygroundViews.swift`, `HarnessRunner.swift`):** Minimal top ribbon with clickable in-place model switcher (`⇧⌘M`) and `•••` menu (`Compare Harnesses…` sequential comparison sheet, `Reset Session`), unified executor selector (`Direct`, `Pi`, `Codex`, `OpenCode`, `Claude`) running CLI harnesses in isolated read-only multi-turn sessions against a Scratch or chosen workspace, calm empty state with 3 coding starter pills, frozen request snapshots on cold Send, muted model labels on multi-model turns, Copy + Retry on the latest eligible response, collapsible reasoning disclosure, muted editorial syntax highlighting, and a flat outlined composer (`Return` or `⌘↩` sends, `Shift+Return` newline).
- **Connect (`ConnectViews.swift`):** Compact **Harnesses** checklist card covering all four coding harnesses (**Pi**, **Codex**, **OpenCode**, **Claude Code**) with selective onboarding checkboxes (Claude Code marked launch-scoped), installed CLI versions, lazy non-blocking npm update pills (`↑ <latest>` click-to-copy), flush refresh button, and a single **Review & Onboard Selected (N)…** / **Review & Sync Selected (N)…** diff CTA (`preview_hash` verified). Selecting a row opens its focused harness detail card (version/update status, harness controls, inline copyable endpoint URL, `Load & Test API` / `Test model API` probe) above a collapsed **Alloy MCP Server** card (`Tools (13)` + `Configuration` / `Manual Snippet`, and `Verify MCP`).
- **HF Discover (`HFModelBrowserSheet.swift`):** Instant-focus search header, `Hide over-limit models` + `Installed` filters (`MLX` shown during search) + `Trending` / `Smallest` / `Largest` / `Downloads` sorting (local for recommendations, server-side for text search), quiet monochrome RAM-fit rows (`96×5pt` semantic bar + neutral caption), `Show in Models` / `Download`, and pinned configured-library footer.
- **Model Settings, Diagnostics, Template Inspector & Settings (`TweaksViews.swift`, `TemplatesViews.swift`, `ChromeViews.swift`):** Compact `elevatedCard` sections with hairline dividers, neutral `Palette.segmentThumb` sliding pickers, **Speculative Decoding** advisor (`Use Recommended Decoding`) alongside hardware-aware `Stage Recommended` presets, `Apply & Test` + unsaved-changes confirmation, read-only `Unsupported` row for Qwen4 KV quant, Diagnostics checklist hidden before a run and kept visible afterward, and unclipped 4-card Settings window with hardware-proportional Memory Limit (`Auto` / `Custom`), local-only auto-sync toggle, and `Apply & Reconnect` / `Reconnect`.

---

### Local oMLX authentication

Alloy provisions a 256-bit API key with the `alloy_` prefix for unconfigured loopback servers. The app and CLI revoke the old bypass marked by `.alloy-auto-loopback-auth`. Provisioning writes `settings.json` atomically with mode `0600`, requires a key for inference, and narrows wildcard CORS while preserving explicit origins. Existing user keys, subkeys, and `OMLX_API_KEY` take precedence over provisioning. Models tries the saved key before restarting a running server. Connect flags stale Pi and OpenCode credentials without displaying the keys in configuration previews.

## 5. Automated Testing Matrix

- **Swift Testing (`swift test`):** 60 tests in 2 suites (`Alloy Core & UI Logic Tests` and `Chat harnesses`, covering hardware-proportional memory limits, direct `omlx serve` launch arguments, loopback admin auth recovery, `trust_remote_code` detection, selective onboarding defaults & CLI update decoding, `CatalogDrift` decoding, `MemoryRingMath`, reversible Move-to-Trash filtering, port clamping/safe socket check, TCC protected-folder detection, and isolated multi-turn harness runners; the live 4-CLI integration test is opt-in via `ALLOY_LIVE_MULTITURN_TEST=1`).
- **Live macOS Accessibility E2E (`swift scripts/ui_e2e_test.swift`):** 13 live UI steps against `/Applications/Alloy.app` (or `ALLOY_UI_TEST_APP`; exits `0` without UI assertions if macOS Accessibility permission is absent).
- **Python, Integrations & MCP Stdio (`uv run python -m unittest discover -s tests -v`):** 35 test methods across 5 test modules (`test_configuration_preview`, `test_integrations`, `test_mcp`, `test_studio_onboarding`, `test_suite`) covering direct serving, loopback auth guards, `preview_hash` preconditions, live local discovery, managed-ID pruning with bounded backups, selective harness onboarding, CLI update checking, all coding harnesses, live oMLX endpoints, and all 13 JSON-RPC 2.0 stdio MCP tools.
