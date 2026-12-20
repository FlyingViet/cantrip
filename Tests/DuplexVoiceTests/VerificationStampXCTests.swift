import XCTest
@testable import Cantrip

/// The restart gate: a staged source build installs only with a verification stamp made for its
/// binary, or with a stated reason that is logged. Everything runs in temporary folders.
final class VerificationStampXCTests: XCTestCase {
    private var root: URL!
    private var cache: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stamp-\(UUID().uuidString)")
        cache = root.appendingPathComponent("gate-cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A bundle with an executable and, optionally, the gate's stamp and build record.
    @discardableResult
    private func makeBundle(_ name: String, in folder: URL? = nil, binary: String = "binary-one",
                            stamp: [String: Any]? = nil, recordSource: String? = nil) throws -> URL {
        let bundle = (folder ?? root).appendingPathComponent(name)
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Resources"),
                                                withIntermediateDirectories: true)
        try Data(binary.utf8).write(to: macOS.appendingPathComponent("Cantrip"))
        if let stamp {
            try JSONSerialization.data(withJSONObject: stamp)
                .write(to: bundle.appendingPathComponent(VerificationStamp.resourcePath))
        }
        if let recordSource {
            let digest = try XCTUnwrap(VerificationStamp.sha256(of: macOS.appendingPathComponent("Cantrip")))
            let builds = cache.appendingPathComponent("builds")
            try FileManager.default.createDirectory(at: builds, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["schema": 1, "binary_sha256": digest, "source_sha256": recordSource])
                .write(to: builds.appendingPathComponent("\(digest).json"))
        }
        return bundle
    }

    private func passing(_ source: String = "aaaa") -> [String: Any] {
        ["schema": 1, "passed": true, "source": ["sha256": source]]
    }

    func testPassingStampMadeForThisBinaryIsAccepted() throws {
        let bundle = try makeBundle("Good.app", stamp: passing(), recordSource: "aaaa")
        XCTAssertNil(VerificationStamp.problem(in: bundle, cacheRoot: cache))
    }

    func testMissingStampBlocks() throws {
        let bundle = try makeBundle("Bare.app")
        XCTAssertEqual(VerificationStamp.problem(in: bundle, cacheRoot: cache)?.contains("no verification stamp"), true)
    }

    func testFailedStampBlocksAndOverrideStampIsAccepted() throws {
        let failed: [String: Any] = ["schema": 1, "passed": false, "source": ["sha256": "aaaa"]]
        let bundle = try makeBundle("Failed.app", stamp: failed, recordSource: "aaaa")
        XCTAssertEqual(VerificationStamp.problem(in: bundle, cacheRoot: cache)?.contains("did not pass"), true)

        var overridden = failed
        overridden["override"] = ["reason": "hotfix while the gate's simulator is down"]
        let logged = try makeBundle("Overridden.app", stamp: overridden, recordSource: "aaaa")
        XCTAssertNil(VerificationStamp.problem(in: logged, cacheRoot: cache))
    }

    func testStampCopiedOntoAnotherBinaryBlocks() throws {
        // The record exists for the binary the stamp was made for; this bundle holds a different one.
        try makeBundle("Original.app", stamp: passing(), recordSource: "aaaa")
        let swapped = try makeBundle("Swapped.app", binary: "binary-two", stamp: passing())
        XCTAssertEqual(VerificationStamp.problem(in: swapped, cacheRoot: cache)?.contains("no build record"), true)

        let other = try makeBundle("OtherSource.app", binary: "binary-three", stamp: passing("aaaa"), recordSource: "bbbb")
        XCTAssertEqual(VerificationStamp.problem(in: other, cacheRoot: cache)?.contains("different sources"), true)
    }

    func testUnknownSchemaBlocks() throws {
        let bundle = try makeBundle("Future.app", stamp: ["schema": 99, "passed": true, "source": ["sha256": "aaaa"]],
                                    recordSource: "aaaa")
        XCTAssertEqual(VerificationStamp.problem(in: bundle, cacheRoot: cache)?.contains("unknown format"), true)
    }

    func testOnlyAStagedBuildOfASourceInstallIsChecked() throws {
        let checkout = root.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data().write(to: checkout.appendingPathComponent("Makefile"))
        let app = try makeBundle("Cantrip.app", in: checkout)
        // Nothing staged: a restart installs nothing, so there is nothing to refuse.
        XCTAssertNil(VerificationStamp.stagedBuildProblem(app: app, cacheRoot: cache))

        try makeBundle(".Cantrip.app.pending", in: checkout, binary: "staged")
        XCTAssertNotNil(VerificationStamp.stagedBuildProblem(app: app, cacheRoot: cache))

        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".Cantrip.app.pending"))
        try makeBundle(".Cantrip.app.pending", in: checkout, binary: "staged", stamp: passing(), recordSource: "aaaa")
        XCTAssertNil(VerificationStamp.stagedBuildProblem(app: app, cacheRoot: cache))

        // A release install (no repository beside the app) updates through the notarized updater.
        let release = root.appendingPathComponent("release")
        let releaseApp = try makeBundle("Cantrip.app", in: release)
        try makeBundle(".Cantrip.app.pending", in: release, binary: "staged")
        XCTAssertNil(VerificationStamp.stagedBuildProblem(app: releaseApp, cacheRoot: cache))
    }

    func testRefusesWithoutAReasonAndLogsTheOverride() throws {
        XCTAssertNoThrow(try VerificationStamp.require(problem: nil, override: nil, action: "test", cacheRoot: cache))
        XCTAssertThrowsError(try VerificationStamp.require(problem: "it has no verification stamp", override: "  ",
                                                           action: "test", cacheRoot: cache)) { error in
            let message = (error as? VerificationStamp.OverrideRequired)?.message ?? ""
            XCTAssertTrue(message.contains("no verification stamp") && message.contains("--unverified"), message)
        }
        let log = cache.appendingPathComponent("overrides.log")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "a refusal must not be logged as an override")

        XCTAssertNoThrow(try VerificationStamp.require(problem: "it has no verification stamp",
                                                       override: "gate host offline", action: "test", cacheRoot: cache))
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(entry["reason"] as? String, "gate host offline")
        XCTAssertEqual(entry["blocked_because"] as? String, "it has no verification stamp")
        XCTAssertEqual(entry["action"] as? String, "test")
    }

    @MainActor
    func testRestartRequestRunsTheStagedBuildCheck() throws {
        // The coordinator's default check is the real one; in a test process nothing is staged.
        XCTAssertNil(GracefulRestartCoordinator.shared.stagedBuildProblem())
    }

    /// Cross-check with the Python side: `Scripts/verify-gate --embed-stamp` and `--record-build`
    /// wrote this bundle (the gate's own tests pass its path here).
    func testBundleStampedByTheGateIsAccepted() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["CANTRIP_VERIFY_STAMPED_BUNDLE"], !path.isEmpty else {
            throw XCTSkip("CANTRIP_VERIFY_STAMPED_BUNDLE is not set")
        }
        let gateCache = VerificationStamp.cacheRoot(environment: environment)
        XCTAssertNil(VerificationStamp.problem(in: URL(fileURLWithPath: path), cacheRoot: gateCache))
    }
}
