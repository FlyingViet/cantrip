import Foundation

/// Wire snapshot returned by `GET/POST /api/v1/hooks` for Launcher, the Mac's Home window,
/// Windows/Electron Gateway, Cantrip Agent iOS/Duo, and Familiar iOS/Duo.
struct CantripHooksRemoteSnapshot: Codable, Equatable, Sendable {
    struct HookRow: Codable, Equatable, Identifiable, Sendable {
        var id: String { "\(scope.rawValue):\(repoPath ?? ""):\(hook.id)" }
        let hookID: String
        let name: String
        let description: String?
        let enabled: Bool
        let scope: CantripHookScope
        let repoPath: String?
        let repoName: String?
        let events: [String]
        let action: String
        let onError: String
        let timeoutSeconds: Int
        let async: Bool
        let summary: String
        let hook: CantripHookDefinition

        private enum CodingKeys: String, CodingKey {
            case hookID, name, description, enabled, scope, repoPath, repoName, events, action, onError, timeoutSeconds, async, summary
        }

        init(hook: CantripHookDefinition, scope: CantripHookScope, repoPath: String? = nil, enabledOverride: Bool? = nil) {
            self.hook = hook
            self.hookID = hook.id
            self.name = hook.name
            self.description = hook.description
            self.enabled = enabledOverride ?? hook.enabled
            self.scope = scope
            self.repoPath = repoPath
            self.repoName = repoPath.map { URL(fileURLWithPath: $0).lastPathComponent }
            self.events = hook.events.map(\.rawValue)
            self.action = hook.action.rawValue
            let primaryEvent = hook.events.first ?? .preToolUse
            self.onError = hook.effectiveOnError(for: primaryEvent).rawValue
            self.timeoutSeconds = hook.effectiveTimeout(for: primaryEvent)
            self.async = hook.isAsync(for: primaryEvent)
            self.summary = Self.buildSummary(hook)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hookID = try c.decode(String.self, forKey: .hookID)
            name = try c.decode(String.self, forKey: .name)
            description = try c.decodeIfPresent(String.self, forKey: .description)
            enabled = try c.decode(Bool.self, forKey: .enabled)
            scope = try c.decode(CantripHookScope.self, forKey: .scope)
            repoPath = try c.decodeIfPresent(String.self, forKey: .repoPath)
            repoName = try c.decodeIfPresent(String.self, forKey: .repoName)
            events = try c.decode([String].self, forKey: .events)
            action = try c.decode(String.self, forKey: .action)
            onError = try c.decode(String.self, forKey: .onError)
            timeoutSeconds = try c.decode(Int.self, forKey: .timeoutSeconds)
            async = try c.decode(Bool.self, forKey: .async)
            summary = try c.decode(String.self, forKey: .summary)
            hook = CantripHookDefinition(
                id: hookID,
                name: name,
                description: description,
                enabled: enabled,
                events: events.compactMap(CantripHookEvent.init(rawValue:)),
                action: CantripHookActionKind(rawValue: action) ?? .command
            )
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(hookID, forKey: .hookID)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(scope, forKey: .scope)
            try c.encodeIfPresent(repoPath, forKey: .repoPath)
            try c.encodeIfPresent(repoName, forKey: .repoName)
            try c.encode(events, forKey: .events)
            try c.encode(action, forKey: .action)
            try c.encode(onError, forKey: .onError)
            try c.encode(timeoutSeconds, forKey: .timeoutSeconds)
            try c.encode(async, forKey: .async)
            try c.encode(summary, forKey: .summary)
        }

        private static func buildSummary(_ hook: CantripHookDefinition) -> String {
            var parts: [String] = []
            if let patterns = hook.matcher?.commandPatterns, !patterns.isEmpty {
                parts.append("cmd: \(patterns.prefix(2).joined(separator: ", "))")
            }
            if let tools = hook.matcher?.tools, !tools.isEmpty {
                parts.append("tools: \(tools.prefix(2).joined(separator: ", "))")
            }
            if let backends = hook.matcher?.backends, !backends.isEmpty {
                parts.append("backends: \(backends.joined(separator: ", "))")
            }
            if let cmd = hook.command, !cmd.isEmpty {
                parts.append(URL(fileURLWithPath: cmd).lastPathComponent)
            } else if let url = hook.url, !url.isEmpty {
                parts.append(URL(string: url)?.host ?? "webhook")
            } else if hook.action == .inject {
                parts.append("context inject")
            }
            return parts.joined(separator: " · ")
        }
    }

    let revision: String
    let enabled: Bool
    let file: String
    let loadError: String?
    let hooks: [HookRow]
    let trustedRepos: [CantripHookRepoTrust]
    let pendingRepoTrusts: [CantripPendingRepoHookTrust]
    let logs: [CantripHookFireRecord]
    let testResult: CantripHookEngine.DryRunResult?
}

