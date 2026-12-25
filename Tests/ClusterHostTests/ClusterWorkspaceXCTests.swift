import CantripCluster
import XCTest
@testable import Cantrip

/// A tab's files between two devices, with real Git repositories in a temporary folder.
final class ClusterWorkspaceXCTests: XCTestCase {
    // As Git prints it: /private/var, not /var.
    let dir = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil))).appendingPathComponent("cluster-work-\(UUID().uuidString)")
    let id = UUID()
    var remote: String { dir.appendingPathComponent("remote.git").path }
    var a: String { dir.appendingPathComponent("a/repo").path }
    var b: String { dir.appendingPathComponent("b/repo").path }
    var trees: URL { dir.appendingPathComponent("b/worktrees") }
    var bundle: URL { dir.appendingPathComponent("work.bundle") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(atPath: a, withIntermediateDirectories: true)
        try git(a, "init", "-q", "-b", "main")
        try write(a, "app/main.txt", "one\n")
        try write(a, ".gitignore", "build/\n.env\n")
        try git(a, "add", "."); try git(a, "commit", "-qm", "first")
        try git(a, "clone", "-q", "--bare", a, remote)
        try git(a, "remote", "add", "origin", remote); try git(a, "fetch", "-q", "origin")
        try git(a, "clone", "-q", remote, b)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func git(_ folder: String, _ arguments: String...) throws -> String { try ClusterWorkspace.git(folder, arguments).text }
    func write(_ root: String, _ path: String, _ text: String) throws {
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    func read(_ root: String, _ path: String) -> String? { try? String(contentsOfFile: root + "/" + path, encoding: .utf8) }
    func failure(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return (error as? ClusterWorkspace.Failure)?.code ?? "\(error)" }
    }

    func testCommittedUncommittedAndUntrackedWorkTravelsAndComesBackInPlace() throws {
        try write(a, "app/committed.txt", "local commit\n"); try git(a, "add", "."); try git(a, "commit", "-qm", "second")
        try write(a, "app/main.txt", "edited\n"); try write(a, "new file.txt", "untracked\n"); try write(a, "build/out.o", "ignored"); try write(a, ".env", "ignored")
        try write(a, "notes.key", "stays"); try write(a, "deploy.txt", "GITHUB=" + "ghp_" + String(repeating: "aB3dE5", count: 6))
        let before = try git(a, "status", "--porcelain")
        let out = try ClusterWorkspace.export(a + "/app", id: id, have: ClusterWorkspace.commits(b), to: bundle)
        XCTAssertEqual(try git(a, "status", "--porcelain"), before, "the source is untouched")
        XCTAssertEqual(try git(a, "for-each-ref", "refs/cantrip"), "")
        XCTAssertEqual(out.stayed.sorted(), ["deploy.txt", "notes.key"])
        XCTAssertEqual(out.work.folder, "app")
        XCTAssertTrue(out.hasBundle)

        // `main` is checked out at b, so the tab gets a branch of its own there.
        let there = try ClusterWorkspace.receive(out.work, id: id, bundle: bundle, repository: b, left: nil, epoch: 1, worktrees: trees)
        XCTAssertEqual(there.folder, there.root + "/app")
        XCTAssertEqual(there.actualBranch, "cantrip/moved/main-\(id.uuidString.lowercased().prefix(8))")
        XCTAssertEqual(read(there.root, "app/main.txt"), "edited\n")
        XCTAssertEqual(read(there.root, "app/committed.txt"), "local commit\n")
        XCTAssertEqual(read(there.root, "new file.txt"), "untracked\n")
        for stays in ["build/out.o", ".env", "notes.key", "deploy.txt"] { XCTAssertNil(read(there.root, stays), stays) }
        XCTAssertEqual(try git(there.root, "status", "--porcelain"), "M app/main.txt\n?? \"new file.txt\"")
        XCTAssertEqual(try git(b, "status", "--porcelain"), "", "b's own checkout is untouched")

        // Work there, then back.
        try git(there.root, "add", "."); try git(there.root, "commit", "-qm", "third")
        try write(there.root, "app/main.txt", "edited twice\n"); try FileManager.default.removeItem(atPath: there.root + "/app/committed.txt")
        let left = ClusterWorkspace.Left(root: out.root, work: out.work, actualBranch: "main")
        let back = try ClusterWorkspace.export(there.folder, id: id, have: ClusterWorkspace.commits(a), to: bundle, known: (there.actualBranch!, "main"))
        XCTAssertEqual(back.work.branch, "main")
        let here = try ClusterWorkspace.receive(back.work, id: id, bundle: bundle, repository: a, left: left, epoch: 2, worktrees: dir.appendingPathComponent("a/worktrees"))
        XCTAssertTrue(here.pending)
        XCTAssertEqual(read(a, "app/main.txt"), "edited\n", "nothing changes before the move is final")
        XCTAssertTrue(try ClusterWorkspace.updateInPlace(left, to: back.work, id: id))
        XCTAssertEqual(read(a, "app/main.txt"), "edited twice\n")
        XCTAssertNil(read(a, "app/committed.txt"))
        XCTAssertEqual(read(a, "new file.txt"), "untracked\n")
        XCTAssertEqual(read(a, ".env"), "ignored"); XCTAssertEqual(read(a, "notes.key"), "stays")
        XCTAssertEqual(try git(a, "log", "--format=%s"), "third\nsecond\nfirst")
        XCTAssertEqual(try git(a, "symbolic-ref", "--short", "HEAD"), "main")
    }

    /// What a lost device did after its last copy stays findable there, and its folder isn't touched.
    /// A project whose first commit is empty has nothing for `git add -u .` to match, which Git calls an error.
    func testAProjectWithoutATrackedFileTravelsAndItsWorkIsKept() throws {
        let c = dir.appendingPathComponent("c/repo").path
        try FileManager.default.createDirectory(atPath: c, withIntermediateDirectories: true)
        try git(c, "init", "-q", "-b", "main"); try git(c, "commit", "-qm", "first", "--allow-empty")
        XCTAssertNil(failure { _ = try ClusterWorkspace.export(c, id: id, have: [], to: bundle) }, "nothing at all yet")
        try write(c, "new.txt", "untracked\n")
        XCTAssertNil(failure {
            let out = try ClusterWorkspace.export(c, id: id, have: [], to: bundle)
            XCTAssertNotEqual(out.work.tree, try git(c, "rev-parse", "HEAD^{tree}"), "the new file travels")
        })
        XCTAssertNil(failure {
            let kept = try XCTUnwrap(try ClusterWorkspace.keepOrphan(c, id: id, epoch: 3))
            XCTAssertEqual(try git(c, "show", "\(kept):new.txt"), "untracked")
        })
    }

    func testWorkOfATabThatWasTakenOverIsKeptInACommit() throws {
        try write(a, "app/main.txt", "after the copy\n"); try write(a, "new.txt", "new\n")
        let before = try git(a, "status", "--porcelain"), head = try git(a, "rev-parse", "HEAD")
        let ref = try XCTUnwrap(try ClusterWorkspace.keepOrphan(a + "/app", id: id, epoch: 3))
        XCTAssertEqual(try git(a, "show", "\(ref):app/main.txt"), "after the copy")
        XCTAssertEqual(try git(a, "show", "\(ref):new.txt"), "new")
        XCTAssertEqual(try git(a, "status", "--porcelain"), before)
        XCTAssertEqual(try git(a, "rev-parse", "HEAD"), head)
        XCTAssertNil(try ClusterWorkspace.keepOrphan(dir.path, id: id, epoch: 3), "control: no repository")
    }

    /// A member's tab can't open a folder outside the project through a link, or move a branch this device has.
    func testAMembersTreeStaysInItsProject() throws {
        try git(b, "branch", "spare"); let spare = try git(b, "rev-parse", "spare")
        try git(a, "checkout", "-qb", "spare")
        try FileManager.default.createSymbolicLink(atPath: a + "/out", withDestinationPath: "/usr")
        try git(a, "add", "."); try git(a, "commit", "-qm", "a link")
        var work = try ClusterWorkspace.export(a, id: id, have: ClusterWorkspace.commits(b), to: bundle).work
        work.folder = "out"
        let there = try ClusterWorkspace.receive(work, id: id, bundle: bundle, repository: b, left: nil, epoch: 1, worktrees: trees, trusted: false)
        XCTAssertEqual(there.folder, there.root)
        XCTAssertTrue(there.actualBranch?.hasPrefix("cantrip/moved/spare-") == true, "\(there.actualBranch ?? "")")
        XCTAssertEqual(try git(b, "rev-parse", "spare"), spare)
        work.folder = "app"
        let own = try ClusterWorkspace.receive(work, id: id, bundle: bundle, repository: b, left: nil, epoch: 2, worktrees: trees)
        XCTAssertEqual(own.folder, own.root + "/app", "control")
        XCTAssertEqual(own.actualBranch, "spare", "control: the coordinator's word moves it")
    }

    /// The same for a tab that comes back into the folder it left: a member may add commits to its branch, not take any away.
    func testAMembersTabComesBackInPlaceOnlyWithTheCommitsThatWereHere() throws {
        try write(a, "app/kept.txt", "a commit only this device has\n"); try git(a, "add", "."); try git(a, "commit", "-qm", "second")
        let head = try git(a, "rev-parse", "HEAD"), own = dir.appendingPathComponent("a/worktrees")
        let out = try ClusterWorkspace.export(a, id: id, have: ClusterWorkspace.commits(b), to: bundle)
        let left = ClusterWorkspace.Left(root: a, work: out.work, actualBranch: "main")
        let there = try ClusterWorkspace.receive(out.work, id: id, bundle: bundle, repository: b, left: nil, epoch: 1, worktrees: trees)
        func back(_ epoch: Int, trusted: Bool) throws -> (ClusterWorkspace.Work, ClusterWorkspace.Restored) {
            let work = try ClusterWorkspace.export(there.root, id: id, have: ClusterWorkspace.commits(a), to: bundle, known: (there.actualBranch!, "main")).work
            return (work, try ClusterWorkspace.receive(work, id: id, bundle: FileManager.default.fileExists(atPath: bundle.path) ? bundle : nil, repository: a, left: left, epoch: epoch, worktrees: own, trusted: trusted))
        }
        try git(there.root, "reset", "-q", "--hard", "HEAD~1"); try write(there.root, "app/other.txt", "instead\n"); try git(there.root, "add", "."); try git(there.root, "commit", "-qm", "instead")
        let (rewritten, apart) = try back(2, trusted: false)
        XCTAssertFalse(apart.pending)
        XCTAssertTrue(apart.actualBranch?.hasPrefix("cantrip/moved/main-") == true, "\(apart.actualBranch ?? "")")
        XCTAssertEqual(read(apart.root, "app/other.txt"), "instead\n", "its work arrives beside it")
        XCTAssertFalse(try ClusterWorkspace.updateInPlace(left, to: rewritten, id: id, trusted: false), "asked again when the move is final")
        XCTAssertEqual(try git(a, "rev-parse", "main"), head)
        XCTAssertEqual(read(a, "app/kept.txt"), "a commit only this device has\n")
        ClusterWorkspace.discard(apart.root)
        XCTAssertTrue(try back(3, trusted: true).1.pending, "control: the coordinator's word is enough")
        // With the commits that were here and one more, it goes back in place.
        try git(there.root, "reset", "-q", "--hard", head); try write(there.root, "app/more.txt", "more\n"); try git(there.root, "add", "."); try git(there.root, "commit", "-qm", "third")
        let (added, here) = try back(4, trusted: false)
        XCTAssertTrue(here.pending)
        XCTAssertTrue(try ClusterWorkspace.updateInPlace(left, to: added, id: id, trusted: false))
        XCTAssertEqual(try git(a, "log", "--format=%s"), "third\nsecond\nfirst")
    }

    func testAFolderThatChangedMeanwhileIsNeverOverwritten() throws {
        let out = try ClusterWorkspace.export(a, id: id, have: ClusterWorkspace.commits(b), to: bundle)
        XCTAssertFalse(out.hasBundle, "b has it all")
        let there = try ClusterWorkspace.receive(out.work, id: id, bundle: nil, repository: b, left: nil, epoch: 1, worktrees: trees)
        try write(there.root, "app/main.txt", "theirs\n")
        let back = try ClusterWorkspace.export(there.root, id: id, have: ClusterWorkspace.commits(a), to: bundle)
        try write(a, "app/main.txt", "mine, meanwhile\n")
        let left = ClusterWorkspace.Left(root: a, work: out.work, actualBranch: "main")
        let here = try ClusterWorkspace.receive(back.work, id: id, bundle: bundle, repository: a, left: left, epoch: 2, worktrees: dir.appendingPathComponent("a/worktrees"))
        XCTAssertFalse(here.pending)
        XCTAssertEqual(read(a, "app/main.txt"), "mine, meanwhile\n")
        XCTAssertEqual(read(here.root, "app/main.txt"), "theirs\n")
        XCTAssertFalse(try ClusterWorkspace.updateInPlace(left, to: back.work, id: id))
        XCTAssertEqual(read(a, "app/main.txt"), "mine, meanwhile\n")
        ClusterWorkspace.discard(here.root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: here.root))
        ClusterWorkspace.discard(a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a), "only a move's own worktree is ever removed")
    }

    func testSecretsAndHalfFinishedWorkRefuseToTravel() throws {
        func export() -> String? { failure { _ = try ClusterWorkspace.export(a, id: id, have: [], to: bundle) } }
        XCTAssertNil(export(), "control")
        let token = "token = \"" + "ghp_" + String(repeating: "aB3dE5", count: 6) + "\"\n"
        try write(a, "app/main.txt", token)
        XCTAssertEqual(export(), "secret")
        try git(a, "commit", "-qam", "oops")
        XCTAssertEqual(export(), "secret", "an unpublished commit counts too")
        try git(a, "reset", "-q", "--hard", "HEAD~1")
        XCTAssertNil(export())
        // A tracked file whose name says credentials, whatever is in it: changed, committed, or taken out again.
        try write(a, "config/server.pem", "looks harmless\n"); try git(a, "add", "-f", "config")
        XCTAssertEqual(export(), "secret", "a tracked .pem")
        try git(a, "commit", "-qm", "certificate"); try git(a, "rm", "-q", "config/server.pem"); try git(a, "commit", "-qm", "taken out")
        XCTAssertEqual(export(), "secret", "an unpublished commit still has it")
        try git(a, "reset", "-q", "--hard", "HEAD~2")
        // One that only a merge added.
        try git(a, "checkout", "-q", "-b", "side"); try write(a, "side.txt", "side\n"); try git(a, "add", "."); try git(a, "commit", "-qm", "side")
        try git(a, "checkout", "-q", "main"); try write(a, "more.txt", "more\n"); try git(a, "add", "."); try git(a, "commit", "-qm", "more")
        try git(a, "merge", "-q", "--no-commit", "side"); try write(a, "side.txt", "side\n" + token); try git(a, "commit", "-qam", "merge")
        try write(a, "side.txt", "side\n"); try git(a, "commit", "-qam", "taken out")
        XCTAssertEqual(export(), "secret", "added by a merge")
        try git(a, "reset", "-q", "--hard", "HEAD~2")
        XCTAssertNil(export())
        try write(a, ".git/MERGE_HEAD", "")
        XCTAssertEqual(export(), "in-progress")
        try FileManager.default.removeItem(atPath: a + "/.git/MERGE_HEAD")
        let empty = dir.appendingPathComponent("empty").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        XCTAssertEqual(failure { _ = try ClusterWorkspace.export(empty, id: id, have: [], to: bundle) }, "not-repository")
    }

    func testWhatADeviceSaysAboutATabsWorkIsChecked() throws {
        let good = ClusterWorkspace.Work(key: "k", branch: "feature/one", head: String(repeating: "a", count: 40), tree: String(repeating: "b", count: 40), folder: "app/ui")
        XCTAssertTrue(good.isSound)
        for (field, value) in [(\ClusterWorkspace.Work.folder, "../../other"), (\.folder, "/etc"), (\.head, "--upload-pack=x"), (\.tree, "HEAD")] {
            var bad = good
            bad[keyPath: field] = value
            XCTAssertFalse(bad.isSound, value)
        }
        for branch in ["-D", "a..b", "../x", "a b", "x@{1}"] {
            var bad = good
            bad.branch = branch
            XCTAssertFalse(bad.isSound, branch)
        }
        let clones = dir.appendingPathComponent("c/repositories")
        for key in ["..", ".", ""] { XCTAssertEqual(failure { _ = try ClusterWorkspace.prepare(key: key, remote: nil, hints: [], projects: nil, clones: clones) }, "bad-request", key) }
    }

    func testARepositoryIsFoundOrClonedOnDemand() throws {
        // A path remote is private to one device, so identity falls back to the first commit.
        let key = try XCTUnwrap(ClusterWorkspace.identity(a)).key
        XCTAssertTrue(key.hasPrefix("root:"))
        let projects = dir.appendingPathComponent("b"), clones = dir.appendingPathComponent("c/repositories")
        XCTAssertEqual(try ClusterWorkspace.prepare(key: key, remote: nil, hints: [], projects: projects, clones: clones).root, b)
        try git(b, "remote", "set-url", "origin", "git\u{40}example.org:team/other.git")
        let made = try ClusterWorkspace.prepare(key: key, remote: nil, hints: [b], projects: projects, clones: clones)
        XCTAssertTrue(made.cloned); XCTAssertEqual(made.have, [])
        // An empty copy gets everything from the other device.
        try write(a, "app/main.txt", "edited\n")
        let out = try ClusterWorkspace.export(a, id: id, have: made.have, to: bundle)
        let there = try ClusterWorkspace.receive(out.work, id: id, bundle: bundle, repository: made.root, left: nil, epoch: 1, worktrees: trees)
        XCTAssertEqual(there.actualBranch, "main")
        XCTAssertEqual(read(there.root, "app/main.txt"), "edited\n")
        XCTAssertFalse(try ClusterWorkspace.prepare(key: key, remote: nil, hints: [], projects: nil, clones: clones).cloned)
    }

    func testAPartialCloneTakesABundle() throws {
        try git(remote, "config", "uploadpack.allowFilter", "true"); try git(remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        let c = dir.appendingPathComponent("c/clone").path
        try git(dir.path, "clone", "-q", "--filter=blob:none", "--no-checkout", "file://" + remote, c)
        try write(a, "app/main.txt", "one\ntwo\n"); try git(a, "commit", "-qam", "second"); try write(a, "app/main.txt", "one\ntwo\nthree\n")
        let out = try ClusterWorkspace.export(a, id: id, have: ClusterWorkspace.commits(c), to: bundle)
        let there = try ClusterWorkspace.receive(out.work, id: id, bundle: bundle, repository: c, left: nil, epoch: 1, worktrees: trees)
        XCTAssertEqual(read(there.root, "app/main.txt"), "one\ntwo\nthree\n")
        XCTAssertEqual(read(there.root, ".gitignore"), "build/\n.env\n", "a file that never travelled comes from the remote")
    }
}
