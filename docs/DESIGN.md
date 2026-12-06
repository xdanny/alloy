# Alloy Design Document — "Machined Copper & Silicon"

**Status:** Active specification for `Alloy.app` (native macOS 27.2 SwiftUI app)  
**Benchmarks:** T3 Code / T3 Chat · LM Studio · Raycast · Linear · OrbStack  
**Platform:** macOS 26/27 Liquid Glass primary (`sdk 27.2`), clean macOS 15 fallback (`minos 15.0`).

---

## 1. Design Thesis & Benchmarks

Earlier Alloy iterations achieved functional clarity (3 destinations, one model selection, zero conflicting buttons), but remained visually **dull** — flat monochrome `#292929` boxes on a `#1E1E1E` canvas using generic macOS system blue (`#007AFF`), stock AppKit segmented pickers, and prose paragraphs where live hardware instruments belong.

Alloy is a **precision Apple Silicon inference instrument** built for AI-native developers who run local models immediately in coding harnesses (**T3 Code**, **Pi**, **Codex CLI**, **OpenCode**, **Claude Code**) and expose local MLX controls via **MCP**.

| Reference App | Signature Craft Pattern Adopted in Alloy |
|---|---|
| **T3 Code / T3 Chat** | Trailing tinted user bubbles, open editorial assistant prose on the canvas, collapsible single-line reasoning blocks, syntax-colored code blocks, and an inviting 2×2 prompt deck right inside the empty Chat canvas. |
| **LM Studio** | Hardware-first memory truthfulness: separate unified RAM budget from disk/PLE offload, per-row visual RAM-fit bars in Discover, clear quant/architecture stamps, and live per-model processing telemetry. |
| **Linear** | Restrained high-contrast surface elevation (top-lit specular 1px borders in Dark Mode, crisp white cards on warm alabaster in Light Mode), dimmed inactive navigation, left-edge active rails, and zero visual clutter. |
| **Raycast** | Tactile `EmblemBadge` icon squircles, frameless instant-focus modal search, keyboard-first navigation (`⌘K`, `⌘1–3`, `⌘⇧A`, `⌘↩`, `↑/↓`), and visible shortcut caps. |
| **OrbStack** | Clear separation of identity mark, selection fill, and live running state dot, plus a pinned live hardware gauge in the sidebar footer. |

---

## 2. Core Principles (Non-Negotiable)

1. **Three destinations only:** `Models` (`⌘1`), `Chat` (`⌘2`), and `Connect` (`⌘3`). Tuning, prompt template parity, and diagnostics live in secondary sheets.
2. **One workspace model selection:** Selecting a model in the sidebar targets that model across Models, Chat, and Connect without silently changing the server default.
3. **Make Apple Silicon memory Alloy's visual signature:** Within 5 seconds on Models, the user sees the active model's live RAM, remaining server budget under the memory guard, and separate PLE SSD offload footprint — never conflating disk bytes with unified RAM.
4. **Liquid Glass strictly on chrome:** Reserve macOS 26/27 `.glassEffect` / `GlassEffectContainer` for floating chrome (toolbar status & server controls, floating Chat composer, `⌘K` palette, toasts). Content panels use machined solid surfaces with 1-physical-pixel `strokeBorder` hairlines.
5. **Truthful, verifiable integrations:** Every harness setup shows an exact diff before writing (with `.bak` backups), preserves unrelated settings (`usageAccess`, existing defaults), and supports live endpoint + MCP stdio verification.
6. **Testable by design:** Every interactive control, navigation row, metric tile, and sheet carries a deterministic `.accessibilityIdentifier` from `AccessibilityID`.

---

## 3. Color, Surface & Atmospheric System

Alloy replaces generic system blue with a **Machined Copper & Silicon** palette honoring the name *Alloy*, with dedicated telemetry colors and verified `≥ 4.5:1` contrast for small text in both Light and Dark appearances:

| Role | Light Mode | Dark Mode | Usage |
|---|---|---|---|
| **Canvas** (`Palette.surface`) | `#F6F5F2` (Warm Aluminum) | `#14161A` (Deep Graphite) | Main detail backdrop |
| **Sidebar** (`Palette.sidebarTint`) | `#EFEEEA` | `#101216` | Left navigation rail |
| **Raised Panel** (`Palette.cardFill`) | `#FFFFFF` + soft ambient shadow | `#1D2027` + top-lit specular rim | Primary cards & cockpit |
| **Elevated Sub-Card** (`Palette.cardElevated`) | `#F9FAFB` | `#242831` | Starter cards, harness tiles, hover states |
| **Recessed Well** (`Palette.codeSurface`) | `#EEF1F5` | `#0D0F13` | Code blocks, metric wells, segmented tracks |
| **Primary / Secondary Ink** | `#1C1F24` / `#525C64` | `#F1F1F0` / `#A9B4C0` | High-contrast labels & prose |
| **Alloy Copper** (`Palette.copper`) | `#B8522A` (white text) | `#F3A47C` (`#1F120B` text) | Brand mark, primary CTA, active rail, hero halo |
| **Silicon Teal** (`Palette.compute`) | `#007A74` | `#5EEAD4` | Active model RAM, prefill/decode telemetry |
| **PLE Violet** (`Palette.thinking`) | `#6849A0` | `#B6A3F4` | PLE SSD offload, DFlash2, thinking levels & reasoning |
| **Phosphor Emerald** (`Palette.live`) | `#13794B` | `#5EE39A` | Loaded state, verified checks, KV cache hits |
| **Thermal Amber** (`Palette.offload`) | `#B45309` | `#F5B952` | Tight fit, near-limit warnings |

