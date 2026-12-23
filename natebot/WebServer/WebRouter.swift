import Foundation
import NIOHTTP1
import InboxCore
import WebAccess

// MARK: - WebRouter
// Dispatches HTTP method + path to handlers. Every route but the page needs the
// token (Config.webToken) as X-API-Key or Bearer.

final class WebRouter {
    private let configManager: ConfigManager
    private let log: ActivityLog
    private let locationTracker: LocationTracker?
    private let calendarAction: CalendarAction
    private let reminderAction: ReminderAction
    private let statusAction: StatusAction
    private let systemAction: SystemAction
    private let brain: BrainSession
    private let canvasFeed: CanvasFeed?
    private let onInbound: (Inbound) -> Void
    private let onInboxError: (String) -> Void
    private let onConfigSaved: () -> Void

    typealias ResponseCallback = (_ statusCode: Int, _ headers: [(String, String)], _ body: Data) -> Void

    init(
        configManager: ConfigManager,
        log: ActivityLog,
        locationTracker: LocationTracker?,
        calendarAction: CalendarAction,
        reminderAction: ReminderAction,
        statusAction: StatusAction,
        systemAction: SystemAction,
        brain: BrainSession,
        canvasFeed: CanvasFeed? = nil,
        onInbound: @escaping (Inbound) -> Void,
        onInboxError: @escaping (String) -> Void,
        onConfigSaved: @escaping () -> Void
    ) {
        self.configManager   = configManager
        self.log             = log
        self.locationTracker = locationTracker
        self.calendarAction  = calendarAction
        self.reminderAction  = reminderAction
        self.statusAction    = statusAction
        self.systemAction    = systemAction
        self.brain           = brain
        self.canvasFeed      = canvasFeed
        self.onInbound       = onInbound
        self.onInboxError    = onInboxError
        self.onConfigSaved   = onConfigSaved
    }

    // MARK: - Dispatch

    func handle(head: HTTPRequestHead, body: Data, completion: @escaping ResponseCallback) {
        let method = head.method
        let uri    = head.uri
        let path   = uri.components(separatedBy: "?").first ?? uri
        let query  = uri.contains("?") ? String(uri.dropFirst(path.count + 1)) : ""

        // CORS + JSON headers for all API responses
        func json(_ obj: Any, status: Int = 200) {
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: .prettyPrinted) else {
                completion(500, [("content-type", "application/json")], Data("{\"error\":\"encode failed\"}".utf8))
                return
            }
            completion(status, [("content-type", "application/json")], data)
        }

        func errResp(_ msg: String, status: Int = 400) {
            let safe = msg.replacingOccurrences(of: "\"", with: "'")
            let data = Data("{\"error\":\"\(safe)\"}".utf8)
            completion(status, [("content-type", "application/json")], data)
        }

        func ok(_ msg: String = "ok") {
            json(["status": msg])
        }

        guard WebAccess.allows(path: path, apiKey: head.headers.first(name: "x-api-key"),
                               authorization: head.headers.first(name: "authorization"),
                               token: configManager.current.webToken) else {
            errResp("unauthorized", status: 401)
            return
        }

        // ── SPA ──────────────────────────────────────────────────────────────
        if method == .GET && path == "/" {
            let html = WebUI.html
            completion(200, [("content-type", "text/html; charset=utf-8")], Data(html.utf8))
            return
        }

        // ── Inbox (natebot-inbox webhook) ────────────────────────────────────
        // An Inbound message, or {"error": "..."} when Messages cannot be read.
        // Answers 202; the reader retries anything else.
        if method == .POST && path == "/api/inbox" {
            if let message = try? JSONDecoder().decode(Inbound.self, from: body) {
                DispatchQueue.main.async { self.onInbound(message) }
            } else if let error = (try? JSONDecoder().decode([String: String].self, from: body))?["error"] {
                DispatchQueue.main.async { self.onInboxError(error) }
            } else {
                errResp("not a message")
                return
            }
            json(["status": "accepted"], status: 202)
            return
        }

