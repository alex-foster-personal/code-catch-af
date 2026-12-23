// Code Catch -- a verification code that arrives by SMS, iMessage, Beeper Desktop or Gmail is put
// on the clipboard, with a notification saying where it came from and a sound. See README.md.
import AppKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

func usage() {
    print("""
    Code Catch: verification codes to the clipboard, with a notification and a sound.

      --agent                 run the watchers (what launchd starts)
      --watch [--include-own] [--dry-run] [--only messages|beeper|gmail]
                              the same in the foreground; --include-own also reads messages you sent
                              (for testing); --dry-run never touches the clipboard
      --check-config          read the settings file and say whether each source can start
      --status                the agent's status as JSON. 0 every source up, 1 a source down, 3 none yet
      --find                  print the code found in the text on standard input (exit 1: none)
      --scan-messages N       run the matcher over your last N messages, digits masked
      --test-deliver [SECONDS]  deliver a made-up code (clipboard, notification, sound)
      --selftest              checks with no network, no clipboard and no real data
      --test-fixtures FILE    the matcher against a JSONL of {id, text, code}
    """)
}

func die(_ message: String, _ status: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("[ERROR] \(message)\n".utf8))
    exit(status)
}

func loadSettings() -> Settings {
    do { return try Settings.load() } catch { die("\(error)") }
}

// ----- the watchers

final class Runner {
    let deliverer: Deliverer
    var watchers: [(name: String, state: SourceState, start: () -> Void)] = []
    let writesStatus: Bool

    init(settings: Settings, includeOwn: Bool, dryRun: Bool, only: String?, writesStatus: Bool) {
        self.writesStatus = writesStatus
        deliverer = Deliverer(dryRun: dryRun, soundName: settings.sound)
        let sink: (Incoming) -> Void = { [deliverer] in deliverer.consider($0) }
        let sources = only.map { [$0] } ?? settings.sources
        let problems = sources.compactMap { settings.problem(for: $0) }
        if !problems.isEmpty { die(problems.joined(separator: "; ")) }
        if sources.contains("messages") {
            let w = MessagesWatcher(dbPath: CFG.chatDB, includeOwn: includeOwn, onMessage: sink)
            watchers.append(("messages", w.state, w.start))
        }
        if sources.contains("beeper") {
            let w = BeeperWatcher(token: settings.beeperToken!, includeOwn: includeOwn, onMessage: sink)
            watchers.append(("beeper", w.state, w.start))
        }
        if sources.contains("gmail") {
            let w = GmailWatcher(gwsPath: settings.gwsPath!, keyringBackend: settings.gwsKeyringBackend,
                                 includeOwn: includeOwn, onMessage: sink)
            watchers.append(("gmail", w.state, w.start))
        }
    }

    func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Deliverer.requestNotificationPermission()
        Log.ok("code-catch starting: \(watchers.map(\.name).joined(separator: ", "))")
        for watcher in watchers { watcher.start() }
        // only the agent writes the status file; a foreground --watch must not overwrite it
        if writesStatus {
            Timer.scheduledTimer(withTimeInterval: CFG.statusEvery, repeats: true) { _ in self.writeStatus() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.writeStatus() }
        }
        withExtendedLifetime(self) { app.run() }
        exit(0)
    }

    func writeStatus() {
        let down = watchers.filter { !$0.state.up }
        let status: [String: Any] = [
            "updated_at": ISO8601DateFormatter().string(from: Date()),
            "ok": down.isEmpty,
            "sources": Dictionary(uniqueKeysWithValues: watchers.map { ($0.name, "\($0.state.up ? "up" : "DOWN"): \($0.state.detail)") }),
            "delivered_since_start": deliverer.delivered,
        ]
        do {
            try FileManager.default.createDirectory(at: CFG.statusURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]).write(to: CFG.statusURL, options: .atomic)
        } catch {
            Log.error("status not written: \(error)")
        }
    }
}

func reportStatus() -> Int32 {
    guard let data = try? Data(contentsOf: CFG.statusURL),
          let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        print(#"{"error":"no status yet"}"#); return 3
    }
    print(String(decoding: data, as: UTF8.self))
    let modified = (try? FileManager.default.attributesOfItem(atPath: CFG.statusURL.path)[.modificationDate] as? Date) ?? .distantPast
    if Date().timeIntervalSince(modified) > CFG.statusMaxAge {
        FileHandle.standardError.write(Data("[ERROR] status is stale: the agent is not running\n".utf8)); return 1
    }
    return (status["ok"] as? Bool) == true ? 0 : 1
}

// ----- other commands