### Atmospheric Depth
- **Hero Halo:** One subtle 180 pt `RadialGradient` in `Palette.copper` (or `Palette.live` when hot-loaded) behind the Models memory ring at `6%` opacity in Light Mode and `12%` in Dark Mode.
- **Hairlines & Corners:** `14 pt` continuous panel radii, `8 pt` control radii, `1 / displayScale` physical `strokeBorder` hairlines (strengthening automatically when **Increase Contrast** is enabled).
- **Motion:** `.smooth(duration: 0.22)` / `.snappy(duration: 0.18)` transitions and `.contentTransition(.numericText())` on all live counters — all gated on `@Environment(\.accessibilityReduceMotion)`.

---

## 4. Screen Specifications

### 4.1 Sidebar & Unified Toolbar (`RootView.swift`)
- **236 pt** `NavigationSplitView` sidebar.
- **Header:** 24 pt Alloy Copper gauge emblem + **`Alloy`** wordmark + detected Apple Silicon host RAM (`64 GB`).
- **Top Navigation Rail:** `Models` (`⌘1`), `Chat` (`⌘2`), `Connect` (`⌘3`) directly beneath the header with Alloy Copper active tint and hover shortcut hints.
- **Model Library (`44 pt` rows):** Neutral surface fill on selected workspace model with left Alloy Copper bar, live emerald dot for loaded state, alias + tabular GiB on line 1, architecture/quant micro-tags (`Qwen4 · oQ6e`) + `★ Default` on line 2.
- **Footer Hardware Gauge:** Pinned 28 pt live **Unified Memory Ring** showing total server loaded model memory vs. server guard (`29.3 / 48 GiB · Model budget`).
- **macOS 27.2 Toolbar:** Grouped native Liquid Glass `StatusPillButton` + `ServerControlButton`; `.navigationTitle` synced deterministically to `app.destination` and `app.selectedModel`.

### 4.2 Models Stage (`ServeViews.swift`)
A single commanding **Cockpit Layout** (`maxWidth: 820`) eliminating dead canvas voids:
1. **Hero Cockpit Panel:**
   - **Left:** `40×40` `EmblemBadge` (quant stamp `oQ6e` / `4bit`), `26 pt` model title, copyable checkpoint slug, detected Apple Silicon chip + physical RAM, optimal-settings status line, and **state-driven primary action**:
     - Unloaded → **`Load Model`** / **`Load with Suggested Settings`** (Copper primary CTA).
     - Loaded & outdated → **`Apply Suggested Settings & Reload`**.
     - Loaded & optimal → **`Open in Chat`** (Copper primary CTA) + secondary `Model Settings…` + `•••` overflow menu.
   - **Right:** **104 pt Unified Memory Ring** (`34 pt` monospaced reading, e.g. `29.3 GiB` used / `18.7 GiB free` under `48 GiB` guard) with soft Copper/Emerald radial glow.
   - **Checkpoint Breakdown Strip:** Separate segmented bar showing full checkpoint size split into **RAM estimate** (Teal) vs. **PLE SSD offload** (Violet) — never mixing SSD bytes into the RAM budget.
   - **Quick-Jump Harness Strip (when loaded):** Compact 5-client dock (**T3 Code**, **Pi**, **Codex**, **OpenCode**, **Claude Code**) that opens Connect directly to that harness and model.
2. **Hardware Telemetry & Capabilities Panel:**
   - **3 Capability Tiles:** Context (`1M`), Speculative (`DFlash2 · Q4`), Reasoning (`5 levels`).
   - **4 Recessed `InstrumentTile`s:** `Decode`, `8K Prefill`, `Warm TTFT`, `Tool Call` + `LiveTelemetrySparkline` (gradient area fill + ghost baseline when unmeasured) + **`Run Speed Check`** & **`Diagnostics >`**.

