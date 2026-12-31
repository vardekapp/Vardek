import Foundation
import Darwin

/// Raw wire requests avoid URLSession adding a missing Host or folding headers.
/// Socket timeouts and a response cap keep malformed-request tests bounded.
func rawHTTPHeaders(port: UInt16, request: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            do {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { throw POSIXError(.EIO) }
                defer { close(fd) }
                var timeout = timeval(tv_sec: 3, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                var noSignal: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
                let bytes = Array(request.utf8)
                try bytes.withUnsafeBytes { buffer in
                    var sent = 0
                    while sent < buffer.count {
                        let count = Darwin.send(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
                        guard count > 0 else { throw POSIXError(.EIO) }
                        sent += count
                    }
                }
                var received = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while received.count < 65536 {
                    let count = recv(fd, &chunk, chunk.count, 0)
                    guard count > 0 else { throw POSIXError(.EIO) }
                    received.append(contentsOf: chunk.prefix(count))
                    if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                        continuation.resume(returning: String(decoding: received[..<end.upperBound], as: UTF8.self))
                        return
                    }
                }
                throw POSIXError(.EOVERFLOW)
            } catch { continuation.resume(throwing: error) }
        }
    }
}

final class ResultBox<T>: @unchecked Sendable { var value: T? }

/// Runs `body` on another thread and returns nil if it has not finished within 5 s, so a
/// regression to a blocking read (a FIFO at the path) fails the test instead of hanging the suite.
func finishesPromptly<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T? {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread { box.value = body(); done.signal() }
    return done.wait(timeout: .now() + 5) == .success ? box.value : nil
}

/// A scratch directory holding a FIFO named `name`; the caller removes the directory.
func makeScratchFIFO(named name: String) throws -> (directory: URL, fifo: URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-fifo-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let fifo = directory.appendingPathComponent(name)
    guard mkfifo(fifo.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return (directory, fifo)
}

/// Gives a FIFO a writer that offers `payload` to whoever opens it for reading (for up to 3 s), so a
/// reader that wrongly opens a FIFO sees valid content instead of failing on garbage.
func offer(_ payload: Data, on fifo: URL) {
    Thread.detachNewThread {
        for _ in 0..<300 {
            let fd = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 {
                _ = fcntl(fd, F_SETNOSIGPIPE, 1)   // the reader may already be gone; that must not kill the test process
                _ = payload.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                close(fd)
                return
            }
            usleep(10_000)
        }
    }
}

final class ScriptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _scripts: [String] = []
    var scripts: [String] { lock.lock(); defer { lock.unlock() }; return _scripts }
    func append(_ s: String) { lock.lock(); _scripts.append(s); lock.unlock() }
}
