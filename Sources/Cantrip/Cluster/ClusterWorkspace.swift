import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A tab's Git work on its way to another device (design section 9): committed, uncommitted and
/// untracked files travel as one Git bundle straight between the devices, never through a public
/// remote. Ignored files stay, and so does anything that looks like a secret. Slow: never on the main thread.
enum ClusterWorkspace {
    /// Where a tab's work stands, in terms every device understands.
    struct Work: Codable, Equatable {
        var key: String
        var remote: String?
        /// The branch as the tab knows it, whatever a device had to call it. Nil when detached.
        var branch: String?
        var head: String
        /// Every travelling file, as a tree.
        var tree: String
        /// The tab's folder inside the repository, "" at its root.
        var folder = ""

        /// Nothing in it can leave its folder or pass for an option of git.
        var isSound: Bool {
            [head, tree].allSatisfy { $0.range(of: "^[0-9a-f]{40,64}$", options: .regularExpression) != nil } && (folder.isEmpty || ClusterBundles.isSafe(folder))
                && branch.map { !$0.hasPrefix("-") && ClusterBundles.isSafe($0) && $0.range(of: #"[\s~^:?*\[\x00-\x1f]|\.\.|@\{"#, options: .regularExpression) == nil } ?? true
        }
    }

    struct Export { var work: Work; var root: String; var hasBundle: Bool; var stayed: [String] }

    struct Failure: LocalizedError, Equatable {
        var code: String, message: String
        init(_ code: String, _ message: String) { self.code = code; self.message = message }
        var errorDescription: String? { message }
    }

    static let largestUntracked = 20_000_000
    static let largestBundle = 500_000_000
    static let freeSpaceFloor: Int64 = 10_000_000_000

    // MARK: git

    private static let base = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "protocol.ext.allow=never", "-c", "gc.auto=0"]

    @discardableResult
    static func git(_ folder: String, _ arguments: [String], environment extra: [String: String] = [:], input: Data? = nil,
                    timeout: TimeInterval = 120, allow: Set<Int32> = [0], quiet: Bool = false) throws -> ProcessRunner.Result {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_SSH_COMMAND"] = "ssh -oBatchMode=yes -oConnectTimeout=10"
        environment["GIT_LITERAL_PATHSPECS"] = "1"
        environment["LC_ALL"] = "C"
        for (key, value) in ["AUTHOR", "COMMITTER"].flatMap({ [("GIT_\($0)_NAME", "Cantrip"), ("GIT_\($0)_EMAIL", "cantrip@localhost")] }) { environment[key] = value }
        environment.merge(extra) { $1 }
        let result = try ProcessRunner.run("/usr/bin/git", base + ["-C", folder] + arguments, environment: environment, input: input, timeout: timeout)
        guard !result.timedOut, allow.contains(result.status) else {
            if !quiet || result.timedOut { Log.write("cluster-move: git \(arguments.first ?? "") failed status=\(result.status) timedOut=\(result.timedOut)") }
            throw Failure("git", "Git couldn't \(arguments.first ?? "run") here: \(String(result.errorText.split(separator: "\n").last ?? "no reason given").prefix(200))")
        }
        return result
    }

    private static func line(_ folder: String, _ arguments: [String]) -> String? {
        guard let r = try? git(folder, arguments, quiet: true), !r.text.isEmpty else { return nil }
        return r.text
    }

    private static func paths(_ data: Data) -> [String] { data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }

    static func currentBranch(_ root: String) -> String? { line(root, ["symbolic-ref", "-q", "--short", "HEAD"]) }

    static func root(of folder: String) -> String? { line(folder, ["rev-parse", "--show-toplevel"]) }

    /// The same on every device: the shared remote, else the first commit.
    static func identity(_ root: String) -> (key: String, remote: String?)? {
        if let url = line(root, ["config", "--get", "remote.origin.url"]), let r = RepositoryRemote(url) { return (r.key, r.remote) }
        return line(root, ["rev-list", "--max-parents=0", "HEAD"]).flatMap { $0.split(separator: "\n").last }.map { ("root:\($0)", nil) }
    }

    // MARK: What travels

