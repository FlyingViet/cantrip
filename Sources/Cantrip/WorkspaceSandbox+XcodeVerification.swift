import Darwin
import Foundation
import Security

extension WorkspaceSandbox {
    /// Resolves versioned active Xcode bundles (e.g. `/Applications/Xcode_26.6.app`, `/Applications/Xcode-beta.app`)
    /// from `DEVELOPER_DIR`, `/var/db/xcode_select_link`, and `/Applications/Xcode.app` (resolving symlinks) for
    /// read-only `file-read*` access (`libxcrun.dylib`).
    /// Strict `process-exec` allowlisting uses `verifiedRootOwnedXcodeRoots()` + `verifiedAppleSignedXcodeExecLiterals()`.
    static func activeXcodeReadRoots() -> [String] {
        var candidates: [String] = ["/Applications/Xcode.app"]
        if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
            candidates.append(devDir)
        }
        candidates.append("/var/db/xcode_select_link")
        candidates.append("/private/var/db/xcode_select_link")
        var roots: [String] = []
        for raw in candidates {
            guard let resolved = try? canonicalRealPath(raw, requireExisting: true) else { continue }
            let bundleRoot: String
            if let range = resolved.range(of: ".app/") {
                bundleRoot = String(resolved[..<range.upperBound].dropLast())
            } else {
                bundleRoot = resolved
            }
            if bundleRoot.hasPrefix("/Applications/Xcode"), bundleRoot.hasSuffix(".app") {
                roots.append(bundleRoot)
            }
        }
        return orderedUnique(roots)
    }

    private struct VerifiedCodeSigKey: Hashable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private static let appleXcodeSigCacheLock = NSLock()
    private static var appleXcodeSigCache: [VerifiedCodeSigKey: Bool] = [:]

    /// Verifies that `binaryPath` is a non-symlink regular executable signed by Apple (`anchor apple`)
    /// with strict code-signature validation. Cached per `(path, dev, ino, mtime)`.
    static func verifyAppleSignedBinary(at binaryPath: String, identifier: String? = nil) -> Bool {
        var st = stat()
        guard lstat(binaryPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o111) != 0,
              (st.st_mode & 0o022) == 0 else {
            return false
        }
        let cachePath = identifier.map { "\(binaryPath)#\($0)" } ?? binaryPath
        let key = VerifiedCodeSigKey(
            path: cachePath,
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
        if let cached = appleXcodeSigCacheLock.withLock({ appleXcodeSigCache[key] }) {
            return cached
        }
        let verified: Bool = {
            let url = URL(fileURLWithPath: binaryPath) as CFURL
            var staticCode: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url, SecCSFlags(), &staticCode) == errSecSuccess,
                  let code = staticCode else {
                return false
            }
            var req: SecRequirement?
            let reqString: String
            if let identifier {
                reqString = "anchor apple and identifier \"\(identifier)\""
            } else {
                reqString = "anchor apple"
            }
            guard SecRequirementCreateWithString(reqString as CFString, SecCSFlags(), &req) == errSecSuccess,
                  let requirement = req else {
                return false
            }
            let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
            let status = SecStaticCodeCheckValidity(code, flags, requirement)
            return status == errSecSuccess
        }()
        appleXcodeSigCacheLock.withLock {
            if appleXcodeSigCache.count > 256 { appleXcodeSigCache.removeAll() }
            appleXcodeSigCache[key] = verified
        }
        return verified
    }

    static func verifyAppleSignedXcodebuild(at binaryPath: String) -> Bool {
        verifyAppleSignedBinary(at: binaryPath, identifier: "com.apple.dt.xcodebuild")
    }

    /// Strict root-owned Xcode roots ONLY (`st_uid == requiredUID`, default `0`).
    /// Never grants broad `(subpath bundleRoot)` execution on user-owned bundles.
    static func verifiedRootOwnedXcodeRoots(
        candidatesOverride: [String]? = nil,
        allowedPrefix: String = "/Applications/Xcode",
        requiredUID: uid_t = 0
    ) -> [String] {
        var candidates: [String]
        if let candidatesOverride {
            candidates = candidatesOverride
        } else {
            candidates = ["/Applications/Xcode.app"]
            if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
                candidates.append(devDir)
            }
            candidates.append("/var/db/xcode_select_link")
            candidates.append("/private/var/db/xcode_select_link")
        }
        var roots: [String] = []
        for raw in candidates {
            guard let resolved = try? canonicalRealPath(raw, requireExisting: true) else { continue }
            let bundleRoot: String
            if let range = resolved.range(of: ".app/") {
                bundleRoot = String(resolved[..<range.upperBound].dropLast())
            } else {
                bundleRoot = resolved
            }
            guard bundleRoot.hasPrefix(allowedPrefix), bundleRoot.hasSuffix(".app") else { continue }
            var rootStat = stat()
            guard lstat(bundleRoot, &rootStat) == 0,
                  (rootStat.st_mode & S_IFMT) == S_IFDIR,
                  rootStat.st_uid == requiredUID,
                  (rootStat.st_mode & 0o022) == 0 else { continue }
            let devPath = (bundleRoot as NSString).appendingPathComponent("Contents/Developer")
            var devStat = stat()
            guard lstat(devPath, &devStat) == 0,
                  (devStat.st_mode & S_IFMT) == S_IFDIR,
                  devStat.st_uid == requiredUID,
                  (devStat.st_mode & 0o022) == 0 else { continue }
            roots.append(bundleRoot)
        }
        return orderedUnique(roots)
    }

    private static let allowedXcodeDevUsrBins: [String] = [
        "make", "gnumake", "xcodebuild", "git", "git-shell", "xcrun", "xcode-select",
        "actool", "ibtool", "ibtoold", "ictool", "xcresulttool", "xctest", "xcstringstool",
        "ld", "gcc", "lldb", "momc", "mapc", "coremlc", "python3"
    ]

    private static let allowedXcodeToolchainBins: [String] = [
        "swift", "swiftc", "swift-driver", "swift-frontend", "swift-package", "swift-build",
        "swift-build-tool", "swift-test", "swift-run", "swift-demangle", "swift-stdlib-tool",
        "swift-plugin-server", "swift-symbolgraph-extract", "swift-help",
        "clang", "clang++", "cc", "c++", "ld", "ld-prime", "ar", "ranlib", "libtool", "lipo",
        "dsymutil", "install_name_tool", "vtool", "codesign_allocate", "metal", "metallib",
        "bitcode_strip", "strip", "otool", "nm", "strings", "sourcekit-lsp", "lldb",
        "llvm-cov", "llvm-profdata", "llvm-dwarfdump", "llvm-objdump", "llvm-readtapi", "tapi"
    ]

    private static let allowedXcodeRelativeSupportBins: [String] = [
        "Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/Support/swbuild",
        "Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService",
        "Contents/SharedFrameworks/XCBuild.framework/Versions/A/PlugIns/XCBBuildService.bundle/Contents/MacOS/XCBBuildService",
        "Contents/Developer/Library/Frameworks/Python3.framework/Versions/Current/Resources/Python.app/Contents/MacOS/Python",
        "Contents/Developer/Library/Xcode/Agents/AssetCatalogAgent-AssetRuntime",
    ]

    /// For non-root official Xcode bundles under `/Applications/Xcode*.app` (such as GitHub Actions
    /// `macos-26-arm64` `runner`-extracted `/Applications/Xcode_26.6.app`), NEVER grant broad
    /// `(subpath bundleRoot)` execution. Instead, individually verify each required Apple developer
    /// binary via `lstat` + strict `SecStaticCodeCheckValidity("anchor apple")` and admit ONLY
    /// those exact verified executable literals.
    static func verifiedAppleSignedXcodeExecLiterals(
        candidatesOverride: [String]? = nil,
        allowedPrefix: String = "/Applications/Xcode"
    ) -> [String] {
        let rootOwned = Set(verifiedRootOwnedXcodeRoots(candidatesOverride: candidatesOverride, allowedPrefix: allowedPrefix, requiredUID: 0))
        let candidates: [String]
        if let candidatesOverride {
            candidates = candidatesOverride
        } else {
            var list = ["/Applications/Xcode.app"]
            if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
                list.append(devDir)
            }
            list.append("/var/db/xcode_select_link")
            list.append("/private/var/db/xcode_select_link")
            candidates = list
        }
        let currentUID = getuid()
        let fm = FileManager.default
        var literals: [String] = []
        var visitedBundles: Set<String> = []

        for raw in candidates {
            guard let resolved = try? canonicalRealPath(raw, requireExisting: true) else { continue }
            let bundleRoot: String
            if let range = resolved.range(of: ".app/") {
                bundleRoot = String(resolved[..<range.upperBound].dropLast())
            } else {
                bundleRoot = resolved
            }
            guard !rootOwned.contains(bundleRoot), visitedBundles.insert(bundleRoot).inserted else { continue }
            guard bundleRoot.hasPrefix(allowedPrefix), bundleRoot.hasSuffix(".app") else { continue }
            var rootStat = stat()
            guard lstat(bundleRoot, &rootStat) == 0,
                  (rootStat.st_mode & S_IFMT) == S_IFDIR,
                  rootStat.st_uid == currentUID,
                  (rootStat.st_mode & 0o022) == 0 else { continue }
            let devPath = (bundleRoot as NSString).appendingPathComponent("Contents/Developer")
            var devStat = stat()
            guard lstat(devPath, &devStat) == 0,
                  (devStat.st_mode & S_IFMT) == S_IFDIR,
                  devStat.st_uid == currentUID,
                  (devStat.st_mode & 0o022) == 0 else { continue }

            let devUsrBin = (devPath as NSString).appendingPathComponent("usr/bin")
            let tcUsrBin = (devPath as NSString).appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/bin")
            let platformUsrBin = (devPath as NSString).appendingPathComponent("Platforms/MacOSX.platform/Developer/usr/bin")
            let bundleSlash = bundleRoot + "/"

            func considerBinary(_ candidatePath: String) {
                guard let realBin = try? canonicalRealPath(candidatePath, requireExisting: true),
                      realBin.hasPrefix(bundleSlash) else { return }
                var st = stat()
                guard lstat(realBin, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      (st.st_uid == 0 || st.st_uid == currentUID),
                      (st.st_mode & 0o022) == 0 else { return }
                if verifyAppleSignedBinary(at: realBin) {
                    literals.append(realBin)
                }
            }

            for name in allowedXcodeDevUsrBins {
                considerBinary((devUsrBin as NSString).appendingPathComponent(name))
            }
            for name in allowedXcodeToolchainBins {
                considerBinary((tcUsrBin as NSString).appendingPathComponent(name))
            }
            for name in ["swift-plugin-server", "xctest"] {
                considerBinary((platformUsrBin as NSString).appendingPathComponent(name))
            }
            for rel in allowedXcodeRelativeSupportBins {
                considerBinary((bundleRoot as NSString).appendingPathComponent(rel))
            }
            let gitCore = (devPath as NSString).appendingPathComponent("usr/libexec/git-core")
            if let entries = try? fm.contentsOfDirectory(atPath: gitCore) {
                for entry in entries where entry.hasPrefix("git") {
                    considerBinary((gitCore as NSString).appendingPathComponent(entry))
                }
            }
        }
        return orderedUnique(literals)
    }
}
