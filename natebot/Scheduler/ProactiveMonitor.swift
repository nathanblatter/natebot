import Foundation

// MARK: - ProactiveMonitor
// Runs background monitors for app health, Docker, and system resources.
// All alerts are sent via ReplyAction to the trusted sender.

class ProactiveMonitor {
    private let config: Config
    private let statusAction: StatusAction
    private let systemAction: SystemAction
    private let reply: ReplyAction
    private let log: ActivityLog

    // Snooze: suppress all proactive alerts until this time
    private(set) var snoozeUntil: Date = .distantPast

    // Alert state — prevents re-alerting on the same condition.
    // Only read and written on `monitorQueue`.
    private var appAlerted:    [String: Bool] = [:]   // app.name -> alerted
    private var dockerAlerted: [String: Bool] = [:]   // container.name -> alerted
    private var diskAlerted    = false
    private var cpuAlerted     = false
    private var cpuHighStart:  Date? = nil

    // Containers this process has seen running. A container is only reported as
    // stopped after it has been seen running, so containers that were already
    // stopped when the daemon booted (or one-shot containers first seen after
    // they exited) never page.
    private var dockerSeenRunning: Set<String> = []
    private var dockerIgnoredStopped: Set<String> = []   // logged once each

    // Serial queue: the monitor timers fire here and all alert state lives here.
    // The checks themselves run off this queue (see MonitorScheduler), so a slow
    // check cannot hold up another monitor.
    private let monitorQueue = DispatchQueue(label: "com.natebot.monitors")
    private let scheduler: MonitorScheduler
    private var started = false

    init(config: Config,
         statusAction: StatusAction,
         systemAction: SystemAction,
         reply: ReplyAction,
         log: ActivityLog)
    {
        self.config       = config
        self.statusAction = statusAction
        self.systemAction = systemAction
        self.reply        = reply
        self.log          = log
        self.scheduler    = MonitorScheduler(timerQueue: monitorQueue)
    }

    // MARK: - Start

    func start() {
        guard !started else {
            print("[ProactiveMonitor] Already started; ignoring second start().")
            return
        }
        started = true

        for monitorConfig in config.monitors {
            let interval = TimeInterval(monitorConfig.intervalSeconds)
            switch monitorConfig.type {
            case "app_health":
                schedule("app_health", interval: interval) { [weak self] done in
                    guard let self = self else { done(); return }
                    self.runAppHealthCheck(done: done)
                }
            case "docker":
                schedule("docker", interval: interval) { [weak self] done in
                    guard let self = self else { done(); return }
                    self.runDockerCheck(done: done)
                }
            case "system":
                schedule("system", interval: interval) { [weak self] done in
                    guard let self = self else { done(); return }
                    // Synchronous and quick (statfs + host_processor_info), so it
                    // runs on the state queue directly.
                    self.monitorQueue.async {
                        self.runSystemCheck(cfg: monitorConfig)
                        done()
                    }
                }
            case "finforge_poll":
                // The FinForge integration was removed; configs written before
                // that may still list this monitor. Skip it without scheduling.
                print("[ProactiveMonitor] Ignoring retired monitor type: finforge_poll")
            default:
                print("[ProactiveMonitor] Unknown monitor type: \(monitorConfig.type)")
            }
        }
        print("[ProactiveMonitor] \(scheduler.count) of \(config.monitors.count) configured monitor(s) scheduled.")
    }

    // MARK: - Stop

    /// Cancel all monitor timers. Checks already in flight finish on their own.
    func stop() {
        scheduler.stop()
        started = false
    }

    deinit { scheduler.stop() }

    // MARK: - Snooze

    func snooze(duration: TimeInterval) {
        snoozeUntil = Date().addingTimeInterval(duration)
        let minutes = Int(duration / 60)
        let unit    = minutes == 1 ? "minute" : "minutes"
        reply.send("⏸ Proactive alerts snoozed for \(minutes) \(unit).")
        log.append(from: "system", message: "snooze \(minutes)m",
                   action: "snooze", result: "ok", reply: "Snoozed \(minutes)m")
    }

    var isSnoozed: Bool { Date() < snoozeUntil }

    // MARK: - App Health

