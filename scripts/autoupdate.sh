#!/usr/bin/env bash
# Discord Phoenix for macOS - automatic updater.
# Checks Discord's latest Phoenix manifest and only re-patches when a newer build is out.
set -euo pipefail

REPO="${PHOENIX_PATCHER_REPO:-aldikosh23/DiscordPhoenixPatcher-macOS}"
APP_PATH="${PHOENIX_APP_PATH:-/Applications/Discord Development.app}"
CACHE_DIR="${PHOENIX_CACHE_DIR:-$HOME/Library/Caches/discord-phoenix-autoupdate}"

CHECK_ONLY=0
FORCE=0
QUIET=0
RELAUNCH=1
EXTRA_ARGS=""

usage() {
    cat <<'EOF'
Discord Phoenix auto-updater for macOS

Usage: autoupdate.sh [options]

Options:
  --check           Only report installed/latest versions; do not patch.
  --force, -f       Patch even if the installed version is already the latest.
  --quiet, -q       Suppress human-readable progress output.
  --no-relaunch     Do not reopen Discord Development if it was running.
  --no-experiments  Skip enabling the Experiments settings tab.
  -h, --help        Show this help.

Environment:
  PHOENIX_APP_PATH      Path to the app (default: /Applications/Discord Development.app).
  PHOENIX_PATCHER_REPO  GitHub repo with the phoenix-patcher release (default: aldikosh23/DiscordPhoenixPatcher-macOS).
  PHOENIX_CACHE_DIR     Where the patcher binary is cached.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) CHECK_ONLY=1 ;;
        --force|-f) FORCE=1 ;;
        --quiet|-q) QUIET=1 ;;
        --no-relaunch) RELAUNCH=0 ;;
        --no-experiments) EXTRA_ARGS="$EXTRA_ARGS --no-experiments" ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

log() { [[ "$QUIET" -eq 1 ]] || echo "$*"; }

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Discord Phoenix auto-updater only runs on macOS." >&2
    exit 1
fi

case "$(uname -m)" in
    arm64) MANIFEST_ARCH=arm64 ;;
    x86_64) MANIFEST_ARCH=x64 ;;
    *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

MANIFEST_URL="https://updates.discord.com/distributions/phoenix/manifests/latest?platform=osx&arch=${MANIFEST_ARCH}&channel=development"
manifest_tmp="$(mktemp "${TMPDIR:-/tmp}/discord-phoenix-manifest.XXXXXX")"
trap 'rm -f "$manifest_tmp"' EXIT

if ! curl -fsSL --max-time 60 "$MANIFEST_URL" -o "$manifest_tmp"; then
    echo "Failed to fetch Discord's Phoenix manifest." >&2
    exit 1
fi

latest="$(plutil -extract full.host_version json -o - "$manifest_tmp" 2>/dev/null | tr -d '[] \n\r' | tr ',' '.')"
if [[ -z "$latest" ]]; then
    echo "Could not read the latest Phoenix version from Discord's manifest." >&2
    exit 1
fi

installed=""
if [[ -f "$APP_PATH/Contents/Info.plist" ]]; then
    installed="$(defaults read "$APP_PATH/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)"
fi

log "Installed: ${installed:-not installed} | Latest: $latest"

if [[ "$FORCE" -eq 0 && "$installed" == "$latest" ]]; then
    log "Already up to date."
    exit 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    log "Update available: ${installed:-none} -> $latest"
    exit 0
fi

# Fetch the native patcher once and keep it cached.
mkdir -p "$CACHE_DIR"
PATCHER="$CACHE_DIR/phoenix-patcher"
if [[ ! -x "$PATCHER" ]]; then
    log "Downloading phoenix-patcher..."
    if ! curl -fsSL --max-time 120 "https://github.com/${REPO}/releases/latest/download/phoenix-patcher-macos-universal.tar.gz" \
        -o "$CACHE_DIR/phoenix-patcher.tar.gz"; then
        echo "Failed to download phoenix-patcher." >&2
        exit 1
    fi
    tar -xzf "$CACHE_DIR/phoenix-patcher.tar.gz" -C "$CACHE_DIR"
    chmod +x "$PATCHER"
    xattr -d com.apple.quarantine "$PATCHER" 2>/dev/null || true
fi

# Remember whether Discord was running so we can bring it back after the update.
WAS_RUNNING=0
if pgrep -f "$APP_PATH/Contents/MacOS/Discord Development" >/dev/null 2>&1; then
    WAS_RUNNING=1
    log "Closing Discord Development..."
    osascript -e 'tell application "Discord Development" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        pgrep -f "$APP_PATH/Contents/MacOS/Discord Development" >/dev/null 2>&1 || break
        sleep 0.25
    done
    pkill -f "$APP_PATH/Contents/MacOS/Discord Development" >/dev/null 2>&1 || true
fi

log "Patching Discord Phoenix $latest..."
# shellcheck disable=SC2086
"$PATCHER" --arch "$MANIFEST_ARCH" --output "$APP_PATH" --force $EXTRA_ARGS

if [[ "$WAS_RUNNING" -eq 1 && "$RELAUNCH" -eq 1 ]]; then
    open "$APP_PATH"
fi

log "Discord Phoenix updated to $latest."
