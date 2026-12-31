import Foundation

/// Atomic, owner-only (0600) file replacement: exclusive-create a temp file in
/// the same directory, write, fsync, rename over the target, then fsync the
/// directory so the rename itself survives power loss. Used for files that
/// other local users must not read (config.json holds Macro Pad command text;
/// widget-approvals.json holds grants).
enum OwnerOnlyFile {
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd); try? FileManager.default.removeItem(at: temporary) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                offset += count
            }
        }
        guard fsync(fd) == 0, rename(temporary.path, url.path) == 0 else { throw posixError() }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY)
        if dir >= 0 { _ = fsync(dir); close(dir) }
    }

    /// Tightens an existing file to 0600 and its directory to 0700. Never follows a symlink at
    /// either path: a planted link would otherwise have its target chmod'ed before the file is refused.
    static func restrict(_ url: URL) {
        fchmodat(AT_FDCWD, url.path, S_IRUSR | S_IWUSR, AT_SYMLINK_NOFOLLOW)
        fchmodat(AT_FDCWD, url.deletingLastPathComponent().path, S_IRWXU, AT_SYMLINK_NOFOLLOW)
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
