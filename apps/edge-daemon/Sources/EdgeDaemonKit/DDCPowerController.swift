import Foundation
import IOKit
import CIOAVShim

/// On/off power toggle for the Edge panel over DDC/CI VCP 0xD6 (MCCS "Power
/// Mode": 0x01 = on, 0x05 = off). Independent of system display sleep — the
/// only way to power just the Edge off without unplugging it. Resolves the
/// Edge by IORegistry product name each call, no cache (self-heals on
/// reconnect). Also serves BrightnessScheduler's luminance (VCP 0x10). Soft
/// dependency: no-ops when the Edge isn't reachable over IOAVService or
/// doesn't support VCP 0xD6 (get can legitimately fail even when set works —
/// MCCS "not supported" is a valid per-feature response).
///
/// Verified against a real Xeneon Edge before the 1.0.15 release: status and
/// power-on work as implemented. Power-off is rejected at the route level
/// (DaemonServer's POST /api/power/set) rather than here — hardware testing
/// found it drops the panel off IOAVService with no software recovery path.
/// The registry-resolution and DDC/CI packet framing below are ported from
/// waydabber/AppleSiliconDDC (MIT), the same logic m1ddc/MonitorControl/
/// BetterDisplay rely on for this exact transport; only the two standard
/// MCCS values (0x01/0x05) are ever written, no other DPM sub-state, per the
/// hardware-safety note in the design plan.
public final class DDCPowerController: @unchecked Sendable {
    public enum PowerState: UInt16 {
        case on = 1
        case off = 5
    }

    private static let vcpPowerMode: UInt8 = 0xD6
    private static let vcpLuminance: UInt8 = 0x10

    private let edgeName: String
    private let findService: @Sendable (String) -> CFTypeRef?
    private let readVCP: @Sendable (CFTypeRef, UInt8) -> UInt16?
    private let writeVCP: @Sendable (CFTypeRef, UInt8, UInt16) -> Bool

    public init(edgeName: String = "XENEON EDGE",
                findService: (@Sendable (String) -> CFTypeRef?)? = nil,
                readVCP: (@Sendable (CFTypeRef, UInt8) -> UInt16?)? = nil,
                writeVCP: (@Sendable (CFTypeRef, UInt8, UInt16) -> Bool)? = nil) {
        self.edgeName = edgeName
        self.findService = findService ?? { name in Self.findIOAVService(named: name) }
        self.readVCP = readVCP ?? { service, vcp in Self.readVCP(service, vcp) }
        self.writeVCP = writeVCP ?? { service, vcp, value in Self.writeVCP(service, vcp, value) }
    }

    public var isAvailable: Bool { findService(edgeName) != nil }

    /// Current reported power state, or nil when unavailable / VCP 0xD6
    /// unsupported by the panel.
    public func status() -> (available: Bool, on: Bool?) {
        guard let service = findService(edgeName) else { return (false, nil) }
        let raw = readVCP(service, Self.vcpPowerMode)
        return (true, raw.map { $0 == PowerState.on.rawValue })
    }

    /// Only ever writes 0x01 (on) or 0x05 (off) — the two standard MCCS
    /// values. Never a DPM sub-state; some displays fail to wake from those
    /// without a hard power cycle.
    @discardableResult
    public func setPower(on: Bool) -> Bool {
        guard let service = findService(edgeName) else { return false }
        let state: PowerState = on ? .on : .off
        return writeVCP(service, Self.vcpPowerMode, state.rawValue)
    }

    /// Edge luminance (MCCS VCP 0x10) for BrightnessScheduler — same transport
    /// and Edge lookup as power, so no external helper binary is needed.
    public func luminance() -> (available: Bool, value: Int?) {
        guard let service = findService(edgeName) else { return (false, nil) }
        return (true, readVCP(service, Self.vcpLuminance).map(Int.init))
    }

    /// Writes a raw 0…100 luminance (clamped); the Edge reports max 100.
    @discardableResult
    public func setLuminance(_ value: Int) -> Bool {
        guard let service = findService(edgeName) else { return false }
        return writeVCP(service, Self.vcpLuminance, UInt16(max(0, min(100, value))))
    }

    // MARK: - IOAVService resolution

