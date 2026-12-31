import Foundation
import CryptoKit
import Darwin

/// Reads each installation through pinned directory descriptors. Neither symlink
/// replacement nor subsequent on-disk changes can affect the published bytes.
enum WidgetSnapshot {
    static let maxFiles = 1_024
    static let maxFileBytes = 10 * 1_024 * 1_024
    static let maxTotalBytes = 50 * 1_024 * 1_024

    struct Invalid: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func openDirectory(_ path: String) throws -> Int32 {
        // macOS exposes its temporary directories through these OS-owned aliases.
        // All remaining components, including the supplied root, must be real directories.
        var absolute = URL(fileURLWithPath: path).standardizedFileURL.path
        for alias in ["/var", "/tmp"] where absolute == alias || absolute.hasPrefix(alias + "/") {
            absolute = "/private" + absolute
            break
        }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Invalid("Cannot open filesystem root") }
        for component in absolute.split(separator: "/") {
            let next = openat(fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw Invalid("Cannot open widget directory without following links") }
            fd = next
        }
        return fd
    }

    /// Finder writes `.DS_Store` into any folder it shows and `._<name>`
    /// AppleDouble files on some volumes. They are never widgets or widget
    /// content: skipped entirely, so they are neither served nor hashed (opening
    /// the folder in Finder must not change an installation ID and revoke its
    /// approval). Only these exact Finder names; other dotfiles still count.
    static func isFinderMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }

    /// `limit` bounds how many entries are listed. With `countingOnlyFolders` (the widgets root) it
    /// bounds folders, and stray files get a separate allowance of the same size, so a few
    /// leftover files never use up the folder budget but a flood of them still cannot grow the
    /// list without bound. An entry of unknown type counts as a folder.
    static func names(in fd: Int32, limit: Int? = nil, countingOnlyFolders: Bool = false) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw Invalid("Cannot enumerate widget directory") }
        guard let dir = fdopendir(copy) else {
            close(copy)
            throw Invalid("Cannot enumerate widget directory")
        }
        defer { closedir(dir) }
        var names: [String] = []
        var folders = 0
        var others = 0
        errno = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
            }
            guard let name else { throw Invalid("Widget filenames must be valid UTF-8") }
            if name != "." && name != ".." && !isFinderMetadata(name) {
                if let limit {
                    let type = Int32(entry.pointee.d_type)
                    if !countingOnlyFolders || type == DT_DIR || type == DT_UNKNOWN {
                        folders += 1
                        if folders > limit {
                            throw Invalid(countingOnlyFolders
                                ? "More than \(limit) widget folders; none were loaded"
                                : "Widget has too many directory entries")
                        }
                    } else {
                        others += 1
                        if others > limit { throw Invalid("More than \(limit) other files in the widgets folder; none were loaded") }
                    }
                }
                names.append(name)
            }
            errno = 0
        }
        guard errno == 0 else { throw Invalid("Cannot enumerate widget directory") }
        return names.sorted()
    }

    static func read(folder name: String, parent: Int32) throws -> [String: Data] {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw Invalid(errno == ENOTDIR ? "Not a folder; only widget folders belong here"
                                           : "Widget folder must be a directory, not a symbolic link")
        }
        defer { close(fd) }
        var files: [String: Data] = [:]
        var total = 0
        var directories = 0
        try walk(fd, prefix: "", depth: 0, files: &files, total: &total, directories: &directories)
        return files
    }

    private static func walk(_ fd: Int32, prefix: String, depth: Int,
                             files: inout [String: Data], total: inout Int,
                             directories: inout Int) throws {
        guard depth <= 64 else { throw Invalid("Widget directories exceed 64 levels") }
        for name in try names(in: fd, limit: maxFiles * 2) {
            let path = prefix + name
            var before = stat()
            guard fstatat(fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Invalid("Widget changed while scanning: \(path)")
            }
            let kind = before.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else {
                throw Invalid("Symbolic links and nonregular files are not allowed: \(path)")
            }
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (kind == S_IFDIR ? O_DIRECTORY : 0)
            let child = openat(fd, name, flags)
            guard child >= 0 else { throw Invalid("Cannot safely open widget file: \(path)") }
            defer { close(child) }
            var opened = stat()
            guard fstat(child, &opened) == 0, before.st_dev == opened.st_dev,
                  before.st_ino == opened.st_ino, kind == opened.st_mode & S_IFMT else {
                throw Invalid("Widget changed while scanning: \(path)")
            }
            if kind == S_IFDIR {
                directories += 1
                guard directories <= maxFiles else { throw Invalid("Widget exceeds 1,024 directories") }
                try walk(child, prefix: path + "/", depth: depth + 1,
                         files: &files, total: &total, directories: &directories)
                continue
            }
            // A hard link could publish a file from elsewhere on disk as widget content.
            guard opened.st_nlink == 1 else { throw Invalid("Hard links are not allowed: \(path)") }
            guard files.count < maxFiles else { throw Invalid("Widget exceeds 1,024 files") }
            guard opened.st_size >= 0, opened.st_size <= maxFileBytes else {
                throw Invalid("Widget file exceeds 10 MiB: \(path)")
            }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = Darwin.read(child, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw Invalid("Cannot read widget file: \(path)") }
                if count == 0 { break }
                guard data.count + count <= maxFileBytes else { throw Invalid("Widget file exceeds 10 MiB: \(path)") }
                guard total + count <= maxTotalBytes else { throw Invalid("Widget exceeds 50 MiB") }
                data.append(contentsOf: buffer.prefix(count))
                total += count
            }
            var after = stat()
            guard fstat(child, &after) == 0, opened.st_size == after.st_size,
                  opened.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  opened.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  opened.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  opened.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                  data.count == after.st_size else { throw Invalid("Widget changed while scanning: \(path)") }
            guard files[path] == nil else { throw Invalid("Duplicate normalized widget path: \(path)") }
            files[path] = data
        }
    }

    static func identity(files: [String: Data]) -> String {
        var hash = SHA256()
        hash.update(data: Data("vardek-installation-v1".utf8))
        // Length framing makes paths and contents unambiguous, including binary data.
        func append(_ data: Data) {
            var length = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
            hash.update(data: data)
        }
        for path in files.keys.sorted() {
            append(Data(path.utf8))
            append(files[path]!)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
