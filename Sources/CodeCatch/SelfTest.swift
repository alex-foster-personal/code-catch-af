// SelfTest.swift -- checks with no network, no clipboard and no real data. Matcher cases live in
// tests/fixtures/messages.jsonl; this covers everything around the matcher.
import Foundation
import SQLite3

enum SelfTest {
    static var failures = 0
    static var count = 0

    static func check(_ what: String, _ ok: Bool) {
        count += 1
        if !ok { failures += 1; print("[FAIL] \(what)") }
    }

    static func run() -> Int32 {
        matcher()
        delivery()
        messages()
        gmail()
        beeper()
        settings()
        print(failures == 0 ? "[OK] selftest: \(count) checks passed" : "[FAIL] selftest: \(failures) of \(count) checks failed")
        return failures == 0 ? 0 : 1
    }

    static func matcher() {
        check("the domain-bound line is read, and wins",
              Matcher.find("Your Example code is 111222\n\n@example.com #333444")?.code == "333444")
        check("a domain-bound line must be the last line", Matcher.domainBound("@example.com #333444\nthanks") == nil)
        check("'Your Example verification code' names Example",
              Matcher.service(in: "Your Example verification code is 482913", code: "482913") == "Example")
        check("a 'Name:' prefix names the service",
              Matcher.service(in: "Acme: your code is 4821", code: "4821") == "Acme")
        check("the service name is never the code",
              Matcher.service(in: "Your QWMZRTKA verification code", code: "QWMZRTKA") == nil
              && Matcher.service(in: "ABC123: enter ABC123 to sign in", code: "ABC123") == nil)
    }

    static func delivery() {
        var d = Deduper(window: 600)
        let t0 = Date()
        check("a first code is new", d.isNew("482913", at: t0))
        check("the same code on a second channel is not", !d.isNew("482913", at: t0.addingTimeInterval(2)))
        check("a different code is new", d.isNew("111222", at: t0.addingTimeInterval(3)))
        check("the same code after the window is new", d.isNew("482913", at: t0.addingTimeInterval(700)))
        check("the redacted form holds no digits", Log.redact("482913") == "******(6)")
        check("a From header shortens to its display name",
              Deliverer.shortSender("Example <no-reply@example.com>") == "Example")
        check("the notification has no sound of its own",
              Deliverer.notificationContent(code: "1", service: "s", channel: "c", dryRun: true).sound == nil)
    }

