import Foundation

// MARK: - CLI (`cantrip sandbox status|profile|test|set`)

extension CantripCLI {
    static let sandboxUsage = """
    Usage:
      cantrip sandbox status [--tab TAB_ID] [--json]
      cantrip sandbox profile TAB_ID [--mode workspace-write|workspace-write-offline] [--json]
      cantrip sandbox test [--dir PATH] [--mode workspace-write|workspace-write-offline] [--json]
      cantrip sandbox set TAB_ID off|workspace-write|workspace-write-offline|inherit [--json]
    """

    static func sandbox(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased() ?? "status"
        if first == "help" || first == "--help" || first == "-h" {
            print(sandboxUsage)
            return 0
        }
        let rest = arguments.first == nil ? [] : Array(arguments.dropFirst())
        let json = rest.contains("--json")

        switch first {
        case "test":
            var dir: String?
            var mode: WorkspaceSandboxMode = .workspaceWriteOffline
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--dir":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--dir requires a directory path.", code: 2) }
                    dir = rest[idx]
                case "--mode":
                    idx += 1
                    guard idx < rest.count, let parsed = WorkspaceSandboxMode(rawValue: rest[idx]), parsed.isActive else {
                        throw Failure(message: "--mode must be workspace-write or workspace-write-offline.", code: 2)
                    }
                    mode = parsed
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(sandboxUsage)", code: 2)
                }
                idx += 1
            }
            let report = WorkspaceSandbox.runSelfTest(workspace: dir, mode: mode)
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            } else {
                print("Seatbelt sandbox self-test (\(report.mode.rawValue)) — \(report.passed ? "PASS" : "FAIL") in \(report.durationMS)ms")
                for check in report.checks {
                    let glyph = check.passed ? "PASS" : "FAIL"
                    print("  [\(glyph)] \(check.label): expected \(check.expectedOutcome), got \(check.actualOutcome)")
                }
            }
            return report.passed ? 0 : 1

        case "status":
            var tabID: String?
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--tab":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--tab requires a tab ID.", code: 2) }
                    tabID = rest[idx]
                case "--json":
                    break
                default:
                    if tabID == nil, !rest[idx].hasPrefix("--") {
                        tabID = rest[idx]
                    } else {
                        throw Failure(message: "Unknown option \(rest[idx]).\n\(sandboxUsage)", code: 2)
                    }
                }
                idx += 1
            }
            var payload: [String: Any] = ["command": "sandbox", "action": "status"]
            if let tabID { payload["tab"] = tabID }
            let reply = try request(payload)
            if let error = reply["error"] as? String { throw Failure(message: error) }
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        case "profile":
            var tabID: String?
            var mode: String?
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--mode":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--mode requires workspace-write or workspace-write-offline.", code: 2) }
                    mode = rest[idx]
                case "--json":
                    break
                default:
                    if tabID == nil, !rest[idx].hasPrefix("--") {
                        tabID = rest[idx]
                    } else {
                        throw Failure(message: "Unknown option \(rest[idx]).\n\(sandboxUsage)", code: 2)
                    }
                }
                idx += 1
            }
            guard let tabID else {
                throw Failure(message: "sandbox profile requires TAB_ID.\n\(sandboxUsage)", code: 2)
            }
            var payload: [String: Any] = ["command": "sandbox", "action": "profile", "tab": tabID]
            if let mode { payload["mode"] = mode }
            let reply = try request(payload)
            if let error = reply["error"] as? String { throw Failure(message: error) }
            if json { printJSON(reply) } else { print(reply["sbpl"] as? String ?? reply["text"] as? String ?? "") }
            return 0

        case "set":
            let positional = rest.filter { $0 != "--json" }
            guard positional.count == 2 else {
                throw Failure(message: "sandbox set requires TAB_ID and off|workspace-write|workspace-write-offline|inherit.\n\(sandboxUsage)", code: 2)
            }
            let payload: [String: Any] = [
                "command": "sandbox",
                "action": "set",
                "tab": positional[0],
                "mode": positional[1],
            ]
            let reply = try request(payload)
            if let error = reply["error"] as? String { throw Failure(message: error) }
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        default:
            throw Failure(message: "Unknown sandbox action \(first).\n\(sandboxUsage)", code: 2)
        }
    }
}

// MARK: - HostControl IPC Handler

extension HostControl {
    func handleSandbox(_ request: [String: Any], manager: SessionManager) -> [String: Any] {
        let action = (request["action"] as? String ?? "status").lowercased()
        let policy = AgentPolicyGate.store.current()

        func findTab(_ raw: String) -> ChatSession? {
            let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return nil }
            return manager.sessions.first {
                $0.id.uuidString.lowercased() == needle || $0.id.uuidString.lowercased().hasPrefix(needle)
            }
        }

