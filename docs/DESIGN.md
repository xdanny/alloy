# Alloy Design Document — Clean Native macOS Pro Interface

**Status:** Active specification for `Alloy.app` (native macOS 27.2 SwiftUI app)  
**Benchmarks:** T3 Code · Linear · OrbStack · Raycast · LM Studio  
**Platform:** macOS 26/27 Liquid Glass on floating chrome (`sdk 27.2`), clean macOS 15 fallback (`minos 15.0`).

---

## 1. Design Philosophy: Quiet Craft, Zero AI Clutter

Alloy is a precision local MLX workbench for Apple Silicon developers. It follows **macOS Pro / Linear / T3 Code / OrbStack restraint**:

- **No neon colors.** Never use electric cyan, neon mint, glowing lavender, or saturated rainbow pills.
- **No AI textures or glows.** Never paint ambient `RadialGradient` halos behind icons, colored corner glows on cards, `AngularGradient` neon rings, or glowing drop shadows under status dots.
- **92% crisp neutral monochrome.** Hierarchy comes from typography, spacing, hairline borders, and disciplined surface steps — not color soup.
- **Semantic color strictly with meaning.** Muted natural green (`#1F883D` / `#3FB950`) is reserved for live running/loaded/verified status dots and pass states; muted amber for tight memory warnings; muted red for errors and destructive actions.
- **High-contrast monochrome primary actions.** Primary buttons use crisp inverted ink (`#18181B` fill / `#FFFFFF` ink in Light Mode; `#F4F4F5` fill / `#111113` ink in Dark Mode), matching T3 Code and Linear.

---

## 2. Core Principles

1. **Three destinations only:** `Models` (`⌘1`), `Chat` (`⌘2`), and `Connect` (`⌘3`). Tuning, prompt inspection, and diagnostics live in secondary sheets that share the exact same card and control system.
2. **One workspace model selection:** Selecting a model in the sidebar targets that model across Models, Chat, and Connect without silently changing the server default.
3. **Truthful Apple Silicon memory telemetry:** Separate live unified RAM budget from PLE SSD offload bytes everywhere, and keep hero and sidebar budget numbers mathematically synchronized.
4. **Liquid Glass strictly on chrome:** Reserve macOS 26/27 `.glassEffect` / `GlassEffectContainer` for floating chrome (toolbar status & server controls, floating Chat composer, `⌘K` palette, toasts). Content panels use flat elevated surfaces with crisp `1 / displayScale` hairline borders.
5. **100% consistency across every sheet and submenu:** Every secondary sheet (`Model Settings`, `HF Discover`, `Diagnostics`, `Template Inspector`, `Settings ⌘,`) uses the exact same `elevatedCard`, neutral `TactileSegmentedControl`, button styles, and pinned footers — no stock blue AppKit segmented controls or mismatched grouped forms.
6. **Testable by design:** Every interactive control, navigation item, metric tile, and sheet carries a deterministic `AccessibilityID`.

---

## 3. Color & Surface System

| Role | Light Mode | Dark Mode | Usage |
|---|---|---|---|
| **Canvas** (`Palette.surface`) | `#F7F7F8` | `#111214` | Main detail backdrop |
| **Sidebar** (`Palette.sidebarTint`) | `#F1F1F3` | `#0D0E10` | Left navigation rail |
| **Card Surface** (`Palette.cardFill`) | `#FFFFFF` | `#18191C` | Primary panels & sheets |
| **Elevated Control** (`Palette.cardElevated`) | `#F4F4F6` | `#23252A` | Active segmented pills, hover states, bubbles |
| **Recessed Well** (`Palette.codeSurface`) | `#F2F3F5` | `#121316` | Code blocks, metric tiles, segmented tracks |
| **Primary / Secondary / Muted Ink** | `#18181B` / `#52525B` / `#71717A` | `#F4F4F5` / `#A1A1AA` / `#71717A` | Crisp editorial hierarchy |
| **Primary Action** (`Palette.accent` / `onAccent`) | `#18181B` / `#FFFFFF` | `#F4F4F5` / `#111113` | Primary CTA buttons, active filter chips |
| **Control Accent** (`Palette.compute`) | `#3B5B8A` | `#7C9AC4` | Muted steel blue for active RAM arc, sliders, switches |
| **Secondary Split** (`Palette.thinking`) | `#6B7280` | `#8E95A2` | Neutral slate for PLE SSD segment & reasoning disclosure |
| **Live / Healthy** (`Palette.live`) | `#1F883D` | `#3FB950` | Loaded/ready status dots, pass states, comfortable fit |
| **Warning / Tight** (`Palette.offload`) | `#9A6700` | `#D29922` | Near-limit warnings, tight fit bars |
| **Error / Destructive** (`Palette.Status.bad`) | `#CF222E` | `#F85149` | Errors, stop actions, destructive confirmations |

---

## 4. Screen & Submenu Specifications

- **Sidebar & Toolbar (`RootView.swift`):** Clean neutral rail (`Models`, `Chat`, `Connect`), structured 44 pt model rows with crisp left selection indicator and muted green loaded dot (no glow), pinned 28 pt live memory budget footer, and native macOS 27.2 Liquid Glass toolbar controls.
- **Models (`ServeViews.swift`):** Clean cockpit card (monochrome quant badge, title, copyable slug, state-driven monochrome primary CTA, synchronized 108 pt unified memory ring with flat solid arcs, monochrome + slate checkpoint footprint split bar, monochrome 5-harness quick-jump dock) + telemetry panel (clean monochrome capability pills, 4 dot-free typographic metric tiles, understated 60s decode sparkline).
- **Chat (`PlaygroundViews.swift`):** Clean top ribbon, halo-free 2×2 starter deck with monochrome icons, neutral trailing user bubbles, open editorial assistant prose, collapsible reasoning disclosure, muted editorial syntax highlighting (`SyntaxCodeBlock`), and floating Liquid Glass composer.
- **Connect (`ConnectViews.swift`):** 5 monochrome 48 pt harness tiles (`T3 Code`, `Pi`, `Codex`, `OpenCode`, `Claude Code`) with tiny semantic status dots, neutral `TactileSegmentedControl` thinking picker, diff-previewed setup sheet with line numbers, and interactive 9-tool Alloy MCP explorer.
- **HF Discover (`HFModelBrowserSheet.swift`):** Instant-focus search header, high-contrast inverted filter chips, monochrome quant badges, clean RAM-fit bars, `Show in Models` + reversible Trash delete, and pinned `~/.omlx/models` shared library footer.
- **Model Settings, Diagnostics, Template Inspector & Settings (`TweaksViews.swift`, `TemplatesViews.swift`, `ChromeViews.swift`):** Uniform card sections, neutral sliding `TactileSegmentedControl`s, muted steel-blue switches/sliders, explicit `Unlimited` Thinking Budget indicator, and clean pinned footers.

---

## 5. Automated Testing Matrix

- **Swift Testing (`swift test`):** 12 core & UI-logic suites.
- **Live macOS Accessibility E2E (`swift scripts/ui_e2e_test.swift`):** 9 live UI steps against `/Applications/Alloy.app` (SDK 27.2).
- **Python, Integrations & MCP Stdio (`uv run python -m unittest discover -s tests -v`):** 12 suites covering all 4 coding harnesses, live oMLX endpoints, and all 9 JSON-RPC 2.0 stdio MCP tools.
