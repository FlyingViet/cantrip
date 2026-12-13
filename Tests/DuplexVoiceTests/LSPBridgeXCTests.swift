import Darwin
import Foundation
import XCTest
@testable import Cantrip

final class LSPBridgeXCTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a self-contained Python 3 mock LSP server that speaks strict Content-Length JSON-RPC 2.0
    /// over stdio, supports push or pull diagnostics, server-to-client `workspace/configuration`
    /// requests, out-of-workspace URI injection (to verify filtering), and optional SIGTERM resistance.
    private func writeMockLSPServer(
        in dir: URL,
        pidLogURL: URL,
        startCountURL: URL,
        outsideFileURL: URL,
        pullDiagnostics: Bool = false,
        ignoreSigterm: Bool = false
    ) throws -> URL {
        let scriptURL = dir.appendingPathComponent("mock_lsp.py")
        let script = """
        import json, os, signal, sys, time
        from urllib.parse import unquote, urlparse

        if \(ignoreSigterm ? "True" : "False"):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)

        with open(\(String(reflecting: pidLogURL.path)), "a") as f:
            f.write(f"{os.getpid()}\\n")
        count = 0
        if os.path.exists(\(String(reflecting: startCountURL.path))):
            with open(\(String(reflecting: startCountURL.path)), "r") as f:
                try:
                    count = int(f.read().strip() or "0")
                except Exception:
                    count = 0
        with open(\(String(reflecting: startCountURL.path)), "w") as f:
            f.write(str(count + 1))

        out = sys.stdout.buffer
        inp = sys.stdin.buffer
        docs = {}
        outside_uri = "file://" + \(String(reflecting: outsideFileURL.path))
        pull_mode = \(pullDiagnostics ? "True" : "False")
        config_replied = False

        def send(obj):
            body = json.dumps(obj).encode("utf-8")
            header = f"Content-Length: {len(body)}\\r\\n\\r\\n".encode("ascii")
            out.write(header + body)
            out.flush()

        def read_message():
            headers = {}
            while True:
                line = inp.readline()
                if not line:
                    return None
                if line in (b"\\r\\n", b"\\n"):
                    break
                if b":" in line:
                    k, v = line.decode("utf-8", "ignore").split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            length = int(headers.get("content-length", "0"))
            if length <= 0:
                return None
            payload = inp.read(length)
            if len(payload) < length:
                return None
            return json.loads(payload.decode("utf-8"))

        def compute_diags(uri, text):
            items = []
            for idx, line in enumerate(text.splitlines()):
                if "BROKEN_TYPE" in line:
                    items.append({
                        "range": {"start": {"line": idx, "character": 4}, "end": {"line": idx, "character": 15}},
                        "severity": 1,
                        "code": "E001",
                        "source": "mock-lsp",
                        "message": "Cannot find type 'BROKEN_TYPE' in scope"
                    })
                if "UNUSED_VAR" in line:
                    items.append({
                        "range": {"start": {"line": idx, "character": 2}, "end": {"line": idx, "character": 12}},
                        "severity": 2,
                        "code": "W002",
                        "source": "mock-lsp",
                        "message": "Immutable value 'UNUSED_VAR' was never used"
                    })
                if "HINT_NOTE" in line:
                    items.append({
                        "range": {"start": {"line": idx, "character": 0}, "end": {"line": idx, "character": 9}},
                        "severity": 4,
                        "source": "mock-lsp",
                        "message": "Stylistic hint"
                    })
            return items

        while True:
            msg = read_message()
            if msg is None:
                if \(ignoreSigterm ? "True" : "False"):
                    # Stay alive ignoring EOF & SIGTERM so test verifies SIGKILL reaping.
                    time.sleep(30)
                    continue
                break
            method = msg.get("method")
            msg_id = msg.get("id")
            params = msg.get("params") or {}

            if method is None and msg_id == 9001:
                config_replied = True
                continue

            if method == "initialize":
                caps = {
                    "textDocumentSync": 1,
                    "definitionProvider": True,
                    "referencesProvider": True,
                    "documentSymbolProvider": True,
                    "workspaceSymbolProvider": True,
                }
                if pull_mode:
                    caps["diagnosticProvider"] = {"interFileDependencies": False, "workspaceDiagnostics": False}
                # Send a server-to-client request to ensure Cantrip answers without deadlocking.
                send({"jsonrpc": "2.0", "id": 9001, "method": "workspace/configuration", "params": {"items": [{"section": "swift"}]}})
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"capabilities": caps}})
            elif method == "initialized":
                pass
            elif method == "textDocument/didOpen":
                td = params.get("textDocument") or {}
                uri = td.get("uri", "")
                text = td.get("text", "")
                docs[uri] = text
                if not pull_mode:
                    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {"uri": uri, "diagnostics": compute_diags(uri, text)}})
            elif method == "textDocument/didChange":
                td = params.get("textDocument") or {}
                uri = td.get("uri", "")
                changes = params.get("contentChanges") or []
                if changes:
                    docs[uri] = changes[-1].get("text", "")
                if not pull_mode:
                    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {"uri": uri, "diagnostics": compute_diags(uri, docs.get(uri, ""))}})
            elif method == "textDocument/didSave":
                pass
            elif method == "textDocument/diagnostic":
                uri = (params.get("textDocument") or {}).get("uri", "")
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"kind": "full", "items": compute_diags(uri, docs.get(uri, ""))}})
            elif method == "textDocument/definition":
                uri = (params.get("textDocument") or {}).get("uri", "")
                # Return one in-workspace LocationLink AND one out-of-workspace Location (must be stripped).
                send({"jsonrpc": "2.0", "id": msg_id, "result": [
                    {
                        "targetUri": uri,
                        "targetRange": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 18}},
                        "targetSelectionRange": {"start": {"line": 0, "character": 7}, "end": {"line": 0, "character": 18}},
                    },
                    {
                        "uri": outside_uri,
                        "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}},
                    },
                ]})
            elif method == "textDocument/references":
                uri = (params.get("textDocument") or {}).get("uri", "")
                send({"jsonrpc": "2.0", "id": msg_id, "result": [
                    {"uri": uri, "range": {"start": {"line": 0, "character": 7}, "end": {"line": 0, "character": 18}}},
                    {"uri": uri, "range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 15}}},
                    {"uri": outside_uri, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 4}}},
                ]})
            elif method == "textDocument/documentSymbol":
                send({"jsonrpc": "2.0", "id": msg_id, "result": [
                    {
                        "name": "Calculator",
                        "kind": 23,
                        "detail": "struct",
                        "range": {"start": {"line": 0, "character": 0}, "end": {"line": 5, "character": 1}},
                        "selectionRange": {"start": {"line": 0, "character": 7}, "end": {"line": 0, "character": 17}},
                        "children": [
                            {
                                "name": "add",
                                "kind": 6,
                                "detail": "(Int, Int) -> Int",
                                "range": {"start": {"line": 1, "character": 4}, "end": {"line": 2, "character": 5}},
                                "selectionRange": {"start": {"line": 1, "character": 9}, "end": {"line": 1, "character": 12}},
                            }
                        ],
                    }
                ]})
            elif method == "workspace/symbol":
                query = (params.get("query") or "").lower()
                first_uri = next(iter(docs.keys()), None)
                if not first_uri:
                    # Fallback to Package.swift sibling Sources/App.swift if opened via workspace query first.
                    cand = os.path.join(os.getcwd(), "Sources", "App.swift")
                    if os.path.exists(cand):
                        first_uri = "file://" + cand
                results = []
                if first_uri and ("calc" in query or query == ""):
                    results.append({
                        "name": "Calculator",
                        "kind": 23,
                        "location": {"uri": first_uri, "range": {"start": {"line": 0, "character": 7}, "end": {"line": 0, "character": 17}}},
                    })
                results.append({
                    "name": "LeakedOutsideSymbol",
                    "kind": 12,
                    "location": {"uri": outside_uri, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}},
                })
                send({"jsonrpc": "2.0", "id": msg_id, "result": results})
            elif method == "shutdown":
                if not \(ignoreSigterm ? "True" : "False"):
                    send({"jsonrpc": "2.0", "id": msg_id, "result": None})
            elif method == "exit":
                if not \(ignoreSigterm ? "True" : "False"):
                    break
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        return scriptURL
    }

    private func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    // MARK: - 1. LSP JSON-RPC Framing

    func testLSPFramingChunkedMultibyteHeadersAndErrorGuards() throws {
        let msg1 = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "result": ["text": "ƒøø — 日本語 🚀"],
        ])
        let msg2 = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": ["diagnostics": []],
        ])
        // Build mixed-case headers + extra Content-Type header + standard encoded frame.
        var combined = Data("content-length: \(msg1.count)\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n".utf8)
        combined.append(msg1)
        combined.append(LSPMessageFramer.encode(msg2))

        // Feed 1 byte at a time to stress every header/delimiter/UTF-8 boundary.
        var framer = LSPMessageFramer()
        var decoded: [Data] = []
        for byte in combined {
            decoded.append(contentsOf: try framer.append(Data([byte])))
        }
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0], msg1)
        XCTAssertEqual(decoded[1], msg2)

        // Feed multiple messages in a single chunk.
        var batchFramer = LSPMessageFramer()
        let batch = try batchFramer.append(combined)
        XCTAssertEqual(batch, [msg1, msg2])

        // Error guards: missing Content-Length, malformed line, oversized payload, oversized header.
        var bad1 = LSPMessageFramer()
        XCTAssertThrowsError(try bad1.append(Data("Content-Type: application/json\r\n\r\n{}".utf8))) { err in
            XCTAssertEqual(err as? LSPFramingError, .missingContentLength)
        }

        var bad2 = LSPMessageFramer()
        XCTAssertThrowsError(try bad2.append(Data("NotAHeader\r\n\r\n".utf8)))

        var bad3 = LSPMessageFramer()
        XCTAssertThrowsError(try bad3.append(Data("Content-Length: 99999999\r\n\r\n".utf8))) { err in
            XCTAssertEqual(err as? LSPFramingError, .payloadTooLarge(99_999_999))
        }

        var bad4 = LSPMessageFramer()
        let hugeHeader = Data(repeating: 0x41, count: LSPMessageFramer.maxHeaderBytes + 64)
        XCTAssertThrowsError(try bad4.append(hugeHeader))
    }

    // MARK: - 2. Single-Flight Multiplexing, 4 LSP Operations, Push & Pull Diagnostics

    func testLSPManagerSingleFlightMultiplexingAndPushPullDiagnostics() async throws {
        let base = try makeTempDir(prefix: "cantrip-lsp-ops")
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("repo", isDirectory: true)
        let sources = workspace.appendingPathComponent("Sources", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "// swift-tools-version:5.9\n".write(to: workspace.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let outsideFile = outside.appendingPathComponent("secret.swift")
        try "let secret = 1\n".write(to: outsideFile, atomically: true, encoding: .utf8)

        let appFile = sources.appendingPathComponent("App.swift")
        try """
        struct Calculator {
            func add(_ a: Int, _ b: Int) -> Int { a + b }
        }
        let x: BROKEN_TYPE = Calculator().add(1, 2)
        let UNUSED_VAR = 42
        // HINT_NOTE
        """.write(to: appFile, atomically: true, encoding: .utf8)

        let pidLog = base.appendingPathComponent("pids.txt")
        let startCountFile = base.appendingPathComponent("starts.txt")
        let mockScript = try writeMockLSPServer(
            in: base,
            pidLogURL: pidLog,
            startCountURL: startCountFile,
            outsideFileURL: outsideFile,
            pullDiagnostics: false
        )

        let manager = LSPManager(
            idleTimeout: 60,
            reapInterval: 10,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [mockScript.path]) : nil
            }
        )
        defer { manager.shutdownAll(syncGraceSeconds: 0.3) }

        // Fire 6 concurrent queries to prove single-flight startup spawns strictly ONE child process.
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let defs = try await manager.definition(workspace: workspace.path, path: "Sources/App.swift", line: 4, column: 22)
                    return defs.count
                }
            }
            for try await count in group {
                XCTAssertEqual(count, 1, "Out-of-workspace Location must be filtered out, leaving 1 workspace definition")
            }
        }
        XCTAssertEqual(manager.liveServerCount, 1)
        let starts = try String(contentsOf: startCountFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(starts, "1", "Single-flight startup must launch exactly 1 language server process")

        // Verify definition, references, document symbols, workspace symbols, and push diagnostics.
        let defs = try await manager.definition(workspace: workspace.path, path: "Sources/App.swift", line: 4, column: 22)
        XCTAssertEqual(defs.count, 1)
        XCTAssertEqual(defs[0].relativePath, "Sources/App.swift")
        XCTAssertEqual(defs[0].line, 1)
        XCTAssertEqual(defs[0].column, 8)
        XCTAssertTrue(defs[0].preview?.contains("struct Calculator") == true)

        let refs = try await manager.references(workspace: workspace.path, path: "Sources/App.swift", line: 1, column: 8)
        XCTAssertEqual(refs.count, 2, "Out-of-workspace reference must be filtered")
        XCTAssertEqual(refs.map(\.line), [1, 4])

        let docSyms = try await manager.symbols(workspace: workspace.path, path: "Sources/App.swift")
        XCTAssertEqual(docSyms.map(\.name), ["Calculator", "add"])
        XCTAssertEqual(docSyms[1].containerName, "Calculator")

        let wsSyms = try await manager.symbols(workspace: workspace.path, path: nil, query: "Calc")
        XCTAssertEqual(wsSyms.map(\.name), ["Calculator"], "Out-of-workspace workspace/symbol entries must be stripped")

        let diags = try await manager.diagnostics(workspace: workspace.path, path: "Sources/App.swift", waitSeconds: 2.0)
        XCTAssertEqual(diags.count, 3)
        XCTAssertEqual(diags.filter { $0.severity == .error }.count, 1)
        XCTAssertEqual(diags.filter { $0.severity == .warning }.count, 1)

        // Edit file on disk to fix diagnostics -> syncDocument sends didChange -> updated clean diagnostics arrive.
        try """
        struct Calculator {
            func add(_ a: Int, _ b: Int) -> Int { a + b }
        }
        let x: Int = Calculator().add(1, 2)
        """.write(to: appFile, atomically: true, encoding: .utf8)
        let afterFix = try await manager.diagnostics(workspace: workspace.path, path: "Sources/App.swift", waitSeconds: 2.0)
        XCTAssertTrue(afterFix.isEmpty, "Fixed file must publish 0 diagnostics after didChange")

        // Also verify LSP 3.17 pull diagnostics (`textDocument/diagnostic`).
        let pullScript = try writeMockLSPServer(
            in: base,
            pidLogURL: base.appendingPathComponent("pull-pids.txt"),
            startCountURL: base.appendingPathComponent("pull-starts.txt"),
            outsideFileURL: outsideFile,
            pullDiagnostics: true
        )
        let pullManager = LSPManager(
            idleTimeout: 60,
            reapInterval: 10,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [pullScript.path]) : nil
            }
        )
        defer { pullManager.shutdownAll(syncGraceSeconds: 0.3) }
        try "let broken: BROKEN_TYPE = 1\n".write(to: appFile, atomically: true, encoding: .utf8)
        let pulled = try await pullManager.diagnostics(workspace: workspace.path, path: "Sources/App.swift", waitSeconds: 2.0)
        XCTAssertEqual(pulled.count, 1)
        XCTAssertEqual(pulled[0].severity, .error)
        XCTAssertTrue(pulled[0].message.contains("BROKEN_TYPE"))
    }

    // MARK: - 3. Lifecycle Reaping (Idle Timeout, Workspace Close, Host Shutdown + SIGKILL)

    func testLSPLifecycleReapingIdleWorkspaceCloseAndStubbornSIGKILL() async throws {
        let base = try makeTempDir(prefix: "cantrip-lsp-reap")
        defer { try? FileManager.default.removeItem(at: base) }

        let wsA = base.appendingPathComponent("ws-a", isDirectory: true)
        let wsB = base.appendingPathComponent("ws-b", isDirectory: true)
        let outside = base.appendingPathComponent("outside.swift")
        try FileManager.default.createDirectory(at: wsA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wsB, withIntermediateDirectories: true)
        try "// pkg\n".write(to: wsA.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "struct A {}\n".write(to: wsA.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "// outside\n".write(to: outside, atomically: true, encoding: .utf8)

        let normalScript = try writeMockLSPServer(
            in: base,
            pidLogURL: base.appendingPathComponent("reap-pids.txt"),
            startCountURL: base.appendingPathComponent("reap-starts.txt"),
            outsideFileURL: outside,
            ignoreSigterm: false
        )

        // 3a. Idle timeout reaping.
        let idleManager = LSPManager(
            idleTimeout: 0.25,
            reapInterval: 0.08,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [normalScript.path]) : nil
            }
        )
        defer { idleManager.shutdownAll(syncGraceSeconds: 0.2) }
        _ = try await idleManager.symbols(workspace: wsA.path, path: "A.swift")
        XCTAssertEqual(idleManager.liveServerCount, 1)
        let idlePID = try XCTUnwrap(idleManager.livePIDs.first)
        XCTAssertTrue(isProcessAlive(idlePID))

        let idleDeadline = Date().addingTimeInterval(3.0)
        while (idleManager.liveServerCount > 0 || isProcessAlive(idlePID)) && Date() < idleDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(idleManager.liveServerCount, 0, "Idle server must be removed from pool")
        XCTAssertFalse(isProcessAlive(idlePID), "Idle LSP child process must be reaped with zero orphan leak")

        // 3b. Workspace close reaping (stays alive while another tab shares wsA, reaped once last tab closes).
        let wsManager = LSPManager(
            idleTimeout: 120,
            reapInterval: 30,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [normalScript.path]) : nil
            }
        )
        defer { wsManager.shutdownAll(syncGraceSeconds: 0.2) }
        _ = try await wsManager.symbols(workspace: wsA.path, path: "A.swift")
        let wsPID = try XCTUnwrap(wsManager.livePIDs.first)
        wsManager.workspaceClosed(wsA.path, remainingOpenWorkdirs: [wsA.path, wsB.path])
        XCTAssertEqual(wsManager.liveServerCount, 1, "Shared workspace server must stay alive while another tab uses it")
        wsManager.workspaceClosed(wsA.path, remainingOpenWorkdirs: [wsB.path])
        XCTAssertEqual(wsManager.liveServerCount, 0)
        let closeDeadline = Date().addingTimeInterval(2.0)
        while isProcessAlive(wsPID) && Date() < closeDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(isProcessAlive(wsPID), "Closed workspace LSP process must be reaped")

        // 3c. Host shutdown with stubborn SIGTERM-ignoring child -> SIGKILL escalation leaves zero orphans.
        let stubbornDir = base.appendingPathComponent("stubborn", isDirectory: true)
        try FileManager.default.createDirectory(at: stubbornDir, withIntermediateDirectories: true)
        let stubbornScript = try writeMockLSPServer(
            in: stubbornDir,
            pidLogURL: stubbornDir.appendingPathComponent("pids.txt"),
            startCountURL: stubbornDir.appendingPathComponent("starts.txt"),
            outsideFileURL: outside,
            ignoreSigterm: true
        )
        let stubbornManager = LSPManager(
            idleTimeout: 120,
            reapInterval: 30,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [stubbornScript.path]) : nil
            }
        )
        _ = try await stubbornManager.symbols(workspace: wsA.path, path: "A.swift")
        let stubbornPID = try XCTUnwrap(stubbornManager.livePIDs.first)
        XCTAssertTrue(isProcessAlive(stubbornPID))
        stubbornManager.shutdownAll(syncGraceSeconds: 0.15)
        XCTAssertEqual(stubbornManager.liveServerCount, 0)
        XCTAssertFalse(isProcessAlive(stubbornPID), "SIGTERM-ignoring LSP process must be SIGKILL-reaped on shutdownAll")
    }

    // MARK: - 4. Graceful Degradation & Monorepo Project Root Detection

    func testGracefulDegradationAndMonorepoMetadataDetection() async throws {
        let base = try makeTempDir(prefix: "cantrip-lsp-degrade")
        defer { try? FileManager.default.removeItem(at: base) }

        let noMetaRepo = base.appendingPathComponent("plain-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: noMetaRepo, withIntermediateDirectories: true)
        try "let x = 1\n".write(to: noMetaRepo.appendingPathComponent("orphan.swift"), atomically: true, encoding: .utf8)
        try "# Readme\n".write(to: noMetaRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let manager = LSPManager(resolveLaunch: { _ in nil })

        // Missing metadata fails gracefully before even checking binary.
        do {
            _ = try await manager.symbols(workspace: noMetaRepo.path, path: "orphan.swift")
            XCTFail("Expected missingProjectMetadata")
        } catch let err as LSPError {
            guard case .missingProjectMetadata(let server, _, _) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(server, .sourcekit)
        }

        // Unsupported file extension fails gracefully.
        do {
            _ = try await manager.diagnostics(workspace: noMetaRepo.path, path: "README.md")
            XCTFail("Expected unsupportedFileType")
        } catch let err as LSPError {
            guard case .unsupportedFileType = err else {
                return XCTFail("Unexpected error: \(err)")
            }
        }

        // Metadata present, binary missing -> binaryNotInstalled.
        let tsMono = base.appendingPathComponent("monorepo", isDirectory: true)
        let webSub = tsMono.appendingPathComponent("web/src", isDirectory: true)
        try FileManager.default.createDirectory(at: webSub, withIntermediateDirectories: true)
        try "{}".write(to: tsMono.appendingPathComponent("web/tsconfig.json"), atomically: true, encoding: .utf8)
        let tsFile = webSub.appendingPathComponent("index.ts")
        try "export const n: number = 1;\n".write(to: tsFile, atomically: true, encoding: .utf8)

        let canonicalMono = try WorkspaceSandbox.canonicalRealPath(tsMono.path, requireExisting: true)
        let canonicalTS = try WorkspaceSandbox.canonicalRealPath(tsFile.path, requireExisting: true)
        let canonicalWeb = try WorkspaceSandbox.canonicalRealPath(tsMono.appendingPathComponent("web").path, requireExisting: true)
        XCTAssertEqual(
            LSPServerKind.typescript.findProjectRoot(forFile: canonicalTS, withinWorkspace: canonicalMono),
            canonicalWeb,
            "Monorepo nested tsconfig.json inside workspace must be discovered without escaping workspace root"
        )

        do {
            _ = try await manager.definition(workspace: tsMono.path, path: "web/src/index.ts", line: 1, column: 14)
            XCTFail("Expected binaryNotInstalled")
        } catch let err as LSPError {
            guard case .binaryNotInstalled(let server, let binary) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(server, .typescript)
            XCTAssertEqual(binary, "typescript-language-server")
        }
        XCTAssertEqual(manager.liveServerCount, 0)
    }

    // MARK: - 5. WorkspaceSandbox & AgentPolicyGate Security Boundaries

    func testWorkspaceSandboxAndAgentPolicyBoundaries() async throws {
        let base = try makeTempDir(prefix: "cantrip-lsp-sec")
        defer { try? FileManager.default.removeItem(at: base) }

        let ws = base.appendingPathComponent("workspace", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "// pkg\n".write(to: ws.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "let ok = 1\n".write(to: ws.appendingPathComponent("Inside.swift"), atomically: true, encoding: .utf8)
        let secretFile = outside.appendingPathComponent("Secret.swift")
        try "let secret = 99\n".write(to: secretFile, atomically: true, encoding: .utf8)
        // Symlink inside workspace pointing outside workspace.
        let escapeLink = ws.appendingPathComponent("Escape.swift")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: secretFile)

        let manager = LSPManager(resolveLaunch: { _ in nil })

        // Broad roots rejected.
        XCTAssertThrowsError(try manager.validateWorkspace("/"))
        XCTAssertThrowsError(try manager.validateWorkspace(NSHomeDirectory()))
        XCTAssertThrowsError(try manager.validateWorkspace("/tmp"))

        let canonicalWS = try manager.validateWorkspace(ws.path)
        // Parent traversal rejected.
        XCTAssertThrowsError(try manager.validateFile("../outside/Secret.swift", withinWorkspace: canonicalWS))
        // Symlink escaping workspace rejected via POSIX realpath(3).
        XCTAssertThrowsError(try manager.validateFile("Escape.swift", withinWorkspace: canonicalWS))
        // Valid in-workspace file succeeds.
        XCTAssertNoThrow(try manager.validateFile("Inside.swift", withinWorkspace: canonicalWS))

        // AgentPolicyGate deny rule blocks cantrip-lsp calls.
        var denyDoc = AgentPolicyDocument()
        denyDoc.enabled = true
        denyDoc.rules = [
            AgentPolicyRule(id: "deny-lsp", effect: .deny, reason: "LSP disabled by policy.", mcp: ["cantrip-lsp/*"]),
        ]
        let host = LSPMCPHost(
            lspManager: manager,
            resolveCaller: { _ in .init(workspaceRoot: ws.path, tabID: UUID(), refusal: nil) }
        )
        host.policyOverride = denyDoc
        let denied = await host.callTool(
            "symbols",
            arguments: ["path": "Inside.swift"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(denied.isError)
        XCTAssertTrue(denied.text.contains("deny-lsp") || denied.text.contains("LSP disabled by policy"))

        // Verified WorkspaceSandbox allows read-only cantrip-lsp inside workspace when no policy rule blocks,
        // and refuses out-of-workspace paths fail-closed.
        let tabID = UUID()
        WorkspaceSandboxRuntimeRegistry.shared.syncTab(
            id: tabID,
            override: .workspaceWrite,
            workdir: ws.path,
            backend: .copilot
        )
        WorkspaceSandboxRuntimeRegistry.shared.markVerified(tabID: tabID, mode: .workspaceWrite, profileDigest: "test-digest")
        defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: tabID) }

        let emptyPolicy = AgentPolicyDocument()
        let allowRefusal = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: tabID.uuidString, backend: "Copilot"),
            server: LSPBridge.virtualServer,
            toolName: "definition",
            arguments: ["path": "Inside.swift", "line": 1, "column": 1],
            workdir: ws.path,
            policy: emptyPolicy
        )
        XCTAssertNil(allowRefusal, "Verified sandbox should permit read-only cantrip-lsp inside owning workspace")

        let escapeRefusal = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: tabID.uuidString, backend: "Copilot"),
            server: LSPBridge.virtualServer,
            toolName: "definition",
            arguments: ["path": "../outside/Secret.swift", "line": 1, "column": 1],
            workdir: ws.path,
            policy: emptyPolicy
        )
        XCTAssertNotNil(escapeRefusal, "Sandbox tool policy must refuse out-of-workspace path fail-closed")

        let policyDeniedRefusal = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: tabID.uuidString, backend: "Copilot"),
            server: LSPBridge.virtualServer,
            toolName: "definition",
            arguments: ["path": "Inside.swift", "line": 1, "column": 1],
            workdir: ws.path,
            policy: denyDoc
        )
        XCTAssertNotNil(policyDeniedRefusal, "Explicit AgentPolicy deny rule must override sandbox allow")

        // Tilde home path must be rejected fail-closed at sandboxToolPolicyRefusal too (parity with validateFile).
        let tildeRefusal = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: tabID.uuidString, backend: "Copilot"),
            server: LSPBridge.virtualServer,
            toolName: "definition",
            arguments: ["path": "~/.ssh/id_rsa", "line": 1, "column": 1],
            workdir: ws.path,
            policy: emptyPolicy
        )
        XCTAssertNotNil(tildeRefusal, "Sandbox tool policy must reject tilde home-relative paths fail-closed")

        // Explicit AgentPolicy .ask rule and .prompt (allowActions off, unsandboxed) must NOT bypass LSPMCPHost.
        var askDoc = AgentPolicyDocument()
        askDoc.enabled = true
        askDoc.rules = [
            AgentPolicyRule(id: "ask-lsp", effect: .ask, reason: "Ask before LSP.", mcp: ["cantrip-lsp/*"]),
        ]
        host.policyOverride = askDoc
        let asked = await host.callTool(
            "symbols",
            arguments: ["path": "Inside.swift"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(asked.isError, "Explicit .ask rule must not be bypassed by LSPMCPHost")
        XCTAssertTrue(asked.text.contains("approval"))

        let promptHost = LSPMCPHost(
            lspManager: manager,
            resolveCaller: { _ in .init(workspaceRoot: ws.path, tabID: UUID(), sandboxMode: .off, approval: .ask, refusal: nil) }
        )
        promptHost.policyOverride = emptyPolicy
        let prompted = await promptHost.callTool(
            "symbols",
            arguments: ["path": "Inside.swift"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(prompted.isError, "Unapproved .prompt verdict must fail closed in LSPMCPHost")

        // Environment scrubbing: host credentials never leak into spawned LSP child processes.
        let scrubbed = LSPClient.sanitizedEnvironment(from: [
            "HOME": "/Users/tester",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            "PATH": "/tmp/evil:.:/usr/bin",
            "BW_SESSION": "secret-bw",
            "GITHUB_TOKEN": "ghp_secret",
            "OPENAI_API_KEY": "sk-secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "AWS_SECRET_ACCESS_KEY": "aws-secret",
            "CANTRIP_SECRET": "cantrip-secret",
        ])
        XCTAssertEqual(scrubbed["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer")
        XCTAssertNil(scrubbed["BW_SESSION"])
        XCTAssertNil(scrubbed["GITHUB_TOKEN"])
        XCTAssertNil(scrubbed["OPENAI_API_KEY"])
        XCTAssertNil(scrubbed["ANTHROPIC_API_KEY"])
        XCTAssertNil(scrubbed["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(scrubbed["CANTRIP_SECRET"])
        XCTAssertFalse((scrubbed["PATH"] ?? "").contains("/tmp/evil"))

        // Trusted binary lookup rejects /tmp and world-writable user directories.
        let untrustedDir = base.appendingPathComponent("world-writable-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: untrustedDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: untrustedDir.path)
        let fakeBin = untrustedDir.appendingPathComponent("pyright-langserver")
        try "#!/bin/sh\nexit 0\n".write(to: fakeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)
        XCTAssertNil(
            LSPManager.trustedExecutablePath(
                for: "pyright-langserver",
                systemDirs: [],
                userDirs: [untrustedDir.path]
            ),
            "World-writable directories must be rejected by trustedExecutablePath"
        )
    }

    // MARK: - 5b. Live Seatbelt Offline Confinement, Pool Isolation & Non-Canonical URI Matching

    func testOfflineSeatbeltConfinementPoolIsolationAndNonCanonicalURI() async throws {
        guard WorkspaceSandbox.isAvailableOnHost else {
            throw XCTSkip("macOS sandbox-exec not available")
        }
        let base = try makeTempDir(prefix: "cantrip-lsp-offline")
        defer { try? FileManager.default.removeItem(at: base) }
        let ws = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "// pkg\n".write(to: ws.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let appFile = ws.appendingPathComponent("App.swift")
        try "let x: BROKEN_TYPE = 1\n".write(to: appFile, atomically: true, encoding: .utf8)

        // Place mock LSP script inside workspace so strict Seatbelt profile can read it without loosening rules.
        let offlineScript = ws.appendingPathComponent(".offline_lsp.py")
        try """
        import json, os, socket, sys

        out = sys.stdout.buffer
        inp = sys.stdin.buffer
        def send(obj):
            body = json.dumps(obj).encode("utf-8")
            out.write(f"Content-Length: {len(body)}\\r\\n\\r\\n".encode("ascii") + body)
            out.flush()
        def read_msg():
            headers = {}
            while True:
                line = inp.readline()
                if not line: return None
                if line in (b"\\r\\n", b"\\n"): break
                if b":" in line:
                    k, v = line.decode().split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            n = int(headers.get("content-length", "0"))
            return json.loads(inp.read(n).decode()) if n > 0 else None

        while True:
            msg = read_msg()
            if msg is None: break
            m = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if m == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"capabilities": {"textDocumentSync": 1, "documentSymbolProvider": True}}})
            elif m == "textDocument/didOpen":
                uri = (params.get("textDocument") or {}).get("uri", "")
                # Publish using non-canonical /var/... form (stripping /private) to verify canonical path keying!
                non_canon = uri.replace("file:///private/var/", "file:///var/")
                net_blocked = False
                try:
                    s = socket.socket()
                    s.settimeout(1)
                    s.connect(("1.1.1.1", 443))
                    s.close()
                except OSError as e:
                    net_blocked = (e.errno == 1)  # EPERM from Seatbelt
                leak_check = "LEAKED" if os.environ.get("BW_SESSION") else "CLEAN"
                send({
                    "jsonrpc": "2.0",
                    "method": "textDocument/publishDiagnostics",
                    "params": {
                        "uri": non_canon,
                        "diagnostics": [{
                            "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
                            "severity": 1,
                            "source": "offline-probe",
                            "message": f"net_eperm={net_blocked} env={leak_check}"
                        }]
                    }
                })
            elif m == "shutdown":
                send({"jsonrpc": "2.0", "id": mid, "result": None})
            elif m == "exit":
                break
        """.write(to: offlineScript, atomically: true, encoding: .utf8)

        let manager = LSPManager(
            idleTimeout: 60,
            reapInterval: 30,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [offlineScript.path]) : nil
            }
        )
        defer { manager.shutdownAll(syncGraceSeconds: 0.3) }

        let offlineTab = UUID()
        let diags = try await manager.diagnostics(
            workspace: ws.path,
            path: "App.swift",
            waitSeconds: 3.0,
            sandboxMode: .workspaceWriteOffline,
            tabID: offlineTab
        )
        XCTAssertEqual(diags.count, 1, "Non-canonical /var/... publishDiagnostics must match canonical /private/var/... document")
        XCTAssertTrue(diags[0].message.contains("net_eperm=True"), "Offline LSP child must be kernel-denied outbound network (EPERM): \(diags[0].message)")
        XCTAssertTrue(diags[0].message.contains("env=CLEAN"), "LSP child must not inherit secret env vars")

        // Verify pool isolation: requesting .off launches a separate ServerKey instead of reusing .workspaceWriteOffline.
        _ = try await manager.diagnostics(workspace: ws.path, path: "App.swift", waitSeconds: 2.0, sandboxMode: .off)
        XCTAssertEqual(manager.liveServerCount, 2, "Sandboxed and unsandboxed LSP servers must never share a pooled ServerKey")
        let modes = Set(manager.liveServerKeys.map(\.sandboxMode))
        XCTAssertEqual(modes, [.workspaceWriteOffline, .off])
    }

    // MARK: - 6. Real MCPRelay End-to-End 4-Tool MCP & Cantrip Home Exclusion

    @MainActor
    func testCantripLSPMCPThroughRealRelayAndHomeExclusion() async throws {
        let base = try makeTempDir(prefix: "cantrip-lsp-relay")
        defer { try? FileManager.default.removeItem(at: base) }

        let ws = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "// pkg\n".write(to: ws.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "struct Calculator {\n    func add() {}\n}\nlet y: BROKEN_TYPE = 1\n".write(
            to: ws.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8
        )
        let outside = base.appendingPathComponent("outside.swift")
        try "let x = 0\n".write(to: outside, atomically: true, encoding: .utf8)

        let mockScript = try writeMockLSPServer(
            in: base,
            pidLogURL: base.appendingPathComponent("pids.txt"),
            startCountURL: base.appendingPathComponent("starts.txt"),
            outsideFileURL: outside
        )
        let manager = LSPManager(
            idleTimeout: 60,
            reapInterval: 30,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [mockScript.path]) : nil
            }
        )
        defer { manager.shutdownAll(syncGraceSeconds: 0.3) }

        let codingTabID = UUID()
        let lspHost = LSPMCPHost(
            lspManager: manager,
            resolveCaller: { hello in
                if hello.tab == codingTabID.uuidString {
                    return .init(workspaceRoot: ws.path, tabID: codingTabID, refusal: nil)
                }
                return LSPMCPHost.defaultCaller(hello)
            }
        )

        // Verify HomeMCPScope & MCPHost.refusal keep cantrip-lsp OFF in Home, Familiar, Home tasks,
        // Specialist Agents, and Cantrip views, while keeping it ON for coding Project Tabs.
        XCTAssertTrue(HomeMCPScope.defaultHomeExcludedServers.contains(LSPBridge.serverName))
        XCTAssertFalse(HomeMCPScope.isEnabled(serverName: LSPBridge.serverName, for: .homeChat))
        XCTAssertFalse(HomeMCPScope.isEnabled(serverName: LSPBridge.serverName, for: .specialistAgents))
        XCTAssertTrue(HomeMCPScope.isEnabled(serverName: LSPBridge.serverName, for: .projectTabs))

        let virtual = LSPBridge.virtualServer
        XCTAssertNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: codingTabID.uuidString, backend: "Copilot"), virtual))
        XCTAssertNotNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: ChatSession.cantripHomeID.uuidString, backend: "Copilot"), virtual))
        XCTAssertNotNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: ChatSession.familiarID.uuidString, backend: "Copilot"), virtual))
        XCTAssertNotNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: nil, backend: "Cantrip views", hostCapability: MCPHost.viewsCapabilityToken), virtual))
        XCTAssertNotNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: nil, backend: "Copilot"), virtual))

        let taskTab = UUID()
        MCPHost.taskRunTabs.insert(taskTab.uuidString.uppercased())
        defer { MCPHost.taskRunTabs.remove(taskTab.uuidString.uppercased()) }
        XCTAssertNotNil(MCPHost.refusal(.init(server: LSPBridge.serverName, tab: taskTab.uuidString, backend: "Copilot"), virtual))

        // Verify CopilotBackend post-edit gate stays off on Home/Familiar/Private/Watch/guardrail.
        XCTAssertTrue(CopilotBackend.enablesPostEditDiagnostics(allowTools: true, readOnly: false, guardrail: nil, tabID: codingTabID))
        XCTAssertFalse(CopilotBackend.enablesPostEditDiagnostics(allowTools: true, readOnly: false, guardrail: nil, tabID: ChatSession.cantripHomeID))
        XCTAssertFalse(CopilotBackend.enablesPostEditDiagnostics(allowTools: true, readOnly: false, guardrail: nil, tabID: ChatSession.familiarID))
        XCTAssertFalse(CopilotBackend.enablesPostEditDiagnostics(allowTools: true, readOnly: false, guardrail: .attended, tabID: codingTabID))
        XCTAssertFalse(CopilotBackend.enablesPostEditDiagnostics(allowTools: true, readOnly: true, guardrail: nil, tabID: codingTabID))

        // Verify MCPBackendConfig exports cantrip-lsp for coding backends and honors exclusion.
        let snap = MCPRegistry.Snapshot(servers: [])
        let copilotServers = MCPBackendConfig.copilot(snap, relay: "/r")["mcpServers"] as? [String: [String: Any]] ?? [:]
        XCTAssertEqual(copilotServers[LSPBridge.serverName]?["args"] as? [String], [LSPBridge.serverName, "--backend", "Copilot"])
        let claudeServers = MCPBackendConfig.claude(snap, tab: codingTabID, relay: "/r")["mcpServers"] as? [String: [String: Any]] ?? [:]
        XCTAssertEqual(claudeServers[LSPBridge.serverName]?["args"] as? [String], [LSPBridge.serverName, "--backend", "Claude Code", "--tab", codingTabID.uuidString])
        let excludedClaude = MCPBackendConfig.claude(snap, excluded: [LSPBridge.serverName], tab: codingTabID, relay: "/r")["mcpServers"] as? [String: Any] ?? [:]
        XCTAssertNil(excludedClaude[LSPBridge.serverName])

        // End-to-end through a real Unix-socket MCPRelay.
        let socketPath = "/tmp/cantrip-lsp-mcp-\(getpid())-\(UUID().uuidString.prefix(6)).sock"
        let relay = MCPRelay(
            environment: MCPRelay.Environment(
                server: { $0 == LSPBridge.serverName ? LSPBridge.virtualServer : nil },
                refusal: { hello, server in
                    DispatchQueue.main.sync { MainActor.assumeIsolated { MCPHost.refusal(hello, server) } }
                },
                builtIn: { hello, deliver in
                    hello.server == LSPBridge.serverName ? LSPMCPUpstream(hello: hello, host: lspHost, deliver: deliver) : nil
                }
            ),
            path: socketPath
        )
        relay.start()
        defer {
            relay.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        // Coding tab gets all 4 read-only tools and live responses.
        let client = MCPRelayClient(server: LSPBridge.serverName, tab: codingTabID, backend: "Copilot", path: socketPath)
        defer { client.close() }
        try await client.open(timeout: 5)
        let listed = try await client.listTools(timeout: 5)
        XCTAssertEqual(listed.compactMap { $0["name"] as? String }, ["definition", "references", "symbols", "diagnostics"])

        let defRes = try await client.callTool("definition", arguments: ["path": "App.swift", "line": 4, "column": 5])
        XCTAssertFalse(defRes.isError)
        XCTAssertTrue(defRes.text.contains("App.swift:1:8"))

        let diagRes = try await client.callTool("diagnostics", arguments: ["path": "App.swift", "severity": "warning"])
        XCTAssertFalse(diagRes.isError)
        XCTAssertTrue(diagRes.text.contains("BROKEN_TYPE"))

        // Home tab is refused over the real relay.
        let homeClient = MCPRelayClient(server: LSPBridge.serverName, tab: ChatSession.cantripHomeID, backend: "Copilot", path: socketPath)
        defer { homeClient.close() }
        do {
            try await homeClient.open(timeout: 5)
            XCTFail("Cantrip Home must be refused cantrip-lsp over MCPRelay")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Home") || error.localizedDescription.contains("switched off"))
        }
    }

    // MARK: - 7. Diagnostic Compaction & Post-Edit Hook Pipeline

    func testDiagnosticCompactionAndPostEditHookPipeline() async throws {
        // Compaction: dedupes, sorts error before warning, caps count/chars, redacts secrets, nil when clean.
        let sample: [LSPDiagnostic] = [
            .init(relativePath: "B.swift", absolutePath: "/ws/B.swift", line: 9, column: 1, severity: .hint, code: nil, source: "s", message: "hint"),
            .init(relativePath: "A.swift", absolutePath: "/ws/A.swift", line: 10, column: 2, severity: .warning, code: "W1", source: "swift", message: "unused variable"),
            .init(relativePath: "A.swift", absolutePath: "/ws/A.swift", line: 4, column: 5, severity: .error, code: "E1", source: "swift", message: "leaked token ghp_1234567890abcdef1234567890"),
            .init(relativePath: "A.swift", absolutePath: "/ws/A.swift", line: 4, column: 5, severity: .error, code: "E1", source: "swift", message: "leaked token ghp_1234567890abcdef1234567890"),
        ]
        let compacted = try XCTUnwrap(LSPDiagnosticCompactor.compact(sample, options: LSPDiagnosticCompactor.postEditOptions))
        XCTAssertTrue(compacted.hasPrefix("1 error, 1 warning:"))
        XCTAssertFalse(compacted.contains("hint"), "Post-edit compaction must drop info/hint noise")
        XCTAssertFalse(compacted.contains("ghp_1234567890abcdef"), "Secrets must be redacted")
        XCTAssertTrue(compacted.contains("[REDACTED]"))
        let errIdx = try XCTUnwrap(compacted.range(of: "A.swift:4:5 error:")?.lowerBound)
        let warnIdx = try XCTUnwrap(compacted.range(of: "A.swift:10:2 warning:")?.lowerBound)
        XCTAssertLessThan(errIdx, warnIdx, "Errors must sort before warnings")
        XCTAssertNil(LSPDiagnosticCompactor.compact([sample[0]], options: LSPDiagnosticCompactor.postEditOptions), "Hints-only must compact to nil in post-edit mode")
        XCTAssertEqual(LSPDiagnosticCompactor.compact([], options: LSPDiagnosticCompactor.toolOptions), "No diagnostics.")

        // Patch & shell path extraction.
        let patchPaths = LSPPostEditDiagnostics.extractEditedPaths(
            tool: "apply_patch",
            arguments: ["patch": "*** Begin Patch\n*** Update File: Sources/Foo.swift\n*** Add File: Sources/Bar.swift\n"]
        )
        XCTAssertEqual(patchPaths, ["Sources/Foo.swift", "Sources/Bar.swift"])
        XCTAssertEqual(
            LSPPostEditDiagnostics.extractShellModifiedSourcePaths(command: "cat <<EOF > Sources/App.swift"),
            ["Sources/App.swift"]
        )
        XCTAssertTrue(LSPPostEditDiagnostics.extractShellModifiedSourcePaths(command: "cat Sources/App.swift").isEmpty)

        // Post-edit CantripHookEngine integration.
        let base = try makeTempDir(prefix: "cantrip-lsp-hook")
        defer { try? FileManager.default.removeItem(at: base) }
        let ws = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "// pkg\n".write(to: ws.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let brokenFile = ws.appendingPathComponent("Broken.swift")
        try "let v: BROKEN_TYPE = 1\n// HINT_NOTE\n".write(to: brokenFile, atomically: true, encoding: .utf8)
        let outside = base.appendingPathComponent("out.swift")
        try "let o = 1\n".write(to: outside, atomically: true, encoding: .utf8)

        let mockScript = try writeMockLSPServer(
            in: base,
            pidLogURL: base.appendingPathComponent("pids.txt"),
            startCountURL: base.appendingPathComponent("starts.txt"),
            outsideFileURL: outside
        )
        let manager = LSPManager(
            idleTimeout: 60,
            reapInterval: 30,
            resolveLaunch: { kind in
                kind == .sourcekit ? .init(executable: "/usr/bin/python3", arguments: [mockScript.path]) : nil
            }
        )
        defer { manager.shutdownAll(syncGraceSeconds: 0.3) }

        let store = CantripHooksStore(
            globalFileURL: base.appendingPathComponent("hooks.json"),
            trustFileURL: base.appendingPathComponent("trusted.json"),
            logFileURL: base.appendingPathComponent("audit.jsonl")
        )
        let engine = CantripHookEngine(store: store)
        engine.lspManager = manager
        engine.lspDiagnostics = LSPPostEditDiagnostics(cacheTTL: 5.0)

        // Home tab must NOT trigger post-edit LSP diagnostics or spawn any server.
        let homeFeedback = await engine.runPostToolUseAsync(
            context: CantripHookContext(workdir: ws.path, backend: "Copilot", tabKind: "home"),
            tool: "edit",
            command: nil,
            files: ["Broken.swift"],
            exitCode: 0,
            summary: nil
        )
        XCTAssertNil(homeFeedback)
        XCTAssertEqual(manager.liveServerCount, 0)

        // AgentPolicyGate .deny, .ask, and .prompt must all block automatic post-edit LSP launch (zero spawned servers).
        let collector = LSPPostEditDiagnostics(cacheTTL: 0.01)
        var denyDoc = AgentPolicyDocument()
        denyDoc.enabled = true
        denyDoc.rules = [AgentPolicyRule(id: "deny-lsp", effect: .deny, reason: "Denied.", mcp: ["cantrip-lsp/*"])]
        let postDenied = await collector.collect(
            workspace: ws.path, tabKind: "regular", tool: "edit", files: ["Broken.swift"],
            approval: .automatic, policy: denyDoc, manager: manager
        )
        XCTAssertNil(postDenied)
        XCTAssertEqual(manager.liveServerCount, 0, "Denied policy must not launch LSP in post-edit path")

        var askDoc = AgentPolicyDocument()
        askDoc.enabled = true
        askDoc.rules = [AgentPolicyRule(id: "ask-lsp", effect: .ask, reason: "Ask.", mcp: ["cantrip-lsp/*"])]
        let postAsked = await collector.collect(
            workspace: ws.path, tabKind: "regular", tool: "edit", files: ["Broken.swift"],
            approval: .automatic, policy: askDoc, manager: manager
        )
        XCTAssertNil(postAsked)
        XCTAssertEqual(manager.liveServerCount, 0, "Ask policy must not launch LSP in post-edit path")

        let postPrompted = await collector.collect(
            workspace: ws.path, tabKind: "regular", tool: "edit", files: ["Broken.swift"],
            approval: .ask, policy: AgentPolicyDocument(), manager: manager
        )
        XCTAssertNil(postPrompted)
        XCTAssertEqual(manager.liveServerCount, 0, "Unapproved prompt verdict must not launch LSP in post-edit path")

        // Path-level read-deny rule must block BOTH MCP calls AND automatic post-edit diagnostics
        // BEFORE reading/hashing the file or launching any LSP server (verify via chmod 000 canary + liveServerCount == 0).
        let protectedFile = ws.appendingPathComponent("ProtectedSecret.swift")
        try "let secret: BROKEN_TYPE = 1\n".write(to: protectedFile, atomically: true, encoding: .utf8)
        let canonicalProtected = try WorkspaceSandbox.canonicalRealPath(protectedFile.path, requireExisting: true)
        var readDenyDoc = AgentPolicyDocument()
        readDenyDoc.enabled = true
        readDenyDoc.rules = [
            AgentPolicyRule(
                id: "deny-secret-read",
                effect: .deny,
                reason: "Protected file may not be read.",
                paths: [canonicalProtected],
                access: .read
            ),
        ]
        // MCP tool call must refuse the read-denied path.
        let pathDenyHost = LSPMCPHost(
            lspManager: manager,
            resolveCaller: { _ in .init(workspaceRoot: ws.path, tabID: UUID(), sandboxMode: .off, approval: .automatic, refusal: nil) }
        )
        pathDenyHost.policyOverride = readDenyDoc
        let mcpReadDenied = await pathDenyHost.callTool(
            "diagnostics",
            arguments: ["path": "ProtectedSecret.swift"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(mcpReadDenied.isError, "Read-deny path rule must block cantrip-lsp MCP call")
        XCTAssertTrue(mcpReadDenied.text.contains("deny-secret-read") || mcpReadDenied.text.contains("Protected file"))
        XCTAssertEqual(manager.liveServerCount, 0)

        // Post-edit collector must also refuse BEFORE reading/hashing (prove zero file reads AND zero server launches).
        final class ReadCounter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
        }
        let readCounter = ReadCounter()
        let trackedCollector = LSPPostEditDiagnostics(cacheTTL: 0.01) { path in
            readCounter.lock.withLock { readCounter.count += 1 }
            return try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
        }
        let postReadDenied = await trackedCollector.collect(
            workspace: ws.path, tabKind: "regular", tool: "edit", files: ["ProtectedSecret.swift"],
            approval: .automatic, policy: readDenyDoc, manager: manager
        )
        XCTAssertNil(postReadDenied)
        XCTAssertEqual(readCounter.lock.withLock { readCounter.count }, 0, "Policy refusal must happen before reading/hashing file bytes")
        XCTAssertEqual(manager.liveServerCount, 0, "Read-deny path rule must block post-edit LSP launch")

        // Recursive project-root protection: requesting an ALLOWED sibling file or pathless workspace
        // symbols/diagnostics in a workspace containing a read-denied sibling must ALSO refuse fail-closed
        // so the LSP process never launches with OS read access to ProtectedSecret.swift.
        let allowedSibling = await pathDenyHost.callTool(
            "symbols",
            arguments: ["path": "Broken.swift"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(allowedSibling.isError, "Allowed sibling request must fail closed when workspace contains a read-denied sibling")
        XCTAssertTrue(allowedSibling.text.contains("deny-secret-read"))
        let pathlessWorkspaceQuery = await pathDenyHost.callTool(
            "symbols",
            arguments: ["query": "Calc"],
            hello: MCPRelay.Hello(server: LSPBridge.serverName, tab: UUID().uuidString, backend: "Copilot")
        )
        XCTAssertTrue(pathlessWorkspaceQuery.isError, "Pathless workspace/symbol must fail closed when workspace contains a read-denied file")
        let allowedSiblingPostEdit = await trackedCollector.collect(
            workspace: ws.path, tabKind: "regular", tool: "edit", files: ["Broken.swift"],
            approval: .automatic, policy: readDenyDoc, manager: manager
        )
        XCTAssertNil(allowedSiblingPostEdit)
        XCTAssertEqual(readCounter.lock.withLock { readCounter.count }, 0)
        XCTAssertEqual(manager.liveServerCount, 0, "Zero LSP servers may launch in a workspace overlapping a read-deny rule")

        // Ensure automatic post-edit test runs with explicit allowActions enabled for this coding tab.
        let savedAllowActions = await MainActor.run { () -> Bool in
            let prev = AppSettings.shared.allowActions
            AppSettings.shared.allowActions = true
            return prev
        }
        addTeardownBlock {
            await MainActor.run { AppSettings.shared.allowActions = savedAllowActions }
        }

        // Coding child tab gets compact post-edit LSP error feedback (excluding hint noise).
        let childFeedback = await engine.runPostToolUseAsync(
            context: CantripHookContext(workdir: ws.path, backend: "Copilot", tabKind: "child"),
            tool: "edit",
            command: nil,
            files: ["Broken.swift"],
            exitCode: 0,
            summary: nil
        )
        let rendered = try XCTUnwrap(childFeedback)
        XCTAssertTrue(rendered.contains("[Cantrip LSP]"))
        XCTAssertTrue(rendered.contains("Broken.swift:1:5 error:"))
        XCTAssertTrue(rendered.contains("BROKEN_TYPE"))
        XCTAssertFalse(rendered.contains("Stylistic hint"))

        // Fixing the file yields nil feedback (zero prompt token noise).
        try "let v: Int = 1\n".write(to: brokenFile, atomically: true, encoding: .utf8)
        let cleanFeedback = await engine.runPostToolUseAsync(
            context: CantripHookContext(workdir: ws.path, backend: "Copilot", tabKind: "regular"),
            tool: "edit",
            command: nil,
            files: ["Broken.swift"],
            exitCode: 0,
            summary: nil
        )
        XCTAssertNil(cleanFeedback)
    }

    // MARK: - 8. Live Host clangd Smoke Test (When Installed)

    func testRealClangdSmokeAndCleanReapIfInstalled() async throws {
        guard let clangd = ToolLocator.shared.path(for: "clangd") else {
            throw XCTSkip("clangd is not installed on this host")
        }
        let base = try makeTempDir(prefix: "cantrip-lsp-clangd")
        defer { try? FileManager.default.removeItem(at: base) }
        let ws = base.appendingPathComponent("cpp-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "-std=c++17\n".write(to: ws.appendingPathComponent("compile_flags.txt"), atomically: true, encoding: .utf8)
        try """
        int add(int a, int b) { return a + b; }
        int main() { return add(1, UNDEFINED_SYMBOL_42); }
        """.write(to: ws.appendingPathComponent("main.cpp"), atomically: true, encoding: .utf8)

        let manager = LSPManager(
            idleTimeout: 30,
            reapInterval: 10,
            resolveLaunch: { kind in
                kind == .clangd ? .init(executable: clangd, arguments: kind.defaultArguments) : nil
            }
        )
        let symbols = try await manager.symbols(workspace: ws.path, path: "main.cpp")
        XCTAssertTrue(symbols.contains { $0.name == "add" || $0.name == "main" }, "Real clangd should return document symbols: \(symbols)")

        let postEdit = await manager.postEditDiagnostics(workspace: ws.path, modifiedPaths: ["main.cpp"], waitSeconds: 4.0)
        XCTAssertNotNil(postEdit, "Real clangd should surface undefined identifier error")
        XCTAssertTrue(postEdit?.contains("UNDEFINED_SYMBOL_42") == true, "Expected real clangd error: \(postEdit ?? "nil")")

        let pid = try XCTUnwrap(manager.livePIDs.first)
        manager.shutdownAll(syncGraceSeconds: 0.4)
        XCTAssertEqual(manager.liveServerCount, 0)
        XCTAssertFalse(isProcessAlive(pid), "Real clangd process must be cleanly reaped on shutdownAll")
    }
}
