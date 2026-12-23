import Foundation
import Checkins

// MARK: - KPIManager
// Orchestrates all KPI check-in logic:
//   Part 1: Morning energy prompt + response
//   Part 2: Nightly metrics prompt + response
//   Part 3: /kpi slash command handler
//   Part 4: 9 PM streak alerts via psql
//   Part 5: /kpi query natural-language handler

class KPIManager {
    private let client: KPIClient
    private let claude: ClaudeAPI
    private let reply: ReplyAction
    private let log: ActivityLog
    private let dbURL: String

    // The last check-in sent, for an answer that is not a swipe reply. Swipe replies need no state.
    private var pendingCheckin: (checkin: Checkin, sent: Date)?
    private let stateLock = NSLock()

    // In-memory note accumulation — avoids a psql read on every /kpi note
    private var noteLines: [String] = []
    private var notesDate: String = ""
    private let notesLock = NSLock()

    init(config: KPIConfig, claude: ClaudeAPI, reply: ReplyAction, log: ActivityLog) {
        self.client = KPIClient(apiURL: config.apiUrl, apiKey: config.apiKey)
        self.claude = claude
        self.reply  = reply
        self.log    = log
        self.dbURL  = config.dbUrl
        seedNotesFromDB()
    }

    /// On startup: load today's existing notes from DB into memory so restarts don't lose prior notes.
    private func seedNotesFromDB() {
        let today = todayString()
        let sql = "SELECT COALESCE(notes, '') FROM kpi_daily_log WHERE date = '\(today)' LIMIT 1;"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            if let raw = self.client.queryDB(sql: sql, dbURL: self.dbURL) {
                let existing = self.unquoteCSV(raw)
                let lines = existing.components(separatedBy: "\n").filter { !$0.isEmpty }
                guard !lines.isEmpty else { return }
                self.notesLock.lock()
                self.noteLines = lines
                self.notesDate = today
                self.notesLock.unlock()
                print("[KPIManager] Seeded \(lines.count) note(s) from DB for \(today)")
            }
        }
    }

    // MARK: - Part 1: Morning Energy Check-in

    /// Called by MorningBriefing after the briefing message is sent.
    func sendMorningCheckin() {
        reply.send(Checkin.morningEnergy.prompt)
        setPending(.morningEnergy)
    }

    // MARK: - Part 2: Nightly Check-in (10 PM)

    func scheduleNightlyCheckin() {
        scheduleDaily(hour: 22, minute: 0) { [weak self] in
            self?.sendNightlyCheckin()
        }
    }

    private func sendNightlyCheckin() {
        reply.send(Checkin.nightlyMetrics.prompt)
        setPending(.nightlyMetrics)
    }

    // MARK: - Check-in answers

    /// How long a plain (not swiped) message can still answer the last check-in.
    private let plainAnswerWindow: TimeInterval = 6 * 3600

    /// Returns true if the message answered a check-in. A swipe reply answers the check-in it
    /// points at, however old, and is logged to that day; answering again corrects it.
    func handleAnswer(_ text: String, swipedText: String?, swipedDate: Date?) -> Bool {
        if let swipedText, let swipedDate {
            guard let checkin = Checkin(sentText: swipedText) else { return false }
            record(checkin, answer: text, day: dayString(swipedDate), fuzzy: true)
            return true
        }
        stateLock.lock()
        let pending = pendingCheckin
        stateLock.unlock()
        guard let pending, Date().timeIntervalSince(pending.sent) < plainAnswerWindow,
              pending.checkin.fields(from: text) != nil else { return false }
        stateLock.lock()
        pendingCheckin = nil
        stateLock.unlock()
        record(pending.checkin, answer: text, day: dayString(pending.sent), fuzzy: false)
        return true
    }

    private func record(_ checkin: Checkin, answer: String, day: String, fuzzy: Bool) {
        if let fields = checkin.fields(from: answer) {
            save(fields, of: checkin, day: day, answer: answer)
        } else if fuzzy {
            interpret(checkin, answer: answer, day: day)
        }
    }

    private func save(_ fields: [String: Any], of checkin: Checkin, day: String, answer: String) {
        client.ingest(fields.merging(["date": day]) { _, date in date }) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                let names = [("energy_am", "energy"), ("meaningful_convos", "convos"), ("new_people", "new people"),
                             ("ideas_count", "ideas"), ("life_sat", "satisfaction")]
                let logged = names.compactMap { key, name in fields[key].map { "\(name) \($0)" } }.joined(separator: ", ")
                let when = day == self.todayString() ? "" : " for \(day)"
                let msg = ok ? "Logged\(when): \(logged)" : "⚠️ Couldn't save that check-in. Swipe-reply again in a bit."
                self.reply.send(msg)
                self.log.append(from: "user", message: answer, action: "kpi_\(checkin.rawValue)", result: ok ? "ok" : "error", reply: msg)
            }
        }
    }

    /// Set from main.swift — authoritative timezone for timestamps and scheduling.
    var timezoneManager: TimezoneManager?

    // MARK: - Public ingest (for NLP kpi_log dispatch in main.swift)

    func ingestFields(_ fields: [String: Any]) {
        client.ingest(fields)
    }

    // MARK: - Part 3: /kpi Slash Command Handler

    func handleCommand(subcommand: String, args: [String], rawMessage: String,
                       completion: @escaping (String) -> Void) {
        switch subcommand.lowercased() {

        case "lc":
            guard let n = args.first.flatMap({ Int($0) }) else {
                completion("Usage: /kpi lc <number>"); return
            }
            client.ingest(["lc_solved": n]) { ok in
                completion(ok ? "Logged." : "Failed to log — check server.")
            }

        case "temple":
            client.ingest(["temple": true]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "church":
            client.ingest(["church": true]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "sat":
            guard let n = args.first.flatMap({ Int($0) }), (1...10).contains(n) else {
                completion("Usage: /kpi sat <1-10>"); return
            }
            client.ingest(["life_sat": n]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "energy":
            guard let n = args.first.flatMap({ Int($0) }), (1...10).contains(n) else {
                completion("Usage: /kpi energy <1-10>"); return
            }
            client.ingest(["energy_am": n]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "met":
            guard let n = args.first.flatMap({ Int($0) }) else {
                completion("Usage: /kpi met <number>"); return
            }
            client.ingest(["new_people": n]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "ideas":
            guard let n = args.first.flatMap({ Int($0) }) else {
                completion("Usage: /kpi ideas <number>"); return
            }
            client.ingest(["ideas_count": n]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "note":
            let noteText = args.joined(separator: " ")
            guard !noteText.isEmpty else {
                completion("Usage: /kpi note <text>"); return
            }
            let ts = (timezoneManager?.formatter(format: "HH:mm") ?? DateFormatter().apply { $0.dateFormat = "HH:mm" }).string(from: Date())
            let newEntry = "• [\(ts)] \(noteText)"
            let today = todayString()

            // Append to in-memory list (reset if it's a new day), then POST the full list
            notesLock.lock()
            if notesDate != today {
                noteLines = []
                notesDate = today
            }
            noteLines.append(newEntry)
            let combined = noteLines.joined(separator: "\n")
            notesLock.unlock()

            client.ingest(["notes": combined]) { ok in
                completion(ok ? "Logged." : "Failed to log.")
            }

        case "status":
            fetchTodayStatus(completion: completion)
            return

        case "week":
            fetchWeekSummary(completion: completion)
            return

        case "query":
            let question = args.joined(separator: " ")
            guard !question.isEmpty else {
                completion("Usage: /kpi query <question>"); return
            }
            handleNLQuery(question: question, completion: completion)
            return

        default:
            completion("""
            /kpi commands:
              lc <n>        — LeetCode problems solved
              temple        — temple attendance
              church        — church attendance
              sat <n>       — life satisfaction (1-10)
              energy <n>    — morning energy (1-10)
              met <n>       — new people met
              ideas <n>     — ideas generated
              note <text>   — append a note
              status        — today's KPI row
              week          — last 7 days summary
              query <q>     — ask a natural language question
            """)
        }

        // Synchronous path already called completion via the ingest callback above.
    }

    // MARK: - Part 4: Streak Alerts (9 PM)

    func scheduleStreakAlerts() {
        scheduleDaily(hour: 21, minute: 0) { [weak self] in
            self?.checkStreaks()
        }
    }

    private func checkStreaks() {
        let sql = """
        SELECT date, life_sat, lc_solved
        FROM kpi_daily_log
        WHERE date >= CURRENT_DATE - INTERVAL '29 days'
        ORDER BY date DESC;
        """
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            guard let output = self.client.queryDB(sql: sql, dbURL: self.dbURL) else { return }
            let alerts = self.buildStreakAlerts(csv: output)
            guard !alerts.isEmpty else { return }
            DispatchQueue.main.async {
                for alert in alerts {
                    self.reply.send(alert)
                    self.log.append(from: "system", message: "streak_check",
                                    action: "kpi_streak", result: "sent", reply: alert)
                }
            }
        }
    }

    private func buildStreakAlerts(csv: String) -> [String] {
        // CSV columns (from --csv --tuples-only): date,life_sat,lc_solved
        let rows = csv.components(separatedBy: "\n").filter { !$0.isEmpty }
        var lifeSatVals: [Int?] = []
        var todayHasLC = false

        for (i, row) in rows.enumerated() {
            let cols = row.components(separatedBy: ",")
            let lifeSat = cols.count > 1 ? parseInt(cols[1]) : nil
            let lc      = cols.count > 2 ? parseInt(cols[2]) : nil
            lifeSatVals.append(lifeSat)
            if i == 0 { todayHasLC = lc != nil }
        }

        var alerts: [String] = []

        let loggedSat = lifeSatVals.compactMap { $0 }
        if loggedSat.count >= 3 && isDeclining(Array(loggedSat.prefix(3))) {
            alerts.append("Life satisfaction has been trending down 3 days. How are you doing?")
        }

        if !todayHasLC {
            alerts.append("No LC problems logged today — streak at risk.")
        }

        return alerts
    }

    // MARK: - Part 5: NL Query

    private func handleNLQuery(question: String, completion: @escaping (String) -> Void) {
        let sql = """
        SELECT date, energy_am, life_sat, meaningful_convos, new_people, ideas_count,
               prayer_am, prayer_pm, scripture, church, workout_type, lc_solved, notes
        FROM kpi_daily_log
        WHERE date >= CURRENT_DATE - INTERVAL '89 days'
        ORDER BY date DESC;
        """
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let dbData = self.client.queryDB(sql: sql, dbURL: self.dbURL) ?? "No data available."
            let system = """
            You are NateBot, Nathan's personal health and productivity assistant.
            Answer his question conversationally based on his KPI log data.
            CSV columns: date,energy_am,life_sat,meaningful_convos,new_people,ideas_count,prayer_am,prayer_pm,scripture,church,workout_type,lc_solved,notes
            Be concise, warm, and specific. Plain text only (no markdown).
            """
            let userMsg = "Last 90 days of KPI data:\n\(dbData)\n\nQuestion: \(question)"
            self.claude.call(system: system, userMessage: userMsg, maxTokens: 1024) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let text): completion(text)
                    case .failure(let err):  completion("Could not answer: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - DB Queries for /kpi status and /kpi week

    private func fetchTodayStatus(completion: @escaping (String) -> Void) {
        let today = todayString()
        // Use row_to_json to avoid enumerating columns manually
        let sql = "SELECT row_to_json(t) FROM kpi_daily_log t WHERE date = '\(today)' LIMIT 1;"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            guard let output = self.client.queryDB(sql: sql, dbURL: self.dbURL),
                  !output.isEmpty else {
                DispatchQueue.main.async { completion("No KPI data logged today yet.") }
                return
            }
            let formatted = self.formatJSON(output, header: "Today's KPI (\(today)):")
            DispatchQueue.main.async { completion(formatted) }
        }
    }

    private func fetchWeekSummary(completion: @escaping (String) -> Void) {
        let sql = """
        SELECT date, energy_am, life_sat, meaningful_convos, new_people, ideas_count,
               prayer_am, prayer_pm, scripture, church, workout_type, lc_solved
        FROM kpi_daily_log
        WHERE date >= CURRENT_DATE - INTERVAL '6 days'
        ORDER BY date DESC;
        """
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            guard let output = self.client.queryDB(sql: sql, dbURL: self.dbURL),
                  !output.isEmpty else {
                DispatchQueue.main.async { completion("No KPI data for the past week.") }
                return
            }
            let formatted = self.formatWeekCSV(output)
            DispatchQueue.main.async { completion(formatted) }
        }
    }

    // MARK: - Free-text answers

    /// An answer that is not in the expected format ("rough night, maybe a 5").
    private func interpret(_ checkin: Checkin, answer: String, day: String) {
        let fields: Set<String> = checkin == .morningEnergy
            ? ["energy_am"] : ["meaningful_convos", "new_people", "ideas_count", "life_sat"]
        let system = """
        The user is answering this check-in:
        \(checkin.prompt)
        Extract the metrics from the answer. Return compact JSON only.
        Fields: \(fields.sorted().joined(separator: ", ")), all int; energy_am and life_sat are 1-10.
        Omit fields you cannot determine. Return only a valid JSON object.
        """
        claude.call(system: system, userMessage: answer, maxTokens: 256) { [weak self] result in
            guard let self else { return }
            var found: [String: Any] = [:]
            if case .success(let text) = result, let data = text.extractJSONObject()?.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (key, value) in json where fields.contains(key) {
                    guard let n = value as? Int, n >= 0 else { continue }
                    if ["energy_am", "life_sat"].contains(key), !(1...10).contains(n) { continue }
                    found[key] = n
                }
            }
            guard !found.isEmpty else {
                let example = checkin == .morningEnergy ? "7" : "2, 1, 3, 7 (convos, new people, ideas, satisfaction)"
                self.reply.send("Couldn't read that. Swipe-reply to the check-in with something like: \(example)")
                return
            }
            self.save(found, of: checkin, day: day, answer: answer)
        }
    }

    // MARK: - Output Formatters

    private func formatJSON(_ jsonString: String, header: String) -> String {
        guard let data = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "\(header)\n\(jsonString)"
        }
        var lines = [header]
        for key in json.keys.sorted() {
            guard let val = json[key], !(val is NSNull) else { continue }
            lines.append("  \(key): \(val)")
        }
        return lines.joined(separator: "\n")
    }

    private func formatWeekCSV(_ csv: String) -> String {
        let headers = ["date","energy_am","life_sat","meaningful_convos","new_people",
                       "ideas_count","prayer_am","prayer_pm","scripture","church",
                       "workout_type","lc_solved"]
        var lines = ["Last 7 days:"]
        for row in csv.components(separatedBy: "\n").filter({ !$0.isEmpty }) {
            let cols = row.components(separatedBy: ",")
            guard let date = cols.first, !date.isEmpty else { continue }
            lines.append("\n\(date):")
            for (i, h) in headers.enumerated() where i > 0 && i < cols.count {
                let v = cols[i].trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { lines.append("  \(h): \(v)") }
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Streak Helpers

    private func isDeclining(_ values: [Int]) -> Bool {
        guard values.count >= 3 else { return false }
        // values[0] is most recent; declining means most recent < previous < one before
        return values[0] < values[1] && values[1] < values[2]
    }

    private func parseInt(_ s: String) -> Int? {
        Int(s.trimmingCharacters(in: .whitespaces))
    }

    // MARK: - CSV Unquoting (for psql --csv output)

    /// Strip surrounding CSV double-quotes and unescape doubled quotes.
    private func unquoteCSV(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 {
            let inner = String(t.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "\"\"", with: "\"")
        }
        return t
    }

    // MARK: - State Helpers

    private func setPending(_ checkin: Checkin) {
        stateLock.lock()
        pendingCheckin = (checkin, Date())
        stateLock.unlock()
    }

    // MARK: - Scheduling

    /// Schedule a one-shot daily fire at hh:mm in the authoritative timezone, then auto-reschedule.
    private func scheduleDaily(hour: Int, minute: Int, block: @escaping () -> Void) {
        let fire: Date
        if let tm = timezoneManager {
            fire = tm.nextDailyFireDate(hour: hour, minute: minute)
        } else {
            var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            comps.hour = hour; comps.minute = minute; comps.second = 0
            var d = Calendar.current.date(from: comps) ?? Date()
            if d <= Date() { d = Calendar.current.date(byAdding: .day, value: 1, to: d) ?? d }
            fire = d
        }
        let delay = fire.timeIntervalSinceNow
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            block()
            self?.scheduleDaily(hour: hour, minute: minute, block: block)
        }
    }

    // MARK: - Date Helper

    private func todayString() -> String { dayString(Date()) }

    private func dayString(_ date: Date) -> String {
        (timezoneManager?.formatter(format: "yyyy-MM-dd") ?? {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            df.locale = Locale(identifier: "en_US_POSIX")
            return df
        }()).string(from: date)
    }
}

// MARK: - DateFormatter builder helper

private extension DateFormatter {
    func apply(_ configure: (DateFormatter) -> Void) -> DateFormatter {
        configure(self)
        return self
    }
}
