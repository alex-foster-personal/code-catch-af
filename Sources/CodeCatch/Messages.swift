// Messages.swift -- SMS and iMessage, read from ~/Library/Messages/chat.db the moment Messages
// writes it. iPhone text message forwarding lands SMS here as well.
//
// Event-driven: a vnode watch on chat.db-wal (Messages commits every new row to the WAL first)
// fires a read of the rows after the last ROWID seen. A slow safety poll catches a WAL that was
// replaced between watches. Reading the database needs Full Disk Access for this app.
import Foundation
import SQLite3

final class MessagesWatcher {
    let dbPath: String
    private let queue = DispatchQueue(label: "io.github.alex-foster-personal.code-catch-af.messages")
    private var db: OpaquePointer?
    private var lastRowID: Int64 = 0
    private var walSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var pending = false
    private let onMessage: (Incoming) -> Void
    private let includeOwn: Bool
    let state = SourceState()

    init(dbPath: String, includeOwn: Bool, onMessage: @escaping (Incoming) -> Void) {
        self.dbPath = dbPath
        self.includeOwn = includeOwn
        self.onMessage = onMessage
    }

    func start() {
        queue.async {
            do {
                try self.open()
                self.lastRowID = try self.maxRowID()
                self.state.markUp("watching from ROWID \(self.lastRowID)")
                Log.ok("messages: watching \(self.dbPath) from ROWID \(self.lastRowID)")
            } catch {
                // one line per change of state, not one per retry
                if self.state.detail != "\(error)" { Log.error("messages: \(error) (does Code Catch have Full Disk Access?)") }
                self.state.markDown("\(error)")
                self.queue.asyncAfter(deadline: .now() + CFG.messagesRetry) { self.start() }
                return
            }
            self.watchFiles()
            self.safetyPoll()
        }
    }

    // ----- watching

    private func watchFiles() {
        walSource?.cancel(); dirSource?.cancel()
        walSource = makeSource(path: dbPath + "-wal", events: [.write, .extend, .delete, .rename]) { [weak self] events in
            guard let self else { return }
            if events.contains(.delete) || events.contains(.rename) { self.watchFiles() }
            self.scheduleRead()
        }
        // The directory changes when the WAL is created or swapped; re-arm the file watch then.
        dirSource = makeSource(path: (dbPath as NSString).deletingLastPathComponent, events: [.write]) { [weak self] _ in
            guard let self else { return }
            if self.walSource == nil { self.watchFiles() }
            self.scheduleRead()
        }
    }

    private func makeSource(path: String, events: DispatchSource.FileSystemEvent,
                            handler: @escaping (DispatchSource.FileSystemEvent) -> Void) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
        source.setEventHandler { handler(source.data) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// Coalesce a burst of WAL writes (one message is several page writes) into one read.
    private func scheduleRead() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + CFG.messagesCoalesce) {
            self.pending = false
            self.readNew()
        }
    }

    private func safetyPoll() {
        queue.asyncAfter(deadline: .now() + CFG.messagesSafetyPoll) {
            self.readNew()
            self.safetyPoll()
        }
    }

    // ----- reading

    private func readNew() {
        let seenAt = Date()
        do {
            try open()   // no-op while open; reopens after a failure (chat.db replaced, access revoked and back)
            let rows = try newRows(after: lastRowID)
            for row in rows {
                lastRowID = max(lastRowID, row.rowID)
                if row.isFromMe && !includeOwn { continue }
                guard let text = row.text, !text.isEmpty else { continue }
                onMessage(Incoming(channel: row.service, source: "messages",
                                   sender: row.handle ?? "unknown", text: text, sentAt: row.date, seenAt: seenAt))
            }
            state.markUp("ROWID \(lastRowID)")
        } catch {
            if state.detail != "\(error)" { Log.error("messages: read failed: \(error)") }   // once per change
            state.markDown("\(error)")
            if let db { sqlite3_close(db) }
            db = nil
        }
    }

    struct Row { let rowID: Int64; let text: String?; let date: Date; let isFromMe: Bool; let service: String; let handle: String? }

    struct DBError: Error, CustomStringConvertible { let description: String }

    /// For --scan-messages: open on the caller's thread and return the newest ROWID.
    func openAndMaxRowID() throws -> Int64 { try open(); return try maxRowID() }

    private func open() throws {
        if db != nil { return }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "rc \(rc)"
            sqlite3_close(handle)
            throw DBError(description: "cannot open chat.db: \(msg)")
        }
        sqlite3_busy_timeout(handle, 2000)
        db = handle
        do { _ = try maxRowID() } catch {   // a TCC refusal can show on the first read rather than on open
            sqlite3_close(handle); db = nil; throw error
        }
    }

    private func maxRowID() throws -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(ROWID),0) FROM message", -1, &stmt, nil) == SQLITE_OK else {
            throw DBError(description: "cannot read chat.db: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw DBError(description: "MAX(ROWID) returned no row") }
        return sqlite3_column_int64(stmt, 0)
    }

    func newRows(after rowID: Int64) throws -> [Row] {
        let sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.date, m.is_from_me, IFNULL(m.service,''), h.id
            FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.ROWID > ? ORDER BY m.ROWID LIMIT 200
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError(description: "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowID)
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw DBError(description: "step failed: \(String(cString: sqlite3_errmsg(db)))") }
            var text = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            if text == nil || text!.isEmpty, let blob = sqlite3_column_blob(stmt, 2) {
                text = MessagesWatcher.decodeAttributedBody(Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 2))))
            }
            rows.append(Row(rowID: sqlite3_column_int64(stmt, 0), text: text,
                            date: MessagesWatcher.appleDate(sqlite3_column_int64(stmt, 3)),
                            isFromMe: sqlite3_column_int(stmt, 4) != 0,
                            service: String(cString: sqlite3_column_text(stmt, 5)),
                            handle: sqlite3_column_text(stmt, 6).map { String(cString: $0) }))
        }
        return rows
    }

    /// chat.db `date` is nanoseconds since 2001-01-01 (seconds on very old rows).
    static func appleDate(_ raw: Int64) -> Date {
        let seconds = raw > 1_000_000_000_000 ? Double(raw) / 1e9 : Double(raw)
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// The plain string inside an NSAttributedString typedstream (newer macOS leaves `text` NULL).
    /// Layout after the "NSString" class name: 5 bytes, then a length (one byte, or 0x81 + UInt16 LE,
    /// or 0x82 + UInt32 LE), then that many UTF-8 bytes.
    static func decodeAttributedBody(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard let at = bytes.firstRange(of: marker)?.upperBound else { return nil }
        var i = at + 5
        guard i < bytes.count else { return nil }
        var length = Int(bytes[i]); i += 1
        if length == 0x81 {
            guard i + 2 <= bytes.count else { return nil }
            length = Int(bytes[i]) | Int(bytes[i + 1]) << 8; i += 2
        } else if length == 0x82 {
            guard i + 4 <= bytes.count else { return nil }
            length = Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24; i += 4
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(bytes: bytes[i..<(i + length)], encoding: .utf8)
    }
}
