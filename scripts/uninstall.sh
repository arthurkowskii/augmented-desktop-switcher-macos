#!/bin/sh
# Stops and removes the installed app and its LaunchAgent.
set -eu

APP_NAME="AugmentedDesktopSwitcher"
APP_DST="/Applications/$APP_NAME.app"
LABEL="com.arthurkowskii.augmented-desktop-switcher"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/AugmentedDesktopSwitcher.log"
UID_VALUE=$(id -u)

launchctl bootout "gui/$UID_VALUE/$LABEL" 2>/dev/null || true
rm -f "$PLIST"
rm -rf "$APP_DST"
rm -f "$LOG"
echo "Uninstalled $APP_NAME."
