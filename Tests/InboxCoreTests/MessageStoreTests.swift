import Foundation
import SQLite3
import Testing
@testable import InboxCore

private let me = "me@example.com"
private let phone = "+15550100001"
private let audience = Audience(trusted: "Me@Example.com", aliases: [phone])

/// A chat.db with just the tables and columns the reader uses.
private final class FakeMessages {
    let path = NSTemporaryDirectory() + "chat-\(UUID().uuidString).db"
    private var db: OpaquePointer?

    init() {
        sqlite3_open(path, &db)
        run("""
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER,
                date INTEGER, is_from_me INTEGER, thread_originator_guid TEXT, associated_message_type INTEGER);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT, mime_type TEXT);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
            INSERT INTO handle VALUES (1, '\(me)'), (2, '\(phone)'), (3, 'stranger@example.com');
            INSERT INTO chat VALUES (1, '\(me)'), (2, '\(phone)'), (3, 'stranger@example.com');
            """)
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(atPath: path)
    }

    func run(_ sql: String) {
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    func add(_ id: Int, _ text: String, chat: Int, fromMe: Bool = false, day: Int = 1, thread: String? = nil, tapback: Int = 0) {
        let date = Int64(day) * 86_400 * 1_000_000_000
        run("""
            INSERT INTO message VALUES (\(id), 'g\(id)', '\(text)', NULL, \(chat), \(date), \(fromMe ? 1 : 0),
                \(thread.map { "'\($0)'" } ?? "NULL"), \(tapback));
            INSERT INTO chat_message_join VALUES (\(chat), \(id));
            """)
    }

    func read(after: Int64 = 0) throws -> [Inbound] {
        try MessageStore(path: path).messages(after: after, for: audience).map(\.message)
    }
}

@Test func aSwipeReplyCarriesTheMessageItPointsAtHoweverManyCameBetween() throws {
    let db = FakeMessages()
    db.add(1, "Quick check-in", chat: 1, fromMe: true, day: 1)
    for id in 2...40 { db.add(id, "noise", chat: 1, fromMe: true, day: 3) }
    db.add(41, "7", chat: 1, day: 5, thread: "g1")
    let got = try db.read()
    #expect(got.map(\.text) == ["7"])
    #expect(got[0].replyTo?.text == "Quick check-in")
    #expect(got[0].replyTo?.date == Date(timeIntervalSinceReferenceDate: 86_400))
}

@Test func thePhoneNumberCountsOnlyWhenItSwipesOnANatebotText() throws {
    let db = FakeMessages()
    db.add(1, "natebot text", chat: 1, fromMe: true)
    db.add(2, "another agent asks something", chat: 2, fromMe: true)
    db.add(3, "answer to natebot", chat: 2, thread: "g1")
    db.add(4, "answer to the other agent", chat: 2, thread: "g2")
    db.add(5, "not a reply", chat: 2)
    #expect(try db.read().map(\.text) == ["answer to natebot"])
}

@Test func strangersAndTapbacksAreIgnored() throws {
    let db = FakeMessages()
    db.add(1, "natebot text", chat: 1, fromMe: true)
    db.add(2, "hello", chat: 3, thread: "g1")
    db.add(3, "Liked it", chat: 1, tapback: 2001)
    db.add(4, "plain", chat: 1)
    let got = try db.read()
    #expect(got.map(\.text) == ["plain"])
    #expect(got[0].replyTo == nil)
}

@Test func onlyMessagesAfterTheCursorInOrder() throws {
    let db = FakeMessages()
    for id in 1...4 { db.add(id, "m\(id)", chat: 1) }
    #expect(try db.read(after: 2).map(\.text) == ["m3", "m4"])
    #expect(try MessageStore(path: db.path).lastRowID() == 4)
}

@Test func aMessageIsNotReadyUntilItsAttachmentIsOnDisk() throws {
    let db = FakeMessages()
    let file = NSTemporaryDirectory() + "\(UUID().uuidString).jpg"
    db.add(1, "\u{FFFC}", chat: 1)
    db.run("INSERT INTO attachment VALUES (1, '\(file)', 'image/jpeg'); INSERT INTO message_attachment_join VALUES (1, 1);")
    let store = try MessageStore(path: db.path)
    #expect(try store.messages(after: 0, for: audience).map(\.ready) == [false])
    FileManager.default.createFile(atPath: file, contents: Data([1]))
    defer { try? FileManager.default.removeItem(atPath: file) }
    let (message, ready) = try #require(try store.messages(after: 0, for: audience).first)
    #expect(ready && message.text.isEmpty)
    #expect(message.attachments == [InboundAttachment(path: file, mime: "image/jpeg")])
}

@Test(arguments: ["7", String(repeating: "é", count: 200)])
func textKeptOnlyInTheAttributedBody(text: String) throws {
    let utf8 = Array(text.utf8)
    let length = utf8.count < 0x80 ? [UInt8(utf8.count)] : [0x81, UInt8(utf8.count & 0xff), UInt8(utf8.count >> 8)]
    let blob = Data("streamtyped NSString".utf8) + Data([1, 0x94, 0x84, 1, 0x2b]) + Data(length) + Data(utf8) + Data([0x86, 0x84])
    #expect(MessageStore.attributedText(blob) == text)
    #expect(MessageStore.attributedText(blob.prefix(26)) == "")  // cut off before the text
}

@Test func anUnreadableDatabaseIsAnErrorNotAnEmptyInbox() {
    #expect(throws: MessageStore.Unreadable.self) { try MessageStore(path: "/nonexistent/chat.db").lastRowID() }
}

@Test func theWebhookBodySurvivesTheTrip() throws {
    let db = FakeMessages()
    db.add(1, "q", chat: 1, fromMe: true)
    db.add(2, "a", chat: 1, thread: "g1")
    let sent = try db.read()[0]
    #expect(try JSONDecoder().decode(Inbound.self, from: JSONEncoder().encode(sent)) == sent)
}
