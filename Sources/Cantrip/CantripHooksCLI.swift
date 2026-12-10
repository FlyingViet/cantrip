import Foundation

/// CLI interface for `cantrip hooks list|test|trust|enable|disable|logs|help`.
/// Works both directly against the local store (offline) and over the host socket when live.
extension CantripCLI {
    static func hooks(_ args: [String]) throws -> Int32 {
        let jsonOutput = args.contains("--json")
        let filtered = args.filter { $0 != "--json" }
        let action = filtered.first?.lowercased() ?? "list"
        let rest = Array(filtered.dropFirst())

        if action == "help" || action == "-h" || action == "--help" {
            print("""
            Usage:
              cantrip hooks list [--repo PATH] [--json]
              cantrip hooks test <hook-id> [--event PreToolUse] [--tool shell] [--command "..."]
                                 [--backend copilot] [--tab-kind regular] [--workdir PATH] [--json]
              cantrip hooks trust <repo-path> [--revoke] [--json]
              cantrip hooks enable <hook-id> [--repo PATH] [--json]
              cantrip hooks disable <hook-id> [--repo PATH] [--json]
              cantrip hooks logs [--limit N] [--hook ID] [--clear] [--json]
            """)
            return 0
        }

        let env = ProcessInfo.processInfo.environment
        let isAgentInvocation = (env["CANTRIP_TAB_ID"]?.isEmpty == false) || (env["CANTRIP_HOOK"] == "1")
        if isAgentInvocation,
           ["trust", "enable", "disable"].contains(action) || (action == "logs" && rest.contains("--clear")) {
            throw Failure(message: "Refused: agent tabs cannot self-approve, toggle, or clear Cantrip Hooks. Ask the user to run `cantrip hooks \(action)` or approve in Settings.")
        }

        let engine = CantripHookEngine.shared
        let store = engine.store
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        switch action {
        case "list":
            var discover: [String] = [FileManager.default.currentDirectoryPath]
            if let idx = rest.firstIndex(of: "--repo"), idx + 1 < rest.count {
                discover.append(rest[idx + 1])
            }
            let snap = CantripHooksRemote.snapshot(engine: engine, discoverWorkdirs: discover)
            if jsonOutput {
                print(String(decoding: try encoder.encode(snap), as: UTF8.self))
                return 0
            }
            print("Cantrip Hooks: \(snap.enabled ? "enabled" : "disabled") (\(snap.file))")
            if let err = snap.loadError { print("Load error: \(err)") }
            if snap.hooks.isEmpty {
                print("  (no hooks configured)")
            } else {
                for row in snap.hooks {
                    let state = row.enabled ? "on " : "off"
                    let scope = row.scope == .global ? "global" : "repo:\(row.repoName ?? "")"
                    print("  [\(state)] \(row.hookID)  [\(scope)]  \(row.events.joined(separator: ",")) · \(row.action) · \(row.onError) (\(row.timeoutSeconds)s)")
                }
            }
            if !snap.pendingRepoTrusts.isEmpty {
                print("\nPending repo hook approvals (fail-closed until trusted):")
                for p in snap.pendingRepoTrusts {
                    print("  ! \(p.repoPath)  sha256:\(p.currentSHA256.prefix(12))  hooks:\(p.hookIDs.joined(separator: ","))")
                    print("    Approve: cantrip hooks trust \"\(p.repoPath)\"")
                }
            }
            return 0

        case "test":
            guard let hookID = rest.first, !hookID.hasPrefix("--") else {
                throw Failure(message: "Usage: cantrip hooks test <hook-id> [--event PreToolUse] [--tool shell] [--command \"...\"] [--workdir PATH] [--json]")
            }
            func flag(_ name: String) -> String? {
                guard let idx = rest.firstIndex(of: name), idx + 1 < rest.count else { return nil }
                return rest[idx + 1]
            }
            let eventRaw = flag("--event") ?? CantripHookEvent.preToolUse.rawValue
            guard let event = CantripHookEvent(rawValue: eventRaw) else {
                throw Failure(message: "Unknown event '\(eventRaw)'. Valid: \(CantripHookEvent.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            let workdir = flag("--workdir") ?? FileManager.default.currentDirectoryPath
            let result = try engine.dryRunTest(
                hookID: hookID,
                event: event,
                workdir: workdir,
                backend: flag("--backend") ?? "copilot",
                tabKind: flag("--tab-kind") ?? "regular",
                tool: flag("--tool") ?? "shell",
                command: flag("--command")
            )
            if jsonOutput {
                print(String(decoding: try encoder.encode(result), as: UTF8.self))
            } else {
                print("\(result.hookID) [\(result.event)] -> \(result.outcome) (decision: \(result.decision ?? "none"), matched: \(result.matched), \(result.durationMs)ms)")
                if let reason = result.reason, !reason.isEmpty { print("  reason: \(reason)") }
                if let ctx = result.additionalContext, !ctx.isEmpty { print("  context: \(ctx)") }
                if let cmd = result.updatedCommand, !cmd.isEmpty { print("  updatedCommand: \(cmd)") }
            }
            return result.decision == CantripHookDecision.block.rawValue ? 2 : 0

        case "trust":
            let revoke = rest.contains("--revoke")
            var expectedSHA: String? = nil
            if let idx = rest.firstIndex(of: "--sha256"), idx + 1 < rest.count {
                expectedSHA = rest[idx + 1]
            }
            let pathArg = rest.first { !$0.hasPrefix("--") && $0 != expectedSHA } ?? FileManager.default.currentDirectoryPath
            if revoke {
                try store.revokeRepoTrust(repoPath: pathArg)
                if jsonOutput {
                    print(#"{"ok":true,"revoked":true}"#)
                } else {
                    print("Revoked hook trust for \(CantripHooksStore.resolveRepoRoot(for: pathArg)).")
                }
                return 0
            }
            let entry = try store.approveRepoTrust(repoPath: pathArg, expectedSHA256: expectedSHA, approvedBy: "CLI")
            if jsonOutput {
                print(String(decoding: try encoder.encode(entry), as: UTF8.self))
            } else {
                print("Trusted .cantrip/hooks.json in \(entry.repoPath) (sha256:\(entry.approvedSHA256.prefix(12)), \(entry.hookCount) hook(s)).")
            }
            return 0

        case "enable", "disable":
            let enable = (action == "enable")
            guard let hookID = rest.first, !hookID.hasPrefix("--") else {
                throw Failure(message: "Usage: cantrip hooks \(action) <hook-id> [--repo PATH] [--json]")
            }
            if let idx = rest.firstIndex(of: "--repo"), idx + 1 < rest.count {
                let entry = try store.setRepoHookEnabled(repoPath: rest[idx + 1], hookID: hookID, enabled: enable)
                if jsonOutput { print(String(decoding: try encoder.encode(entry), as: UTF8.self)) }
                else { print("\(enable ? "Enabled" : "Disabled") repo hook '\(hookID)' in \(entry.repoPath).") }
            } else {
                let doc = try store.setGlobalHookEnabled(id: hookID, enabled: enable)
                if jsonOutput { print(String(decoding: try encoder.encode(doc), as: UTF8.self)) }
                else { print("\(enable ? "Enabled" : "Disabled") global hook '\(hookID)'.") }
            }
            return 0

        case "logs":
            if rest.contains("--clear") {
                store.clearLogs()
                if jsonOutput { print(#"{"ok":true,"cleared":true}"#) }
                else { print("Cleared hook logs.") }
                return 0
            }
            var limit = 25
            if let idx = rest.firstIndex(of: "--limit"), idx + 1 < rest.count, let n = Int(rest[idx + 1]) {
                limit = n
            }
            var hookFilter: String? = nil
            if let idx = rest.firstIndex(of: "--hook"), idx + 1 < rest.count {
                hookFilter = rest[idx + 1]
            }
            let entries = store.recentLogs(limit: limit, hookID: hookFilter)
            if jsonOutput {
                print(String(decoding: try encoder.encode(entries), as: UTF8.self))
                return 0
            }
            if entries.isEmpty {
                print("No hook executions logged yet.")
                return 0
            }
            let fmt = ISO8601DateFormatter()
            for e in entries {
                let reasonSuffix = e.reason.map { " — \($0)" } ?? ""
                print("\(fmt.string(from: e.timestamp))  [\(e.outcome.rawValue)]  \(e.hookID) (\(e.event) · \(e.backend) · \(e.durationMs)ms)\(reasonSuffix)")
            }
            return 0

        default:
            throw Failure(message: "Unknown hooks subcommand '\(action)'. Run `cantrip hooks help`.")
        }
    }
}
