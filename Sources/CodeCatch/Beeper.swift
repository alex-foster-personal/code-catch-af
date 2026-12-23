// Beeper.swift -- WhatsApp, Signal, Telegram and every other network bridged into this Mac's
// Beeper Desktop, pushed over its WebSocket (/v1/ws): `message.upserted` arrives the moment Beeper
// has the message. Delivery is at-most-once with no replay, so after a reconnect nothing is
// refetched: a code is only useful for a few minutes anyway, and reconnects take seconds.
//
// The access token comes from the settings file and is never logged.
import Foundation

final class BeeperWatcher: NSObject, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "io.github.alex-foster-personal.code-catch-af.beeper")
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private let token: String
    private var seen = Set<String>()
    private var backoff: TimeInterval = CFG.beeperMinBackoff
    private let onMessage: (Incoming) -> Void
    private let includeOwn: Bool
    private var networks: [String: String] = [:]   // accountID -> "WhatsApp"
    let state = SourceState()

    init(token: String, includeOwn: Bool, onMessage: @escaping (Incoming) -> Void) {
        self.token = token
        self.includeOwn = includeOwn
        self.onMessage = onMessage
        super.init()
        let opq = OperationQueue(); opq.underlyingQueue = queue; opq.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .default, delegate: self, delegateQueue: opq)
    }

    func start() { queue.async { self.connect() } }

    private func connect() {
        do {
            networks = try fetchNetworks()
        } catch {
            fail("\(error)")
            return
        }
        var request = URLRequest(url: URL(string: CFG.beeperBase.replacingOccurrences(of: "http", with: "ws") + "/v1/ws")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self, task === self.task else { return }
            switch result {
            case .failure(let error):
                self.fail("websocket: \(error.localizedDescription)")
            case .success(let frame):
                if case .string(let text) = frame { self.handle(text, task: task) }
                else if case .data(let data) = frame, let text = String(data: data, encoding: .utf8) { self.handle(text, task: task) }
                self.receive(task)
            }
        }
    }

    private func handle(_ text: String, task: URLSessionWebSocketTask) {
        guard let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "ready":
            let subscribe = #"{"type":"subscriptions.set","chatIDs":["*"],"app":{"state":false}}"#
            task.send(.string(subscribe)) { error in
                if let error { self.queue.async { if task === self.task { self.fail("subscribe: \(error)") } } }
            }
        case "subscriptions.updated":
            backoff = CFG.beeperMinBackoff
            state.markUp("subscribed to every chat")
            Log.ok("beeper: subscribed to every chat on \(Set(networks.values).sorted().joined(separator: ", "))")
            ping(task)
        case "message.upserted":
            let seenAt = Date()
            for entry in event["entries"] as? [[String: Any]] ?? [] {
                guard let message = BeeperWatcher.parse(entry, networks: networks, includeOwn: includeOwn) else { continue }
                guard seen.insert(message.id).inserted else { continue }
                onMessage(Incoming(channel: message.network, source: "beeper", sender: message.sender,
                                   text: message.text, sentAt: message.timestamp, seenAt: seenAt))
            }
            if seen.count > 5000 { seen.removeAll() }
        case "error":
            Log.warn("beeper: server error \(event["message"] as? String ?? "with no message")")
        default:
            break
        }
    }

    /// A Desktop that hangs without closing the socket answers no pong: after CFG.beeperPongTimeout
    /// that is a failure, so a hung Beeper cannot sit marked "up" while delivering nothing.
    private func ping(_ task: URLSessionWebSocketTask) {
        queue.asyncAfter(deadline: .now() + CFG.beeperPing) { [weak self] in
            guard let self, task === self.task else { return }
            var answered = false
            task.sendPing { error in
                self.queue.async {
                    guard task === self.task else { return }   // a ping from a socket already replaced
                    answered = true
                    if let error { self.fail("ping: \(error.localizedDescription)") } else { self.ping(task) }
                }
            }
            self.queue.asyncAfter(deadline: .now() + CFG.beeperPongTimeout) {
                if !answered, task === self.task { self.fail("no pong in \(Int(CFG.beeperPongTimeout))s") }
            }
        }
    }

    private func fail(_ why: String) {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        if state.up || state.detail != why { Log.error("beeper: \(why); reconnecting in \(Int(backoff))s") }
        state.markDown(why)
        let delay = backoff
        backoff = min(backoff * 2, CFG.beeperMaxBackoff)
        queue.asyncAfter(deadline: .now() + delay) { self.connect() }
    }

    // ----- parsing (pure, selftested)

    struct Message { let id: String; let network: String; let sender: String; let text: String; let timestamp: Date }

    static func parse(_ entry: [String: Any], networks: [String: String], includeOwn: Bool) -> Message? {
        guard let id = entry["id"] as? String, let text = entry["text"] as? String, !text.isEmpty else { return nil }
        if (entry["isSender"] as? Bool ?? false) && !includeOwn { return nil }
        if entry["isDeleted"] as? Bool ?? false { return nil }
        if let type = entry["type"] as? String, type != "TEXT", type != "NOTICE" { return nil }
        let account = entry["accountID"] as? String ?? ""
        let network = networks[account] ?? account.split(separator: ".").first.map(String.init) ?? "Beeper"
        let stamp = (entry["timestamp"] as? String).flatMap(parseDate) ?? Date()
        let chat = entry["chatID"] as? String ?? ""
        return Message(id: "\(chat)/\(id)", network: network, sender: entry["senderName"] as? String ?? entry["senderID"] as? String ?? "?",
                       text: text, timestamp: stamp)
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    // ----- HTTP

    struct BeeperError: Error, CustomStringConvertible { let description: String }

    private func get(_ path: String) throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: CFG.beeperBase + path)!, timeoutInterval: 5)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let done = DispatchSemaphore(value: 0)
        var result: (Int, Data) = (0, Data())
        var failure: Error?
        URLSession.shared.dataTask(with: request) { data, response, error in
            failure = error
            result = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data())
            done.signal()
        }.resume()
        done.wait()
        if let failure { throw BeeperError(description: "GET \(path): \(failure.localizedDescription) (is Beeper Desktop running?)") }
        return result
    }

    private func fetchNetworks() throws -> [String: String] {
        let (status, data) = try get("/v1/accounts")
        guard status == 200 else { throw BeeperError(description: "GET /v1/accounts: \(status)\(status == 401 ? " (check \"beeperToken\", then restart)" : "")") }
        let json = try JSONSerialization.jsonObject(with: data)
        let items = json as? [[String: Any]] ?? (json as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var map: [String: String] = [:]
        for a in items { if let id = a["accountID"] as? String { map[id] = a["network"] as? String ?? id } }
        return map
    }
}