    /// Names that hold credentials whatever is in them.
    static func isSecretName(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name.hasPrefix(".env"), !["example", "sample", "template"].contains(where: name.contains) { return true }
        return ["pem", "p12", "pfx", "p8", "key", "keystore", "jks", "mobileprovision", "kdbx"].contains((name as NSString).pathExtension)
            || ["id_rsa", "id_ed25519", "id_ecdsa", ".netrc", ".npmrc", ".pypirc", "credentials", "credentials.json", "secrets.json", ".git-credentials"].contains(name)
    }

    /// Every travelling file as a tree, through a copy of the index: the tab's own index is untouched.
    private static func snapshot(_ root: String) throws -> (tree: String, stayed: [String]) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        if let own = line(root, ["rev-parse", "--path-format=absolute", "--git-path", "index"]), FileManager.default.fileExists(atPath: own) {
            try FileManager.default.copyItem(atPath: own, toPath: scratch.path)
        }
        let index = ["GIT_INDEX_FILE": scratch.path]
        var travel: [String] = [], stayed: [String] = []
        for path in paths(try git(root, ["ls-files", "-o", "--exclude-standard", "-z"]).output) {
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
            let secret = isSecretName(path) || (values?.isSymbolicLink != true && ((try? Data(contentsOf: url)).map {
                $0.count <= largestUntracked && !SecretScan.scan(text: String(decoding: $0, as: UTF8.self), file: path).isEmpty } ?? true))
            if path.hasSuffix("/") || secret || (values?.fileSize ?? 0) > largestUntracked { stayed.append(path) } else { travel.append(path) }
        }
        try git(root, ["add", "-u", "."], environment: index)
        if !travel.isEmpty {
            try git(root, ["add", "--pathspec-from-file=-", "--pathspec-file-nul"], environment: index, input: Data(travel.joined(separator: "\0").utf8))
        }
        return (try git(root, ["write-tree"], environment: index).text, stayed)
    }

    private static func refuseSecretNames(_ names: Data) throws {
        guard let name = paths(names).first(where: isSecretName) else { return }
        throw Failure("secret", "\((name as NSString).lastPathComponent) changed, and files with that name often hold a password or key, which never leave a device. Undo the change, or push it to the remote if it holds none, then move the tab.")
    }

    /// Lines a diff adds, checked for credentials. In a merge's diff, what only the merge added starts with two or more.
    private static func addsSecret(_ diff: Data) -> Bool {
        let added = String(decoding: diff, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("+") && !$0.hasPrefix("+++ b/") && !$0.hasPrefix("+++ /dev/null") }.map { $0.dropFirst() }.joined(separator: "\n")
        return !SecretScan.scan(text: added, file: "").isEmpty
    }

    /// Why this folder's work can't travel now; nil when it can.
    static func refusal(_ root: String) -> Failure? {
        guard line(root, ["rev-parse", "--verify", "HEAD^{commit}"]) != nil else { return Failure("unborn", "This repository has no commit yet. Commit once, then move the tab.") }
        for (file, what) in [("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")] {
            if let path = line(root, ["rev-parse", "--path-format=absolute", "--git-path", file]), FileManager.default.fileExists(atPath: path) {
                return Failure("in-progress", "A \(what) is in progress in this tab's folder. Finish it, then move the tab.")
            }
        }
        let status = (try? git(root, ["status", "--porcelain=v2", "--untracked-files=no"]).text) ?? ""
        for entry in status.split(separator: "\n") {
            let fields = entry.split(separator: " ")
            if fields.count > 2, fields[0] == "1" || fields[0] == "2", fields[2].hasPrefix("S") {
                return Failure("submodule", "A submodule has changes of its own, which wouldn't travel. Commit them, then move the tab.")
            }
        }
        return nil
    }

