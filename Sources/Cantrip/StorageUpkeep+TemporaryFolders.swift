import Darwin
import Foundation

/// Test runs' and `mktemp -d`'s leftovers in the user's temporary folder, which macOS empties only when
/// the Mac starts. Nothing else there is ever looked at.
extension StorageUpkeep {
    static let temporaryFolderPrefixes = ["tmp.", "cantrip-verify-home-"]
    static let temporaryFolderIdle: TimeInterval = 86_400

    /// Where `mktemp` puts folders, whatever TMPDIR says.
    static func userTemporaryFolder() -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    /// Removes `tmp.*` and `cantrip-verify-home-*` folders directly inside `folder` that nothing changed
    /// for `temporaryFolderIdle` and no process has open or names. One that holds a worktree the sweep
    /// before this kept, or an open tab's folder, stays.
    static func sweepTemporaryFolders(_ folder: URL, _ c: Configuration, keeping kept: [String], dryRun: Bool,
                                      log: (String) -> Void) -> DisposableCacheReport {
        var report = DisposableCacheReport()
        let root = URL(fileURLWithPath: resolved(folder.path), isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
        let held = (kept + c.protectedPaths).map(resolved)
        for name in names where temporaryFolderPrefixes.contains(where: { name.hasPrefix($0) && name != $0 }) {
            let item = root.appendingPathComponent(name, isDirectory: true)
            var status = stat()
            guard lstat(item.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(),
                  !held.contains(where: { isUnder($0, [item]) }),
                  let changed = lastChangeAnywhere(item), c.now.timeIntervalSince(changed) >= temporaryFolderIdle,
                  let open = c.openPaths(), !open.contains(where: { isUnder($0, [item]) }),
                  !c.processes().uses(item.path) else { continue }
            let bytes = allocatedSize(item)
            if !dryRun {
                do { try removeTree(item) } catch {
                    report.errors.append("\(item.path): \(error.localizedDescription)")
                    continue
                }
            }
            let hours = Int(c.now.timeIntervalSince(changed) / 3_600)
            report.removed.append(.init(path: item.path, category: "temporary folder", bytes: bytes, reason: "idle \(hours) h"))
            log("temporary folder \(dryRun ? "would remove" : "removed"): \(item.path) (\(format(bytes)), idle \(hours) h, not open)")
        }
        return report
    }

    /// The newest change of a folder or anything in it, generated folders and git's data included. A copied
    /// file keeps its old modification date, so the date its entry changed counts too. nil when part of the
    /// folder can't be read.
    static func lastChangeAnywhere(_ root: URL) -> Date? {
        var newest = Date.distantPast
        func look(_ path: String) -> Bool {
            var status = stat()
            guard lstat(path, &status) == 0 else { return false }
            for time in [status.st_mtimespec, status.st_ctimespec] {
                newest = max(newest, Date(timeIntervalSince1970: TimeInterval(time.tv_sec)))
            }
            return true
        }
        guard look(root.path) else { return nil }
        var readable = true
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [],
                                                          errorHandler: { _, _ in readable = false; return false }) else { return nil }
        for case let url as URL in walker where !look(url.path) { return nil }
        return readable ? newest : nil
    }
}

extension StorageUpkeep.ProcessSnapshot {
    /// What this user's processes have open: their files, working folder and program. nil when the list of
    /// processes can't be read. Another user's process can't be asked.
    static func openPaths() -> [String]? {
        let capacity = max(Int(proc_listallpids(nil, 0)), 0) + 256
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { Int(proc_listallpids($0.baseAddress, Int32($0.count))) }
        guard count > 0 else { return nil }
        func text<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        }
        var paths: [String] = []
        for pid in pids.prefix(min(count, capacity)) where pid > 0 {
            var program = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = Int(proc_pidpath(pid, &program, UInt32(program.count)))
            if length > 0 { paths.append(String(decoding: program.prefix(length), as: UTF8.self)) }
            var folders = proc_vnodepathinfo()
            let foldersSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &folders, foldersSize) == foldersSize {
                paths.append(text(folders.pvi_cdir.vip_path))
            }
            let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
            guard needed > 0 else { continue }
            let stride = MemoryLayout<proc_fdinfo>.stride
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: needed / stride + 32)
            let filled = descriptors.withUnsafeMutableBytes {
                Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)))
            }
            for descriptor in descriptors.prefix(max(filled, 0) / stride)
            where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var file = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, size) == size {
                    paths.append(text(file.pvip.vip_path))
                }
            }
        }
        return paths.filter { !$0.isEmpty }
    }
}
