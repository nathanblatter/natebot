import Foundation

// MARK: - MonitorScheduler
// Runs named, repeating jobs on independent timers.
//
// - Every job has its own DispatchSourceTimer on `timerQueue`. There is no run
//   loop, and the timer handler never does the job's work itself, so one job
//   can never keep another job's timer from firing.
// - The work runs on `workQueue` (concurrent), so a check that blocks (shelling
//   out to docker, a slow HTTP call) only delays itself.
// - A job never overlaps itself: a tick that arrives while the previous run has
//   not called `done` is skipped and logged. A run that never finishes therefore
//   pins only its own job, and never piles up more copies of the stuck work.

final class MonitorScheduler {
    /// A job's work. It must call `done` exactly once when the run is over,
    /// from any thread. Extra calls are ignored.
    typealias Work = (_ done: @escaping () -> Void) -> Void

    private final class Job {
        let name: String
        let timer: DispatchSourceTimer
        var inFlight = false
        var runs = 0
        var skipped = 0

        init(name: String, timer: DispatchSourceTimer) {
            self.name = name
            self.timer = timer
        }
    }

    private let timerQueue: DispatchQueue
    private let workQueue: DispatchQueue
    private let lock = NSLock()
    private var jobs: [Job] = []   // retains the timers; guarded by `lock`

    init(timerQueue: DispatchQueue,
         workQueue: DispatchQueue = .global(qos: .utility))
    {
        self.timerQueue = timerQueue
        self.workQueue = workQueue
    }

    deinit { stop() }

    /// Number of jobs currently scheduled.
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return jobs.count
    }

    /// Schedule `work` every `interval` seconds. Like the repeating `Timer` this
    /// replaces, the first run happens one interval after scheduling.
    /// Returns false (and schedules nothing) for a non-positive interval.
    @discardableResult
    func schedule(name: String, interval: TimeInterval, work: @escaping Work) -> Bool {
        guard interval > 0, interval.isFinite else {
            print("[MonitorScheduler] Not scheduling '\(name)': invalid interval \(interval)s")
            return false
        }

        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        let job = Job(name: name, timer: timer)
        let leeway = DispatchTimeInterval.milliseconds(Int(min(interval / 10, 1.0) * 1000))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self, weak job] in
            guard let self = self, let job = job else { return }
            self.fire(job, work: work)
        }

        lock.lock()
        jobs.append(job)
        lock.unlock()

        timer.resume()
        return true
    }

    /// Cancel every timer. Runs already in flight finish on their own.
    func stop() {
        lock.lock()
        let cancelled = jobs
        jobs.removeAll()
        lock.unlock()
        for job in cancelled { job.timer.cancel() }
    }

    // MARK: - Private

    /// Timer handler, on `timerQueue`. Only bookkeeping happens here.
    private func fire(_ job: Job, work: @escaping Work) {
        lock.lock()
        if job.inFlight {
            job.skipped += 1
            let skipped = job.skipped
            lock.unlock()
            print("[MonitorScheduler] '\(job.name)' is still running; skipped this tick (\(skipped) in a row)")
            return
        }
        job.inFlight = true
        job.runs += 1
        let isFirstRun = job.runs == 1
        lock.unlock()

        if isFirstRun {
            print("[MonitorScheduler] '\(job.name)' fired for the first time")
        }

        var finished = false   // guarded by `lock`; makes `done` idempotent
        let done: () -> Void = { [weak self, weak job] in
            guard let self = self, let job = job else { return }
            self.lock.lock()
            if !finished {
                finished = true
                job.inFlight = false
                job.skipped = 0
            }
            self.lock.unlock()
        }

        workQueue.async { work(done) }
    }
}
