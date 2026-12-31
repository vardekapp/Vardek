import Darwin
import Foundation
import Testing
@testable import VardekIPC

@Suite struct GuardedHandleTests {
    // Descriptor numbers are reused by parallel tests, so "closed" is probed through the handle:
    // a one-byte write to an open pipe succeeds and throws once the handle is closed.
    private func isClosed(_ handle: FileHandle) -> Bool { (try? handle.write(contentsOf: Data([0]))) == nil }

    @Test func closeWaitsForTheLastUserThenClosesOnce() {
        let pipe = Pipe()
        let handle = pipe.fileHandleForWriting
        let guarded = GuardedHandle(handle)
        _ = guarded.use { _ in
            guarded.close()
            #expect(fcntl(handle.fileDescriptor, F_GETFD) != -1)   // still in use: must stay open
            #expect(guarded.use { _ in 1 } == nil)                 // and refuse new users
        }
        #expect(isClosed(handle))
        guarded.close()                                            // idempotent
    }

    @Test func closesImmediatelyWhenIdle() {
        let pipe = Pipe()
        GuardedHandle(pipe.fileHandleForWriting).close()
        #expect(isClosed(pipe.fileHandleForWriting))
    }
}

@Suite struct IPCFramingBoundaryTests {
    private func frame(length: UInt32, payload: Data) -> Data {
        var prefix = length.bigEndian
        return withUnsafeBytes(of: &prefix) { Data($0) } + payload
    }

    private func read(_ bytes: Data) throws -> Data? {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        return try IPCFraming.read(from: pipe.fileHandleForReading)
    }

    @Test func zeroLengthFrameIsRefused() {
        #expect(throws: IPCFraming.Failure.self) { _ = try read(frame(length: 0, payload: Data())) }
    }

    @Test func oversizedFrameIsRefusedBeforeReadingItsBody() {
        let tooBig = UInt32(IPCFraming.maximumFrameBytes + 1)
        #expect(throws: IPCFraming.Failure.self) { _ = try read(frame(length: tooBig, payload: Data())) }
    }

    @Test func truncatedBodyIsAnError() {
        #expect(throws: IPCFraming.Failure.self) { _ = try read(frame(length: 10, payload: Data(count: 4))) }
        #expect(throws: IPCFraming.Failure.self) { _ = try read(Data([0, 0])) }   // partial prefix
    }

    @Test func cleanEOFBetweenFramesIsNil() throws {
        #expect(try read(Data()) == nil)
    }

    @Test func oneByteFrameRoundTrips() throws {
        #expect(try read(frame(length: 1, payload: Data([7]))) == Data([7]))
    }

    @Test func writeRefusesEmptyAndOversizedPayloads() {
        let pipe = Pipe()
        #expect(throws: IPCFraming.Failure.self) { try IPCFraming.write(Data(), to: pipe.fileHandleForWriting) }
        #expect(throws: IPCFraming.Failure.self) {
            try IPCFraming.write(Data(count: IPCFraming.maximumFrameBytes + 1), to: pipe.fileHandleForWriting)
        }
    }
}