func checkConfig() -> Int32 {
    let settings = loadSettings()
    var bad = false
    for source in settings.sources {
        if let problem = settings.problem(for: source) { print("[ERROR] \(source): \(problem)"); bad = true }
        else { print("[OK] \(source): settings present") }
    }
    return bad ? 2 : 0
}

func testFixtures(_ path: String) -> Int32 {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { die("cannot read \(path)") }
    var pass = 0, fail = 0
    for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
        guard let fx = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = fx["id"] as? String, let body = fx["text"] as? String,
              fx["code"] is String || fx["code"] is NSNull else { die("bad fixture line: \(line)") }
        let got = Matcher.find(body)
        if got?.code == fx["code"] as? String { pass += 1 } else {
            fail += 1
            print("[FAIL] \(id): got \(got.map { "\($0.code) by \($0.rule)" } ?? "nothing")")
        }
    }
    print("\(fail == 0 ? "[OK]" : "[FAIL]") fixtures: \(pass) passed, \(fail) failed")
    return fail == 0 && pass > 0 ? 0 : 1
}

func scanMessages(_ n: Int) -> Int32 {
    do {
        let reader = MessagesWatcher(dbPath: CFG.chatDB, includeOwn: true) { _ in }
        var cursor = max(0, try reader.openAndMaxRowID() - Int64(n))
        var scanned = 0, hits = 0
        while true {
            let batch = try reader.newRows(after: cursor)
            guard let last = batch.last else { break }
            cursor = last.rowID
            scanned += batch.count
            for row in batch {
                guard let text = row.text, let m = Matcher.find(text) else { continue }
                hits += 1
                // every digit masked: a split code is stored joined, so masking the code string misses it
                let masked = text.replacingOccurrences(of: m.code, with: String(repeating: "#", count: m.code.count))
                    .replacingOccurrences(of: #"\d"#, with: "#", options: .regularExpression)
                    .replacingOccurrences(of: "\n", with: " ")
                print("hit rule=\(m.rule) from_me=\(row.isFromMe) | \(masked.prefix(110))")
            }
        }
        print("[OK] scanned \(scanned) messages, \(hits) codes found")
        return 0
    } catch {
        die("\(error)")
    }
}

func testDeliver(_ secondsAgo: Double) -> Never {
    let d = Deliverer(dryRun: false, soundName: loadSettings().sound)
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Deliverer.requestNotificationPermission()
    let code = String(format: "%06d", Int.random(in: 100000...999999))
    d.consider(Incoming(channel: "Test", source: "test-deliver", sender: "Code Catch",
                        text: "Your Example verification code is \(code)", sentAt: Date().addingTimeInterval(-secondsAgo), seenAt: Date()))
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(d.delivered == 1 ? 0 : 1) }
    app.run()
    exit(1)
}

/// The agent's plist cannot name a log under $HOME, so the agent sends its own stderr there.
func redirectErrorOutput(to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let target = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard target >= 0 else { return }
    dup2(target, STDERR_FILENO)
    close(target)
}

// ----- dispatch

func flag(_ name: String) -> Bool { arguments.contains(name) }
func value(after name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

switch arguments.first {
case "--agent":
    redirectErrorOutput(to: CFG.logURL)
    Runner(settings: loadSettings(), includeOwn: false, dryRun: false, only: nil, writesStatus: true).run()
case "--watch":
    // A mistyped --dry-run must not go on to write real codes to the clipboard.
    var rest = arguments.dropFirst()
    while let option = rest.popFirst() {
        if option == "--only" { _ = rest.popFirst(); continue }
        guard ["--include-own", "--dry-run"].contains(option) else { die("unknown option \(option) for --watch") }
    }
    let only = value(after: "--only")
    if flag("--only"), !Settings.knownSources.contains(only ?? "") { die("--only takes messages, beeper or gmail") }
    Runner(settings: loadSettings(), includeOwn: flag("--include-own"), dryRun: flag("--dry-run"), only: only, writesStatus: false).run()
case "--check-config": exit(checkConfig())
case "--status": exit(reportStatus())
case "--find":
    let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    guard let match = Matcher.find(input) else { exit(1) }
    print(match.code); exit(0)
case "--selftest": exit(SelfTest.run())
case "--test-fixtures":
    guard let path = value(after: "--test-fixtures") else { die("--test-fixtures needs a file") }
    exit(testFixtures(path))
case "--scan-messages": exit(scanMessages(Int(value(after: "--scan-messages") ?? "") ?? 500))
case "--test-deliver": testDeliver(Double(value(after: "--test-deliver") ?? "") ?? 1)
case nil, "--help", "-h": usage(); exit(0)
default:
    FileHandle.standardError.write(Data("[ERROR] unknown option \(arguments.first!)\n".utf8))
    usage(); exit(2)
}
