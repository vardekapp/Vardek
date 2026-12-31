import Foundation
import CIOHIDShim

public enum HIDTemperatures {
    /// All temperature sensors visible to the HID event system, name → °C.
    public static func readAll() -> [String: Double] { reader.readAll() }

    private static let reader = Reader()

    /// Owns the event-system client and its service list, and the lock that guards them. They are
    /// created once and reused across samples — client creation and service enumeration are the
    /// expensive part, and readAll() runs once per second forever (plus per /api/sensors request).
    /// Per call we only IOHIDServiceClientCopyEvent each cached service. readAll() is reachable
    /// concurrently from the sensor loop and the HTTP route, so every access to the two properties
    /// below holds `lock`; that is what makes `@unchecked Sendable` true. (Synchronization.Mutex
    /// would say it in the type, but needs macOS 15 and the deployment target is 13.)
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        // IOHIDEventSystemClientCreate follows the CF Create rule; the typedef is a
        // private opaque struct pointer (not a CF-tagged type), so Swift ARC does not
        // manage it — released via the C shim VardekReleaseHIDClient on teardown.
        private var client: IOHIDEventSystemClientRef?
        // Retain the CFArray from CopyServices (ARC-managed): keeping it alive keeps
        // the service refs it holds valid across calls.
        private var servicesArray: CFArray?

        func readAll() -> [String: Double] {
            lock.lock()
            defer { lock.unlock() }
            ensureClientLocked()
            let (readings, serviceCount) = readCurrentLocked()
            // If we have services but none produced a reading, the device likely
            // re-enumerated (wake/replug) and the cached refs are stale — rebuild the
            // client once and retry. A genuine zero-sensor host (Intel) has
            // serviceCount == 0 and is left cached, so it doesn't thrash.
            if readings.isEmpty && serviceCount > 0 {
                teardownLocked()
                ensureClientLocked()
                return readCurrentLocked().readings
            }
            return readings
        }

        private func ensureClientLocked() {
            if client != nil { return }
            guard let c = IOHIDEventSystemClientCreate(kCFAllocatorDefault) else { return }
            let matching: [String: Int] = [
                "PrimaryUsagePage": Int(kVardekHIDUsagePageAppleVendor),
                "PrimaryUsage": Int(kVardekHIDUsageTemperatureSensor),
            ]
            IOHIDEventSystemClientSetMatching(c, matching as CFDictionary)
            client = c
            servicesArray = IOHIDEventSystemClientCopyServices(c)
        }

        private func teardownLocked() {
            if let c = client { VardekReleaseHIDClient(c) }
            client = nil
            servicesArray = nil
        }

        /// Reads every cached service once. Returns the readings and how many
        /// services were present (to distinguish "no sensors" from "stale refs").
        private func readCurrentLocked() -> (readings: [String: Double], serviceCount: Int) {
            guard let services = servicesArray else { return ([:], 0) }
            var readings: [String: Double] = [:]
            let count = CFArrayGetCount(services)
            for i in 0..<count {
                guard let rawRef = CFArrayGetValueAtIndex(services, i) else { continue }
                let service: IOHIDServiceClientRef = unsafeBitCast(rawRef, to: IOHIDServiceClientRef.self)
                // CFTypeRef bridges to ARC-managed AnyObject — no manual release needed.
                guard let nameRef = IOHIDServiceClientCopyProperty(service, "Product" as CFString) else { continue }
                guard let name = nameRef as? String else { continue }
                // IOHIDServiceClientCopyEvent follows the CF Copy rule; IOHIDEventRef is a private
                // opaque struct pointer, so Swift ARC does not manage it — release each event.
                // CFRelease is unavailable in Swift, so we use the C shim VardekReleaseHIDEvent.
                guard let event = IOHIDServiceClientCopyEvent(
                    service, Int64(kVardekHIDEventTypeTemperature), 0, 0) else { continue }
                defer { VardekReleaseHIDEvent(event) }
                let value = IOHIDEventGetFloatValue(event, Int32(kVardekHIDTemperatureField))
                if value > -40, value < 130 { readings[name] = value }
            }
            return (readings, count)
        }
    }

    /// Average of CPU-cluster sensors (performance + efficiency cores).
    public static func cpuTemperature() -> Double? {
        cpuTemperature(from: readAll())
    }

    // MARK: Internal overloads (accept pre-fetched readings to avoid redundant readAll calls)

    static func cpuTemperature(from readings: [String: Double]) -> Double? {
        average(matching: ["pACC", "eACC", "CPU", "Die"], in: readings)
    }

    static func gpuTemperature(from readings: [String: Double]) -> Double? {
        average(matching: ["GPU"], in: readings)
    }

    private static func average(matching needles: [String], in readings: [String: Double]) -> Double? {
        let values = readings.filter { name, _ in
            needles.contains { name.localizedCaseInsensitiveContains($0) }
        }.map(\.value)
        guard !values.isEmpty else { return nil }
        return (values.reduce(0, +) / Double(values.count) * 10).rounded() / 10
    }
}
