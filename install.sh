#!/bin/bash
# install.sh               build, copy to ~/Applications, and start it at login with launchd
# install.sh --uninstall   stop it and remove the app and the launchd file
# install.sh --print-plist print the launchd file it would write, and change nothing
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="io.github.alex-foster-personal.code-catch-af"
APP="$HOME/Applications/Code Catch.app"
EXE="$APP/Contents/MacOS/CodeCatch"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

print_plist() {
  local exe="${EXE//&/&amp;}"; exe="${exe//</&lt;}"
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$exe</string><string>--agent</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
}

stop() {
  launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || return 0
  launchctl bootout "$DOMAIN/$LABEL"
  # bootout returns before launchd has finished
  for _ in $(seq 50); do launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || return 0; sleep 0.1; done
  echo "[ERROR] $LABEL is still loaded" >&2; return 1
}

case "${1:-}" in
  --print-plist) print_plist ;;
  --uninstall)
    stop
    rm -f "$PLIST"
    rm -rf "$APP"
    echo "[OK] removed. Settings, log and status file are left; README.md lists them." ;;
  "")
    "$HERE/build.sh"
    # the launchd agent reads only the default settings path, so check that one
    env -u CODE_CATCH_CONFIG "$HERE/build/Code Catch.app/Contents/MacOS/CodeCatch" --check-config
    stop
    mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
    rm -rf "$APP"
    cp -R "$HERE/build/Code Catch.app" "$APP"
    print_plist > "$PLIST"
    launchctl bootstrap "$DOMAIN" "$PLIST"
    echo "[OK] installed and started. Next: give Code Catch Full Disk Access (see README.md)." ;;
  *) echo "usage: install.sh [--uninstall | --print-plist]" >&2; exit 2 ;;
esac
