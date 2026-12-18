import Darwin
import Foundation

/// Owner bindings and observations are not ordinary project files. Never follow repository
/// links into them or silently repair a permissive file by replacing it.
enum ContextFile {
    private static let limit = 2 * 1024 * 1024

    private static func parent(_ file: URL, create: Bool) throws -> Int32 {
        guard let (fd, _) = CantripPaths.openAnchoredDirectoryFD(file.deletingLastPathComponent(), createIfMissing: create)
        else { throw CocoaError(.fileReadNoPermission) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & 0o777 == 0o700 else {
            Darwin.close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    static func read<T: Decodable>(_ type: T.Type, from file: URL) throws -> T? {
        if !FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) { return nil }
        let folder = try parent(file, create: false)
        defer { Darwin.close(folder) }
        let fd = openat(folder, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_uid == geteuid(), st.st_mode & 0o777 == 0o600, st.st_size <= limit
        else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: limit + 1), data.count == st.st_size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, to file: URL) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else { throw CocoaError(.fileWriteOutOfSpace) }
        let folder = try parent(file, create: true)
        defer { Darwin.close(folder) }
        let name = UUID().uuidString
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(fd); unlinkat(folder, name, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard renameat(folder, name, folder, file.lastPathComponent) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
