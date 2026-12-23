// Deliver.swift -- one code found: dedupe it, put it on the clipboard,
// show a notification, play the sound. Also the log, which never holds a code.
import AppKit
import Foundation
import UserNotifications

/// One message that may hold a code, from any source.
struct Incoming {
    let channel: String      // "SMS", "iMessage", "WhatsApp", "Email", ...
    let source: String       // "messages" | "beeper" | "gmail": which watcher saw it
    let sender: String       // phone, short code, display name, From header
    let text: String
    let sentAt: Date         // the message's own timestamp (sent, or received by the server)
    let seenAt: Date         // when the watcher read it
}

enum Log {
    static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static func line(_ level: String, _ message: String) {
        FileHandle.standardError.write(Data("\(formatter.string(from: Date())) [\(level)] \(message)\n".utf8))
    }
    static func ok(_ m: String) { line("OK", m) }
    static func info(_ m: String) { line("..", m) }
    static func warn(_ m: String) { line("WARN", m) }
    static func error(_ m: String) { line("ERROR", m) }

    /// The log carries a code's length, never its characters.
    static func redact(_ code: String) -> String { String(repeating: "*", count: code.count) + "(\(code.count))" }
}

/// Pure dedupe: the same code arriving on two channels (iMessage via chat.db AND via Beeper, an
/// SMS AND an email) is delivered once.
struct Deduper {
    var window: TimeInterval
    private(set) var recent: [String: Date] = [:]

    init(window: TimeInterval) { self.window = window }

    mutating func isNew(_ code: String, at now: Date) -> Bool {
        recent = recent.filter { now.timeIntervalSince($0.value) < window }
        if recent[code] != nil { return false }
        recent[code] = now
        return true
    }
}

final class Deliverer {
    private let queue = DispatchQueue(label: "io.github.alex-foster-personal.code-catch-af.deliver")
    private var deduper = Deduper(window: CFG.dedupeWindow)
    private let dryRun: Bool
    private let soundName: String
    private var _delivered = 0
    private let countLock = NSLock()
    /// read from main (status file), written on the deliver queue. A lock, not queue.sync: the deliver
    /// queue itself waits on main (DispatchQueue.main.sync), so main must never wait on it.
    var delivered: Int { countLock.withLock { _delivered } }

    init(dryRun: Bool, soundName: String) {
        self.dryRun = dryRun
        self.soundName = soundName
    }

    /// Called from any watcher's queue.
    func consider(_ message: Incoming) {
        queue.async { self.handle(message) }
    }

    private func handle(_ m: Incoming) {
        let age = Date().timeIntervalSince(m.sentAt)
        guard age < CFG.maxMessageAge else { return }   // backfill or an edit of an old message
        guard let match = Matcher.find(m.text) else { return }
        guard deduper.isNew(match.code, at: Date()) else {
            Log.info("duplicate code=\(Log.redact(match.code)) channel=\(m.channel) source=\(m.source) skipped")
            return
        }
        let named = Matcher.service(in: m.text, code: match.code)
        var service = named ?? Deliverer.shortSender(m.sender)
        if service.contains(match.code) || service.isEmpty { service = m.channel }
        // the log takes only a name read from the text: a sender can be a phone number or a person
        let logged = named ?? "-"
        let started = Date()
        var kept = true
        DispatchQueue.main.sync {
            if !dryRun { kept = Deliverer.copy(match.code) }
            Deliverer.notify(code: match.code, service: service, channel: m.channel, dryRun: dryRun)
        }
        if !dryRun && !soundName.isEmpty { DispatchQueue.main.async { Deliverer.playSound(self.soundName) } }
        let ms = { (a: Date, b: Date) in Int((b.timeIntervalSince(a) * 1000).rounded()) }
        guard kept else {
            Log.error("NOT on the clipboard after 2 writes: channel=\(m.channel) source=\(m.source) service=\"\(logged)\" code=\(Log.redact(match.code))")
            return
        }
        countLock.withLock { _delivered += 1 }
        Log.ok("delivered channel=\(m.channel) source=\(m.source) service=\"\(logged)\" code=\(Log.redact(match.code)) rule=\(match.rule)"
               + " arrival_to_clipboard_ms=\(ms(m.sentAt, Date())) seen_to_clipboard_ms=\(ms(m.seenAt, Date())) deliver_ms=\(ms(started, Date()))"
               + (dryRun ? " dry_run=1" : ""))
    }

    // ----- effects (main thread)

    /// Writes the code and reads it back, with one retry: "delivered" is only logged for a code the
    /// pasteboard holds.
    static func copy(_ code: String) -> Bool {
        let pb = NSPasteboard.general
        for attempt in 1...2 {
            pb.clearContents()
            let accepted = pb.setString(code, forType: .string)
            if accepted, pb.string(forType: .string) == code { return true }
            Log.warn("clipboard did not keep the code (attempt \(attempt), accepted=\(accepted), changeCount=\(pb.changeCount))")
            usleep(50_000)
        }
        return false
    }

    /// No sound of its own: the one sound is playSound, set by "sound" in the settings file.
    static func notificationContent(code: String, service: String, channel: String, dryRun: Bool) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Code \(code) from \(service) (\(channel))"
        content.body = dryRun ? "Test run: nothing was copied" : "Copied and ready to paste"
        content.sound = nil
        return content
    }

    /// Notifications need an app bundle: the bare binary from `swift build` would crash asking for them.
    static var canNotify: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func notify(code: String, service: String, channel: String, dryRun: Bool) {
        guard canNotify else { return }
        let content = notificationContent(code: code, service: service, channel: channel, dryRun: dryRun)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Log.error("notification not shown: \(error.localizedDescription)") }
        }
    }

    static func playSound(_ name: String) {
        guard let sound = NSSound(named: name) else {
            Log.error("system sound \(name) not found")
            return
        }
        sound.play()
    }

    /// "Example <no-reply@example.com>" becomes "Example"; a bare phone number or address stays as is.
    static func shortSender(_ sender: String) -> String {
        if let lt = sender.firstIndex(of: "<") {
            let name = sender[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            if !name.isEmpty { return name }
            let addr = sender[sender.index(after: lt)...].split(separator: "@").last.map(String.init) ?? sender
            return addr.trimmingCharacters(in: CharacterSet(charactersIn: ">"))
        }
        return sender
    }

    static func requestNotificationPermission() {
        guard canNotify else { Log.warn("not running from an app bundle: no notifications"); return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            if let error { Log.error("notification permission request failed: \(error.localizedDescription)") }
            Log.info("notifications authorized=\(granted)")
        }
    }
}
