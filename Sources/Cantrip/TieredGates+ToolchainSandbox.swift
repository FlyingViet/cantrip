import CryptoKit
import Foundation

extension TieredGatesEngine {
    /// Sandbox augmentation for Apple toolchain command gates (`swift build`/`test` and `xcodebuild`),
    /// redirecting scratch/DerivedData/package caches to isolated Cantrip-owned directories so builds
    /// run cleanly inside offline default-deny Seatbelt without weakening workspace process-exec guards.
    struct ToolchainGateSandboxAugmentation {
        var arguments: [String]
        var extraEnvironment: [String: String] = [:]
        var extraAllowedEnvKeys: Set<String> = []
        var extraReadOnlyLiterals: [String] = []
        var extraReadOnlySubpaths: [String] = []
        var extraWritableLiterals: [String] = []
        var extraWritableSubpaths: [String] = []
        var extraWritableRegexes: [String] = []
        var extraExecLiterals: [String] = []
        var extraExecSubpaths: [String] = []
        var extraExecRegexes: [String] = []
        var extraMachLookupNames: [String] = []
        var includeDirHelperMachLookup: Bool = true
        var allowPrivateTempManifestExec: Bool = false
        /// When non-nil, stage an immutable `0500` `SWIFT_EXEC_MANIFEST` wrapper exporting `TMPDIR` + `CLANG_MODULE_CACHE_PATH`
        /// so `xcodebuild`'s ManifestLoader stays strictly inside our per-run `0700` `privateTempDir` with zero `/var/folders` access.
        var manifestWrapperModuleCache: String? = nil
        /// Symlinks to populate inside `privateTempDir` before launch (e.g. read-only MetalToolchain metadata).
        var tempHomeSymlinks: [(relativePath: String, target: String)] = []
    }

    /// Creates and validates an owner-only (`0700`), symlink-free directory chain under `cacheRoot`,
    /// failing closed if any component is a symlink, wrong-owner, group/world-accessible, escapes
    /// `cacheRoot`, or overlaps `repoRoot`.
    static func ensureSecureGateCacheDir(
        root cacheRoot: URL,
        components: [String],
        repoRoot: String
    ) throws -> String {
        let fm = FileManager.default
        let uid = getuid()
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheRoot.path)
        let rootReal = try WorkspaceSandbox.canonicalRealPath(cacheRoot.path, requireExisting: true)
        let repoReal = try WorkspaceSandbox.canonicalRealPath(repoRoot, requireExisting: true)

        var rootSt = stat()
        guard lstat(rootReal, &rootSt) == 0,
              (rootSt.st_mode & S_IFMT) == S_IFDIR,
              rootSt.st_uid == uid,
              (rootSt.st_mode & 0o077) == 0 else {
            throw CantripHomeError(403, "Gate cache root failed ownership/permission verification: \(rootReal)")
        }

        var current = rootReal
        for comp in components {
            guard !comp.isEmpty, comp != ".", comp != "..", !comp.contains("/") else {
                throw CantripHomeError(400, "Invalid gate cache path component: \(comp)")
            }
            current = (current as NSString).appendingPathComponent(comp)
            var st = stat()
            if lstat(current, &st) != 0 {
                if errno != ENOENT {
                    throw CantripHomeError(500, "Could not inspect gate cache directory \(current) (errno=\(errno)).")
                }
                if mkdir(current, 0o700) != 0 && errno != EEXIST {
                    throw CantripHomeError(500, "Could not create gate cache directory \(current) (errno=\(errno)).")
                }
                guard lstat(current, &st) == 0 else {
                    throw CantripHomeError(500, "Could not stat gate cache directory \(current).")
                }
            }
            // Strictly reject symlinks (O_NOFOLLOW semantics via lstat), wrong ownership, or loose permissions.
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw CantripHomeError(403, "Refusing non-directory / symlink gate cache path: \(current)")
            }
            guard st.st_uid == uid else {
                throw CantripHomeError(403, "Refusing gate cache directory owned by another user: \(current)")
            }
            if (st.st_mode & 0o077) != 0 {
                guard chmod(current, 0o700) == 0, lstat(current, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR, (st.st_mode & 0o077) == 0 else {
                    throw CantripHomeError(403, "Refusing group/world-accessible gate cache directory: \(current)")
                }
            }
        }

