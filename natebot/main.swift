// NateBot — macOS iMessage Automation Daemon
// Runs as a launchd agent. Every inbound iMessage is handed to a headless
// Claude Code session (BrainSession) — there is no command routing in the
// daemon. The daemon's jobs: take messages from natebot-inbox, host the capability REST API
// (EventKit calendar/reminders, status, location), run scheduled briefings
// and KPI check-ins, and relay replies.

import Foundation
import EventKit
import Darwin
import InboxCore

// Disable stdout buffering so launchd log files get output immediately
setbuf(stdout, nil)

// MARK: - Boot

print("[NateBot] Starting up...")

// 1. Load config + URL
let configManager: ConfigManager
do {
    let (config, url) = try ConfigLoader.loadWithURL()
    configManager = ConfigManager(config: config, configURL: url)
    print("[NateBot] Config loaded. Trusted sender: \(config.trustedSender)")
} catch ConfigError.notFound {
    print("[NateBot] FATAL: natebot.json not found. Place it at ~/.config/natebot/natebot.json or next to the executable.")
    exit(1)
} catch ConfigError.invalid(let msg) {
    print("[NateBot] FATAL: Config parse error — \(msg)")
    exit(1)
} catch {
    print("[NateBot] FATAL: \(error)")
    exit(1)
}

// 2. Initialize shared services
let log        = ActivityLog(maxEntries: configManager.current.log.maxEntries)
let claude     = ClaudeAPI(apiKey: configManager.current.claudeApiKey)
let replyAction = ReplyAction(trustedSender: configManager.current.trustedSender, log: log)

// Timezone manager — authoritative timezone for the entire daemon
let timezoneManager = TimezoneManager(claude: claude)

// 3. Request EventKit access (Calendar + Reminders)
let eventStore = EKEventStore()

let eventKitAccessTimeout: TimeInterval = 20

func requestEventKitAccess(completion: @escaping (Bool) -> Void) {
    var calGranted: Bool  = false
    var remGranted: Bool  = false
    let group = DispatchGroup()

    group.enter()
    if #available(macOS 14.0, *) {
        eventStore.requestFullAccessToEvents { granted, _ in
            calGranted = granted
            group.leave()
        }
    } else {
        eventStore.requestAccess(to: .event) { granted, _ in
            calGranted = granted
            group.leave()
        }
    }

    group.enter()
    if #available(macOS 14.0, *) {
        eventStore.requestFullAccessToReminders { granted, _ in
            remGranted = granted
            group.leave()
        }
    } else {
        eventStore.requestAccess(to: .reminder) { granted, _ in
            remGranted = granted
            group.leave()
        }
    }

    // Never let boot hang on this. A rebuilt (ad-hoc signed) binary can lose its
    // TCC grant, and macOS then shows a consent prompt that nobody is there to
    // answer on a locked, headless mini: the callbacks above never fire, and
    // before this timeout the daemon sat here forever without ever starting the
    // message watcher (2026-12-21: 20+ minutes deaf after a deploy). Proceed
    // without Calendar/Reminders instead; a later grant still takes effect
    // because EventKit calls are checked at use.
    var finished = false  // touched on the main queue only
    let finish: (Bool) -> Void = { granted in
        if finished { return }
        finished = true
        completion(granted)
    }
    group.notify(queue: .main) {
        finish(calGranted && remGranted)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + eventKitAccessTimeout) {
        if !finished {
            print("[NateBot] EventKit access request unanswered after \(Int(eventKitAccessTimeout))s (pending macOS consent prompt?). Continuing boot without Calendar/Reminders.")
            finish(false)
        }
    }
}

// 4. Action handlers (back the REST API + scheduled briefings)
let calendarAction = CalendarAction(store: eventStore, config: configManager.current, claude: claude)
let reminderAction = ReminderAction(store: eventStore, config: configManager.current, claude: claude)
let statusAction   = StatusAction(apps: configManager.current.apps)
let systemAction   = SystemAction(config: configManager.current, reply: replyAction)

// 5. Location tracking (optional — enabled via location_tracking config)
var locationTracker: LocationTracker? = nil

if let locConfig = configManager.current.locationTracking, locConfig.enabled {
    locationTracker = LocationTracker(
        dbURL: configManager.current.kpi?.dbUrl ?? "",
        device: locConfig.device,
        namedLocations: locConfig.namedLocations,
        namedPlaces: locConfig.namedPlaces ?? []
    )
}

// 6. KPI tracking (optional — enabled via kpi config)
var kpiManager: KPIManager? = nil
if let kc = configManager.current.kpi, kc.enabled {
    kpiManager = KPIManager(config: kc, claude: claude, reply: replyAction, log: log)
    print("[Boot] KPI tracking enabled — ingest at \(kc.apiUrl)")
}

