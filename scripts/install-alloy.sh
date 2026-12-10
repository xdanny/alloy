#!/usr/bin/env bash
# Clean one-command Apple Silicon installer for the `alloy` CLI, 13-tool MCP server, and shared ~/.omlx/models setup.
# Works both from a local git clone (`./scripts/install-alloy.sh`) and piped directly from GitHub:
#   curl -fsSL https://raw.githubusercontent.com/xdanny/alloy/main/scripts/install-alloy.sh | bash
set -euo pipefail

REPO_URL="${ALLOY_REPO_URL:-https://github.com/xdanny/alloy.git}"
DEFAULT_INSTALL_ROOT="${ALLOY_HOME:-$HOME/.local/share/alloy}"
INSTALL_CLI=true

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-cli) INSTALL_CLI=false ;;
        -h|--help)
            cat <<'USAGE'
Usage: install-alloy.sh [--no-cli]

Installs the `alloy` CLI and stdio MCP server via uv, prepares ~/.omlx/models,
and initializes a loopback API key in ~/.omlx/settings.json if none is configured.
USAGE
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "Error: Alloy requires macOS on Apple Silicon (arm64)." >&2
    exit 1
fi

if ! command -v uv >/dev/null 2>&1; then
    echo "Installing uv (Python package manager)…"
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$PATH"
fi

# Determine whether we are already inside a valid checkout or running standalone via curl | bash
SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
REPO_DIR=""
if [[ -n "$SCRIPT_SOURCE" && -f "$SCRIPT_SOURCE" ]]; then
    CANDIDATE="$(cd -- "$(dirname -- "$SCRIPT_SOURCE")/.." && pwd)"
    if [[ -f "$CANDIDATE/locks/manifest.json" && -f "$CANDIDATE/pyproject.toml" ]]; then
        REPO_DIR="$CANDIDATE"
    fi
fi

if [[ -z "$REPO_DIR" ]]; then
    REPO_DIR="$DEFAULT_INSTALL_ROOT"
    mkdir -p "$(dirname "$REPO_DIR")"
    if [[ -d "$REPO_DIR/.git" ]]; then
        echo "Updating Alloy checkout at ${REPO_DIR}..."
        git -C "$REPO_DIR" pull --ff-only
    else
        echo "Cloning Alloy into ${REPO_DIR}..."
        TMP_CLONE="$(mktemp -d "${TMPDIR:-/tmp}/alloy-clone.XXXXXX")"
        git clone --depth 1 "$REPO_URL" "$TMP_CLONE"
        rm -rf "$REPO_DIR"
        mv "$TMP_CLONE" "$REPO_DIR"
    fi
fi

echo "1/3 Preparing Python environment..."
(cd "$REPO_DIR" && uv sync)
"$REPO_DIR/.venv/bin/python" -c '
import json, pathlib, tempfile
from alloy import cli, diagnostics, harnesses, mcp_server, omlx, onboarding, plan, profiles, skill, studio
import bench.serving.api

manifest = json.loads((omlx.ROOT / "locks" / "manifest.json").read_text(encoding="utf-8"))
with tempfile.TemporaryDirectory(prefix="alloy-cfg-check-") as tmp:
    profiles.apply_offline(manifest, base_path=pathlib.Path(tmp), model_profile="64gb", server_profile="codex-64gb")
'

if [[ "$INSTALL_CLI" == true ]]; then
    echo "2/3 Installing global alloy CLI via uv tool..."
    if ! uv tool install --force --editable "$REPO_DIR"; then
        echo "Warning: global alloy CLI install failed (run via: uv --project \"${REPO_DIR}\" run alloy)." >&2
    fi
else
    echo "2/3 Skipping global CLI install (--no-cli)."
fi

echo "3/3 Preparing shared oMLX config & reconciling harness keys..."
ALLOY_REPO_DIR="$REPO_DIR" "$REPO_DIR/.venv/bin/python" -c '
import json, os, pathlib
from alloy import harnesses, omlx

base = omlx.resolve_base_path()
(base / "models").mkdir(parents=True, exist_ok=True)
(base / "drafts").mkdir(parents=True, exist_ok=True)
omlx.ensure_loopback_auth(base, "127.0.0.1", dict(os.environ))
manifest = json.loads((pathlib.Path(os.environ["ALLOY_REPO_DIR"]) / "locks" / "manifest.json").read_text(encoding="utf-8"))
synced = harnesses.reconcile_loopback_auth(manifest, omlx.resolve_base_url(base_path=base))
if synced:
    print("  Synced oMLX API key to:", ", ".join(synced))
' || true

echo ""
echo "Alloy is installed!"
echo "  Model library:  ~/.omlx/models"
echo "  CLI / MCP:      alloy serve   |   alloy sync --dry-run   |   alloy mcp"
echo "  macOS GUI:      use upstream oMLX.app (https://github.com/jundot/omlx/releases)"