        let finalReal = try WorkspaceSandbox.canonicalRealPath(current, requireExisting: true)
        guard finalReal.hasPrefix(rootReal + "/") else {
            throw CantripHomeError(403, "Gate cache directory escaped cache root: \(finalReal)")
        }
        guard finalReal != repoReal,
              !finalReal.hasPrefix(repoReal + "/"),
              !repoReal.hasPrefix(finalReal + "/") else {
            throw CantripHomeError(403, "Gate cache directory must not overlap repository workspace: \(finalReal)")
        }
        return finalReal
    }

    /// Creates an immutable `0500` `SWIFT_EXEC_MANIFEST` wrapper inside an owner-only `0500` staging
    /// directory outside writable build dirs so `xcodebuild`'s ManifestLoader inherits `TMPDIR` (our
    /// per-run `0700` `privateTempDir`) and `CLANG_MODULE_CACHE_PATH` without ever touching `/var/folders`.
    static func stageManifestSwiftcWrapper(
        privateTempDir: String,
        moduleCacheDir: String,
        repoRoot: String,
        stageParentOverride: URL? = nil
    ) throws -> (wrapperPath: String, stagingDir: String) {
        let fm = FileManager.default
        let xcodeRoots = WorkspaceSandbox.verifiedRootOwnedXcodeRoots()
        let swiftcPath: String = {
            for root in xcodeRoots {
                let candidate = (root as NSString).appendingPathComponent("Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc")
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
            return "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        }()
        let stageParent = stageParentOverride ?? CantripPaths.cache("gate-staging")
        let dirReal = try ensureSecureGateCacheDir(
            root: stageParent,
            components: ["manifest-\(UUID().uuidString.prefix(12))"],
            repoRoot: repoRoot
        )
        let dirURL = URL(fileURLWithPath: dirReal, isDirectory: true)
        let scriptURL = dirURL.appendingPathComponent("swiftc-manifest")
        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let body = """
        #!/bin/sh
        export TMPDIR=\(quote(privateTempDir))
        export CLANG_MODULE_CACHE_PATH=\(quote(moduleCacheDir))
        exec \(quote(swiftcPath)) "$@"
        """
        let fd = open(scriptURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o500)
        guard fd >= 0 else {
            try? fm.removeItem(at: dirURL)
            throw CantripHomeError(500, "Could not stage immutable manifest swiftc wrapper (errno=\(errno)).")
        }
        let bytes = Array(body.utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == bytes.count else {
            try? fm.removeItem(at: dirURL)
            throw CantripHomeError(500, "Incomplete write for manifest swiftc wrapper.")
        }
        chmod(scriptURL.path, 0o500)
        chmod(dirURL.path, 0o500)
        let realWrapper = try WorkspaceSandbox.canonicalRealPath(scriptURL.path, requireExisting: true)
        let repoReal = try WorkspaceSandbox.canonicalRealPath(repoRoot, requireExisting: true)
        let tmpReal = try WorkspaceSandbox.canonicalRealPath(privateTempDir, requireExisting: true)
        guard !realWrapper.hasPrefix(repoReal + "/"),
              !realWrapper.hasPrefix(tmpReal + "/") else {
            chmod(dirURL.path, 0o700)
            try? fm.removeItem(at: dirURL)
            throw CantripHomeError(403, "Staged manifest wrapper must stay outside workspace and writable temp dirs")
        }
        return (realWrapper, dirURL.path)
    }

    static func toolchainSandboxAugmentation(
        executable: String,
        arguments: [String],
        repoRoot: String,
        workdir: String,
        cacheBaseOverride: URL? = nil
    ) throws -> ToolchainGateSandboxAugmentation {
        var aug = ToolchainGateSandboxAugmentation(arguments: arguments)
        let execName = URL(fileURLWithPath: executable).lastPathComponent
        let isSwift = execName == "swift"
        let isXcodebuild = execName == "xcodebuild"
        guard isSwift || isXcodebuild else { return aug }

        // Disabling `com.apple.bsd.dirhelper` forces macOS `confstr(_CS_DARWIN_USER_TEMP_DIR)` /
        // `NSTemporaryDirectory()` to fall back to `TMPDIR` (our per-run `0700` `privateTempDir`),
        // eliminating ALL access to shared `/var/folders/...` temp/cache directories and eliminating
        // any cross-process `TemporaryDirectory.*` regex outside our own run-owned directory.
        aug.includeDirHelperMachLookup = false
        aug.allowPrivateTempManifestExec = true

        let fm = FileManager.default
        let repoReal = try WorkspaceSandbox.canonicalRealPath(repoRoot, requireExisting: true)
        let repoHash = String(SHA256.hash(data: Data(repoReal.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
        let gateCacheBase = cacheBaseOverride ?? CantripPaths.cache("sandbox-caches/gates")

        if isSwift {
            let subcmd = arguments.first ?? ""
            if subcmd == "build" || subcmd == "test" {
                let realScratch = try ensureSecureGateCacheDir(
                    root: gateCacheBase,
                    components: ["swift-\(repoHash)", "build"],
                    repoRoot: repoReal
                )
                let realCache = try ensureSecureGateCacheDir(
                    root: gateCacheBase,
                    components: ["swift-\(repoHash)", "cache"],
                    repoRoot: repoReal
                )
                let realModCache = try ensureSecureGateCacheDir(
                    root: gateCacheBase,
                    components: ["swift-\(repoHash)", "mod-cache"],
                    repoRoot: repoReal
                )
                aug.extraWritableSubpaths.append(contentsOf: [realScratch, realCache, realModCache])
                // Allow executing compiled test runners inside the verified 0700 Cantrip-owned scratch dir (never workspace).
                aug.extraExecSubpaths.append(realScratch)
                aug.extraEnvironment["CLANG_MODULE_CACHE_PATH"] = realModCache
                aug.extraAllowedEnvKeys.insert("CLANG_MODULE_CACHE_PATH")
                var extraArgs: [String] = []
                if !arguments.contains("--build-system") {
                    extraArgs.append(contentsOf: ["--build-system", "native"])
                }
                if !arguments.contains("--disable-sandbox") {
                    extraArgs.append("--disable-sandbox")
                }
                if !arguments.contains("--scratch-path") && !arguments.contains("--build-path") {
                    extraArgs.append(contentsOf: ["--scratch-path", realScratch])
                }
                if !arguments.contains("--cache-path") {
                    extraArgs.append(contentsOf: ["--cache-path", realCache])
                }
                // Disable swiftc driver + swift-frontend nested macro plugin sandbox and pin Clang/Swift module cache.
                if !arguments.contains("-Xfrontend") {
                    extraArgs.append(contentsOf: ["-Xswiftc", "-disable-sandbox", "-Xswiftc", "-Xfrontend", "-Xswiftc", "-disable-sandbox"])
                }
                if !arguments.contains("-module-cache-path") {
                    extraArgs.append(contentsOf: [
                        "-Xswiftc", "-module-cache-path", "-Xswiftc", realModCache,
                        "-Xcc", "-fmodules-cache-path=\(realModCache)",
                    ])
                }
                aug.arguments = [subcmd] + extraArgs + Array(arguments.dropFirst())
            }
            return aug
        }

        // `xcodebuild`: redirect DerivedData + SwiftPM + module caches into verified 0700 Cantrip-owned gate cache,
        // reuse pre-cloned read-only `.spm` packages for offline resolution, and admit root-owned Apple
        // MetalToolchain cryptex mounts + read-only metadata.
        let realDD = try ensureSecureGateCacheDir(
            root: gateCacheBase,
            components: ["xcode-\(repoHash)", "dd"],
            repoRoot: repoReal
        )
        let realPkg = try ensureSecureGateCacheDir(
            root: gateCacheBase,
            components: ["xcode-\(repoHash)", "pkg-cache"],
            repoRoot: repoReal
        )
        let realModCache = try ensureSecureGateCacheDir(
            root: gateCacheBase,
            components: ["xcode-\(repoHash)", "mod-cache"],
            repoRoot: repoReal
        )
        aug.extraWritableSubpaths.append(contentsOf: [realDD, realPkg, realModCache])
        aug.extraExecSubpaths.append(realDD)
        aug.manifestWrapperModuleCache = realModCache
        if !arguments.contains("-derivedDataPath") {
            aug.arguments.append(contentsOf: ["-derivedDataPath", realDD])
        }
        if !arguments.contains("-packageCachePath") {
            aug.arguments.append(contentsOf: ["-packageCachePath", realPkg])
        }

        // Locate pre-cloned `.spm` packages next to `-project` (worktree first, then primary git repo).
        if !arguments.contains("-clonedSourcePackagesDirPath"),
           let projIdx = arguments.firstIndex(of: "-project"),
           projIdx + 1 < arguments.count {
            let projRel = arguments[projIdx + 1]
            let projDirRel = (projRel as NSString).deletingLastPathComponent
            var spmCandidates: [String] = []
            let localProjDir = projDirRel.isEmpty ? workdir : (workdir as NSString).appendingPathComponent(projDirRel)
            spmCandidates.append((localProjDir as NSString).appendingPathComponent(".spm"))
            if let primaryRoot = primaryRepoRoot(for: repoReal), primaryRoot != repoReal {
                let primaryProjDir = projDirRel.isEmpty ? primaryRoot : (primaryRoot as NSString).appendingPathComponent(projDirRel)
                spmCandidates.append((primaryProjDir as NSString).appendingPathComponent(".spm"))
            }
            for candidate in spmCandidates {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue,
                   let realSPM = try? WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true) {
                    aug.extraReadOnlySubpaths.append(realSPM)
                    aug.arguments.append(contentsOf: [
                        "-clonedSourcePackagesDirPath", realSPM,
                        "-disableAutomaticPackageResolution",
                        "-onlyUsePackageVersionsFromResolvedFile",
                    ])
                    break
                }
            }
        }

        if !aug.arguments.contains(where: { $0.hasPrefix("-IDEPackageSupportDisableManifestSandbox") }) {
            aug.arguments.append("-IDEPackageSupportDisableManifestSandbox=YES")
        }
        if !aug.arguments.contains(where: { $0.hasPrefix("-IDEPackageSupportDisablePluginExecutionSandbox") }) {
            aug.arguments.append("-IDEPackageSupportDisablePluginExecutionSandbox=YES")
        }
        if !aug.arguments.contains(where: { $0.hasPrefix("MODULE_CACHE_DIR=") }) {
            aug.arguments.append("MODULE_CACHE_DIR=\(realModCache)")
        }
        if !aug.arguments.contains(where: { $0.hasPrefix("OTHER_SWIFT_FLAGS=") }) {
            aug.arguments.append("OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -disable-sandbox")
        }

        // CoreThemeDefinition (`actool` compiling `.xcassets`) hardcodes `/private/tmp/<UUIDv4>` and
        // `/private/tmp/Untitled-<8-alnum>.uicatalog(-journal|-wal|-shm)?` when `dirhelper` is disabled.
        // Admit ONLY those exact fully-anchored, non-executable formats (unrolled because SBPL regex
        // does not support `{n}` quantifiers; never `/private/tmp` itself, never `TemporaryDirectory.*`).
        let hex = "[0-9A-F]"
        let h3 = String(repeating: hex, count: 3)
        let h4 = String(repeating: hex, count: 4)
        let h8 = String(repeating: hex, count: 8)
        let h12 = String(repeating: hex, count: 12)
        let alnum8 = String(repeating: "[A-Za-z0-9]", count: 8)
        aug.extraWritableRegexes.append("^/private/tmp/\(h8)-\(h4)-4\(h3)-[89AB]\(h3)-\(h12)(/.*)?$")
        aug.extraWritableRegexes.append("^/private/tmp/Untitled-\(alnum8)\\.uicatalog(-journal|-wal|-shm)?$")

        // Root-owned Apple cryptex mount + read-only MetalToolchain metadata for CompileMetalFile.
        let cryptexMnt = "/private/var/run/com.apple.security.cryptexd/mnt"
        var cryptexSt = stat()
        if lstat(cryptexMnt, &cryptexSt) == 0,
           (cryptexSt.st_mode & S_IFMT) == S_IFDIR,
           cryptexSt.st_uid == 0,
           (cryptexSt.st_mode & 0o022) == 0 {
            aug.extraReadOnlySubpaths.append(cryptexMnt)
            aug.extraExecSubpaths.append(cryptexMnt)
            aug.extraMachLookupNames.append(contentsOf: [
                "com.apple.mobileassetd.v2",
                "com.apple.mobileasset.autoasset",
                "com.apple.security.cryptexd",
            ])
        }
        if let homeReal = try? WorkspaceSandbox.canonicalRealPath(fm.homeDirectoryForCurrentUser.path, requireExisting: true) {
            let metalPlist = (homeReal as NSString).appendingPathComponent("Library/Developer/Xcode/XcodeToMetalToolchainIndexMapping.plist")
            if let realPlist = try? WorkspaceSandbox.canonicalRealPath(metalPlist, requireExisting: true) {
                aug.extraReadOnlyLiterals.append(realPlist)
                aug.tempHomeSymlinks.append(("Library/Developer/Xcode/XcodeToMetalToolchainIndexMapping.plist", realPlist))
            }
            let metalAssets = (homeReal as NSString).appendingPathComponent("Library/Developer/DVTDownloads/Assets/MetalToolchain")
            if let realAssets = try? WorkspaceSandbox.canonicalRealPath(metalAssets, requireExisting: true) {
                aug.extraReadOnlySubpaths.append(realAssets)
                aug.tempHomeSymlinks.append(("Library/Developer/DVTDownloads/Assets/MetalToolchain", realAssets))
            }
        }

        aug.extraEnvironment["SWIFTPM_MODULECACHE_OVERRIDE"] = realModCache
        aug.extraEnvironment["CLANG_MODULE_CACHE_PATH"] = realModCache
        aug.extraEnvironment["GIT_CONFIG_COUNT"] = "1"
        aug.extraEnvironment["GIT_CONFIG_KEY_0"] = "safe.bareRepository"
        aug.extraEnvironment["GIT_CONFIG_VALUE_0"] = "all"
        aug.extraAllowedEnvKeys.formUnion([
            "SWIFTPM_MODULECACHE_OVERRIDE", "CLANG_MODULE_CACHE_PATH",
            "SWIFT_EXEC_MANIFEST",
            "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0",
        ])
        return aug
    }

    static func primaryRepoRoot(for repoRoot: String) -> String? {
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "rev-parse", "--git-common-dir"], errorOutput: .discard, timeout: 5),
              res.succeeded else { return nil }
        let raw = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let commonDir = raw.hasPrefix("/") ? raw : (repoRoot as NSString).appendingPathComponent(raw)
        let parent = (commonDir as NSString).deletingLastPathComponent
        return try? WorkspaceSandbox.canonicalRealPath(parent, requireExisting: true)
    }
}
