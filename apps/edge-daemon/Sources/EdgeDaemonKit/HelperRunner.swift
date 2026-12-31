import Foundation

/// Runs the helper programs of widgets that have Mac access (ADR 0006) and keeps each one's latest
/// result in memory. A helper runs while its widget is approved, allowed and placed; `tick()`
/// compares that with what is running, so every change is handled the same way: call `tick()`.
public actor HelperRunner {
    /// Exit status and standard output.
    public typealias Completion = @Sendable (Int32, Data) -> Void
    /// Starts a program and returns a closure that stops it. A seam for tests.
    public typealias Launch = @Sendable (Data, @escaping Completion) throws -> @Sendable () -> Void

    static let timeLimit: TimeInterval = 60
    static let outputLimit = 1_048_576
    /// How soon a new placement or a wake from sleep is noticed.
    static let pollInterval: TimeInterval = 5

    enum Failure: String { case launch, timeout, exit, tooLarge = "too-large", notJSON = "not-json" }

    /// What is known under one grant. A new grant starts empty.
    private struct Slot {
        let grant: UUID
        var lastStart: Date?
        var goodAt: Date?
        var goodData: Data?
        var failure: Failure?
    }
    /// `cancelled` is set once the run has been stopped. Its output is then discarded, even if the
    /// widget is back on the dashboard with the same grant by the time it ends.
    private struct Run {
        let widgetID: String; let grant: UUID; let startedAt: Date; let stop: @Sendable () -> Void
        var cancelled = false
    }

    private let authorization: InstallationAuthorization
    private let hub: SubscriptionHub
    private let placed: @Sendable () -> Set<String>
    private let launch: Launch
    private let now: @Sendable () -> Date
    private var slots: [String: Slot] = [:]
    // ponytail: one helper at a time, so a slow one delays the rest by up to a minute. Allow a few
    // at once if someone runs several slow helpers.
    private var running: Run?
    private var stopped = false

    init(authorization: InstallationAuthorization, hub: SubscriptionHub,
         placed: @escaping @Sendable () -> Set<String>, launch: @escaping Launch = HelperRunner.spawn,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.authorization = authorization
        self.hub = hub
        self.placed = placed
        self.launch = launch
        self.now = now
    }

    public static let spawn: Launch = { program, completion in
        try ActionRunner.spawnHelper(program, timeout: timeLimit, outputLimit: outputLimit, completion: completion)
    }

    func runForever() async {
        while !stopped {
            await tick()
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
        }
    }

    func stop() {
        stopped = true
        cancelRunning()
    }

    /// Stops the running helper once; later calls do nothing.
    private func cancelRunning() {
        guard var run = running, !run.cancelled else { return }
        run.cancelled = true
        running = run
        run.stop()
    }

    /// Drops what is no longer allowed, then starts the helper that has waited longest, if one is due.
    func tick() async {
        guard !stopped else { return }
        let onDashboard = placed()
        let jobs = authorization.allowedHelpers().filter { onDashboard.contains($0.widgetID) }
        let grants = Dictionary(uniqueKeysWithValues: jobs.map { ($0.widgetID, $0.grant) })
        // Widgets whose access began or ended: each is told, so it stops showing the old state.
        var changed = Set(slots.filter { grants[$0.key] != $0.value.grant }.map(\.key))
        for id in changed { slots[id] = nil }
        for job in jobs where slots[job.widgetID] == nil {
            slots[job.widgetID] = Slot(grant: job.grant)
            changed.insert(job.widgetID)
        }
        if let running, grants[running.widgetID] != running.grant { cancelRunning() }

        if running == nil, let job = nextDue(jobs) {
            let start = now()
            slots[job.widgetID]?.lastStart = start
            do {
                let stop = try launch(job.program) { [weak self] status, output in
                    Task { await self?.finish(job.grant, status: status, output: output) }
                }
                running = Run(widgetID: job.widgetID, grant: job.grant, startedAt: start, stop: stop)
            } catch {
                slots[job.widgetID]?.failure = .launch
                changed.insert(job.widgetID)
            }
        }
        for id in changed { await notify(id) }
    }

    private func nextDue(_ jobs: [InstallationAuthorization.HelperJob]) -> InstallationAuthorization.HelperJob? {
        let start = { (job: InstallationAuthorization.HelperJob) in self.slots[job.widgetID]?.lastStart ?? .distantPast }
        let time = now()
        return jobs.filter {
            let waited = time.timeIntervalSince(start($0))
            return waited >= $0.every || waited < 0   // the clock was set back: do not wait for it to catch up
        }.min { start($0) < start($1) }
    }

    private func finish(_ grant: UUID, status: Int32, output: Data) async {
        guard let run = running, run.grant == grant else { return }
        running = nil
        let id = run.widgetID
        // A stopped run leaves no trace. Access or placement may have ended while it ran, even if no tick
        // has noticed yet.
        if !run.cancelled, placed().contains(id), slots[id]?.grant == grant,
           authorization.allowedHelpers().contains(where: { $0.grant == grant }) {
            let time = now()
            var failure: Failure?
            var data: Data?
            if output.count > Self.outputLimit { failure = .tooLarge }
            else if status != 0 { failure = time.timeIntervalSince(run.startedAt) >= Self.timeLimit ? .timeout : .exit }
            else {
                // Written out again so that what is stored is known to be one JSON value in UTF-8. A number
                // that overflows, such as -1e400, parses to infinity, which cannot be written: that raises an
                // Objective-C exception try? cannot catch, and the daemon would crash on every start. Check first.
                if let value = try? JSONSerialization.jsonObject(with: output, options: .fragmentsAllowed),
                   JSONSerialization.isValidJSONObject([value]) {
                    data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
                }
                if data == nil { failure = .notJSON }
            }
            slots[id]?.failure = failure
            if let data { slots[id]?.goodData = data; slots[id]?.goodAt = time }
            if let failure {
                // Never log output: it can be private.
                FileHandle.standardError.write(Data("[Vardek] helper of \(id): \(failure.rawValue), status \(status)\n".utf8))
            }
            await notify(id)
        }
        await tick()
    }

    private func notify(_ widgetID: String) async {
        await hub.broadcast(channel: "helper", payloadJSON: #"{"widgetId":"\#(widgetID)"}"#)
    }

    /// `{ state, at, data, reason }` for `GET /api/widgets/<id>/helper`.
    func result(_ id: String, installation: String?) throws -> Data {
        let grant = try authorization.macAccess(id, installation: installation)
        let slot = slots[id].flatMap { $0.grant == grant ? $0 : nil }
        let state = grant == nil ? "off" : slot?.failure != nil ? "failed" : slot?.goodData != nil ? "ok" : "waiting"
        let at = slot?.goodAt.map { String(Int($0.timeIntervalSince1970 * 1000)) } ?? "null"
        let reason = slot?.failure.map { "\"\($0.rawValue)\"" } ?? "null"
        var body = Data(#"{"state":"\#(state)","at":\#(at),"reason":\#(reason),"data":"#.utf8)
        body.append(slot?.goodData ?? Data("null".utf8))
        body.append(Data("}".utf8))
        return body
    }
}
