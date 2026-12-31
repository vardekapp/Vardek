import Foundation
import Darwin

/// Four-byte big-endian length followed by bounded JSON bytes. This protocol
/// travels only over inherited descriptors; it never discovers a local endpoint.
public enum IPCFraming {
    public static let maximumFrameBytes = 16 * 1024 * 1024
    public enum Failure: Error { case invalidLength, truncated }

    public static func read(from handle: FileHandle) throws -> Data? {
        guard let prefix = try readExactly(4, from: handle, allowEOF: true) else { return nil }
        let length = prefix.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0, length <= UInt32(maximumFrameBytes) else { throw Failure.invalidLength }
        return try readExactly(Int(length), from: handle, allowEOF: false)
    }

    /// The owner must serialize writes for a descriptor.
    public static func write(_ data: Data, to handle: FileHandle) throws {
        guard !data.isEmpty, data.count <= maximumFrameBytes else { throw Failure.invalidLength }
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw POSIXError(.EIO) }
        var length = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: &length) { try handle.write(contentsOf: Data($0)) }
        try handle.write(contentsOf: data)
    }

    private static func readExactly(_ count: Int, from handle: FileHandle, allowEOF: Bool) throws -> Data? {
        // POSIX read, not FileHandle.read(upToCount:): that call leaks an 8 KB buffer per call
        // (macOS 27), ~0.5-0.9 GB/hour in the shell's read loop.
        var bytes = Data(count: count)
        var got = 0
        while got < count {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress! + got, count - got) }
            if n > 0 { got += n; continue }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if allowEOF && got == 0 { return nil }
            throw Failure.truncated
        }
        return bytes
    }
}
