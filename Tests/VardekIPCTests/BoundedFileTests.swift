import Foundation
import Darwin
import Testing
@testable import VardekIPC

/// config.json and the approval files are untrusted input: whatever sits at the path must not be
/// able to hang the daemon or the shell, or make them load an unbounded file.
@Suite struct BoundedFileTests {
    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-bounded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func readsARegularFileWithinTheLimit() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: file)
        #expect(try BoundedFile.read(file, maxBytes: 2) == Data("{}".utf8))
    }

    @Test func refusesAFileOverTheLimit() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.json")
        try Data("abc".utf8).write(to: file)
        #expect(throws: BoundedFile.Refused.self) { try BoundedFile.read(file, maxBytes: 2) }
    }

    /// With no writer, a blocking open of a FIFO never returns. This must return at once.
    @Test func refusesAFIFOWithoutBlocking() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("config.json")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        #expect(throws: BoundedFile.Refused.self) { try BoundedFile.read(fifo, maxBytes: 1024) }
    }

    /// OwnerOnlyFile.write renames over the path, so a legitimate file is never a symlink.
    @Test func refusesASymlinkToAValidFile() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        let link = directory.appendingPathComponent("config.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        do {
            _ = try BoundedFile.read(link, maxBytes: 1024)
            Issue.record("a symlink must be refused")
        } catch let error as POSIXError {
            #expect(error.code == .ELOOP)
        }
    }

    @Test func refusesADirectory() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: BoundedFile.Refused.self) { try BoundedFile.read(directory, maxBytes: 1024) }
    }

    @Test func aMissingFileIsAnErrorNotAnEmptyRead() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: POSIXError.self) { try BoundedFile.read(directory.appendingPathComponent("absent"), maxBytes: 1024) }
    }
}
