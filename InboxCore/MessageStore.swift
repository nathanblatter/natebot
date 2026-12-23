import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Read-only access to Messages' chat.db.
public final class MessageStore {
    private var db: OpaquePointer?
    private let home: String

    public struct Unreadable: Error, CustomStringConvertible {
        public let description: String
    }

    public init(path: String, home: String = NSHomeDirectory()) throws {
        self.home = home
        // Opening succeeds lazily; the first query is what macOS refuses without Full Disk Access.
        let code = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK else {
            let why = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            throw Unreadable(description: why)
        }
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { sqlite3_close(db) }

    public func lastRowID() throws -> Int64 {
        try rows("SELECT COALESCE(MAX(ROWID), 0) FROM message") { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    /// Messages after `rowID` that `audience` accepts, oldest first. `ready` is false while an
    /// attachment is still downloading.
    public func messages(after rowID: Int64, for audience: Audience) throws -> [(message: Inbound, ready: Bool)] {
        let marks = audience.senders.map { _ in "?" }.joined(separator: ",")
        // Tapbacks (associated_message_type) are not messages.
        let sql = """
            SELECT m.ROWID, m.guid, h.id, m.text, m.attributedBody, m.date, m.thread_originator_guid
            FROM message m JOIN handle h ON m.handle_id = h.ROWID
            WHERE m.ROWID > ? AND m.is_from_me = 0 AND LOWER(h.id) IN (\(marks))
              AND COALESCE(m.associated_message_type, 0) = 0
            ORDER BY m.ROWID
            """
        let found = try rows(sql, bind: [.int(rowID)] + audience.senders.map { .text($0) }) { s in
            (id: sqlite3_column_int64(s, 0), guid: Self.string(s, 1), sender: Self.string(s, 2),
             text: Self.body(s, text: 3, blob: 4), date: Self.date(s, 5), thread: Self.string(s, 6))
        }
        return try found.compactMap { row in
            let (attachments, ready) = try self.attachments(of: row.id)
            let message = Inbound(
                rowID: row.id, guid: row.guid, sender: row.sender, text: row.text, date: row.date,
                attachments: attachments, replyTo: row.thread.isEmpty ? nil : try original(row.thread)
            )
            guard audience.accepts(message) else { return nil }
            return (message, ready)
        }
    }

    private func original(_ guid: String) throws -> Inbound.Original? {
        let sql = """
            SELECT m.guid, m.text, m.attributedBody, m.date, m.is_from_me, c.chat_identifier
            FROM message m
            LEFT JOIN chat_message_join j ON j.message_id = m.ROWID
            LEFT JOIN chat c ON c.ROWID = j.chat_id
            WHERE m.guid = ? LIMIT 1
            """
        return try rows(sql, bind: [.text(guid)]) { s in
            Inbound.Original(guid: Self.string(s, 0), text: Self.body(s, text: 1, blob: 2), date: Self.date(s, 3),
                             fromMe: sqlite3_column_int(s, 4) == 1, chat: Self.string(s, 5))
        }.first
    }

    private func attachments(of messageID: Int64) throws -> ([InboundAttachment], ready: Bool) {
        let sql = """
            SELECT a.filename, COALESCE(a.mime_type, '')
            FROM message_attachment_join j JOIN attachment a ON j.attachment_id = a.ROWID
            WHERE j.message_id = ?
            """
        var ready = true
        let files = try rows(sql, bind: [.int(messageID)]) { s -> InboundAttachment? in
            var path = Self.string(s, 0)
            if path.hasPrefix("~/") { path = self.home + path.dropFirst(1) }
            var isDir: ObjCBool = false
            guard !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                ready = false
                return nil
            }
            return InboundAttachment(path: path, mime: Self.string(s, 1))
        }
        return (files.compactMap { $0 }, ready)
    }

    // MARK: - SQLite

    private enum Value { case int(Int64), text(String) }

    private func rows<T>(_ sql: String, bind values: [Value] = [], _ read: (OpaquePointer) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        for (i, value) in values.enumerated() {
            switch value {
            case .int(let n): sqlite3_bind_int64(stmt, Int32(i + 1), n)
            case .text(let t): sqlite3_bind_text(stmt, Int32(i + 1), t, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            }
        }
        var out: [T] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: out.append(read(stmt))
            case SQLITE_DONE: return out
            default: throw failure()
            }
        }
    }

    private func failure() -> Unreadable { Unreadable(description: String(cString: sqlite3_errmsg(db))) }

    private static func string(_ s: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(s, column).map { String(cString: $0) } ?? ""
    }

    /// chat.db stores nanoseconds since 2001.
    private static func date(_ s: OpaquePointer, _ column: Int32) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(sqlite3_column_int64(s, column)) / 1e9)
    }

    private static func body(_ s: OpaquePointer, text: Int32, blob: Int32) -> String {
        var out = string(s, text)
        if out.isEmpty, let bytes = sqlite3_column_blob(s, blob) {
            out = attributedText(Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, blob))))
        }
        // U+FFFC stands where an attachment sits in the text.
        return out.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The string inside an `attributedBody` typedstream. Some macOS versions leave `text` empty
    /// and keep the message only there.
    static func attributedText(_ data: Data) -> String {
        guard let marker = data.range(of: Data("NSString".utf8)) else { return "" }
        let b = [UInt8](data[marker.upperBound...].dropFirst(5))
        func field(_ width: Int) -> (Int, Int)? {
            guard b.count > width else { return nil }
            return ((0..<width).reduce(0) { $0 | Int(b[1 + $1]) << (8 * $1) }, 1 + width)
        }
        guard let first = b.first,
              let (length, start) = first == 0x81 ? field(2) : first == 0x82 ? field(4) : (Int(first), 1),
              start + length <= b.count else { return "" }
        return String(decoding: b[start..<(start + length)], as: UTF8.self)
    }
}
