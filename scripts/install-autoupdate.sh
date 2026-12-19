#!/usr/bin/env bash
# Installs (or removes) a LaunchAgent that keeps Discord Phoenix patched.
set -euo pipefail

LABEL="com.aldik.discord-phoenix-autoupdate"
SUPPORT_DIR="$HOME/Library/Application Support/DiscordPhoenixAutoUpdate"
LOG_PATH="$HOME/Library/Logs/discord-phoenix-autoupdate.log"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

INTERVAL=21600
UNINSTALL=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --uninstall) UNINSTALL=1 ;;
        --interval) INTERVAL="${2:?Missing value for --interval}"; shift ;;
        -h|--help)
            echo "Usage: install-autoupdate.sh [--interval SECONDS] [--uninstall]"
            echo "Default interval: 21600 seconds (6 hours). Runs once at load."
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ "$UNINSTALL" -eq 1 ]]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "Removed $LABEL. Script and logs left in place: $SUPPORT_DIR"
    exit 0
fi

mkdir -p "$SUPPORT_DIR" "$HOME/Library/LaunchAgents"
cp "$SCRIPT_DIR/autoupdate.sh" "$SUPPORT_DIR/autoupdate.sh"
chmod +x "$SUPPORT_DIR/autoupdate.sh"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SUPPORT_DIR/autoupdate.sh</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>$INTERVAL</integer>
    <key>StandardOutPath</key><string>$LOG_PATH</string>
    <key>StandardErrorPath</key><string>$LOG_PATH</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed $LABEL: checks every ${INTERVAL}s and on login."
echo "Log: $LOG_PATH"
