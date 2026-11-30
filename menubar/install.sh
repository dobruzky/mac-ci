#!/bin/bash
# Build the Mac CI menu bar app from MacCI.swift and start it at login.
#
#   bash menubar/install.sh            # build, install, start
#   bash menubar/install.sh uninstall  # stop and remove
#
# Needs Xcode or the Command Line Tools (xcrun swiftc), macOS 13+, `gh`
# signed in, and the agent installed (mac-ci install CONFIG.json): the app
# reads the agent's config and status. The app goes to ~/Applications/Mac CI.app,
# ad-hoc signed.
set -euo pipefail

src_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$HOME/Applications/Mac CI.app"
label=io.github.mac-ci.menubar
plist="$HOME/Library/LaunchAgents/$label.plist"

stop() {
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  pkill -x MacCI 2>/dev/null || true
}

if [[ "${1:-}" == uninstall ]]; then
  stop
  rm -rf "$app" "$plist"
  echo "Removed Mac CI."
  exit 0
fi

build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
echo "Building Mac CI..."
xcrun swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" \
  "$src_dir/MacCI.swift" -o "$build/MacCI"

stop
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$(dirname "$plist")"
mv "$build/MacCI" "$app/Contents/MacOS/MacCI"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Mac CI</string>
  <key>CFBundleIdentifier</key><string>io.github.mac-ci</string>
  <key>CFBundleExecutable</key><string>MacCI</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$app" >/dev/null

cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>$app/Contents/MacOS/MacCI</string></array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "Mac CI is in the menu bar and starts at login. Remove: bash $0 uninstall"
