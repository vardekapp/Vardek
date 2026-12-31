import Foundation
import Darwin

/// Reads a file the daemon or the shell does not control (config.json, approvals, bookkeeping)
/// without trusting what sits at the path. A FIFO there would block `Data(contentsOf:)` forever
/// and a huge file would be loaded whole, so the file is opened without blocking and judged from
/// that one descriptor: it must be a regular file no larger than `maxBytes`. A symlink is
/// refused (open fails with ELOOP): `OwnerOnlyFile.write` renames over the path, so a legitimate
/// file is never a link and one that is has been planted.
public enum BoundedFile {
    /// config.json. Admin's own writes are capped at 1 MB; this leaves room for a hand-edited file
    /// and still bounds what a hostile one can make the daemon or the shell load.
    public static let configLimit = 16 << 20
    /// Small bookkeeping the daemon writes itself (approvals, secret-lifecycle state).
    public static let stateLimit = 4 << 20

    public struct Refused: Error, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    public static func read(_ url: URL, maxBytes: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw Refused("not a regular file")
        }
        guard info.st_size >= 0, info.st_size <= off_t(maxBytes) else {
            throw Refused("larger than \(maxBytes) bytes")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            // The size was checked above, but the file can grow while it is read.
            guard data.count + count <= maxBytes else { throw Refused("larger than \(maxBytes) bytes") }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
