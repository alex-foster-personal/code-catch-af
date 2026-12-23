# code-catch-af

Code Catch is a small macOS background app that puts a verification code on your clipboard when it arrives by SMS, iMessage, Gmail or a chat network connected to Beeper Desktop, then shows a notification and plays a sound. It is for people who are tired of switching apps to copy six digits and are comfortable building a Swift program from source.

Started Wed 25 Nov 2026 as a private tool. This public copy was cleaned up and published, with a fresh history, on Wed 23 Dec 2026.

![Made-up text messages go in: the tool picks the sign-in code out of a bank text with a sort code in it, and ignores a door code and an order number.](docs/demo.svg)

## Requirements

- macOS 14 or later
- Swift 5.9 or later (Xcode or the Command Line Tools: `xcode-select --install`)
- For SMS and iMessage: Messages signed in on this Mac (SMS also needs Text Message Forwarding from your iPhone), and Full Disk Access for Code Catch
- Optional, for Beeper: [Beeper Desktop](https://www.beeper.com) running, with its Desktop API enabled
- Optional, for Gmail: the [`gws` command line tool](https://github.com/googleworkspace/cli), signed in

No third-party Swift packages are used.

## Install

```bash
git clone https://github.com/alex-foster-personal/code-catch-af.git
cd code-catch-af
./install.sh
```

This builds the app, copies it to `~/Applications/Code Catch.app`, writes `~/Library/LaunchAgents/io.github.alex-foster-personal.code-catch-af.plist` and starts it. It starts again at each login. `./install.sh --print-plist` shows the launchd file without changing anything.

Then:

1. System Settings > Privacy & Security > Full Disk Access > add `~/Applications/Code Catch.app`. Without it the app cannot read `~/Library/Messages/chat.db`.
2. System Settings > Notifications > Code Catch > allow, if you were not asked.
3. Try it:

```bash
"$HOME/Applications/Code Catch.app/Contents/MacOS/CodeCatch" --test-deliver
```

That puts a random made-up code on your clipboard.

The app is signed ad hoc by default, so expect to grant Full Disk Access again after a rebuild. If you have a signing identity, `CODESIGN_IDENTITY="Your identity" ./install.sh` keeps the app's identity the same between builds.

## Settings

With no settings file, Code Catch watches Messages only. To add sources, create `~/.config/code-catch-af/config.json`:

```json
{
  "sources": ["messages", "beeper", "gmail"],
  "beeperToken": "paste-your-token-here",
  "gwsPath": "/opt/homebrew/bin/gws",
  "sound": "Hero"
}
```

| key | meaning |
|:--|:--|
| `sources` | any of `messages`, `beeper`, `gmail`. Default `["messages"]` |
| `beeperToken` | needed for `beeper`. In Beeper Desktop: Settings > Integrations > "+" next to "Approved connections" |
| `gwsPath` | needed for `gmail`. The full path printed by `which gws` |
| `gwsKeyringBackend` | optional. If you export `GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND` in your shell, put the same value here, because launchd does not read your shell profile |
| `sound` | a macOS system sound name, or `""` for silence. Default `Hero` |

The file holds a token, so run `chmod 600 ~/.config/code-catch-af/config.json`. A source that is listed but not set up stops the app with a message naming the missing key. Check before you restart:

```bash
"$HOME/Applications/Code Catch.app/Contents/MacOS/CodeCatch" --check-config
```

Run `./install.sh` again to restart after a change.

For Gmail, install and sign in to `gws` first, following its README (`gws auth setup`, then `gws auth login -s gmail`).

## Use

Once installed there is nothing to do: request a code, wait for the sound, paste.

```bash
BIN="$HOME/Applications/Code Catch.app/Contents/MacOS/CodeCatch"
"$BIN" --status                              # is each source up?
echo "Your code is 482913" | "$BIN" --find   # what would the matcher take from this text?
"$BIN" --watch --dry-run                     # foreground; notifies, never touches the clipboard
"$BIN" --scan-messages 500                   # matcher over your last 500 messages, digits masked
```

`--watch` and `--scan-messages` run from a terminal read Messages with the terminal's permissions, so the terminal needs Full Disk Access for that. While the installed app is running, `--watch` will notify you a second time.

The log is `~/Library/Logs/io.github.alex-foster-personal.code-catch-af.log`. It records the channel, the service name when the message states one, the code's length and timings, not the code itself.

## How it works

- **Messages:** watches `chat.db-wal` for writes and reads the rows added since the last one, with a poll every 5 seconds as a backstop.
- **Beeper:** subscribes to the local WebSocket at `127.0.0.1:23373/v1/ws`.
- **Gmail:** asks the history API, through `gws`, what is new every 3 seconds, and fetches only new messages.
- **Matching:** plain rules in `Sources/CodeCatch/Matcher.swift`, no model and no network call. An `@domain #code` last line is read directly. Otherwise each code-shaped token is a candidate, candidates that look like money, phone numbers, order numbers or door codes are dropped, and the rest are scored by the words around them.
- **Delivery:** messages older than 10 minutes are ignored, the same code arriving on two channels within 10 minutes is delivered once, and messages you sent are skipped (mail you send to yourself counts as received).

Message text is processed on your Mac. The app's own network traffic is to Beeper Desktop on localhost; Gmail traffic is made by `gws`. Each `gws` reply, including the text of a fetched email, passes through a file in the temporary folder that is deleted when the call ends (it can be left behind if the app is killed mid-call).

## Test

```bash
bash tests/test.sh
```

It builds the app (compiler output in `.build`, the bundle in a temporary folder) and runs the self-checks, the matcher cases in `tests/fixtures/messages.jsonl` (all made up) and a few command line checks. It does not use the clipboard, your messages, launchd or the network.

## Uninstall

```bash
./install.sh --uninstall
```

To remove what is left, delete `~/.config/code-catch-af`, `~/Library/Application Support/code-catch-af` and the log file, and remove Code Catch from the Full Disk Access list.

## Known gaps

- **The live paths are untested in this repository.** The tests cover the matcher, message parsing and reading a test database. Installing, permissions, notifications and the live Messages, Beeper and Gmail connections are not covered by any automated test, so treat the first run as a trial.
- **The matcher is made of rules and will be wrong sometimes.** The fixtures were written alongside it, so they show what it is meant to do, not how often it is right on real messages.
  - It can take a number it should not: "Claim your free code 889900 now" and "Your code review has 1204 lines changed" both match.
  - It misses codes written in groups of two ("48 29 13") and most languages other than English. There is some support for Spanish, French, Italian and Chinese wording. German is not supported.
  - A message containing a word such as "discount", "voucher", "promo" or "checkout" is ignored entirely, unless it ends with an `@domain #code` line.
- **A code on the clipboard is visible to other things**: clipboard managers may keep it, Universal Clipboard may copy it to your other devices, and the notification shows it, possibly on the lock screen.
- Codes that arrive while the app is not running are not picked up later.
- `gws` is not an officially supported Google product and its commands may change. It gets whatever Gmail access you grant at sign-in.
- Beeper marks its WebSocket API as experimental, and events missed during a reconnect are not replayed.
- There is no menu bar icon, settings window or prebuilt download.

## Licence

Apache-2.0, see `LICENSE`. Copyright 2026 Alex Foster.
