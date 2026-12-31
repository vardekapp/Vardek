import Foundation
import Testing
@testable import EdgeDaemonKit

private final class DDCLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _writes: [(UInt8, UInt16)] = []
    private var _reads = 0
    private var _lookups = 0
    var failWrites = false
    var writes: [(UInt8, UInt16)] { lock.lock(); defer { lock.unlock() }; return _writes }
    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }
    var lookups: Int { lock.lock(); defer { lock.unlock() }; return _lookups }
    func write(_ vcp: UInt8, _ v: UInt16) -> Bool {
        lock.lock(); defer { lock.unlock() }; _writes.append((vcp, v)); return !failWrites
    }
    func read() { lock.lock(); _reads += 1; lock.unlock() }
    func lookup() { lock.lock(); _lookups += 1; lock.unlock() }
}

struct BrightnessSchedulerTests {
    private func at(_ hhmm: String) -> Date {
        let parts = hhmm.split(separator: ":")
        var c = DateComponents()
        c.year = 2026; c.month = 7; c.day = 4
        c.hour = Int(parts[0]); c.minute = Int(parts[1])
        return Calendar.current.date(from: c)!
    }

    // MARK: phase math

    @Test func phaseWithinSameDayWindow() {
        #expect(BrightnessScheduler.phase(at: at("08:00"), dayStart: "07:30", nightStart: "22:00") == "day")
        #expect(BrightnessScheduler.phase(at: at("23:00"), dayStart: "07:30", nightStart: "22:00") == "night")
        #expect(BrightnessScheduler.phase(at: at("07:29"), dayStart: "07:30", nightStart: "22:00") == "night")
        #expect(BrightnessScheduler.phase(at: at("22:00"), dayStart: "07:30", nightStart: "22:00") == "night")
    }

    @Test func phaseWrapsPastMidnight() {
        // day window 08:00 → 02:00 (next day)
        #expect(BrightnessScheduler.phase(at: at("23:00"), dayStart: "08:00", nightStart: "02:00") == "day")
        #expect(BrightnessScheduler.phase(at: at("01:00"), dayStart: "08:00", nightStart: "02:00") == "day")
        #expect(BrightnessScheduler.phase(at: at("03:00"), dayStart: "08:00", nightStart: "02:00") == "night")
    }

    @Test func minutesOfDayRejectsMalformed() {
        #expect(BrightnessScheduler.minutesOfDay("07:30") == 450)
        #expect(BrightnessScheduler.minutesOfDay("24:00") == nil)
        #expect(BrightnessScheduler.minutesOfDay("7") == nil)
        #expect(BrightnessScheduler.minutesOfDay("07:60") == nil)
        #expect(BrightnessScheduler.minutesOfDay("aa:bb") == nil)
    }

    // MARK: tick applies only on phase change

    private func scheduler(_ log: DDCLog, edgePresent: Bool = true,
                           now: @escaping @Sendable () -> Date) -> BrightnessScheduler {
        let ddc = DDCPowerController(
            findService: { _ in log.lookup(); return edgePresent ? "edge" as CFTypeRef : nil },
            readVCP: { _, vcp in log.read(); return vcp == 0x10 ? 50 : nil },
            writeVCP: { _, vcp, v in log.write(vcp, v) })
        return BrightnessScheduler(ddc: ddc, now: now)
    }

    @Test func tickWritesOnlyOnTransition() {
        let log = DDCLog()
        nonisolated(unsafe) var clock = self.at("08:00")
        let s = scheduler(log, now: { clock })
        let schedule = BrightnessScheduler.Schedule(day: 80, night: 25, dayStart: "07:30", nightStart: "22:00")
        s.tick(schedule)                                    // enters day → writes 80
        s.tick(schedule)                                    // still day → no write
        clock = self.at("23:00")
        s.tick(schedule)                                    // → night → writes 25
        #expect(log.writes.map(\.0) == [0x10, 0x10])
        #expect(log.writes.map(\.1) == [80, 25])
    }

    // A transition whose write fails (Edge asleep/unplugged) is retried on the
    // next tick instead of leaving the panel at the previous phase's level.
    @Test func failedTransitionWriteIsRetried() {
        let log = DDCLog()
        log.failWrites = true
        let s = scheduler(log, now: { self.at("23:00") })
        let schedule = BrightnessScheduler.Schedule(day: 80, night: 25, dayStart: "07:30", nightStart: "22:00")
        s.tick(schedule)
        log.failWrites = false
        s.tick(schedule)
        s.tick(schedule)
        #expect(log.writes.map(\.1) == [25, 25])
    }

    @Test func nilScheduleNoOps() {
        let log = DDCLog()
        scheduler(log, now: { self.at("08:00") }).tick(nil)
        #expect(log.writes.isEmpty && log.lookups == 0)
    }

    // MARK: manual override + availability

    @Test func setLuminanceClampsAndTargetsLuminanceVCP() {
        let log = DDCLog()
        let s = scheduler(log, now: { self.at("08:00") })
        #expect(s.setLuminance(150))
        #expect(log.writes.last?.0 == 0x10 && log.writes.last?.1 == 100)
        _ = s.setLuminance(-5)
        #expect(log.writes.last?.1 == 0)
    }

    @Test func statusLooksUpTheEdgeOnce() {
        let log = DDCLog()
        let result = scheduler(log, now: { self.at("08:00") }).status()
        #expect(result.available)
        #expect(result.current == 50)
        #expect(log.lookups == 1 && log.reads == 1)
    }

    @Test func unavailableWhenEdgeAbsent() {
        let log = DDCLog()
        let s = scheduler(log, edgePresent: false, now: { self.at("08:00") })
        #expect(!s.isAvailable)
        #expect(!s.setLuminance(50))
        #expect(s.currentLuminance() == nil)
        let result = s.status()
        #expect(!result.available && result.current == nil)
        #expect(log.writes.isEmpty)
    }
}
