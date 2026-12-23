#!/bin/bash
# test.sh -- build, then check the app without touching the clipboard, your messages, launchd or
# the network. SWIFT_FLAGS is passed to `swift build`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[FAIL] $1"; exit 1; }

mkdir "$TMP/precious"; touch "$TMP/precious/file"
if "$HERE/build.sh" "$TMP/precious" >/dev/null 2>&1; then fail "build.sh replaced a folder that is not a bundle"; fi
[[ -f "$TMP/precious/file" ]] || fail "build.sh deleted a folder that is not a bundle"

# not named .app, so macOS does not register a throwaway bundle
"$HERE/build.sh" "$TMP/bundle"
BIN="$TMP/bundle/Contents/MacOS/CodeCatch"
"$BIN" --selftest
"$BIN" --test-fixtures "$HERE/tests/fixtures/messages.jsonl"

got="$(echo "Your Example verification code is 482913" | "$BIN" --find)"
[[ "$got" == "482913" ]] || fail "--find printed '$got'"
if echo "see you tomorrow" | "$BIN" --find >/dev/null; then fail "--find found a code in chat"; fi
if "$BIN" --no-such-flag >/dev/null 2>&1; then fail "an unknown flag exited 0"; fi
out="$("$BIN" --watch --dryrun --dry-run --only none 2>&1)" && fail "a mistyped --watch option exited 0"
grep -q "unknown option --dryrun" <<<"$out" || fail "the mistyped option was not named: $out"

echo '{"sources":["beeper"]}' > "$TMP/config.json"
if out="$(CODE_CATCH_CONFIG="$TMP/config.json" "$BIN" --check-config)"; then fail "a missing token passed"; fi
grep -q beeperToken <<<"$out" || fail "the missing token was not named: $out"
echo '{"sources":["messages"]}' > "$TMP/config.json"
CODE_CATCH_CONFIG="$TMP/config.json" "$BIN" --check-config >/dev/null || fail "a good settings file was refused"

"$HERE/install.sh" --print-plist | plutil -lint - >/dev/null || fail "the launchd file is not a valid plist"
bash -n "$HERE/install.sh"
echo "[OK] all tests passed"
