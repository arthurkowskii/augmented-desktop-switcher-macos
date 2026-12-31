#!/bin/sh
# Builds, installs and starts Augmented Desktop Switcher as a login agent.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
APP_NAME="AugmentedDesktopSwitcher"
APP_SRC="$ROOT/dist/$APP_NAME.app"
APP_DST="/Applications/$APP_NAME.app"
LABEL="com.arthurkowskii.augmented-desktop-switcher"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/AugmentedDesktopSwitcher.log"
UID_VALUE=$(id -u)

if [ "${1:-}" != "--skip-build" ]; then
    "$ROOT/scripts/build_app.sh"
fi

echo "==> installing to $APP_DST"
launchctl bootout "gui/$UID_VALUE/$LABEL" 2>/dev/null || true
rm -rf "$APP_DST"
ditto "$APP_SRC" "$APP_DST"

echo "==> writing LaunchAgent"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$APP_DST/Contents/MacOS/ads</string>
		<string>run</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>StandardOutPath</key>
	<string>$LOG</string>
	<key>StandardErrorPath</key>
	<string>$LOG</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$UID_VALUE" "$PLIST"
launchctl kickstart "gui/$UID_VALUE/$LABEL"

echo
echo "Installed and started."
echo "  1. If macOS asks, grant full app control in System Settings > Privacy & Security:"
echo "     - macOS 27.3+: System & App Protection Override > + > Augmented Desktop Switcher > Override System Protections"
echo "     - older macOS: Accessibility"
echo "     The app shows a guide and opens the right pane automatically."
echo "  2. Mission Control shortcuts (Ctrl+1…9 and Ctrl+Left/Right) are configured by the app itself."
echo "  3. Run diagnostics: $APP_DST/Contents/MacOS/ads doctor"
