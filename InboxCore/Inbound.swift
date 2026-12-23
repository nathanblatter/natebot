import Foundation

/// One message from Nathan, as natebot-inbox posts it to the daemon.
public struct Inbound: Codable, Equatable {
    public let rowID: Int64
    public let guid: String
    public let sender: String
    public let text: String
    public let date: Date
    public var attachments: [InboundAttachment]
    /// The message he swiped on, if this is a swipe reply.
    public let replyTo: Original?

    public struct Original: Codable, Equatable {
        public let guid: String
        public let text: String
        public let date: Date
        public let fromMe: Bool
        /// Who the original was exchanged with. Tells natebot's own texts from those
        /// other services on this Mac send to Nathan's phone number.
        public let chat: String
    }
}

public struct InboundAttachment: Codable, Equatable {
    public let path: String   // absolute path on disk
    public let mime: String   // may be empty if chat.db has no mime_type

    public init(path: String, mime: String) {
        self.path = path
        self.mime = mime
    }
}

/// Which messages are meant for natebot.
public struct Audience {
    let trusted: String
    let aliases: Set<String>

    public init(trusted: String, aliases: [String]) {
        self.trusted = trusted.lowercased()
        self.aliases = Set(aliases.map { $0.lowercased() })
    }

    var senders: [String] { [trusted] + aliases }

    /// Everything from the trusted address. From Nathan's other addresses only swipe replies to
    /// a text natebot sent: an iPhone can answer from the phone number, and that chat also holds
    /// his answers to other agents' questions.
    public func accepts(_ m: Inbound) -> Bool {
        let sender = m.sender.lowercased()
        if sender == trusted { return true }
        guard aliases.contains(sender), let original = m.replyTo else { return false }
        return original.fromMe && original.chat.lowercased() == trusted
    }
}
