import Foundation
import Darwin
import Testing
import VardekIPC
@testable import EdgeDaemonKit

/// BoundedFile is tested on its own; these pin that the daemon's own readers actually use it.
/// The FIFO and the oversized file both carry valid JSON, so a call site reverted to
/// `Data(contentsOf:)` would load them and the test would fail (a blocked read fails after 5 s).
@Suite struct BoundedReadCallSiteTests {
    private func oversizedFile(containing json: Data, over limit: Int) throws -> (directory: URL, file: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-big-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("file.json")
        try (json + Data(repeating: 0x20, count: limit + 1)).write(to: file)   // trailing whitespace is valid JSON
        return (directory, file)
    }

    private func expectInvalid(_ result: Result<ConfigStore, Error>?, _ comment: Comment) {
        guard let result else { Issue.record("blocked on the file: \(comment)"); return }
        switch result {
        case .success: Issue.record("expected ConfigError.invalid: \(comment)")
        case .failure(let error):
            guard case ConfigError.invalid = error else { Issue.record("wrong error \(error): \(comment)"); return }
        }
    }

    private var defaultConfigJSON: Data { get throws { try JSONEncoder().encode(EdgeConfig.default) } }

    @Test func configStoreOverAFIFOThrowsInvalidPromptly() throws {
        let (directory, fifo) = try makeScratchFIFO(named: "config.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        offer(try defaultConfigJSON, on: fifo)
        expectInvalid(finishesPromptly { Result { try ConfigStore(url: fifo) } }, "FIFO")
    }

    @Test func configStoreOverAnOversizedFileThrowsInvalid() throws {
        let (directory, file) = try oversizedFile(containing: try defaultConfigJSON, over: BoundedFile.configLimit)
        defer { try? FileManager.default.removeItem(at: directory) }
        expectInvalid(finishesPromptly { Result { try ConfigStore(url: file) } }, "oversized")
    }

    @Test func approvalStoreOverAFIFOFailsPromptly() throws {
        let (directory, fifo) = try makeScratchFIFO(named: "approvals.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        offer(Data("{}".utf8), on: fifo)
        let result = finishesPromptly { Result { try WidgetApprovalStore(url: fifo) } }
        #expect(result != nil, "blocked on the FIFO")
        if case .success? = result { Issue.record("a FIFO must not load as an approval file") }
    }

    @Test func approvalStoreOverAnOversizedFileFails() throws {
        let (directory, file) = try oversizedFile(containing: Data("{}".utf8), over: BoundedFile.stateLimit)
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = finishesPromptly { Result { try WidgetApprovalStore(url: file) } }
        #expect(result != nil, "blocked on the file")
        if case .success? = result { Issue.record("an oversized file must not load as an approval file") }
    }
}