    /// Starts one health request per app and returns; `done` runs once every
    /// app has answered (each request has a 5 s timeout).
    private func runAppHealthCheck(done: @escaping () -> Void) {
        guard !isSnoozed else { done(); return }
        let group = DispatchGroup()
        for app in config.apps {
            group.enter()
            statusAction.checkHealth(app: app) { [weak self] isUp, _ in
                guard let self = self else { group.leave(); return }
                self.monitorQueue.async {
                    defer { group.leave() }
                    let wasAlerted = self.appAlerted[app.name] ?? false

                    if !isUp && !wasAlerted {
                        self.appAlerted[app.name] = true
                        var msg = "⚠️ \(app.displayName) is down."
                        if let last = self.statusAction.lastHealthy[app.name] {
                            let mins = Int(-last.timeIntervalSinceNow / 60)
                            msg += " Last healthy: \(mins) min ago."
                        }
                        self.alert(msg, action: "app_down")
                    } else if isUp && wasAlerted {
                        self.appAlerted[app.name] = false
                        self.alert("✅ \(app.displayName) is back online.", action: "app_recovered")
                    }
                }
            }
        }
        group.notify(queue: monitorQueue, execute: done)
    }

    // MARK: - Docker

    /// `docker ps -a` runs on a background queue; `done` runs after its result
    /// has been processed.
    private func runDockerCheck(done: @escaping () -> Void) {
        guard !isSnoozed else { done(); return }
        SystemAction.getDockerStatuses { [weak self] containers in
            guard let self = self else { done(); return }
            self.monitorQueue.async {
                defer { done() }
                for container in containers {
                    let name       = container.name
                    let stopped    = !container.isRunning
                    let wasAlerted = self.dockerAlerted[name] ?? false

                    if !stopped {
                        self.dockerSeenRunning.insert(name)
                        if wasAlerted {
                            self.dockerAlerted[name] = false
                            let msg = "✅ Docker container '\(name)' is running again."
                            self.alert(msg, action: "docker_recovered")
                        }
                    } else if !self.dockerSeenRunning.contains(name) {
                        // Never seen running by this process: it was stopped
                        // before we started watching. Not a transition, no alert.
                        if self.dockerIgnoredStopped.insert(name).inserted {
                            print("[ProactiveMonitor] docker: '\(name)' was already stopped when first seen (\(container.status)); not alerting.")
                        }
                    } else if !wasAlerted {
                        self.dockerAlerted[name] = true
                        let msg = "⚠️ Docker container '\(name)' stopped. Status: \(container.status)"
                        self.alert(msg, action: "docker_stopped")
                    }
                }
            }
        }
    }

    // MARK: - System

    /// Runs on `monitorQueue`.
    private func runSystemCheck(cfg: MonitorConfig) {
        guard !isSnoozed else { return }

        let diskThreshold = Double(cfg.diskThresholdPercent ?? 90)
        let cpuThreshold  = Double(cfg.cpuThresholdPercent ?? 95)
        let sustainMins   = Double(cfg.cpuSustainedMinutes ?? 5)

        // Disk
        let (diskUsed, diskTotal) = SystemAction.getDiskUsage()
        if diskTotal > 0 {
            let pct = (diskUsed / diskTotal) * 100
            if pct >= diskThreshold && !diskAlerted {
                diskAlerted = true
                let msg = String(format: "⚠️ Disk usage critical: %.0f%% (%.0f/%.0f GB)",
                                 pct, diskUsed, diskTotal)
                alert(msg, action: "disk_critical")
            } else if pct < diskThreshold - 5 {
                diskAlerted = false
            }
        }

        // CPU
        let cpu = SystemAction.getCPUUsage()
        if cpu >= cpuThreshold {
            if cpuHighStart == nil { cpuHighStart = Date() }
            if let start = cpuHighStart,
               !cpuAlerted,
               -start.timeIntervalSinceNow >= sustainMins * 60 {
                cpuAlerted = true
                let msg = String(format: "⚠️ CPU sustained at %.0f%% for %.0f+ minutes.", cpu, sustainMins)
                alert(msg, action: "cpu_critical")
            }
        } else {
            cpuHighStart = nil
            if cpuAlerted { cpuAlerted = false }
        }
    }

    // MARK: - Helpers

    private func alert(_ message: String, action: String) {
        DispatchQueue.main.async {
            self.reply.send(message)
            self.log.append(from: "monitor", message: action,
                            action: action, result: "alert", reply: message)
        }
    }

    private func schedule(_ name: String, interval: TimeInterval, work: @escaping MonitorScheduler.Work) {
        if scheduler.schedule(name: name, interval: interval, work: work) {
            print("[ProactiveMonitor] Scheduled \(name) every \(Int(interval))s.")
        }
    }
}