    /// Walks the IORegistry for a DCP-backed AV service matching the given
    /// product name (case-insensitive substring). AppleCLCD2 (product name,
    /// via DisplayAttributes) and DCPAVServiceProxy (the io_service_t
    /// IOAVServiceCreateWithService needs) are NOT ancestor/descendant —
    /// they're on separate registry branches. The only way to correlate them
    /// is a single flat recursive walk of the whole IOService tree, tracking
    /// the most-recently-seen AppleCLCD2's properties as context for the
    /// DCPAVServiceProxy that follows it in iteration order — that ordering
    /// is what every DDC utility on Apple Silicon actually relies on. Ported
    /// from waydabber/AppleSiliconDDC's getIoregServicesForMatching (MIT).
    private static func findIOAVService(named name: String) -> CFTypeRef? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var currentProductName: String?
        // Fetch inside the loop condition: a defer that advanced the iterator
        // leaked the entry after the matching one on the early return.
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            // A node whose class can't be read could be a framebuffer: forget the pairing, never carry a stale name.
            guard let className = ioRegistryClassName(entry) else { currentProductName = nil; continue }
            if className == "AppleCLCD2" || className == "IOMobileFramebufferShim" {
                currentProductName = displayAttributesProductName(entry)
            } else if className == "DCPAVServiceProxy" {
                guard let productName = currentProductName,
                      productName.localizedCaseInsensitiveContains(name),
                      ioRegistryStringProperty(entry, "Location") == "External",
                      let avServiceRef = IOAVServiceCreateWithService(kCFAllocatorDefault, entry) else { continue }
                return avServiceRef.takeRetainedValue()
            }
        }
        return nil
    }

    private static func ioRegistryClassName(_ entry: io_registry_entry_t) -> String? {
        let name = UnsafeMutablePointer<CChar>.allocate(capacity: MemoryLayout<io_name_t>.size)
        defer { name.deallocate() }
        guard IOObjectGetClass(entry, name) == KERN_SUCCESS else { return nil }
        return String(validatingCString: name)   // not valid UTF-8: no match, never a repaired name
    }

    private static func displayAttributesProductName(_ entry: io_registry_entry_t) -> String? {
        guard let ref = IORegistryEntryCreateCFProperty(
            entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0) else { return nil }
        guard let attributes = ref.takeRetainedValue() as? [String: Any],
              let productAttributes = attributes["ProductAttributes"] as? [String: Any] else { return nil }
        return productAttributes["ProductName"] as? String
    }

    private static func ioRegistryStringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let ref = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return ref.takeRetainedValue() as? String
    }

    // MARK: - DDC/CI packet framing
    //
    // Ported from waydabber/AppleSiliconDDC's performDDCCommunication/checksum
    // (MIT) rather than hand-framed from the VESA spec — this is the exact
    // logic every Apple-Silicon DDC tool (m1ddc, MonitorControl, BetterDisplay)
    // relies on for this chip/data address pairing on this transport, and
    // getting the retry/settle timing subtly wrong is exactly the kind of bug
    // that reads as "unsupported" instead of a protocol mistake.

    private static let ddc7BitAddress: UInt8 = 0x37   // DisplayPort DDC chip address
    private static let ddcDataAddress: UInt8 = 0x51

    /// Sends a "Set VCP Feature" (3-byte payload: command, value-hi, value-lo).
    private static func writeVCP(_ service: CFTypeRef, _ vcp: UInt8, _ value: UInt16) -> Bool {
        var send: [UInt8] = [vcp, UInt8(value >> 8), UInt8(value & 0xFF)]
        var reply: [UInt8] = []
        return performDDCCommunication(service, send: &send, reply: &reply)
    }

    /// Sends a "Get VCP Feature" (1-byte payload: command) and parses the
    /// 11-byte reply for the current value. Returns nil if the display NACKs,
    /// times out, or the reply checksum doesn't verify — all of which are
    /// valid "unsupported feature" outcomes per MCCS, not necessarily errors.
    private static func readVCP(_ service: CFTypeRef, _ vcp: UInt8) -> UInt16? {
        var send: [UInt8] = [vcp]
        var reply = [UInt8](repeating: 0, count: 11)
        guard performDDCCommunication(service, send: &send, reply: &reply) else { return nil }
        return parseVCPReply(reply, vcp: vcp)
    }

    /// MCCS Get VCP Feature reply: byte 1 is the length (0x80 | 8 data bytes), byte 2 the reply
    /// opcode (0x02), byte 3 the result code (0 = no error, 1 = unsupported feature), byte 4 echoes
    /// the requested opcode, bytes 8-9 hold the current value. The panel is untrusted input: a
    /// reply of any other shape is no reading. An "unsupported" reply carries a valid checksum and
    /// zeros, which would otherwise read as 0.
    static func parseVCPReply(_ reply: [UInt8], vcp: UInt8) -> UInt16? {
        guard reply.count == 11, reply[1] == 0x88, reply[2] == 0x02,
              reply[3] == 0, reply[4] == vcp else { return nil }
        return UInt16(reply[8]) * 256 + UInt16(reply[9])
    }

    /// One DDC transaction at a time: the scheduler timer and the brightness/
    /// power routes share the bus, and interleaved write/read pairs garble replies.
    private static let busLock = NSLock()

    @discardableResult
    private static func performDDCCommunication(
        _ service: CFTypeRef, send: inout [UInt8], reply: inout [UInt8]
    ) -> Bool {
        busLock.lock(); defer { busLock.unlock() }
        var success = false
        var packet: [UInt8] = [UInt8(0x80 | (send.count + 1)), UInt8(send.count)] + send + [0]
        packet[packet.count - 1] = checksum(
            seed: send.count == 1 ? ddc7BitAddress << 1 : (ddc7BitAddress << 1) ^ ddcDataAddress,
            data: packet, start: 0, end: packet.count - 2)
        for _ in 0...4 {
            for _ in 0..<2 {
                usleep(10_000)
                success = packet.withUnsafeMutableBytes { buf in
                    IOAVServiceWriteI2C(service, UInt32(ddc7BitAddress), UInt32(ddcDataAddress),
                                        buf.baseAddress, UInt32(buf.count))
                } == KERN_SUCCESS
            }
            if !reply.isEmpty {
                usleep(50_000)
                let readOK = reply.withUnsafeMutableBytes { buf in
                    IOAVServiceReadI2C(service, UInt32(ddc7BitAddress), UInt32(ddcDataAddress),
                                       buf.baseAddress, UInt32(buf.count))
                } == KERN_SUCCESS
                if readOK {
                    success = checksum(seed: 0x50, data: reply, start: 0, end: reply.count - 2) == reply[reply.count - 1]
                }
            }
            if success { return true }
            usleep(20_000)
        }
        return success
    }

    private static func checksum(seed: UInt8, data: [UInt8], start: Int, end: Int) -> UInt8 {
        var sum = seed
        for i in start...end { sum ^= data[i] }
        return sum
    }
}
