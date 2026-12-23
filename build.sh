#!/bin/bash
# build.sh [BUNDLE] -- release build, assembled into an app bundle (default: "build/Code Catch.app").
# Installs nothing. CODESIGN_IDENTITY names a signing identity; the default "-" signs ad hoc.
# SWIFT_FLAGS is passed to `swift build`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${1:-$HERE/build/Code Catch.app}"
LABEL="io.github.alex-foster-personal.code-catch-af"
# BUNDLE is replaced, so refuse to delete anything that is not an earlier build
if [[ -e "$APP" && ! -f "$APP/Contents/MacOS/CodeCatch" ]]; then
  echo "[ERROR] $APP exists and is not a Code Catch bundle; not replacing it" >&2; exit 1
fi
read -r -a FLAGS <<<"${SWIFT_FLAGS:-}"
swift build --package-path "$HERE" -c release ${FLAGS[@]+"${FLAGS[@]}"}
BIN="$(swift build --package-path "$HERE" -c release ${FLAGS[@]+"${FLAGS[@]}"} --show-bin-path)/CodeCatch"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/CodeCatch"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Code Catch</string>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleExecutable</key><string>CodeCatch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$APP"
echo "[OK] built $APP"
