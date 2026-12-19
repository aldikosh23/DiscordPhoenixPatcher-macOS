# Discord Phoenix Patcher for macOS

[![macOS CI](https://github.com/aldikosh23/DiscordPhoenixPatcher-macOS/actions/workflows/ci.yml/badge.svg)](https://github.com/aldikosh23/DiscordPhoenixPatcher-macOS/actions/workflows/ci.yml)
![Platform: macOS 13+](https://img.shields.io/badge/platform-macOS%2013%2B-black?logo=apple)
![Architecture: Apple Silicon & Intel](https://img.shields.io/badge/arch-arm64%20%7C%20x64-blue)
![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)
![Zero Dependencies](https://img.shields.io/badge/dependencies-zero-brightgreen)

A native macOS Swift port of [Vendicated/DiscordPhoenixPatcher](https://github.com/Vendicated/DiscordPhoenixPatcher) — available as a **one-line terminal command**, a **native SwiftUI macOS app** (`Discord Phoenix Patcher.app`), and a **CLI tool** (`phoenix-patcher`), with zero Node.js or external dependencies.

It downloads the official Discord Phoenix macOS build from Discord's CDN, patches the Mach-O binary to remove the account access gate (and optionally enable **Experiments** in Settings), and properly re-signs the app bundle so macOS AMFI and Gatekeeper launch it cleanly.

---

## One-Line Install & Patch (No Git Clone Needed)

Open **Terminal** and run:

```sh
curl -fsSL https://raw.githubusercontent.com/aldikosh23/DiscordPhoenixPatcher-macOS/main/scripts/install.sh | bash
```

What this single command does automatically:
1. Fetches the prebuilt Universal (`arm64` + `x86_64`) `phoenix-patcher` binary from the latest GitHub Release (falling back to building from source if unavailable).
2. Downloads the latest Discord Phoenix macOS build for your Mac (`Apple Silicon` or `Intel`) and verifies its SHA-256 digest.
3. Patches the access gate + enables **Experiments** in Settings.
4. Strips restricted entitlements & `embedded.provisionprofile`, re-signs with `codesign`, clears quarantine, installs to `/Applications/Discord Development.app`, and launches it.

You can also pass any CLI flags through `bash -s --`:

```sh
# Install without enabling Experiments
curl -fsSL https://raw.githubusercontent.com/aldikosh23/DiscordPhoenixPatcher-macOS/main/scripts/install.sh | bash -s -- --no-experiments --force

# Patch an already installed Discord Development.app in-place
curl -fsSL https://raw.githubusercontent.com/aldikosh23/DiscordPhoenixPatcher-macOS/main/scripts/install.sh | bash -s -- --input "/Applications/Discord Development.app"

# Only fix code signature and quarantine on an already patched .app
curl -fsSL https://raw.githubusercontent.com/aldikosh23/DiscordPhoenixPatcher-macOS/main/scripts/install.sh | bash -s -- --input "/Applications/Discord Development.app" --resign-only
```

---

## Auto-Update (macOS LaunchAgent)

`scripts/autoupdate.sh` checks Discord's Phoenix manifest and re-patches only when Discord
requires a newer build (no needless 330 MB downloads). If Discord Development was running it
quits it, patches in the background, and brings it back.

```sh
# check only
./scripts/autoupdate.sh --check

# update now (relaunches only if it was running)
./scripts/autoupdate.sh

# update even if versions match
./scripts/autoupdate.sh --force
```

Install a LaunchAgent that runs the check every 6 hours and at login:

```sh
./scripts/install-autoupdate.sh                  # default: every 21600 s
./scripts/install-autoupdate.sh --interval 3600
./scripts/install-autoupdate.sh --uninstall
```

Logs: `~/Library/Logs/discord-phoenix-autoupdate.log`.

---

## Prebuilt GUI App (No Terminal / No Xcode Needed)

1. Download **`Discord-Phoenix-Patcher-macOS-universal.zip`** from the [Releases](https://github.com/aldikosh23/DiscordPhoenixPatcher-macOS/releases/latest) page.
2. Unzip it and drag **`Discord Phoenix Patcher.app`** into `/Applications`.
3. If macOS Gatekeeper warns about an unidentified developer on the downloaded patcher app, run once:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/Discord Phoenix Patcher.app"
   ```
4. Open **Discord Phoenix Patcher** and click **Download, Patch & Install**, then **Launch Discord Development**.

---

## Why Upstream Patching Fails on macOS

If you only patch the Mach-O binary (`Discord Development.app/Contents/MacOS/Discord Development`) without fixing macOS code signing, macOS refuses to run the app:

1. **Invalidated Developer ID signature** — modifying executable code pages invalidates Discord's code signature, causing AMFI / Gatekeeper to block execution (especially on Apple Silicon).
2. **Restricted Apple entitlements & provisioning profile** — Discord's bundle includes `Contents/embedded.provisionprofile` and restricted entitlements (`com.apple.application-identifier`, `com.apple.developer.*`, `keychain-access-groups`). A naive `codesign --force --sign -` leaves restricted entitlements or a mismatched provisioning profile behind, which AMFI rejects at launch.

### How This Patcher Fixes It

- Removes `Contents/embedded.provisionprofile` and stale `Contents/CodeResources`.
- Reads the bundle's existing entitlements, strips Apple-restricted keys, and keeps safe runtime entitlements (`audio-input`, `camera`, `network.client`, `allow-jit`, `allow-unsigned-executable-memory`, `disable-library-validation`).
- Re-signs the outer `.app` bundle with `codesign` while preserving untouched CEF framework and helper app signatures (automatically falling back to inside-out signing if any nested component has an invalid signature).
- Recursively removes `com.apple.quarantine` and verifies the final bundle with `codesign --verify --deep --strict`.

---

## Features

- **Zero runtime dependencies** — pure Apple frameworks (`Compression`, `CryptoKit`, `SwiftUI`, `AppKit`, `Foundation`).
- **Three operating modes** (in both GUI and CLI):
  - **Download Latest** — fetches the latest Discord Phoenix macOS manifest (`arm64` or `x64`), verifies exact size and SHA-256, unpacks, patches, signs, and installs.
  - **Local `.distro` (Offline)** — patches a locally stored `full.distro` archive with optional hex/SRI SHA-256 verification.
  - **Existing `.app`** — full patch, Experiments-only patch, or signature-only repair on an installed `Discord Development.app` / `Discord Phoenix.app`.
- **Fast native streaming** — unpacks Brotli + GNU tar in a single pass (~3–4 seconds for a 300 MB build) with no intermediate 770 MB `.tar` file.
- **Full Mach-O support** — 64-bit `arm64`, `x64`, and Universal (Fat) Mach-O binaries, `LC_FUNCTION_STARTS`, and `LC_DYLD_CHAINED_FIXUPS` pointer formats `2` and `6`.

---

## Building from Source

Requires **macOS 13+** and Xcode Command Line Tools (`xcode-select --install`) with Swift 6+.

```sh
git clone https://github.com/aldikosh23/DiscordPhoenixPatcher-macOS.git
cd DiscordPhoenixPatcher-macOS

# Build native SwiftUI .app bundle (and embedded CLI)
./scripts/build-app.sh
open "build/Discord Phoenix Patcher.app"

# Or build Universal (arm64 + x86_64) release archives
./scripts/build-app.sh --release-assets
```

### CLI Usage

```sh
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
"${BIN_DIR}/phoenix-patcher" --force --launch
```

| Flag | Description |
| ---- | ----------- |
| `-i, --input PATH` | Local `.distro` archive or existing `.app` bundle. Omit to download the latest build. |
| `-o, --output PATH` | Destination `.app` path or directory (default: `/Applications/Discord Development.app`, or in-place for `.app`). |
| `-a, --arch arm64\|x64` | Target macOS architecture (defaults to the host Mac's architecture). |
| `--sha256 HASH` | Expected SHA-256 digest (64 hex chars or `sha256-<base64>` SRI) for `--input FILE.distro`. |
| `--no-experiments` | Skip patching the Settings Experiments visibility jump table. |
| `--experiments-only` | For `.app` input: only enable Experiments and re-sign. |
| `--resign-only` | For `.app` input: only fix entitlements, clear quarantine, and re-sign. |
| `--sign-identity ID` | Code signing identity passed to `codesign` (default: `-` ad-hoc). |
| `-f, --force` | Overwrite an existing `.app` at the destination. |
| `--launch` | Open the patched `.app` automatically after patching completes. |
| `-h, --help` | Print usage help. |

---

## Known macOS Caveats

- **Keychain**: Because ad-hoc signed apps cannot claim Discord's restricted `keychain-access-groups`, Discord Phoenix automatically detects this and falls back cleanly to your standard macOS **Login Keychain**.
- **Krisp Noise Suppression**: Krisp verifies that the host binary is signed with `Developer ID Application: Discord, Inc.`. With a locally re-signed app, Discord automatically uses **Standard** noise suppression.
- **Permissions (Mic / Camera / Screen Recording)**: Ad-hoc signatures change their CDHash after each Discord update, so macOS may ask for permissions again after updating. If you have a local self-signed or Apple Development certificate in Keychain, pass `--sign-identity "Your Cert Name"` (or configure it under *Advanced Code Signing Options* in the GUI) for a persistent signing identity.

---

## Project Structure

```text
├── Package.swift
├── scripts/
│   ├── install.sh                # One-line curl | bash installer & patcher
│   ├── build-app.sh              # Builds signed macOS .app bundle & release archives
│   └── generate-icon.swift       # Generates AppIcon.icns via CoreGraphics + iconutil
├── Sources/
│   ├── PhoenixPatcherCore/       # Reusable Swift 6 Mach-O patching & codesign library
│   ├── PhoenixPatcherCLI/        # Native CLI (`phoenix-patcher`)
│   └── DiscordPhoenixPatcherApp/ # Native SwiftUI macOS desktop app
└── Tests/
    └── PhoenixPatcherCoreTests/  # Unit tests (arm64/x64 Mach-O, Experiments, Brotli/tar, signing)
```

## Running Tests

```sh
swift test
```

## Credits

- Original cross-platform patcher and Mach-O binary patching logic by [Vendicated/DiscordPhoenixPatcher](https://github.com/Vendicated/DiscordPhoenixPatcher).
- Licensed under the **ISC License**.
