// natebot-inbox: watches Messages and posts Nathan's messages to the natebot
// daemon (POST /api/inbox), with the message each swipe reply points at.
//
// Needs Full Disk Access. macOS ties that to the exact build, so this stays a
// separate program that deploys replace only when its own code changes.

import Foundation
import InboxCore

setbuf(stdout, nil)

struct Settings: Decodable {
    let trusted_sender: String
    let trusted_aliases: [String]?
    let chat_token: String?
    let passphrase: String
    let webui_port: Int?
}

let home = NSHomeDirectory()
let configDir = home + "/.config/natebot"
let cursorPath = configDir + "/inbox-cursor"
let spool = home + "/natebot-brain/inbox"
let pollSeconds: UInt32 = 3
let attachmentPolls = 20      // a message waits this many polls for its attachments to download
let refusedPolls = 20         // then exit: launchd starts a fresh process, which sees a new grant

guard let data = FileManager.default.contents(atPath: configDir + "/natebot.json"),
      let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
    print("[inbox] FATAL: no readable ~/.config/natebot/natebot.json")
    sleep(30)
    exit(1)
}
let audience = Audience(trusted: settings.trusted_sender, aliases: settings.trusted_aliases ?? [])
let endpoint = URL(string: "http://127.0.0.1:\(settings.webui_port ?? 47382)/api/inbox")!

/// Whether the daemon took it.
func post<T: Encodable>(_ body: T) -> Bool {
    var request = URLRequest(url: endpoint, timeoutInterval: 15)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(settings.chat_token ?? settings.passphrase, forHTTPHeaderField: "X-API-Key")
    request.httpBody = try? JSONEncoder().encode(body)
    let done = DispatchSemaphore(value: 0)
    var status = 0
    URLSession.shared.dataTask(with: request) { _, response, _ in
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        done.signal()
    }.resume()
    done.wait()
    if status != 202 { print("[inbox] daemon answered \(status); will retry") }
    return status == 202
}

func loadCursor() -> Int64? {
    (try? String(contentsOfFile: cursorPath, encoding: .utf8)).flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

func saveCursor(_ rowID: Int64) {
    do {
        try String(rowID).write(toFile: cursorPath, atomically: true, encoding: .utf8)
    } catch {
        print("[inbox] could not save the cursor: \(error)")
    }
}

/// The daemon has no access to Messages' attachment folder: hand it copies.
func copied(_ attachments: [InboundAttachment]) -> [InboundAttachment] {
    attachments.compactMap { a in
        let dest = "\(spool)/\(UUID().uuidString.prefix(8))-\((a.path as NSString).lastPathComponent)"
        do {
            try FileManager.default.createDirectory(atPath: spool, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: a.path, toPath: dest)
            return InboundAttachment(path: dest, mime: a.mime)
        } catch {
            print("[inbox] could not copy an attachment: \(error)")
            return nil
        }
    }
}

var cursor = loadCursor()
var refused = 0
var waiting: (rowID: Int64, polls: Int) = (0, 0)
print("[inbox] started")

while true {
    defer { sleep(pollSeconds) }
    do {
        let store = try MessageStore(path: home + "/Library/Messages/chat.db")
        let newest = try store.lastRowID()
        if refused > 0 { print("[inbox] Messages is readable again") }
        refused = 0
        // First run, or a rebuilt database: start from now, never replay history.
        guard var at = cursor, at <= newest else {
            cursor = newest
            saveCursor(newest)
            print("[inbox] starting after message \(newest)")
            continue
        }
        for (message, ready) in try store.messages(after: at, for: audience) {
            if !ready {
                waiting = waiting.rowID == message.rowID ? (message.rowID, waiting.polls + 1) : (message.rowID, 1)
                if waiting.polls <= attachmentPolls { break }
                print("[inbox] giving up on the attachments of message \(message.rowID)")
            }
            var outgoing = message
            outgoing.attachments = copied(message.attachments)
            guard post(outgoing) else { break }
            print("[inbox] delivered message \(message.rowID)\(message.replyTo == nil ? "" : " (swipe reply)")")
            at = message.rowID
            cursor = at
            saveCursor(at)
        }
    } catch {
        refused += 1
        if refused == 2 {
            print("[inbox] cannot read Messages: \(error). Grant Full Disk Access to \(CommandLine.arguments[0]).")
            _ = post(["error": "\(error)"])
        }
        if refused > refusedPolls { exit(1) }
    }
}
