# Notes for coding agents

- Test with `bash tests/test.sh`. It is safe to run: no clipboard, messages, launchd or network.
- Do not run `install.sh` (other than `--print-plist`), `--test-deliver`, `--watch` or `--scan-messages` unless the user asks. They change the machine or read real messages.
- A missed code is better than a wrong one: a false match overwrites the user's clipboard.
- Codes must never reach the log, the status file or test output from real messages.
- Fixtures are invented. Never copy a real message into the repository.
- A new setting goes in `Settings` (`Config.swift`), in `knownKeys`, and in the README table. A missing required setting must fail with a message that names it.
