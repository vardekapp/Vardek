import Foundation

/// Auto-brightness for the Edge panel (Phase 12). Drives display luminance over
/// DDC/CI VCP 0x10 in-process (DDCPowerController's IOAVService transport). Two scheduled levels (day/night) applied on phase
/// transitions only — a manual override therefore persists until the next
/// transition rather than being stomped every tick. Targets the Edge by product
/// name so display renumbering on reconnect doesn't matter; silently no-ops when
/// the Edge is absent or doesn't answer DDC.
public final class BrightnessScheduler: @unchecked Sendable {
    public struct Schedule: Equatable {
        public var day: Int
        public var night: Int
        public var dayStart: String    // "HH:MM"
        public var nightStart: String  // "HH:MM"
        public init(day: Int, night: Int, dayStart: String, nightStart: String) {
            self.day = day; self.night = night
            self.dayStart = dayStart; self.nightStart = nightStart
        }
    }

    /// "day" when dayStart <= now < nightStart (same-day window), else "night".
    /// Handles the wrap where nightStart < dayStart (night spans midnight).
    public static func phase(at date: Date, dayStart: String, nightStart: String,
                             calendar: Calendar = .current) -> String? {
        guard let day = minutesOfDay(dayStart), let night = minutesOfDay(nightStart) else {
            return nil
        }
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let now = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if day == night { return "day" }
        if day < night {
            return (now >= day && now < night) ? "day" : "night"
        } else {
            // day window wraps past midnight (e.g. dayStart 08:00, nightStart 02:00)
            return (now >= day || now < night) ? "day" : "night"
        }
    }

    /// Parses "HH:MM" into minutes-of-day; nil on malformed input (validation
    /// upstream, but this is also the exec-arg trust boundary).
    public static func minutesOfDay(_ hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    private let now: @Sendable () -> Date
    private let ddc: DDCPowerController

    private let lock = NSLock()
    private var lastPhase: String?
    private var timer: DispatchSourceTimer?
    private var scheduleProvider: (@Sendable () -> Schedule?)?

    public init(ddc: DDCPowerController = DDCPowerController(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.ddc = ddc
    }

    /// True when the Edge is reachable over IOAVService.
    public var isAvailable: Bool { ddc.isAvailable }

    /// Current Edge luminance (0–100) or nil when unavailable.
    public func currentLuminance() -> Int? { ddc.luminance().value }

    /// Availability + luminance with a single Edge lookup.
    public func status() -> (available: Bool, current: Int?) {
        let s = ddc.luminance()
        return (s.available, s.value)
    }

    /// Manual override — clamps to 0…100, writes immediately, leaves the
    /// scheduled phase untouched so it persists until the next transition.
    @discardableResult
    public func setLuminance(_ value: Int) -> Bool { ddc.setLuminance(value) }

    /// One scheduler tick — applies the day/night level only when the phase
    /// changes. Call periodically; cheap when nothing transitions.
    public func tick(_ schedule: Schedule?) {
        guard let schedule,
              let phase = Self.phase(at: now(), dayStart: schedule.dayStart,
                                     nightStart: schedule.nightStart) else { return }
        lock.lock()
        let changed = phase != lastPhase
        lock.unlock()
        guard changed else { return }
        // Record the phase only once the write lands, so a transition missed
        // while the Edge was asleep/unplugged is retried on the next tick.
        guard setLuminance(phase == "day" ? schedule.day : schedule.night) else { return }
        lock.lock(); lastPhase = phase; lock.unlock()
    }

    /// Starts a periodic tick reading the latest schedule from `provider`.
    public func start(interval: TimeInterval = 30,
                      provider: @escaping @Sendable () -> Schedule?) {
        lock.lock(); scheduleProvider = provider; lock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 1, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let p = self.scheduleProvider; self.lock.unlock()
            self.tick(p?())
        }
        timer.resume()
        lock.lock(); self.timer = timer; lock.unlock()
    }
}