    static func messages() {
        check("an attributedBody typedstream decodes",
              MessagesWatcher.decodeAttributedBody(attributedBody("Your code is 918273")) == "Your code is 918273")
        let long = String(repeating: "x", count: 300) + " code 1"
        check("a long attributedBody decodes", MessagesWatcher.decodeAttributedBody(attributedBody(long)) == long)
        check("nanosecond dates are read",
              abs(MessagesWatcher.appleDate(800_000_000_000_000_000).timeIntervalSinceReferenceDate - 800_000_000) < 1)

        // the reader against a temporary database with the columns it uses
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("code-catch-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("chat.db").path
        var db: OpaquePointer?
        sqlite3_open(path, &db)
        let sql = """
            CREATE TABLE handle (id TEXT);
            CREATE TABLE message (text TEXT, attributedBody BLOB, date INTEGER, is_from_me INTEGER, service TEXT, handle_id INTEGER);
            INSERT INTO handle VALUES ('sender@example.com');
            INSERT INTO message VALUES ('Your code is 482913', NULL, 800000000000000000, 0, 'SMS', 1);
            """
        let made = sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
        sqlite3_close(db)
        let reader = MessagesWatcher(dbPath: path, includeOwn: false) { _ in }
        let newest = try? reader.openAndMaxRowID()
        let rows = (try? reader.newRows(after: 0)) ?? []
        check("a new row is read from a database with its sender and service",
              made && newest == 1 && rows.count == 1 && rows.first?.text == "Your code is 482913"
              && rows.first?.handle == "sender@example.com" && rows.first?.service == "SMS")
    }

    static func gmail() {
        let plain = Data("Your verification code is 482913".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let message: [String: Any] = ["internalDate": "1800000000000", "payload": [
            "mimeType": "multipart/alternative",
            "headers": [["name": "Subject", "value": "Sign in"], ["name": "From", "value": "Example <a@example.com>"]],
            "parts": [["mimeType": "text/plain", "body": ["data": plain]], ["mimeType": "text/html", "body": ["data": ""]]]]]
        let parsed = GmailWatcher.parse(message)
        check("a multipart message yields subject and plain body",
              parsed?.text == "Subject: Sign in\nYour verification code is 482913" && parsed?.from == "Example <a@example.com>")
        check("internalDate is read", parsed.map { abs($0.received.timeIntervalSince1970 - 1_800_000_000) < 1 } ?? false)
        let stripped = GmailWatcher.stripHTML("<style>p{color:#333333}</style><p>Verify your address</p>")
        check("style blocks and tags are dropped from HTML mail",
              stripped.trimmingCharacters(in: .whitespacesAndNewlines) == "Verify your address")
        let env = GmailWatcher.environment(["PATH": "/usr/bin"], gwsPath: "/opt/example/bin/gws", keyringBackend: "file")
        check("gws runs with its own folder on PATH and the keyring backend",
              env["PATH"] == "/opt/example/bin:/usr/bin" && env["GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND"] == "file")
    }

    static func beeper() {
        let networks = ["wa": "WhatsApp"]
        let inbound: [String: Any] = ["id": "1", "chatID": "!a", "accountID": "wa", "text": "code 123-456",
                                      "type": "TEXT", "isSender": false, "timestamp": "2030-01-01T00:00:00.000Z"]
        check("an incoming message is parsed with its network",
              BeeperWatcher.parse(inbound, networks: networks, includeOwn: false)?.network == "WhatsApp")
        var own = inbound; own["isSender"] = true
        check("your own message is ignored", BeeperWatcher.parse(own, networks: networks, includeOwn: false) == nil)
        check("--include-own admits it", BeeperWatcher.parse(own, networks: networks, includeOwn: true) != nil)
        var reaction = inbound; reaction["type"] = "REACTION"
        check("a reaction is not a message", BeeperWatcher.parse(reaction, networks: networks, includeOwn: false) == nil)
    }

    static func settings() {
        func parse(_ json: String) -> Settings? { try? Settings.parse(Data(json.utf8)) }
        check("an empty settings file means messages only", parse("{}")?.sources == ["messages"])
        check("a misspelled key is refused", parse(#"{"beeperTokn":"x"}"#) == nil)
        check("a source listed twice is watched once", parse(#"{"sources":["messages","messages"]}"#)?.sources == ["messages"])
        check("an unknown source is refused", parse(#"{"sources":["pager"]}"#) == nil)
        check("a wrong type is refused", parse(#"{"sound":3}"#) == nil)
        check("beeper without a token says so",
              parse(#"{"sources":["beeper"]}"#)?.problem(for: "beeper")?.contains("beeperToken") == true)
        check("gmail without gwsPath says so",
              parse(#"{"sources":["gmail"]}"#)?.problem(for: "gmail")?.contains("gwsPath") == true)
        check("gmail with a missing gws says so",
              parse(#"{"gwsPath":"/nonexistent/gws"}"#)?.problem(for: "gmail")?.contains("not an executable") == true)
        check("a named settings file that is missing is an error",
              (try? Settings.load(environment: [CFG.settingsEnv: "/nonexistent/config.json"])) == nil)
    }

    /// A minimal NSAttributedString typedstream: header, "NSString", 5 bytes, length, UTF-8.
    static func attributedBody(_ text: String) -> Data {
        var bytes = Array("streamtyped NSAttributedString NSObject ".utf8)
        bytes += Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B]
        let utf8 = Array(text.utf8)
        if utf8.count < 0x80 { bytes.append(UInt8(utf8.count)) } else { bytes += [0x81, UInt8(utf8.count & 0xFF), UInt8(utf8.count >> 8)] }
        bytes += utf8 + [0x86, 0x84]
        return Data(bytes)
    }
}
