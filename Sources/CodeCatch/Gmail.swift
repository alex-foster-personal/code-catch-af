// Gmail.swift -- new mail through the `gws` command line tool (installed and signed in by you):
// one history.list every CFG.gmailInterval, and a messages.get only for messages that are new.
//
// Push (users.watch) is not used: it needs a Cloud Pub/Sub topic, a subscription and a pull loop.
import Foundation

final class GmailWatcher {
    private let queue = DispatchQueue(label: "io.github.alex-foster-personal.code-catch-af.gmail")
    private var historyID: String?
    private var seen = Set<String>()
    private var getFailures: [String: Int] = [:]   // id -> failed messages.get attempts
    private let onMessage: (Incoming) -> Void
    private let includeOwn: Bool
    let state = SourceState()
    private var failures = 0

    private let gwsPath: String
    private let keyringBackend: String?

    init(gwsPath: String, keyringBackend: String?, includeOwn: Bool, onMessage: @escaping (Incoming) -> Void) {
        self.gwsPath = gwsPath
        self.keyringBackend = keyringBackend
        self.includeOwn = includeOwn
        self.onMessage = onMessage
    }

    func start() { queue.async { self.tick() } }

    private func tick() {
        do {
            if historyID == nil {
                let profile = try gws(["gmail", "users", "getProfile"], ["userId": "me"])
                guard let id = profile["historyId"] as? String else { throw GwsError(description: "getProfile has no historyId") }
                historyID = id
                Log.ok("gmail: watching from history \(id)")
            } else {
                try poll()
            }
            if failures > 0 { Log.ok("gmail: recovered after \(failures) failed polls") }
            failures = 0
            state.markUp("history \(historyID ?? "?")")
        } catch let error as GwsError where error.historyGone && historyID != nil {
            // history ids expire after a while offline; restart from now (mail in the gap is skipped)
            Log.warn("gmail: history \(historyID ?? "?") expired, restarting from now")
            historyID = nil
            failures += 1
            state.markDown("history expired")
        } catch {
            failures += 1
            state.markDown("\(error)")
            // one line per change of state, not one per failed poll
            if failures == 1 { Log.error("gmail: \(error)") }
        }
        let delay = failures == 0 ? CFG.gmailInterval : min(CFG.gmailMaxBackoff, CFG.gmailInterval * pow(2, Double(min(failures, 6))))
        queue.asyncAfter(deadline: .now() + delay) { self.tick() }
    }

    /// The cursor moves and ids are marked seen only once the whole batch is fetched, so a gws call
    /// that fails once is retried on the next tick instead of losing that message.
    private func poll() throws {
        guard let start = historyID else { return }
        var added: [[String: Any]] = [], next: String?, pageToken: String?
        repeat {
            var params = ["userId": "me", "startHistoryId": start, "historyTypes": "messageAdded"]
            if let pageToken { params["pageToken"] = pageToken }
            let page = try gws(["gmail", "users", "history", "list"], params, historyCall: true)
            added += (page["history"] as? [[String: Any]] ?? []).flatMap { $0["messagesAdded"] as? [[String: Any]] ?? [] }
            next = page["historyId"] as? String ?? next
            pageToken = page["nextPageToken"] as? String
        } while pageToken != nil
        let seenAt = Date()
        var fetched: [(id: String, mail: Parsed)] = []
        var batchError: Error?
        var failedIDs: [String] = [], anyRead = false
        for entry in added {
            guard let message = entry["message"] as? [String: Any], let id = message["id"] as? String,
                  !seen.contains(id), !fetched.contains(where: { $0.id == id }) else { continue }
            let labels = message["labelIds"] as? [String] ?? []
            if labels.contains("DRAFT") { continue }
            // a sent mail lands as SENT only; one sent to yourself carries INBOX too
            if labels.contains("SENT") && !labels.contains("INBOX") && !includeOwn { continue }
            let full: [String: Any]
            do {
                full = try gws(["gmail", "users", "messages", "get"], ["userId": "me", "id": id, "format": "full"])
            } catch let error as GwsError where error.notFound {
                seen.insert(id); continue   // deleted between history and get: nothing to read
            } catch {
                // retried next tick; one message that always fails is dropped after CFG.gmailGetAttempts,
                // so it can never hold the cursor (and every later code) back
                failedIDs.append(id)
                batchError = batchError ?? error
                continue
            }
            anyRead = true
            getFailures[id] = nil
            if let parsed = GmailWatcher.parse(full) { fetched.append((id: id, mail: parsed)) }
        }
        for (id, mail) in fetched {
            seen.insert(id)
            onMessage(Incoming(channel: "Email", source: "gmail", sender: mail.from, text: mail.text,
                               sentAt: mail.received, seenAt: seenAt))
        }
        // a strike counts only when other reads in the batch worked: a network flap that fails every
        // read must never drop a message, only one message that fails on its own
        if anyRead {
            for id in failedIDs {
                getFailures[id, default: 0] += 1
                if getFailures[id]! >= CFG.gmailGetAttempts {
                    seen.insert(id); getFailures[id] = nil
                    Log.warn("gmail: gave up on one message after \(CFG.gmailGetAttempts) failed reads")
                }
            }
        }
        if let batchError { throw batchError }   // delivered what was read; the cursor stays for the rest
        if let next { historyID = next }
        if seen.count > 5000 { seen.removeAll() }
    }

