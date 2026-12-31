import Foundation
import Testing
@testable import EdgeDaemonKit

private final class WriteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(UInt8, UInt16)] = []
    var calls: [(UInt8, UInt16)] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ vcp: UInt8, _ value: UInt16) { lock.lock(); _calls.append((vcp, value)); lock.unlock() }
}

struct DDCPowerControllerTests {
    private let fakeService = "fake-edge-service" as CFTypeRef

    private func controller(
        service: CFTypeRef? = nil,
        read: (@Sendable (CFTypeRef, UInt8) -> UInt16?)? = nil,
        write: (@Sendable (CFTypeRef, UInt8, UInt16) -> Bool)? = nil
    ) -> DDCPowerController {
        nonisolated(unsafe) let found = service   // an immutable stand-in object, only ever read
        return DDCPowerController(
            findService: { _ in found },
            readVCP: read ?? { _, _ in nil },
            writeVCP: write ?? { _, _, _ in false }
        )
    }

    @Test func unavailableWhenEdgeAbsent() {
        let c = controller(service: nil)
        #expect(!c.isAvailable)
        #expect(!c.setPower(on: true))
        let s = c.status()
        #expect(!s.available)
        #expect(s.on == nil)
    }

    @Test func statusReportsOnOffFromRawVCP() {
        let onController = controller(service: fakeService, read: { _, _ in 1 })
        #expect(onController.status().on == true)

        let offController = controller(service: fakeService, read: { _, _ in 5 })
        #expect(offController.status().on == false)
    }

    @Test func statusGracefullyDegradesWhenGetUnsupported() {
        let c = controller(service: fakeService, read: { _, _ in nil })
        let s = c.status()
        #expect(s.available)
        #expect(s.on == nil)
    }

    @Test func setPowerWritesCorrectMCCSValue() {
        let log = WriteLog()
        let c = controller(service: fakeService, write: { _, vcp, value in
            log.record(vcp, value)
            return true
        })
        #expect(c.setPower(on: true))
        #expect(c.setPower(on: false))
        let calls = log.calls
        #expect(calls.count == 2)
        #expect(calls[0] == (0xD6, 1))
        #expect(calls[1] == (0xD6, 5))
    }

    @Test func setPowerFailsWhenEdgeAbsent() {
        let c = controller(service: nil, write: { _, _, _ in true })
        #expect(!c.setPower(on: true))
    }
}

@Suite struct DDCReplyParsingTests {
    /// 0x6E, length, 0x02 reply opcode, result, vcp, type, max hi/lo, cur hi/lo, checksum.
    private func reply(length: UInt8 = 0x88, opcode: UInt8 = 0x02, result: UInt8 = 0,
                       vcp: UInt8 = 0x10, current: UInt16 = 70) -> [UInt8] {
        [0x6E, length, opcode, result, vcp, 0, 0, 100, UInt8(current >> 8), UInt8(current & 0xFF), 0]
    }

    @Test func readsTheCurrentValue() {
        #expect(DDCPowerController.parseVCPReply(reply(), vcp: 0x10) == 70)
        #expect(DDCPowerController.parseVCPReply(reply(vcp: 0xD6, current: 5), vcp: 0xD6) == 5)
    }

    @Test func unsupportedFeatureIsNotAZeroReading() {
        #expect(DDCPowerController.parseVCPReply(reply(result: 1, current: 0), vcp: 0x10) == nil)
    }

    @Test func aReplyForAnotherFeatureIsRejected() {
        #expect(DDCPowerController.parseVCPReply(reply(vcp: 0xD6), vcp: 0x10) == nil)
    }

    @Test func aShortReplyIsRejected() {
        #expect(DDCPowerController.parseVCPReply([0x6E, 0x88], vcp: 0x10) == nil)
    }

    @Test func aReplyOfAnotherTypeIsRejected() {
        #expect(DDCPowerController.parseVCPReply(reply(opcode: 0x03), vcp: 0x10) == nil)
    }

    @Test func aReplyWithTheWrongLengthIsRejected() {
        #expect(DDCPowerController.parseVCPReply(reply(length: 0x80), vcp: 0x10) == nil)
    }
}
