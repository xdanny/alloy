#!/usr/bin/env bash
set -euo pipefail

dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd -- "$dir/../.." && pwd)"
cd "$dir"

rebuild=false
install_app=false
build_dmg=false
install_dir=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --rebuild) rebuild=true ;;
        --install) install_app=true ;;
        --dmg) build_dmg=true ;;
        --install-dir)
            install_dir="${2:-}"
            shift
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: build-app.sh [--rebuild] [--install] [--install-dir DIR] [--dmg]

  --rebuild           Force a clean Swift release build
  --install           Install Alloy.app into /Applications (or ~/Applications if not writable)
  --install-dir DIR   Custom target Applications directory for --install
  --dmg               Package a drag-to-Applications .build/Alloy.dmg for distribution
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

app_bundle="$dir/.build/Alloy.app"
if [[ "$rebuild" == true || ! -d "$app_bundle" ]]; then
    sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
    sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
    swift build -c release \
        --sdk "$sdk_path" \
        -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker "$sdk_version"
    bin_path="$(swift build -c release --show-bin-path)"
    exe="$bin_path/Alloy"
    res_bundle="$bin_path/Alloy_Alloy.bundle"

    rm -rf "$app_bundle"
    mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources"
    cp "$exe" "$app_bundle/Contents/MacOS/Alloy"
    cp "$dir/Info.plist" "$app_bundle/Contents/Info.plist"
    if [[ -d "$res_bundle" ]]; then
        cp -R "$res_bundle" "$app_bundle/Contents/Resources/"
    fi

    # Stamp the runtime path into the built bundle Info.plist so /Applications/Alloy.app
    # finds the local bridge/venv automatically without ever hardcoding user paths in git.
    runtime_repo="${ALLOY_RUNTIME_REPO:-$repo_root}"
    if [[ -x /usr/libexec/PlistBuddy ]]; then
        /usr/libexec/PlistBuddy -c "Delete :AlloyRepoPath" "$app_bundle/Contents/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :AlloyRepoPath string $runtime_repo" "$app_bundle/Contents/Info.plist"
    fi

    # Render native macOS .icns icon using built-in AppIconRenderer
    iconset="$dir/.build/AppIcon.iconset"
    rm -rf "$iconset"
    if "$exe" --render-icon "$iconset" 2>/dev/null && command -v iconutil >/dev/null; then
        iconutil -c icns "$iconset" -o "$app_bundle/Contents/Resources/AppIcon.icns" || true
    fi
    rm -rf "$iconset"

    codesign --force --deep --sign - "$app_bundle" >/dev/null 2>&1 || true
    echo "Built $app_bundle (linked SDK $sdk_version)"
fi

if [[ "$install_app" == true ]]; then
    if [[ -z "$install_dir" ]]; then
        if [[ -w /Applications ]]; then
            install_dir="/Applications"
        else
            install_dir="$HOME/Applications"
            mkdir -p "$install_dir"
        fi
    fi
    target_app="$install_dir/Alloy.app"
    pkill -x Alloy 2>/dev/null || true
    pkill -x CodexMLXStudio 2>/dev/null || true
    sleep 0.3
    rm -rf "$target_app"
    ditto "$app_bundle" "$target_app"
    xattr -dr com.apple.quarantine "$target_app" 2>/dev/null || true
    codesign --force --deep --sign - "$target_app" >/dev/null 2>&1 || true
    touch "$target_app" "$target_app/Contents/Info.plist" "$target_app/Contents/Resources/AppIcon.icns" 2>/dev/null || true
    lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [[ -x "$lsregister" ]]; then
        "$lsregister" -f "$target_app" >/dev/null 2>&1 || true
    fi
    echo "Installed $target_app"
fi

if [[ "$build_dmg" == true ]]; then
    dmg_path="$dir/.build/Alloy.dmg"
    stage_dir="$dir/.build/dmg-stage"
    rm -rf "$stage_dir" "$dmg_path"
    mkdir -p "$stage_dir"
    ditto "$app_bundle" "$stage_dir/Alloy.app"
    # Strip machine-specific AlloyRepoPath from distributable DMG bundle
    if [[ -x /usr/libexec/PlistBuddy ]]; then
        /usr/libexec/PlistBuddy -c "Delete :AlloyRepoPath" "$stage_dir/Alloy.app/Contents/Info.plist" 2>/dev/null || true
        codesign --force --deep --sign - "$stage_dir/Alloy.app" >/dev/null 2>&1 || true
    fi
    ln -s /Applications "$stage_dir/Applications"
    hdiutil create -volname "Alloy" -srcfolder "$stage_dir" -ov -format UDZO "$dmg_path" >/dev/null
    rm -rf "$stage_dir"
    echo "Packaged $dmg_path"
fi