    // ----- parsing (pure, selftested)

    struct Parsed { let from: String; let text: String; let received: Date }

    static func parse(_ message: [String: Any]) -> Parsed? {
        guard let payload = message["payload"] as? [String: Any] else { return nil }
        let headers = payload["headers"] as? [[String: Any]] ?? []
        func header(_ name: String) -> String {
            headers.first { ($0["name"] as? String)?.lowercased() == name }?["value"] as? String ?? ""
        }
        var plain: [String] = [], html: [String] = []
        collectBodies(payload, plain: &plain, html: &html)
        let body = plain.isEmpty ? html.map(stripHTML).joined(separator: "\n") : plain.joined(separator: "\n")
        let ms = Double(message["internalDate"] as? String ?? "") ?? Date().timeIntervalSince1970 * 1000
        return Parsed(from: header("from"), text: "Subject: \(header("subject"))\n\(body)",
                      received: Date(timeIntervalSince1970: ms / 1000))
    }

    static func collectBodies(_ part: [String: Any], plain: inout [String], html: inout [String]) {
        let mime = part["mimeType"] as? String ?? ""
        if let body = part["body"] as? [String: Any], let data = body["data"] as? String, let text = base64URL(data) {
            if mime == "text/plain" { plain.append(text) } else if mime == "text/html" { html.append(text) }
        }
        for child in part["parts"] as? [[String: Any]] ?? [] { collectBodies(child, plain: &plain, html: &html) }
    }

    static func base64URL(_ s: String) -> String? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Text only: style and script blocks dropped (a CSS colour like #333333 is not a code).
    static func stripHTML(_ html: String) -> String {
        var s = html
        for pattern in [#"(?is)<(style|script|head)\b.*?</\1>"#, #"(?i)<br\s*/?>|</(p|div|tr|td|li|h\d)>"#, #"<[^>]+>"#] {
            let replacement = pattern.contains("br") ? "\n" : " "
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&zwnj;": ""]
        for (k, v) in entities { s = s.replacingOccurrences(of: k, with: v) }
        return s.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
    }

    // ----- gws

    struct GwsError: Error, CustomStringConvertible {
        let description: String
        var code = 0
        var historyCall = false
        var notFound: Bool { code == 404 }
        /// only a 404 from history.list means the start id expired
        var historyGone: Bool { historyCall && code == 404 }
    }

    /// launchd gives a short PATH and does not read your shell profile. A `gws` that is a script
    /// (`#!/usr/bin/env node`) needs its own folder on PATH, and a keyring backend you export in the
    /// shell has to be repeated in the settings file ("gwsKeyringBackend").
    static func environment(_ base: [String: String], gwsPath: String, keyringBackend: String?) -> [String: String] {
        var env = base
        env["PATH"] = (gwsPath as NSString).deletingLastPathComponent + ":" + (base["PATH"] ?? "/usr/bin:/bin")
        if let keyringBackend { env["GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND"] = keyringBackend }
        return env
    }

    func gws(_ command: [String], _ params: [String: String], historyCall: Bool = false) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gwsPath)
        let paramJSON = String(data: try JSONSerialization.data(withJSONObject: params), encoding: .utf8)!
        process.arguments = command + ["--params", paramJSON]
        process.environment = GmailWatcher.environment(ProcessInfo.processInfo.environment, gwsPath: gwsPath, keyringBackend: keyringBackend)
        // stdout and stderr go to files, so neither can fill a pipe and block; a hung gws is killed
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("code-catch-gws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("out"), errURL = dir.appendingPathComponent("err")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: outURL), errHandle = try FileHandle(forWritingTo: errURL)
        defer { try? outHandle.close(); try? errHandle.close() }
        process.standardOutput = outHandle; process.standardError = errHandle
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + CFG.gwsTimeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL); _ = exited.wait(timeout: .now() + 2) }
            throw GwsError(description: "gws \(command.suffix(2).joined(separator: " ")) hung for \(Int(CFG.gwsTimeout))s and was killed", historyCall: historyCall)
        }
        let stdout = (try? Data(contentsOf: outURL)) ?? Data()
        let stderr = String(data: (try? Data(contentsOf: errURL)) ?? Data(), encoding: .utf8) ?? ""
        let json = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any]
        if let error = json?["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? 0
            let message = "gws \(command.suffix(2).joined(separator: " ")): \(code) \(error["message"] as? String ?? "?")"
            throw GwsError(description: message, code: code, historyCall: historyCall)
        }
        guard process.terminationStatus == 0, let json else {
            let tail = stderr.split(separator: "\n").filter { !$0.contains("keyring backend") }.suffix(2).joined(separator: " | ")
            throw GwsError(description: "gws \(command.suffix(2).joined(separator: " ")) exit \(process.terminationStatus): \(tail)", historyCall: historyCall)
        }
        return json
    }
}
