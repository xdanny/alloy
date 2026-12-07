#!/usr/bin/env bash
# Clean one-command macOS installer for Alloy.app + alloy CLI + shared model library (~/.omlx/models).
# Works both from a local git clone (`./scripts/install-alloy.sh`) and piped directly from GitHub:
#   curl -fsSL https://raw.githubusercontent.com/xdanny/alloy/main/scripts/install-alloy.sh | bash
set -euo pipefail

REPO_URL="${ALLOY_REPO_URL:-https://github.com/xdanny/alloy.git}"
DEFAULT_INSTALL_ROOT="${ALLOY_HOME:-$HOME/.local/share/alloy}"
OPEN_AFTER=false
INSTALL_CLI=true

while [[ $# -gt 0 ]]; do
    case "$1" in
        --open) OPEN_AFTER=true ;;
        --no-cli) INSTALL_CLI=false ;;
        -h|--help)
            cat <<'USAGE'
Usage: install-alloy.sh [--open] [--no-cli]

Installs Alloy.app into /Applications (or ~/Applications), prepares the Python bridge
via uv, ensures ~/.omlx/models exists, and optionally installs the `alloy` CLI tool.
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

if ! command -v swift >/dev/null 2>&1; then
    echo "Error: Swift toolchain not found. Install Xcode Command Line Tools first:" >&2
    echo "  xcode-select --install" >&2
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
    if [[ -f "$CANDIDATE/locks/manifest.json" && -f "$CANDIDATE/apps/Alloy/Package.swift" ]]; then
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

echo "1/4 Preparing non-TCC runtime home & Python environment..."
RUNTIME_DIR="$REPO_DIR"
case "$REPO_DIR" in
    "$HOME/Documents/"*|"$HOME/Downloads/"*|"$HOME/Desktop/"*)
        # macOS TCC prompts whenever /Applications/Alloy.app reads inside Documents/Downloads/Desktop.
        # Mirror runtime assets into ~/.local/share/alloy so Alloy.app launches cleanly with zero folder prompts.
        RUNTIME_DIR="$DEFAULT_INSTALL_ROOT"
        mkdir -p "$RUNTIME_DIR"
        rsync -a --delete \
            --exclude='__pycache__/' \
            --exclude='*.pyc' \
            --include='/bench/***' \
            --include='/alloy/***' \
            --include='/locks/***' \
            --include='/profiles/***' \
            --include='/scripts/***' \
            --include='/pyproject.toml' \
            --include='/uv.lock' \
            --include='/LICENSE' \
            --include='/README.md' \
            --exclude='*' \
            "$REPO_DIR/" "$RUNTIME_DIR/"
        ;;
esac
(cd "$RUNTIME_DIR" && uv sync)
# Self-validate the staged runtime with its own interpreter before publishing Alloy.app
"$RUNTIME_DIR/.venv/bin/python" -c "import bench.serving.api, alloy.studio, alloy.mcp_server"
TMP_CFG_CHECK="$(mktemp -d "${TMPDIR:-/tmp}/alloy-cfg-check.XXXXXX")"
trap 'rm -rf "$TMP_CFG_CHECK"' EXIT
"$RUNTIME_DIR/.venv/bin/python" "$RUNTIME_DIR/scripts/configure-models.py" \
    --offline --base-path "$TMP_CFG_CHECK" --model-profile 64gb --server-profile codex-64gb >/dev/null
rm -rf "$TMP_CFG_CHECK"

if [[ "$INSTALL_CLI" == true ]]; then
    echo "2/4 Installing global alloy CLI via uv tool..."
    if ! uv tool install --force --editable "$RUNTIME_DIR"; then
        echo "Warning: global alloy CLI install failed (Alloy.app will still work via ${RUNTIME_DIR}/.venv)." >&2
    fi
else
    echo "2/4 Skipping global CLI install (--no-cli)."
fi

echo "3/4 Preparing shared model library at ~/.omlx/models..."
mkdir -p "$HOME/.omlx/models" "$HOME/.omlx/drafts"
"$RUNTIME_DIR/.venv/bin/python" -c 'import os, sys; from alloy.cli import _ensure_loopback_admin_auth; _ensure_loopback_admin_auth(sys.argv[1], "127.0.0.1", dict(os.environ))' "$HOME/.omlx" || true

echo "4/4 Building Alloy.app and installing to /Applications..."
ALLOY_RUNTIME_REPO="$RUNTIME_DIR" "$REPO_DIR/apps/Alloy/scripts/build-app.sh" --rebuild --install
if [[ "$RUNTIME_DIR" != "$REPO_DIR" ]]; then
    defaults write day.quotie.Alloy repoPath "$RUNTIME_DIR" 2>/dev/null || true
fi

INSTALLED_APP="/Applications/Alloy.app"
if [[ ! -d "$INSTALLED_APP" && -d "$HOME/Applications/Alloy.app" ]]; then
    INSTALLED_APP="$HOME/Applications/Alloy.app"
fi

echo ""
echo "Alloy is installed!"
echo "  App:            ${INSTALLED_APP}  (or open via Spotlight: Alloy)"
echo "  Model library:  ~/.omlx/models"
echo "  CLI / MCP:      alloy gui   |   alloy mcp   |   uv --project \"$REPO_DIR\" run alloy"

if [[ "$OPEN_AFTER" == true ]]; then
    open -a "$INSTALLED_APP"
fi
