# Alloy.app design

Alloy.app v0.3.0 build 8 connects coding harnesses to oMLX and tests local models through the API or an isolated CLI session. The app targets macOS 15.0 and uses Liquid Glass on supported macOS 26+ systems.

---

## 1. Visual hierarchy

Alloy uses neutral surfaces, compact controls, and status colors with specific meanings.

- **No neon colors.** Never use electric cyan, neon mint, glowing lavender, or saturated rainbow pills.
- **No AI textures or glows.** Never paint ambient `RadialGradient` halos behind icons, colored corner glows on cards, `AngularGradient` neon rings, or glowing drop shadows under status dots.
- **Predominantly neutral monochrome.** Use typography, spacing, and hairline borders to show which controls belong together.
- **Semantic color strictly with meaning.** Muted natural green (`#1F883D` / `#3FB950`) is reserved for live running/loaded/verified status dots and pass states; muted amber for tight memory warnings; muted red for errors and destructive actions.
- **High-contrast monochrome primary actions.** Primary buttons use crisp inverted ink (`#18181B` fill / `#FFFFFF` ink in Light Mode; `#F4F4F5` fill / `#111113` ink in Dark Mode), matching T3 Code and Linear.

---

## 2. Core Principles

1. Open on **Connect** (`⌘1`). **Chat** (`⌘2`) is the second destination.
2. Share one model selection across both screens. Only the explicit **Set as Server Default** action changes the oMLX default.
3. Show live model memory in the sidebar footer against the oMLX RAM cap.
4. Use glass on floating controls, the command palette, toasts, and **Jump to latest**. Use flat outlined surfaces for cards and the Chat composer.
5. Give primary controls deterministic accessibility identifiers and verify them at a 940×640 minimum window size.

---

## 3. Color & Surface System

| Role | Light Mode | Dark Mode | Usage |
|---|---|---|---|
| **Canvas** (`Palette.surface`) | `#F7F7F8` | `#111214` | Main detail backdrop |
| **Sidebar** (`Palette.sidebarTint`) | `#F1F1F3` | `#0D0E10` | Left navigation rail |
| **Card Surface** (`Palette.cardFill`) | `#FFFFFF` | `#18191C` | Primary panels & sheets |
| **Elevated Control** (`Palette.cardElevated`) | `#F4F4F6` | `#23252A` | Active segmented pills, hover states, bubbles |
| **Recessed Well** (`Palette.codeSurface`) | `#F2F3F5` | `#121316` | Code blocks and segmented tracks |
| **Primary / Secondary / Muted Ink** | `#18181B` / `#52525B` / `#63636B` | `#F4F4F5` / `#A1A1AA` / `#868690` | Crisp editorial hierarchy (`#71717A` for syntax comments) |
| **Primary Action** (`Palette.accent` / `onAccent`) | `#18181B` / `#FFFFFF` | `#F4F4F5` / `#111113` | Primary buttons and active controls |
| **Control Accent** (`Palette.compute`) | `#3B5B8A` | `#7C9AC4` | Muted steel blue for RAM usage and controls |
| **Secondary Split** (`Palette.thinking`) | `#6B7280` | `#8E95A2` | Neutral slate for reasoning disclosure |
| **Live / Healthy** (`Palette.live`) | `#1F883D` | `#3FB950` | Loaded and ready status dots and pass states |
| **Warning / Tight** (`Palette.offload`) | `#9A6700` | `#D29922` | RAM near the limit |
| **Error / Destructive** (`Palette.Status.bad`) | `#CF222E` | `#F85149` | Errors, stop actions, destructive confirmations |

---

## 4. Screens and controls

- **Connect** shows Pi, Codex, OpenCode, and Claude Code with CLI versions and copyable update commands. The review button previews onboarding or sync changes for selected harnesses. Alloy verifies the `preview_hash` before writing. Claude Code uses launch-scoped configuration. The selected harness card provides a copyable endpoint, launch controls, and an API probe. Expand **Alloy MCP Server** to see all 13 tools, the configuration snippet, and **Verify MCP**.
- **Chat** offers **Direct**, **Pi**, **Codex**, **OpenCode**, and **Claude**. CLI executors use isolated, read-only multi-turn sessions in scratch or a chosen workspace. Chat keeps coding starters, Copy and Retry, reasoning disclosure, syntax-highlighted Markdown, and a floating composer. **Compare Harnesses…** runs the same prompt through selected executors in sequence. **Inspect Rendered Prompt** opens Template Inspector with the selected model and the current conversation. Use `⇧⌘M` to switch models, `Return` or `⌘↩` to send, and `Shift+Return` for a new line.
- **Sidebar** places the two destinations above **Models** and a loaded count. At 236–280 pt wide, each row has a selection button and a separate **Load** or **Unload** button with its own progress indicator. The footer reads `oMLX RAM X / Y GiB`.
- **Toolbar and menus** expose the Command Palette (`⌘K`), **Open oMLX** (`⇧⌘O`), and live server status. **Open oMLX** launches the installed app or opens the connected server’s `/admin` page. The status popover offers local server controls, the OpenAI base URL, and Settings. The menu bar extra also shows loaded models with quick unload.
- **Recovery banner** appears above either screen when oMLX requires a key, the server is offline, or the selected model failed to load. For a `trust_remote_code` refusal, it lists up to six top-level Python files and offers **Reveal in Finder** and a confirmed **Enable Trust Remote Code & Load**. Other model load errors can be dismissed.
- **Settings (`⌘,`)** uses two cards. **oMLX Connection** has Host, Port, API Key (Keychain), **Apply & Reconnect**, and **Open oMLX**. **Harnesses & Workspace** has Default Terminal, Default Project Directory, Alloy Bridge Path, and an auto-sync toggle for connected local harnesses. With auto-sync enabled, Alloy refreshes connected harness catalogs when it observes a catalog change on loopback.

The oMLX app and web admin handle downloads and server tuning. The Alloy CLI and 13-tool stdio MCP server retain their full workflows.

### Local oMLX authentication

Alloy provisions a 256-bit API key with the `alloy_` prefix for unconfigured loopback servers. The app and CLI revoke the old bypass marked by `.alloy-auto-loopback-auth`. Provisioning writes `settings.json` atomically with mode `0600`, requires a key for inference, and narrows wildcard CORS while preserving explicit origins. Existing user keys, subkeys, and `OMLX_API_KEY` take precedence over provisioning. The recovery action tries the saved key before restarting a running server. Connect flags stale Pi and OpenCode credentials without displaying the keys in configuration previews.

## 5. Verification

| Command | Coverage |
|---|---|
| `swift test --package-path apps/Alloy` | 56 tests in two suites covering navigation, Open oMLX target selection, accessibility IDs, connection and auth, oMLX model interface compatibility, onboarding, and isolated harness sessions. Set `ALLOY_LIVE_MULTITURN_TEST=1` to exercise all four installed CLIs against live oMLX. |
| `swift scripts/ui_e2e_test.swift` | Nine live macOS Accessibility steps covering launch, both screens, sidebar actions, keyboard navigation, Settings, server default isolation, and minimum window geometry. Requires Accessibility access (exit 77 when unavailable) and a running oMLX server with a model in its catalog. Use `ALLOY_UI_TEST_APP` to point to a staged build and `ALLOY_UI_TEST_OMLX_URL` to match a nondefault endpoint. |
| `uv run python -m unittest discover -s tests -v` | 36 tests covering serving, auth, harness integration and configuration, and all 13 stdio MCP tools. |
| `uv run python scripts/export_results.py --check` | Verifies the published benchmark results. |