        // ── Chat (Apple Shortcuts webhook) ───────────────────────────────────
        // Text: POST /api/chat {"message": "..."}. Voice: POST raw audio body
        // with an audio/* content-type. Responds 202
        // immediately — the brain's reply arrives over iMessage.
        if method == .POST && path == "/api/chat" {
            let contentType = head.headers.first(name: "content-type") ?? ""
            if contentType.hasPrefix("audio/") || contentType == "application/octet-stream" {
                guard !body.isEmpty else { errResp("empty audio body"); return }
                let ext = contentType.contains("wav") ? "wav" : contentType.contains("mp4") || contentType.contains("m4a") ? "m4a" : "caf"
                let tmp = NSTemporaryDirectory() + "natebot-chat-\(UUID().uuidString.prefix(8)).\(ext)"
                do {
                    try body.write(to: URL(fileURLWithPath: tmp))
                } catch {
                    errResp("could not save audio: \(error.localizedDescription)", status: 500)
                    return
                }
                brain.handle("", attachments: [InboundAttachment(path: tmp, mime: contentType)])
                json(["status": "processing", "note": "reply will arrive via iMessage"], status: 202)
                return
            }

            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let message = obj["message"] as? String,
                  !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errResp("missing message")
                return
            }
            brain.handle(message)
            json(["status": "processing", "note": "reply will arrive via iMessage"], status: 202)
            return
        }

        // ── Config ───────────────────────────────────────────────────────────
        if path == "/api/config" {
            if method == .GET {
                guard let config = configManager.current.dictionary else { errResp("encode failed", status: 500); return }
                json(WebAccess.redacted(config))
                return
            }
            if method == .PUT {
                guard let edited = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let stored = configManager.current.dictionary,
                      let data = try? JSONSerialization.data(withJSONObject: WebAccess.restored(edited, from: stored)),
                      let newConfig = try? JSONDecoder().decode(Config.self, from: data) else {
                    errResp("invalid config JSON"); return
                }
                do {
                    try configManager.save(newConfig)
                } catch {
                    errResp("save failed: \(error.localizedDescription)", status: 500)
                    return
                }
                ok("saved")
                onConfigSaved()
                return
            }
        }

        // ── Activity Log ─────────────────────────────────────────────────────
        if method == .GET && path == "/api/log" {
            let count = queryInt(query, key: "count") ?? 50
            let entries = log.recent(count: count)
            let arr = entries.map { e -> [String: String] in
                ["timestamp": e.timestamp, "from": e.from, "message": e.message,
                 "action": e.action, "result": e.result, "reply": e.reply]
            }
            json(arr)
            return
        }

        // ── Status ────────────────────────────────────────────────────────────
        if method == .GET && path == "/api/status" {
            let apps = configManager.current.apps
            let group = DispatchGroup()
            var results: [[String: Any]] = []
            let lock = NSLock()
            for app in apps {
                group.enter()
                statusAction.checkHealth(app: app) { isUp, detail in
                    lock.lock()
                    var d: [String: Any] = ["name": app.name, "displayName": app.displayName, "isUp": isUp]
                    if let det = detail { d["detail"] = det }
                    results.append(d)
                    lock.unlock()
                    group.leave()
                }
            }
            group.notify(queue: .global()) { json(results) }
            return
        }

        if method == .GET && path == "/api/status/system" {
            let cpu = SystemAction.getCPUUsage()
            let (ramUsed, ramTotal) = SystemAction.getRAMUsage()
            let (diskUsed, diskTotal) = SystemAction.getDiskUsage()
            json([
                "cpuPercent": cpu,
                "ramUsedGB": ramUsed, "ramTotalGB": ramTotal,
                "diskUsedGB": diskUsed, "diskTotalGB": diskTotal
            ])
            return
        }

        if method == .GET && path == "/api/status/docker" {
            SystemAction.getDockerStatuses { containers in
                let arr = containers.map { c -> [String: Any] in
                    ["name": c.name, "status": c.status, "isRunning": c.isRunning]
                }
                json(arr)
            }
            return
        }

        // ── Calendar ──────────────────────────────────────────────────────────
        if path == "/api/calendar/events" {
            if method == .GET {
                let days = queryInt(query, key: "days") ?? 14
                calendarAction.listUpcomingEvents(days: days) { events in json(events) }
                return
            }
            if method == .POST {
                guard let b = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let details = b["details"] as? String else { errResp("missing details"); return }
                calendarAction.addEvent(details: details) { reply in
                    json(["reply": reply])
                }
                return
            }
        }

        // /api/calendar/events/:id  (DELETE)
        if method == .DELETE && path.hasPrefix("/api/calendar/events/") {
            let eventId = String(path.dropFirst("/api/calendar/events/".count))
            calendarAction.deleteEvent(eventId: eventId) { success, msg in
                if success { json(["status": "deleted"]) } else { errResp(msg, status: 404) }
            }
            return
        }

        // ── Canvas (school assignments from the Instructure .ics feed) ────────
        if path == "/api/canvas/assignments" && method == .GET {
            guard let feed = canvasFeed else { errResp("canvas feed not configured", status: 503); return }
            let days = queryInt(query, key: "days") ?? 14
            let tz = feed.timezoneManager?.currentTimezone ?? TimeZone.current
            json(feed.upcoming(days: days).map { $0.toJSON(tz: tz) })
            return
        }
        if path == "/api/canvas/status" && method == .GET {
            guard let feed = canvasFeed else { errResp("canvas feed not configured", status: 503); return }
            json(feed.statusJSON())
            return
        }
        if path == "/api/canvas/refresh" && method == .POST {
            guard let feed = canvasFeed else { errResp("canvas feed not configured", status: 503); return }
            feed.refresh { err in
                if let err = err { errResp(err, status: 502) } else { json(feed.statusJSON()) }
            }
            return
        }

        // ── Reminders ─────────────────────────────────────────────────────────
        if path == "/api/reminders" {
            if method == .GET {
                reminderAction.listReminders { reminders in json(reminders) }
                return
            }
            if method == .POST {
                guard let b = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let details = b["details"] as? String else { errResp("missing details"); return }
                reminderAction.addReminder(details: details) { reply in
                    json(["reply": reply])
                }
                return
            }
        }

        // /api/reminders/:id/complete  (PUT)
        if method == .PUT && path.hasSuffix("/complete") && path.hasPrefix("/api/reminders/") {
            let mid = path.dropFirst("/api/reminders/".count).dropLast("/complete".count)
            reminderAction.completeReminder(reminderId: String(mid)) { success, msg in
                if success { ok() } else { errResp(msg, status: 404) }
            }
            return
        }

        // /api/reminders/:id  (DELETE)
        if method == .DELETE && path.hasPrefix("/api/reminders/") && !path.hasSuffix("/complete") {
            let reminderId = String(path.dropFirst("/api/reminders/".count))
            reminderAction.deleteReminder(reminderId: reminderId) { success, msg in
                if success { ok() } else { errResp(msg, status: 404) }
            }
            return
        }

        // ── Location ─────────────────────────────────────────────────────────
        if method == .GET && path == "/api/location/current" {
            guard let tracker = locationTracker else { json(["error": "location tracking disabled"]); return }
            if let entry = tracker.latestEntry() {
                var d: [String: Any] = ["device": entry.device, "address": entry.address, "timestamp": entry.timestamp]
                if let label = entry.label { d["label"] = label }
                if let lat = entry.latitude { d["latitude"] = lat }
                if let lon = entry.longitude { d["longitude"] = lon }
                json(d)
            } else {
                json(["error": "no location data"])
            }
            return
        }

        if method == .GET && path == "/api/location/history" {
            guard let tracker = locationTracker else { json([]); return }
            let dateStr = queryString(query, key: "date") ?? todayDateString()
            let history = tracker.entries(for: dateStr)
            let arr = history.map { e -> [String: Any] in
                var d: [String: Any] = ["device": e.device, "address": e.address, "timestamp": e.timestamp]
                if let label = e.label { d["label"] = label }
                if let lat = e.latitude { d["latitude"] = lat }
                if let lon = e.longitude { d["longitude"] = lon }
                return d
            }
            json(arr)
            return
        }

        if method == .POST && path == "/api/location/scrape" {
            guard let tracker = locationTracker else { errResp("location tracking disabled"); return }
            tracker.scrapeNow { entry in
                if let e = entry {
                    var d: [String: Any] = ["status": "ok", "device": e.device, "address": e.address, "timestamp": e.timestamp]
                    if let label = e.label { d["label"] = label }
                    if let lat = e.latitude { d["latitude"] = lat }
                    if let lon = e.longitude { d["longitude"] = lon }
                    json(d)
                } else {
                    errResp("scrape failed — device not found or Find My not running")
                }
            }
            return
        }

        // ── 404 ───────────────────────────────────────────────────────────────
        errResp("not found", status: 404)
    }

    // MARK: - Helpers

    private func queryInt(_ query: String, key: String) -> Int? {
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count == 2 && kv[0] == key { return Int(kv[1]) }
        }
        return nil
    }

    private func queryString(_ query: String, key: String) -> String? {
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count == 2 && kv[0] == key { return kv[1] }
        }
        return nil
    }

    private func todayDateString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date())
    }

}
