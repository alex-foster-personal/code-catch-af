# Contributing

- Run `bash tests/test.sh` before opening a pull request.
- A matcher change needs a case in `tests/fixtures/messages.jsonl`: one line with `id`, `text` and `code` (`null` when nothing should be taken).
- **Never paste a real message.** Write a new one with made-up codes, `example.com` addresses and 555 numbers. Changing a few digits of a real message is not enough.
- Matcher code must be your own work. Do not copy patterns from another project.
- Keep it small: no third-party packages without a clear reason.

Contributions are accepted under the Apache-2.0 licence.
