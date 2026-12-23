// Config.swift -- fixed values, and the user's settings file.
import Foundation

enum CFG {
    static let label = "io.github.alex-foster-personal.code-catch-af"
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let logURL = URL(fileURLWithPath: "\(home)/Library/Logs/\(label).log")
    static let statusURL = URL(fileURLWithPath: "\(home)/Library/Application Support/code-catch-af/status.json")
    static let settingsPath = "\(home)/.config/code-catch-af/config.json"
    static let settingsEnv = "CODE_CATCH_CONFIG"

    // delivery
    static let dedupeWindow: TimeInterval = 600  // the same code on two channels within 10 min is one code
    static let maxMessageAge: TimeInterval = 600 // older than this is backfill or an edit: never delivered

    // SMS / iMessage
    static let chatDB = "\(home)/Library/Messages/chat.db"
    static let messagesCoalesce: TimeInterval = 0.05
    static let messagesSafetyPoll: TimeInterval = 5
    static let messagesRetry: TimeInterval = 30

    // Beeper Desktop
    static let beeperBase = "http://127.0.0.1:23373"
    static let beeperPing: TimeInterval = 30
    static let beeperPongTimeout: TimeInterval = 10
    static let beeperMinBackoff: TimeInterval = 2
    static let beeperMaxBackoff: TimeInterval = 60

    // Gmail
    static let gmailInterval: TimeInterval = 3
    static let gmailMaxBackoff: TimeInterval = 120
    static let gwsTimeout: TimeInterval = 20
    static let gmailGetAttempts = 3

    static let statusEvery: TimeInterval = 60
    static let statusMaxAge: TimeInterval = 300
}

/// The settings file. See README.md for each key.
struct Settings: Equatable {
    static let knownSources = ["messages", "beeper", "gmail"]
    static let knownKeys: Set<String> = ["sources", "beeperToken", "gwsPath", "gwsKeyringBackend", "sound"]

    var sources = ["messages"]
    var beeperToken: String?
    var gwsPath: String?
    var gwsKeyringBackend: String?
    var sound = "Hero"   // a macOS system sound; "" for silence

    struct Invalid: Error, CustomStringConvertible { let description: String }

    static func parse(_ data: Data) throws -> Settings {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Invalid(description: "not a JSON object")
        }
        let unknown = json.keys.filter { !knownKeys.contains($0) }.sorted()
        if !unknown.isEmpty { throw Invalid(description: "unknown key: \(unknown.joined(separator: ", "))") }
        func string(_ key: String) throws -> String? {
            guard let value = json[key] else { return nil }
            guard let s = value as? String else { throw Invalid(description: "\"\(key)\" must be a string") }
            return s
        }
        var s = Settings()
        if let value = json["sources"] {
            guard let list = value as? [String], !list.isEmpty, list.allSatisfy(knownSources.contains) else {
                throw Invalid(description: "\"sources\" must be a non-empty list of: \(knownSources.joined(separator: ", "))")
            }
            // a source listed twice is one watcher: the status file is keyed by source name
            s.sources = knownSources.filter(list.contains)
        }
        s.beeperToken = try string("beeperToken")
        s.gwsPath = try string("gwsPath")
        s.gwsKeyringBackend = try string("gwsKeyringBackend")
        s.sound = try string("sound") ?? s.sound
        return s
    }

    /// Why a source cannot start, or nil.
    func problem(for source: String) -> String? {
        switch source {
        case "beeper" where (beeperToken ?? "").isEmpty:
            return "the beeper source needs \"beeperToken\" in the settings file"
        case "gmail" where (gwsPath ?? "").isEmpty:
            return "the gmail source needs \"gwsPath\" in the settings file (run: which gws)"
        case "gmail" where !FileManager.default.isExecutableFile(atPath: gwsPath!):
            return "\"gwsPath\" is not an executable file: \(gwsPath!)"
        default:
            return nil
        }
    }

    /// No file at the default path means the defaults. A path named in CODE_CATCH_CONFIG must exist.
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Settings {
        let named = environment[CFG.settingsEnv]
        let path = named ?? CFG.settingsPath
        if named == nil && !FileManager.default.fileExists(atPath: path) { return Settings() }
        do {
            return try parse(try Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            throw Invalid(description: "settings file \(path): \(error)")
        }
    }
}

/// One watcher's health, for the status file. Written on the watcher's queue, read on main: locked.
final class SourceState {
    private let lock = NSLock()
    private var _up = false
    private var _detail = "starting"

    var up: Bool { lock.withLock { _up } }
    var detail: String { lock.withLock { _detail } }
    func markUp(_ detail: String) { lock.withLock { _up = true; _detail = detail } }
    func markDown(_ detail: String) { lock.withLock { _up = false; _detail = detail } }
}
