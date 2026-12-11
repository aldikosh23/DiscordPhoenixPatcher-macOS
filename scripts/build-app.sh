#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Discord Phoenix Patcher"
APP_BUNDLE="${ROOT_DIR}/build/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"

UNIVERSAL=0
PACKAGE_RELEASE=0

for arg in "$@"; do
    case "$arg" in
        --universal)
            UNIVERSAL=1
            ;;
        --release-assets)
            UNIVERSAL=1
            PACKAGE_RELEASE=1
            ;;
        -h|--help)
            echo "Usage: ./scripts/build-app.sh [--universal] [--release-assets]"
            exit 0
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

cd "${ROOT_DIR}"
BUILD_FLAGS=(-c release)
if [[ "${UNIVERSAL}" -eq 1 ]]; then
    echo "Building Universal (arm64 + x86_64) release binaries with SwiftPM..."
    BUILD_FLAGS+=(--arch arm64 --arch x86_64)
else
    echo "Building release binaries with SwiftPM..."
fi

swift build "${BUILD_FLAGS[@]}"
BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
GUI_BIN="${BIN_DIR}/DiscordPhoenixPatcherApp"
CLI_BIN="${BIN_DIR}/phoenix-patcher"

echo "Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${CONTENTS}/MacOS" "${CONTENTS}/Resources"

cp "${GUI_BIN}" "${CONTENTS}/MacOS/${APP_NAME}"
cp "${CLI_BIN}" "${CONTENTS}/MacOS/phoenix-patcher"
chmod +x "${CONTENTS}/MacOS/${APP_NAME}" "${CONTENTS}/MacOS/phoenix-patcher"

echo "Generating AppIcon.icns..."
swift "${ROOT_DIR}/scripts/generate-icon.swift" "${CONTENTS}/Resources/AppIcon.icns"

cat > "${CONTENTS}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Discord Phoenix Patcher</string>
    <key>CFBundleExecutable</key>
    <string>Discord Phoenix Patcher</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.phoenixpatcher.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Discord Phoenix Patcher</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

printf 'APPL????' > "${CONTENTS}/PkgInfo"

xattr -dr com.apple.quarantine "${APP_BUNDLE}" 2>/dev/null || true
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

if [[ "${PACKAGE_RELEASE}" -eq 1 ]]; then
    echo "Packaging GitHub Release archives..."
    rm -f "${ROOT_DIR}/build/Discord-Phoenix-Patcher-macOS-universal.zip" \
          "${ROOT_DIR}/build/phoenix-patcher-macos-universal.tar.gz"
    ditto -c -k --keepParent "${APP_BUNDLE}" "${ROOT_DIR}/build/Discord-Phoenix-Patcher-macOS-universal.zip"
    # Sign standalone CLI binary cleanly before archiving
    TMP_CLI_DIR="$(mktemp -d)"
    cp "${CLI_BIN}" "${TMP_CLI_DIR}/phoenix-patcher"
    chmod +x "${TMP_CLI_DIR}/phoenix-patcher"
    codesign --force --sign - "${TMP_CLI_DIR}/phoenix-patcher"
    tar -czf "${ROOT_DIR}/build/phoenix-patcher-macos-universal.tar.gz" -C "${TMP_CLI_DIR}" phoenix-patcher
    rm -rf "${TMP_CLI_DIR}"
    echo "Release assets:"
    echo "  ${ROOT_DIR}/build/Discord-Phoenix-Patcher-macOS-universal.zip"
    echo "  ${ROOT_DIR}/build/phoenix-patcher-macos-universal.tar.gz"
fi

echo ""
echo "Built macOS app bundle:"
echo "  ${APP_BUNDLE}"
echo "CLI binary:"
echo "  ${CLI_BIN}"
