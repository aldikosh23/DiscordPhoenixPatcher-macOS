#!/usr/bin/env bash
set -euo pipefail

REPO="aldikosh23/DiscordPhoenixPatcher-macOS"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/discord-phoenix-patcher-XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: Discord Phoenix Patcher for macOS only runs on macOS." >&2
    exit 1
fi

FROM_SOURCE=0
PASS_ARGS=()
HAS_FORCE=0
HAS_LAUNCH=0
HAS_HELP=0

for arg in "$@"; do
    case "$arg" in
        --from-source)
            FROM_SOURCE=1
            ;;
        -f|--force)
            HAS_FORCE=1
            PASS_ARGS+=("$arg")
            ;;
        --launch)
            HAS_LAUNCH=1
            PASS_ARGS+=("$arg")
            ;;
        -h|--help)
            HAS_HELP=1
            PASS_ARGS+=("$arg")
            ;;
        *)
            PASS_ARGS+=("$arg")
            ;;
    esac
done

# Default to --force when invoked with no arguments so one-line install/update just works.
if [[ "${HAS_HELP}" -eq 0 && "${#PASS_ARGS[@]}" -eq 0 ]]; then
    PASS_ARGS+=(--force --launch)
elif [[ "${HAS_HELP}" -eq 0 && "${HAS_FORCE}" -eq 0 ]]; then
    # Keep user's explicit flags untouched if they passed custom flags.
    :
fi

BIN_PATH=""

if [[ "${FROM_SOURCE}" -eq 0 ]]; then
    RELEASE_URL="https://github.com/${REPO}/releases/latest/download/phoenix-patcher-macos-universal.tar.gz"
    echo "Fetching prebuilt phoenix-patcher (Universal macOS)…"
    if curl -fsSL "${RELEASE_URL}" -o "${TMP_DIR}/phoenix-patcher.tar.gz" 2>/dev/null; then
        tar -xzf "${TMP_DIR}/phoenix-patcher.tar.gz" -C "${TMP_DIR}"
        if [[ -x "${TMP_DIR}/phoenix-patcher" ]]; then
            xattr -d com.apple.quarantine "${TMP_DIR}/phoenix-patcher" 2>/dev/null || true
            BIN_PATH="${TMP_DIR}/phoenix-patcher"
        fi
    fi
fi

if [[ -z "${BIN_PATH}" ]]; then
    if ! command -v swift >/dev/null 2>&1; then
        echo "Error: Could not download prebuilt binary and Swift is not installed." >&2
        echo "Install Xcode Command Line Tools with: xcode-select --install" >&2
        exit 1
    fi
    echo "Building phoenix-patcher from source…"
    TARBALL_URL="https://github.com/${REPO}/archive/refs/heads/main.tar.gz"
    curl -fsSL "${TARBALL_URL}" -o "${TMP_DIR}/source.tar.gz"
    tar -xzf "${TMP_DIR}/source.tar.gz" -C "${TMP_DIR}"
    SRC_DIR="$(find "${TMP_DIR}" -maxdepth 1 -type d -name 'DiscordPhoenixPatcher-macOS-*' | head -n 1)"
    if [[ -z "${SRC_DIR}" ]]; then
        echo "Error: Failed to unpack source archive." >&2
        exit 1
    fi
    (cd "${SRC_DIR}" && swift build -c release --product phoenix-patcher)
    BIN_DIR="$(cd "${SRC_DIR}" && swift build -c release --show-bin-path)"
    BIN_PATH="${BIN_DIR}/phoenix-patcher"
fi

"${BIN_PATH}" "${PASS_ARGS[@]}"