    /// Packs what the other device lacks. `have` is its commits; `known` the branch name the tab uses for `actual`.
    static func export(_ folder: String, id: UUID, have: [String], to bundle: URL, known: (actual: String, logical: String?)? = nil) throws -> Export {
        guard let root = root(of: folder), let identity = identity(root) else { throw Failure("not-repository", "This tab's folder isn't a Git repository.") }
        if let refusal = refusal(root) { throw refusal }
        let head = try git(root, ["rev-parse", "HEAD"]).text
        let (tree, stayed) = try snapshot(root)
        let headTree = try git(root, ["rev-parse", "HEAD^{tree}"]).text
        if tree != headTree {
            try refuseSecretNames(try git(root, ["diff", "--name-only", "--no-renames", "--diff-filter=d", "-z", headTree, tree]).output)
            if addsSecret(try git(root, ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U0", headTree, tree]).output) {
                throw Failure("secret", "A changed file seems to hold a password or key, and those never leave a device. Remove it, then move the tab.")
            }
        }
        let present = have.isEmpty ? [] : try git(root, ["cat-file", "--batch-check=%(objectname) %(objecttype)"], input: Data((have.joined(separator: "\n") + "\n").utf8)).text
            .split(separator: "\n").filter { $0.hasSuffix(" commit") }.map { String($0.prefix { $0 != " " }) }
        // Commits nobody else has seen are checked too.
        let range = Data((["HEAD", "--not", "--remotes"] + present).joined(separator: "\n").appending("\n").utf8)
        try refuseSecretNames(try git(root, ["log", "--cc", "--name-only", "--no-renames", "--diff-filter=d", "-z", "--format=", "--stdin"], input: range).output)
        let unseen = try git(root, ["log", "-p", "--cc", "--no-color", "--no-ext-diff", "--no-textconv", "-U0", "--format=", "--stdin"], input: range).output
        guard unseen.count < 15_000_000 else { throw Failure("too-large", "This repository has too many unpublished changes to check for secrets. Push it to its remote, then move the tab.") }
        if addsSecret(unseen) { throw Failure("secret", "A commit that isn't on the remote yet seems to hold a password or key, and those never leave a device.") }

        let current = line(root, ["symbolic-ref", "-q", "--short", "HEAD"])
        let branch = known?.actual == current ? known?.logical : current
        let work = Work(key: identity.key, remote: identity.remote, branch: branch, head: head, tree: tree,
                        folder: line(folder, ["rev-parse", "--show-prefix"]).map { String($0.dropLast($0.hasSuffix("/") ? 1 : 0)) } ?? "")
        let tip = tree == headTree ? head : try git(root, ["commit-tree", tree, "-p", head, "-m", "Uncommitted work of a moved tab"]).text
        let count = try git(root, ["rev-list", "--count", "--stdin"], input: Data(([tip, "--not"] + present).joined(separator: "\n").appending("\n").utf8)).text
        var hasBundle = false
        if count != "0" {
            let ref = "refs/cantrip/move/\(id.uuidString.lowercased())"
            try git(root, ["update-ref", ref, tip])
            defer { _ = try? git(root, ["update-ref", "-d", ref]) }
            try? FileManager.default.removeItem(at: bundle)
            try git(root, ["bundle", "create", "-q", bundle.path, "--stdin"], input: Data(([ref] + present.map { "^\($0)" }).joined(separator: "\n").appending("\n").utf8), timeout: 300)
            let size = (try FileManager.default.attributesOfItem(atPath: bundle.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size <= largestBundle else {
                try? FileManager.default.removeItem(at: bundle)
                throw Failure("too-large", "This tab's work is too large to send (\(size / 1_000_000) MB).")
            }
            hasBundle = true
        }
        return Export(work: work, root: root, hasBundle: hasBundle, stayed: stayed)
    }

    /// Keeps what a tab did in this folder after another device took it over: a commit only this device has.
    static func keepOrphan(_ folder: String, id: UUID, epoch: Int) throws -> String? {
        guard let root = root(of: folder), let head = line(root, ["rev-parse", "--verify", "HEAD^{commit}"]) else { return nil }
        let tree = try snapshot(root).tree, ref = "refs/cantrip/orphan/\(id.uuidString.lowercased())-\(epoch)"
        try git(root, ["update-ref", ref, try git(root, ["commit-tree", tree, "-p", head, "-m", "Work of a tab that another device took over"]).text])
        return ref
    }

    // MARK: The device that takes the tab

    struct Place: Equatable { var root: String; var have: [String]; var cloned: Bool }

    /// This device's copy of a repository: where it was before, an open tab's, one in the projects
    /// folder, else a clone made now.
    static func prepare(key: String, remote: String?, hints: [String], projects: URL?, clones: URL = CantripPaths.cache("repositories")) throws -> Place {
        let fm = FileManager.default
        var candidates = hints
        if let projects, let names = try? fm.contentsOfDirectory(atPath: projects.path) {
            candidates += names.sorted().map { projects.appendingPathComponent($0).path }.filter { fm.fileExists(atPath: $0 + "/.git") }
        }
        let name = key.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
        guard name.contains(where: { $0 != "." }) else { throw Failure("bad-request", "That project has no usable name.") }
        let own = clones.appendingPathComponent(name)
        candidates.append(own.path)
        for path in candidates where fm.fileExists(atPath: path) {
            if let root = root(of: path), identity(root)?.key == key || path == own.path { return Place(root: root, have: commits(root), cloned: false) }
        }
        let free = (try? fm.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard free > freeSpaceFloor else { throw Failure("disk", "That device has only \(free / 1_000_000_000) GB free, too little for a new copy of this project.") }
        try fm.createDirectory(at: clones, withIntermediateDirectories: true)
        // Files come when they're needed (`blob:none`), so a clone stays small.
        if let remote = remote.flatMap(RepositoryRemote.init)?.remote, // Never `ext::` or a folder.
           (try? git(clones.path, ["clone", "-q", "--filter=blob:none", "--no-checkout", "--", remote, own.path], timeout: 600)) != nil {
            // Its branch stays free for the tab.
            if let head = line(own.path, ["rev-parse", "--verify", "HEAD"]) { try git(own.path, ["update-ref", "--no-deref", "HEAD", head]) }
            return Place(root: own.path, have: commits(own.path), cloned: true)
        }
        // No remote, or none this device can read: everything comes from the other device.
        try? fm.removeItem(at: own)
        try git(clones.path, ["init", "-q", "-b", "cantrip-empty", own.path])
        if let remote { try git(own.path, ["remote", "add", "origin", remote]) }
        return Place(root: own.path, have: [], cloned: true)
    }

    static func commits(_ root: String) -> [String] {
        let refs = (line(root, ["for-each-ref", "--format=%(objectname)", "--sort=-committerdate", "--count=2000"]) ?? "").split(separator: "\n").map(String.init)
        return Array(Set(refs + [line(root, ["rev-parse", "--verify", "HEAD"])].compactMap { $0 })).sorted()
    }

    /// Commits any device can fetch from the project's remote, as this folder last saw it.
    static func published(_ folder: String) -> [String] {
        guard let root = root(of: folder) else { return [] }
        return Array(Set((line(root, ["for-each-ref", "--format=%(objectname)", "--sort=-committerdate", "--count=2000", "refs/remotes"]) ?? "").split(separator: "\n").map(String.init))).sorted()
    }

    /// What a device had when the tab left it.
    struct Left: Codable, Equatable { var root: String; var work: Work; var actualBranch: String? }

    struct Restored: Codable, Equatable {
        /// The tab's folder, and the worktree it is in.
        var folder: String, root: String
        var actualBranch: String?
        /// The folder the tab had here before, still to be brought up to date by `updateInPlace`.
        var pending = false
        var created = false
    }

    private static func ref(_ id: UUID) -> String { "refs/cantrip/moved/\(id.uuidString.lowercased())" }

    /// Brings the bundle in and gives the tab a folder. The folder it left is only checked here:
    /// nothing in it changes until the move is final. `trusted`: the coordinator sent it.
    static func receive(_ work: Work, id: UUID, bundle: URL?, repository: String, left: Left?, epoch: Int, worktrees: URL = CantripPaths.cache("worktrees"),
                        keepRef: Bool = false, trusted: Bool = true) throws -> Restored {
        if keepRef {
            // Brought in earlier by the same move.
        } else {
            func bring() throws {
                if let bundle {
                    try git(repository, ["fetch", "-q", "--no-tags", "--no-write-fetch-head", bundle.path, "+refs/cantrip/move/\(id.uuidString.lowercased()):\(ref(id))"], timeout: 600)
                } else {
                    try git(repository, ["update-ref", ref(id), work.head])
                }
            }
            do { try bring() } catch {
                // A copy leaves out what is on the project's remote, and this folder may be older than that.
                guard work.remote != nil, (try? git(repository, ["fetch", "-q", "origin"], timeout: 600)) != nil else { throw error }
                try bring()
            }
        }
        guard line(repository, ["rev-parse", "\(ref(id))^{tree}"]) == work.tree,
              line(repository, ["cat-file", "-t", work.head]) == "commit" else { throw Failure("damaged", "The tab's files didn't arrive whole. Nothing was changed.") }
        if let left, canUpdate(left, to: work, trusted: trusted) {
            return Restored(folder: join(left.root, work.folder), root: left.root, actualBranch: left.actualBranch, pending: true)
        }
        let root = worktrees.appendingPathComponent("\(id.uuidString)-m\(epoch)").path
        if FileManager.default.fileExists(atPath: root) { discard(root) }
        try FileManager.default.createDirectory(at: worktrees, withIntermediateDirectories: true)
        var actual: String?
        if let branch = work.branch {
            let free = (try? git(repository, ["worktree", "list", "--porcelain"]).text.split(separator: "\n").contains("branch refs/heads/\(branch)")) == false
            let old = line(repository, ["rev-parse", "--verify", "-q", "refs/heads/\(branch)"])
            let forwards = old == nil || (try? git(repository, ["merge-base", "--is-ancestor", old!, work.head])) != nil
            // Only this device's own word moves a branch it already had.
            let name = free && forwards && (trusted || old == nil || old == work.head) ? branch : "cantrip/moved/\(branch)-\(id.uuidString.lowercased().prefix(8))"
            try git(repository, ["branch", "-f", "--no-track", name, work.head])
            try git(repository, ["worktree", "add", "-q", "--no-checkout", root, name], timeout: 300)
            actual = name
        } else {
            try git(repository, ["worktree", "add", "-q", "--no-checkout", "--detach", root, work.head], timeout: 300)
        }
        do {
            try git(root, ["read-tree", "--reset", "-u", work.tree], timeout: 600)
            try git(root, ["reset", "-q", "--mixed", "HEAD"], timeout: 300)
        } catch { discard(root); throw error }
        return Restored(folder: join(root, work.folder), root: root, actualBranch: actual, created: true)
    }

    static func join(_ root: String, _ sub: String) -> String {
        let folder = sub.isEmpty ? root : (root as NSString).appendingPathComponent(sub)
        // What arrived may hold a link that leads out of the project.
        guard let real = realpath(folder, nil), let top = realpath(root, nil) else { return root }
        defer { free(real); free(top) }
        return (String(cString: real) + "/").hasPrefix(String(cString: top) + "/") ? folder : root
    }

    /// The folder is as the tab left it, so its newer state can go back in without losing anything.
    /// A member's word only adds to its branch: work without the commits that were here gets a folder and a branch of its own.
    private static func canUpdate(_ left: Left, to work: Work, trusted: Bool) -> Bool {
        guard FileManager.default.fileExists(atPath: left.root), left.work.key == work.key, left.work.branch == work.branch, refusal(left.root) == nil,
              line(left.root, ["rev-parse", "HEAD"]) == left.work.head, line(left.root, ["symbolic-ref", "-q", "--short", "HEAD"]) == left.actualBranch,
              (try? snapshot(left.root).tree) == left.work.tree,
              trusted || (try? git(left.root, ["merge-base", "--is-ancestor", left.work.head, work.head])) != nil else { return false }
        return (try? replaceFiles(left, work, dryRun: true)) != nil
    }

    private static func replaceFiles(_ left: Left, _ work: Work, dryRun: Bool) throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let index = ["GIT_INDEX_FILE": scratch.path]
        try git(left.root, ["read-tree", left.work.tree], environment: index)
        try git(left.root, ["update-index", "-q", "--refresh"], environment: index, allow: [0, 1])
        // Refuses to write over a file that stayed here.
        try git(left.root, ["read-tree"] + (dryRun ? ["-n"] : []) + ["-m", "-u", left.work.tree, work.tree], environment: index, timeout: 600)
    }

    /// The tab is back where it was: its folder gets the newer files and commits. False when the
    /// folder changed since `receive`; it is untouched then.
    static func updateInPlace(_ left: Left, to work: Work, id: UUID, trusted: Bool = true) throws -> Bool {
        guard canUpdate(left, to: work, trusted: trusted) else { return false }
        try git(left.root, ["update-ref", "\(ref(id))-before", left.work.head])
        try replaceFiles(left, work, dryRun: false)
        try git(left.root, ["update-ref", "-m", "cantrip: tab moved back", "HEAD", work.head, left.work.head])
        try git(left.root, ["reset", "-q", "--mixed", "HEAD"], timeout: 300)
        return true
    }

    /// Removes a worktree this file made for a move that didn't happen.
    static func discard(_ root: String) {
        guard root.contains("/worktrees/"), root.range(of: #"/[0-9A-F-]{36}-m[0-9]+$"#, options: .regularExpression) != nil else { return }
        if (try? git(root, ["worktree", "remove", "--force", root])) == nil { try? FileManager.default.removeItem(atPath: root) }
    }
}
#endif