### 4.3 Chat Studio (`PlaygroundViews.swift`)
- **Minimal Top Ribbon:** Hollow/filled live status dot + model alias + quant/context chip on the left; bordered `Run Sample`, `Inspect Prompt…`, and `New Chat` on the right.
- **Empty State 2×2 Starter Deck:** Model crest emblem + 4 tactile `72 pt` cards with distinct colored SF Symbols and 1-line subtitles (*Write a Python LRU cache*, *Check tool-call JSON*, *Compare cold & warm cache*, *Try Codex Responses endpoint*). Clicking runs or stages cleanly; grid vanishes after first message.
- **Transcript (`maxWidth: 740`):**
  - Trailing Copper-tinted user bubble (collapsing >12-line prompts cleanly).
  - Open editorial assistant prose with **Violet collapsible reasoning disclosure** (`Thought for X.Xs`), **real syntax-highlighted `SyntaxCodeBlock`** (Violet keywords, Teal strings, Copper literals/types, Slate comments for Swift, Python, Rust, TypeScript, JSON, TOML, Shell) with language bar & Copy button, and per-reply telemetry footer (`First output · Decode tok/s · tokens · % KV cached`).
- **Floating Liquid Glass Composer:** Anchored via `.safeAreaInset(edge: .bottom)` + `.softBottomScrollEdge()`, tactile **Thinking** & **Options** pills, `⌘↩` shortcut, and integrated circular Send / `Load & Send` / red Stop orb.

### 4.4 Connect & Interactive MCP Studio (`ConnectViews.swift`)
- **5 Tactile 48 pt Harness Identity Tiles:** `T3 Code` (*via Pi*), `Pi`, `Codex`, `OpenCode`, `Claude Code` with custom `EmblemBadge`s and live status dots.
- **Two-Part Readiness Strip:** `Model Endpoint` (`Configured` / `Endpoint tested`) + `Alloy MCP` (`Registered` / `Stdio verified · 9 tools`).
- **Client Setup Card:** Sliding Violet `TactileSegmentedControl` for Thinking Level, compact `.switch` toggle for opt-in default, primary Copper **`Configure …`** / **`Launch …`** CTA, bordered **`Test Endpoint`**, and syntax-highlighted `ConfigureDiffSheet` with line numbers & `+`/`−` gutter.
- **Interactive Alloy MCP Tool Explorer:** Live expandable **`Inspect tools (9)`** explorer listing all 9 stdio tools with descriptions, `inputSchema`, and a live **`Run alloy_status`** test button showing elapsed milliseconds + syntax-highlighted JSON output.

### 4.5 Hugging Face Discover Sheet (`HFModelBrowserSheet.swift`)
- **`820 × 540 pt`** modal with instant-focus Raycast-style search header and interactive filter chips (`Fits my Mac`, `MLX`, `Installed`).
- **Aligned `62 pt` Rows:** `34×34` quant `EmblemBadge` (`oQ6e`, `oQ4e`, `4bit`), bold model name + publisher/params, **96×5 pt visual RAM-fit bar** (`35.8 / 48 GiB RAM est. · Tight` + `57.8 GiB on disk` underneath; dashed track for `Fit unknown`; `Near limit` for 94–100%; `Over limit` >100%), and stable trailing action (`Show in Models` / `Download` / inline progress).
- **Loading State:** 4 row-shaped shimmer placeholders (static under Reduce Motion).

---

## 5. Automated Testing Matrix

Every layer of Alloy is verified by automated tests runnable from one command:

| Layer | Suite | Coverage |
|---|---|---|
| **Core & SwiftUI Logic** | `apps/CodexMLXStudio/Tests/CodexMLXStudioTests/` (`swift test`) | Formatters, RateCalculator, ModelSettingsPatch, ExperimentRanking, SuggestedSpec hardware math, PLE RAM vs disk display, HF fit & manifest repo matching, Markdown & syntax highlighter, Connect line-diff engine, first-run RAM profile detection, model isolation invariants. |
| **Live macOS UI E2E** | `scripts/ui_e2e_test.swift` | Launches real `Alloy.app` (SDK 27.2), drives macOS Accessibility (`AXUIElement`) + shortcuts (`⌘1–3`, `⌘K`, `⌘⇧A`, `Esc`), verifies window title/destination sync, sidebar model switch without server-default mutation, HF Discover local-model `Show in Models`, Connect harness tabs + live MCP verify, and zero crashes/overflows. |
| **Harness Integrations** | `tests/test_integrations.py` | Dry-run vs real write parity, `.bak` backups, idempotency, preserving `usageAccess` / `MiniMax-M2.7` / `gpt-6.2-sol`, TOML quoted/indented tables, launch command generation, and live oMLX endpoint health/status. |
| **MCP Stdio Protocol** | `tests/test_mcp.py` | Spawns real `uv run alloy mcp` JSON-RPC 2.0 server, tests `initialize`, `tools/list`, all 9 tools end-to-end, PLE-aware HF filtering, unknown-model safety refusal, malformed JSON recovery, and `studio verify-mcp` exit codes. |
