import AppKit
import SwiftUI

/// Settings › Cantrip Hooks in the macOS Launcher: view & toggle global/repo hooks,
/// approve or revoke hash-pinned `.cantrip/hooks.json` trust, and inspect recent fire logs.
struct CantripHooksView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot = CantripHooksRemote.snapshot()
    @State private var error: String?
    @State private var showHooks = false
    @State private var showLogs = false
    @State private var approvingRepo: CantripPendingRepoHookTrust?
    @State private var revokingRepo: CantripHookRepoTrust?
    @State private var confirmingClearLogs = false
    @State private var testingRowID: String?

    private var semanticGreen: Color {
        colorScheme == .light ? Color(red: 0.016, green: 0.471, blue: 0.341) : Color(red: 0.204, green: 0.827, blue: 0.600)
    }

    private var semanticAmber: Color {
        colorScheme == .light ? Color(red: 0.706, green: 0.325, blue: 0.035) : Color(red: 0.984, green: 0.749, blue: 0.141)
    }

    private var semanticRed: Color {
        colorScheme == .light ? Color(red: 0.725, green: 0.110, blue: 0.110) : Color(red: 0.973, green: 0.443, blue: 0.443)
    }

    private var semanticBlue: Color {
        colorScheme == .light ? Color(red: 0.145, green: 0.388, blue: 0.922) : Color(red: 0.376, green: 0.647, blue: 0.980)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Cantrip hooks").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Open File") {
                    if !CantripHookEngine.shared.store.globalFileExists {
                        _ = try? CantripHookEngine.shared.store.saveGlobal { _ in }
                    }
                    NSWorkspace.shared.open(CantripHookEngine.shared.store.globalFileURL)
                }
                Button("Reload") { reload() }
            }
            .font(.caption)

            Text("Host-owned hooks run identically across every backend after AgentPolicyGate's hard rules. Repo .cantrip/hooks.json files fail closed until explicitly trust-approved by SHA-256.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Run Cantrip Hooks across every backend", isOn: Binding(
                get: { snapshot.enabled },
                set: { value in apply(["enabled": value]) }
            ))
            .font(.caption).toggleStyle(.checkbox)

            if !snapshot.pendingRepoTrusts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(semanticAmber)
                            .accessibilityHidden(true)
                        Text("Pending repo hook approvals (\(snapshot.pendingRepoTrusts.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    ForEach(snapshot.pendingRepoTrusts) { pending in
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pending.repoName).font(.caption.weight(.semibold))
                                Text("sha256: \(pending.currentSHA256.prefix(12)) · \(pending.hookIDs.joined(separator: ", "))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                if !pending.hookSummaries.isEmpty {
                                    Text(pending.hookSummaries.joined(separator: "\n"))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Text(pending.reason)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Button("Approve") { approvingRepo = pending }
                                .font(.caption2)
                        }
                        .padding(6)
                        .background(semanticAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            DisclosureGroup(isExpanded: $showHooks) {
                VStack(alignment: .leading, spacing: 6) {
                    if snapshot.hooks.isEmpty {
                        Text("No hooks configured yet. Open hooks.json or run `cantrip hooks list`.")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        ForEach(snapshot.hooks) { row in
                            hookRow(row)
                        }
                    }
                    if !snapshot.trustedRepos.isEmpty {
                        Divider().opacity(0.3)
                        Text("Trusted repo hooks (\(snapshot.trustedRepos.count))")
                            .font(.caption.weight(.semibold))
                        ForEach(snapshot.trustedRepos) { repo in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(URL(fileURLWithPath: repo.repoPath).lastPathComponent)
                                        .font(.caption2.weight(.semibold))
                                    Text("sha256:\(repo.approvedSHA256.prefix(12)) · \(repo.hookCount) hook(s)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Revoke", role: .destructive) { revokingRepo = repo }
                                    .font(.caption2)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            } label: {
                Text("Hooks (\(snapshot.hooks.count))").font(.caption)
            }

            if let test = snapshot.testResult {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: icon(forRaw: test.outcome))
                        .font(.caption2)
                        .foregroundStyle(color(forRaw: test.outcome))
                        .accessibilityHidden(true)
                    Text("Test \(test.hookID): \(outcomeLabel(test.outcome)) (\(test.durationMs)ms)\(test.reason.map { " — \($0)" } ?? "")")
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            DisclosureGroup(isExpanded: $showLogs) {
                VStack(alignment: .leading, spacing: 4) {
                    if snapshot.logs.isEmpty {
                        Text("No hook executions logged yet.").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Latest \(min(snapshot.logs.count, 20)) runs").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear", role: .destructive) { confirmingClearLogs = true }.font(.caption2)
                        }
                        ForEach(snapshot.logs.prefix(20)) { entry in
                            logRow(entry)
                        }
                    }
                }
                .padding(.top, 4)
            } label: {
                Text("Recent hook activity (\(snapshot.logs.count))").font(.caption)
            }

            if let msg = error ?? snapshot.loadError {
                Text(msg).font(.caption2).foregroundStyle(semanticRed).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { reload() }
        .confirmationDialog(
            "Clear hook history?",
            isPresented: $confirmingClearLogs,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                confirmingClearLogs = false
                apply(["clearLogs": true])
            }
            Button("Cancel", role: .cancel) { confirmingClearLogs = false }
        } message: {
            Text("Removes all \(snapshot.logs.count) logged hook runs from this Mac.")
        }
        .confirmationDialog(
            "Trust repo hooks in \(approvingRepo?.repoName ?? "")?",
            isPresented: Binding(get: { approvingRepo != nil }, set: { if !$0 { approvingRepo = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = approvingRepo {
                Button("Trust SHA \(pending.currentSHA256.prefix(12))") {
                    approvingRepo = nil
                    apply(["trustRepo": ["repoPath": pending.repoPath, "sha256": pending.currentSHA256]])
                }
            }
            Button("Cancel", role: .cancel) { approvingRepo = nil }
        } message: {
            if let pending = approvingRepo {
                Text("Approves .cantrip/hooks.json (\(pending.hookIDs.joined(separator: ", "))) at hash \(pending.currentSHA256.prefix(12)). Any edit to the file or its scripts invalidates trust.")
            }
        }
        .confirmationDialog(
            "Revoke trust for \(revokingRepo.map { URL(fileURLWithPath: $0.repoPath).lastPathComponent } ?? "")?",
            isPresented: Binding(get: { revokingRepo != nil }, set: { if !$0 { revokingRepo = nil } }),
            titleVisibility: .visible
        ) {
            if let repo = revokingRepo {
                Button("Revoke Trust", role: .destructive) {
                    revokingRepo = nil
                    apply(["revokeRepo": ["repoPath": repo.repoPath]])
                }
            }
            Button("Keep", role: .cancel) { revokingRepo = nil }
        }
    }

    private func hookRow(_ row: CantripHooksRemoteSnapshot.HookRow) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Toggle("", isOn: Binding(
                get: { row.enabled },
                set: { value in
                    var payload: [String: Any] = ["id": row.hookID, "enabled": value]
                    if let repoPath = row.repoPath { payload["repoPath"] = repoPath }
                    apply(["setHookEnabled": payload])
                }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.name).font(.caption.weight(.medium))
                    Text(row.scope == .global ? "global" : "repo:\(row.repoName ?? "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("\(row.events.joined(separator: ", ")) · \(row.action) · \(row.onError) · \(row.timeoutSeconds)s")
                    .font(.caption2).foregroundStyle(.secondary)
                if !row.summary.isEmpty {
                    Text(row.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(testingRowID == row.id ? "Testing…" : "Test") {
                testingRowID = row.id
                let event = row.events.first ?? CantripHookEvent.preToolUse.rawValue
                let hookID = row.hookID
                let repoPath = row.repoPath
                Task {
                    let result: Result<CantripHooksRemoteSnapshot, Error> = await Task.detached(priority: .userInitiated) {
                        var body: [String: Any] = ["id": hookID, "event": event]
                        if let repoPath { body["workdir"] = repoPath }
                        return Result { try CantripHooksRemote.apply(["testHook": body], source: "Launcher") }
                    }.value
                    await MainActor.run {
                        testingRowID = nil
                        switch result {
                        case .success(let updated):
                            snapshot = updated
                            error = nil
                        case .failure(let err):
                            error = (err as? CantripHomeError)?.message ?? err.localizedDescription
                        }
                    }
                }
            }
            .font(.caption2)
            .disabled(testingRowID != nil)
        }
    }

    private func logRow(_ entry: CantripHookFireRecord) -> some View {
        let label = outcomeLabel(entry.outcome.rawValue)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon(forRaw: entry.outcome.rawValue))
                .font(.caption2)
                .foregroundStyle(color(forRaw: entry.outcome.rawValue))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(entry.hookID).font(.caption2.weight(.semibold))
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                    Text("\(entry.event) · \(entry.backend) · \(entry.durationMs)ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let reason = entry.reason, !reason.isEmpty {
                    Text(reason).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func outcomeLabel(_ raw: String) -> String {
        switch raw {
        case "skippedUntrusted": return "UNTRUSTED"
        default: return raw.uppercased()
        }
    }

    private func icon(forRaw outcome: String) -> String {
        switch outcome {
        case "pass": return "checkmark.circle.fill"
        case "notify": return "bell.fill"
        case "block": return "hand.raised.fill"
        case "ask": return "questionmark.circle.fill"
        case "modify", "inject": return "wand.and.stars"
        case "skippedUntrusted": return "shield.slash.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private func color(forRaw outcome: String) -> Color {
        switch outcome {
        case "pass", "notify": return semanticGreen
        case "block", "error": return semanticRed
        case "ask", "skippedUntrusted": return semanticAmber
        case "modify", "inject": return semanticBlue
        default: return .secondary
        }
    }

    private func reload() {
        snapshot = CantripHooksRemote.snapshot()
        error = nil
    }

    private func apply(_ json: [String: Any]) {
        do {
            snapshot = try CantripHooksRemote.apply(json, source: "Launcher")
            error = nil
        } catch let err as CantripHomeError {
            error = err.message
        } catch {
            self.error = error.localizedDescription
        }
    }
}