// 6c. Canvas assignment feed (optional — enabled via canvas config)
var canvasFeed: CanvasFeed? = nil
if let cc = configManager.current.canvas, let feed = CanvasFeed(config: cc) {
    canvasFeed = feed
    print("[Boot] Canvas feed enabled — refreshing every \(cc.refreshMinutes ?? 30) min")
}

// 7. The brain — headless Claude Code session orchestrator
let brain = BrainSession(apiKey: configManager.current.claudeApiKey, webToken: configManager.current.webToken, reply: replyAction, log: log)

// 8. Proactive monitors + morning briefing
let proactiveMonitor = ProactiveMonitor(
    config: configManager.current,
    statusAction: statusAction,
    systemAction: systemAction,
    reply: replyAction,
    log: log
)
let morningBriefing = MorningBriefing(
    config: configManager.current,
    store: eventStore,
    reply: replyAction,
    log: log
)

// MARK: - Startup

/// Every message natebot-inbox delivers. Runs on the main queue.
var delivered: [String] = []  // recent message guids: the reader repeats one whose answer it did not get
func handleInbound(_ message: Inbound) {
    guard !delivered.contains(message.guid) else { return }
    delivered = delivered.suffix(199) + [message.guid]
    let original = message.replyTo
    if message.attachments.isEmpty, let km = kpiManager,
       km.handleAnswer(message.text, swipedText: original?.text, swipedDate: original?.date) {
        return
    }
    guard !message.text.isEmpty || !message.attachments.isEmpty else { return }
    let formatter = timezoneManager.formatter(format: "EEE MMM d, HH:mm")
    brain.handle(message.text, attachments: message.attachments,
                 replyTo: original.map { ($0.text, formatter.string(from: $0.date)) })
}

/// Most settings are read once at startup, and natebot-inbox holds the web token too: start both
/// again. launchd brings this process back.
func restartWithNewConfig() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        let kick = Process()
        kick.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        kick.arguments = ["kickstart", "-k", "gui/\(getuid())/com.natebot.inbox"]
        try? kick.run()
        kick.waitUntilExit()
        print("[NateBot] Config saved; restarting.")
        exit(0)
    }
}

/// natebot-inbox cannot read Messages. Say so once per run instead of going quietly deaf.
var warnedInboxDown = false
func handleInboxError(_ error: String) {
    print("[NateBot] natebot-inbox cannot read Messages: \(error)")
    guard !warnedInboxDown else { return }
    warnedInboxDown = true
    replyAction.send("⚠️ I can't read your replies. On the Mini: System Settings → Privacy & Security → Full Disk Access → turn on natebot-inbox.")
}

requestEventKitAccess { granted in
    if !granted {
        print("[NateBot] WARNING: EventKit access denied. Calendar/Reminder features will fail.")
        let warning = "⚠️ EventKit access not granted. Calendar and Reminder features are disabled. Check System Settings → Privacy."
        replyAction.send(warning)
    }

    // Wire KPI manager
    morningBriefing.kpiManager = kpiManager

    // Wire timezone manager to all scheduling and formatting components
    morningBriefing.timezoneManager = timezoneManager
    kpiManager?.timezoneManager = timezoneManager
    calendarAction.timezoneManager = timezoneManager
    reminderAction.timezoneManager = timezoneManager
    canvasFeed?.timezoneManager = timezoneManager
    morningBriefing.canvasFeed = canvasFeed
    canvasFeed?.start()

    // Start proactive monitors
    proactiveMonitor.start()

    // Schedule morning briefing
    morningBriefing.scheduleDailyBriefing()

    // Start location tracking
    locationTracker?.startTracking()

    // Schedule evening briefing (if configured)
    morningBriefing.scheduleEveningBriefing()

    // Schedule KPI nightly check-in (10 PM) and streak alerts (9 PM)
    kpiManager?.scheduleNightlyCheckin()
    kpiManager?.scheduleStreakAlerts()

    // Pass location tracker to morning briefing for evening summaries
    morningBriefing.locationTracker = locationTracker

    let webRouter = WebRouter(
        configManager: configManager,
        log: log,
        locationTracker: locationTracker,
        calendarAction: calendarAction,
        reminderAction: reminderAction,
        statusAction: statusAction,
        systemAction: systemAction,
        brain: brain,
        canvasFeed: canvasFeed,
        onInbound: handleInbound,
        onInboxError: handleInboxError,
        onConfigSaved: restartWithNewConfig
    )
    let webServer = WebServer(router: webRouter)
    webServer.start(hosts: ["127.0.0.1", configManager.current.webUIHost], port: configManager.current.webUIPort)

    // Send startup message
    let ts = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .short)
    let startupMsg = "🤖 NateBot is online. \(ts) — brain session mode, monitors active."
    replyAction.send(startupMsg)
    log.append(from: "system", message: "startup", action: "startup", result: "ok", reply: startupMsg)

    print("[NateBot] Online. Listening for messages from \(configManager.current.trustedSender)")
}

// Keep daemon alive
RunLoop.main.run()
