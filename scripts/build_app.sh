#!/bin/sh
# Builds dist/AugmentedDesktopSwitcher.app from the Blood project.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
APP_NAME="AugmentedDesktopSwitcher"
APP="$ROOT/dist/$APP_NAME.app"

export PATH="$HOME/.blood/bin:$PATH"

# Blood needs a Swift/Clang toolchain that understands the installed SDK.
# Prefer a full Xcode when present; fall back to the active developer dir.
if [ -z "${DEVELOPER_DIR:-}" ]; then
    for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer; do
        if [ -d "$candidate" ]; then
            export DEVELOPER_DIR="$candidate"
            break
        fi
    done
fi

if ! command -v blood >/dev/null 2>&1; then
    echo "build_app: blood is not installed. Run: curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.28" >&2
    exit 1
fi

echo "==> blood check"
(cd "$ROOT" && blood check)
echo "==> blood test"
(cd "$ROOT" && blood test)

echo "==> blood build"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
(cd "$ROOT" && blood build -o "$APP/Contents/MacOS/ads")
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> ad-hoc code signature"
codesign --force --sign - --timestamp=none "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "Built $APP"
du -sh "$APP"