        switch action {
        case "effective-mode":
            let rawPath = (request["path"] as? String) ?? FileManager.default.currentDirectoryPath
            let verifiedCaller = request["_verifiedCaller"] as? String
            if verifiedCaller == "unverified" {
                return [
                    "mode": WorkspaceSandboxMode.workspaceWriteOffline.rawValue,
                    "source": "unverified-fail-closed"
                ]
            }
            let callerTabID = verifiedCaller.flatMap(UUID.init)
            let parentID = callerTabID.flatMap { ChildTabStore.shared.record($0)?.parentID }
            let engine = TieredGatesEngine()
            let mode = engine.effectiveSandboxMode(for: rawPath, tabID: callerTabID, parentTabID: parentID)
            var out: [String: Any] = ["mode": mode.rawValue]
            if let callerTabID { out["tabID"] = callerTabID.uuidString }
            if let parentID { out["parentTabID"] = parentID.uuidString }
            return out

        case "status":
            if let rawTab = request["tab"] as? String {
                guard let session = findTab(rawTab) else {
                    return ["error": "No open tab matches \(rawTab)."]
                }
                let snap = sandboxTabPayload(session)
                let mode = session.effectiveSandboxMode
                let verified = session.sandboxVerifiedActive ? "verified" : (mode.isActive ? "armed (verifies on launch)" : "inactive")
                let text = "\(session.title) (\(session.id.uuidString.prefix(8))): mode=\(mode.rawValue) (\(verified)), violations=\(session.sandboxViolations.count)"
                return ["tab": snap, "available": WorkspaceSandbox.isAvailableOnHost, "text": text]
            }
            let tabs = manager.sessions.map(sandboxTabPayload)
            let projectDefaults = policy.projects.compactMap { project -> [String: Any]? in
                guard let mode = project.sandboxMode else { return nil }
                return ["path": project.path, "mode": mode.rawValue]
            }
            var lines = [
                "Seatbelt (/usr/bin/sandbox-exec): \(WorkspaceSandbox.isAvailableOnHost ? "available" : "unavailable")",
                "Project defaults: \(projectDefaults.count)"
            ]
            for proj in projectDefaults {
                lines.append("  \(proj["path"] as? String ?? "") -> \(proj["mode"] as? String ?? "")")
            }
            lines.append("Open tabs (\(tabs.count)):")
            for session in manager.sessions {
                let res = session.effectiveSandboxResolution
                let source = res.inheritedFromProject ? "project" : (res.tabOverride != nil ? "tab" : "default")
                let state = session.sandboxVerifiedActive ? "verified" : (res.effectiveMode.isActive ? "armed" : "off")
                lines.append("  \(session.id.uuidString.prefix(8))  \(res.effectiveMode.rawValue.padding(toLength: 23, withPad: " ", startingAt: 0)) \(state.padding(toLength: 8, withPad: " ", startingAt: 0)) (\(source))  \(session.title)")
            }
            return [
                "available": WorkspaceSandbox.isAvailableOnHost,
                "sandboxExecPath": WorkspaceSandbox.sandboxExecPath,
                "projectDefaults": projectDefaults,
                "tabs": tabs,
                "text": lines.joined(separator: "\n")
            ]

        case "profile":
            guard let rawTab = request["tab"] as? String, let session = findTab(rawTab) else {
                return ["error": "No open tab matches \(request["tab"] as? String ?? "")."]
            }
            let requestedMode: WorkspaceSandboxMode
            if let rawMode = request["mode"] as? String {
                guard let parsed = WorkspaceSandboxMode(rawValue: rawMode), parsed.isActive else {
                    return ["error": "--mode must be workspace-write or workspace-write-offline."]
                }
                requestedMode = parsed
            } else {
                requestedMode = session.effectiveSandboxMode.isActive ? session.effectiveSandboxMode : .workspaceWrite
            }
            do {
                let profile = try WorkspaceSandbox.generateProfile(
                    mode: requestedMode,
                    workspace: session.workdir,
                    tabID: session.id,
                    backend: requestedMode.isOffline ? nil : session.effectiveBackendKind,
                    includeBuildCaches: true
                )
                return [
                    "tabID": session.id.uuidString,
                    "mode": profile.mode.rawValue,
                    "workspace": profile.workspaceRealPath,
                    "privateTempDir": profile.privateTempDir,
                    "writableRoots": profile.writableRoots,
                    "gitWorktreeGrants": profile.gitWorktreeGrants,
                    "sha256": profile.sha256,
                    "sbpl": profile.sbpl,
                    "text": profile.sbpl
                ]
            } catch {
                return ["error": error.localizedDescription]
            }

        case "set":
            guard let rawTab = request["tab"] as? String, let session = findTab(rawTab) else {
                return ["error": "No open tab matches \(request["tab"] as? String ?? "")."]
            }
            let rawMode = (request["mode"] as? String ?? "").lowercased()
            let override: WorkspaceSandboxMode?
            if rawMode == "inherit" || rawMode == "default" {
                override = nil
            } else if let parsed = WorkspaceSandboxMode(rawValue: rawMode) {
                override = parsed
            } else {
                return ["error": "Mode must be off, workspace-write, workspace-write-offline, or inherit."]
            }
            do {
                try session.setSandboxMode(override)
                let res = session.effectiveSandboxResolution
                return [
                    "tab": sandboxTabPayload(session),
                    "text": "\(session.title): sandbox set to \(override?.rawValue ?? "inherit") (effective: \(res.effectiveMode.rawValue))"
                ]
            } catch {
                return ["error": error.localizedDescription]
            }

        default:
            return ["error": "Unknown sandbox action \(action)."]
        }
    }

    private func sandboxTabPayload(_ session: ChatSession) -> [String: Any] {
        let res = session.effectiveSandboxResolution
        var payload: [String: Any] = [
            "id": session.id.uuidString,
            "title": session.title,
            "workdir": session.workdir,
            "effectiveMode": res.effectiveMode.rawValue,
            "inheritedFromProject": res.inheritedFromProject,
            "verified": session.sandboxVerifiedActive,
            "violationCount": session.sandboxViolations.count,
        ]
        if let override = res.tabOverride { payload["tabOverride"] = override.rawValue }
        if let projectDefault = res.projectDefault { payload["projectDefault"] = projectDefault.rawValue }
        if let projectPath = res.projectPath { payload["projectPath"] = projectPath }
        return payload
    }
}