enum CantripHooksRemote {
    static func snapshot(
        engine: CantripHookEngine = .shared,
        discoverWorkdirs: [String] = [],
        testResult: CantripHookEngine.DryRunResult? = nil
    ) -> CantripHooksRemoteSnapshot {
        let store = engine.store
        for dir in discoverWorkdirs where !dir.isEmpty {
            _ = store.inspectRepoHooks(forWorkdir: dir)
        }
        let doc = store.currentGlobal()
        var rows: [CantripHooksRemoteSnapshot.HookRow] = doc.hooks.map {
            .init(hook: $0, scope: .global)
        }
        let trusted = store.trustedRepos()
        for entry in trusted {
            if case .trusted(let root, let repoDoc, _, let disabledIDs) = store.inspectRepoHooks(forWorkdir: entry.repoPath) {
                for hook in repoDoc.hooks {
                    rows.append(.init(
                        hook: hook,
                        scope: .repo,
                        repoPath: root,
                        enabledOverride: repoDoc.enabled && hook.enabled && !disabledIDs.contains(hook.id)
                    ))
                }
            }
        }
        let pending = store.pendingRepoTrusts()
        let logs = store.recentLogs(limit: 60)
        let revInput = "\(doc.revision)|\(doc.enabled)|\(rows.count)|\(trusted.map(\.approvedSHA256).joined())|\(pending.map(\.currentSHA256).joined())|\(logs.first?.id.uuidString ?? "none")|\(logs.count)"
        let rev = String(format: "%08x", Data(revInput.utf8).reduce(into: UInt32(2_166_136_261)) {
            $0 = ($0 ^ UInt32($1)) &* 16_777_619
        })
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let displayFile = store.globalFileURL.path.replacingOccurrences(of: homePath, with: "~")
        return CantripHooksRemoteSnapshot(
            revision: rev,
            enabled: doc.enabled,
            file: displayFile,
            loadError: store.loadError,
            hooks: rows,
            trustedRepos: trusted,
            pendingRepoTrusts: pending,
            logs: logs,
            testResult: testResult
        )
    }

    static func apply(
        _ json: [String: Any],
        engine: CantripHookEngine = .shared,
        discoverWorkdirs: [String] = [],
        source: String = "Remote"
    ) throws -> CantripHooksRemoteSnapshot {
        let store = engine.store
        if let enabled = json["enabled"] as? Bool {
            _ = try store.saveGlobal { $0.enabled = enabled }
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        if let toggle = json["setHookEnabled"] as? [String: Any],
           let id = toggle["id"] as? String,
           let enabled = toggle["enabled"] as? Bool {
            if let repoPath = toggle["repoPath"] as? String, !repoPath.isEmpty {
                _ = try store.setRepoHookEnabled(repoPath: repoPath, hookID: id, enabled: enabled)
            } else {
                _ = try store.setGlobalHookEnabled(id: id, enabled: enabled)
            }
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        if let trust = json["trustRepo"] as? [String: Any],
           let repoPath = trust["repoPath"] as? String {
            guard let expected = trust["sha256"] as? String,
                  expected.count == 64,
                  expected.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) else {
                throw CantripHomeError(400, "trustRepo requires the 64-character SHA-256 fingerprint you inspected.")
            }
            _ = try store.approveRepoTrust(repoPath: repoPath, expectedSHA256: expected.lowercased(), approvedBy: source)
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        if let revoke = json["revokeRepo"] as? [String: Any],
           let repoPath = revoke["repoPath"] as? String {
            try store.revokeRepoTrust(repoPath: repoPath)
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        if let test = json["testHook"] as? [String: Any],
           let id = test["id"] as? String {
            let rawEvent = (test["event"] as? String) ?? CantripHookEvent.preToolUse.rawValue
            guard let event = CantripHookEvent(rawValue: rawEvent) else {
                throw CantripHomeError(400, "Unknown hook event '\(rawEvent)'.")
            }
            let workdir = (test["workdir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedWorkdir = (workdir?.isEmpty == false ? workdir! : FileManager.default.homeDirectoryForCurrentUser.path)
            let result = try engine.dryRunTest(
                hookID: id,
                event: event,
                workdir: resolvedWorkdir,
                backend: (test["backend"] as? String) ?? "copilot",
                tabKind: (test["tabKind"] as? String) ?? "regular",
                tool: test["tool"] as? String,
                command: test["command"] as? String
            )
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs, testResult: result)
        }
        if json["clearLogs"] as? Bool == true {
            store.clearLogs()
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        if json["reload"] as? Bool == true {
            _ = store.reload()
            return snapshot(engine: engine, discoverWorkdirs: discoverWorkdirs)
        }
        throw CantripHomeError(400, "Send enabled, setHookEnabled, trustRepo, revokeRepo, testHook, clearLogs, or reload.")
    }
}
