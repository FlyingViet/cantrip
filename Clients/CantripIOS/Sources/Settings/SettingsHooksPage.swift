import SwiftUI

/// Settings › Cantrip Hooks: manage host-owned, backend-agnostic hooks, approve or revoke
/// hash-pinned `.cantrip/hooks.json` repositories, run dry-run tests, and inspect recent fire logs.
/// Shared across Home Window macOS, Cantrip Agent iOS/Duo, and Familiar iOS/Duo.
struct SettingsHooksPage: View {
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: CantripHooksSnapshot?
    @State private var error: String?
    @State private var saving = false
    @State private var approvingRepo: CantripHookPendingRepoTrust?
    @State private var revokingRepo: CantripHookTrustedRepo?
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
        Form {
            Section { SettingsScopeLabel.allTabs(on: remote.macName) }

            if let snapshot {
                Section {
                    Toggle("Enable Cantrip Hooks", isOn: Binding(
                        get: { snapshot.enabled },
                        set: { value in
                            guard CantripSwipeTaps.allowsTap() else { return }
                            post(["enabled": value])
                        }
                    ))
                    .accessibilityIdentifier("hooks.enabled")
                    #if os(macOS)
                    Text("Deterministic gates, context injectors, and async webhooks run on your Mac across every backend after AgentPolicyGate's hard safety rules.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    #endif
                } footer: {
                    #if os(iOS)
                    Text("Deterministic gates, context injectors, and async webhooks run on your Mac across every backend after AgentPolicyGate's hard safety rules.")
                    #endif
                }

                if !snapshot.pendingRepoTrusts.isEmpty {
                    Section {
                        ForEach(snapshot.pendingRepoTrusts) { pending in
                            pendingTrustRow(pending)
                        }
                        #if os(macOS)
                        Text("Repo-local .cantrip/hooks.json files fail closed until you approve their SHA-256 fingerprint. Any change to the file or its scripts requires re-approval.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        #endif
                    } header: {
                        Text("Pending Repo Trust (\(snapshot.pendingRepoTrusts.count))")
                    } footer: {
                        #if os(iOS)
                        Text("Repo-local .cantrip/hooks.json files fail closed until you approve their SHA-256 fingerprint. Any change to the file or its scripts requires re-approval.")
                        #endif
                    }
                }

                let globalHooks = snapshot.hooks.filter { $0.scope == "global" }
                Section("Global Hooks (\(globalHooks.count))") {
                    if globalHooks.isEmpty {
                        Text("No global hooks in \(snapshot.file).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(globalHooks) { row in hookRow(row) }
                    }
                }

                let repoHooks = snapshot.hooks.filter { $0.scope == "repo" }
                if !repoHooks.isEmpty || !snapshot.trustedRepos.isEmpty {
                    Section("Trusted Repository Hooks (\(repoHooks.count))") {
                        ForEach(repoHooks) { row in hookRow(row) }
                        ForEach(snapshot.trustedRepos) { repo in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(repo.repoName)
                                        .font(.subheadline.weight(.semibold))
                                    Text("sha256: \(repo.approvedSHA256.prefix(12)) · \(repo.hookCount) hook(s)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Button(role: .destructive) {
                                    guard CantripSwipeTaps.allowsTap() else { return }
                                    revokingRepo = repo
                                } label: {
                                    Text("Revoke")
                                        .font(.caption.weight(.semibold))
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                if let test = snapshot.testResult {
                    Section("Last Dry-Run Test") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: outcomeIcon(test.outcome))
                                    .foregroundStyle(outcomeColor(test.outcome))
                                    .accessibilityHidden(true)
                                Text("\(test.hookName) (\(test.event))")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("\(outcomeLabel(test.outcome)) · \(test.durationMs)ms")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            if let reason = test.reason, !reason.isEmpty {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                            if let ctx = test.additionalContext, !ctx.isEmpty {
                                Text("Injected: \(ctx)").font(.caption).foregroundStyle(.secondary)
                            }
                            if let cmd = test.updatedCommand, !cmd.isEmpty {
                                Text("Rewritten command: \(cmd)").font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    if snapshot.logs.isEmpty {
                        Text("No recent hook executions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(snapshot.logs.prefix(30)) { entry in
                            logRow(entry)
                        }
                        Button(role: .destructive) {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            confirmingClearLogs = true
                        } label: {
                            Label("Clear Hook History", systemImage: "trash")
                                .frame(minHeight: 44)
                        }
                    }
                } header: {
                    Text("Recent Activity (\(snapshot.logs.count))")
                }

                Section {
                    LabeledContent("Config file", value: snapshot.file)
                    #if os(macOS)
                    Text("Hooks run with scrubbed environments and bounded timeouts. Security/release gates fail closed; advisory and notify hooks fail open.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    #endif
                } footer: {
                    #if os(iOS)
                    Text("Hooks run with scrubbed environments and bounded timeouts. Security/release gates fail closed; advisory and notify hooks fail open.")
                    #endif
                }
            } else if error == nil {
                Section { ProgressView() }
            }

            if let message = error ?? snapshot?.loadError {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(semanticAmber)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(saving)
        .navigationTitle("Cantrip Hooks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    Task { await load(forceReload: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Reload hooks")
            }
        }
        .task { await load() }
        .refreshable { await load(forceReload: true) }
        .confirmationDialog(
            "Approve repo hooks in \(approvingRepo?.repoName ?? "")?",
            isPresented: Binding(get: { approvingRepo != nil }, set: { if !$0 { approvingRepo = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = approvingRepo {
                Button("Trust SHA \(pending.currentSHA256.prefix(12))") {
                    approvingRepo = nil
                    post(["trustRepo": ["repoPath": pending.repoPath, "sha256": pending.currentSHA256]])
                }
            }
            Button("Cancel", role: .cancel) { approvingRepo = nil }
        } message: {
            if let pending = approvingRepo {
                Text("Approves .cantrip/hooks.json (\(pending.hookIDs.joined(separator: ", "))). Modifying the file or any referenced script automatically revokes trust.")
            }
        }
        .confirmationDialog(
            "Revoke trust for \(revokingRepo?.repoName ?? "")?",
            isPresented: Binding(get: { revokingRepo != nil }, set: { if !$0 { revokingRepo = nil } }),
            titleVisibility: .visible
        ) {
            if let repo = revokingRepo {
                Button("Revoke Trust", role: .destructive) {
                    revokingRepo = nil
                    post(["revokeRepo": ["repoPath": repo.repoPath]])
                }
            }
            Button("Keep", role: .cancel) { revokingRepo = nil }
        }
        .confirmationDialog(
            "Clear hook history?",
            isPresented: $confirmingClearLogs,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                confirmingClearLogs = false
                post(["clearLogs": true])
            }
            Button("Cancel", role: .cancel) { confirmingClearLogs = false }
        } message: {
            Text("Removes logged hook fire records on \(remote.macName).")
        }
    }

    private func pendingTrustRow(_ pending: CantripHookPendingRepoTrust) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(semanticAmber)
                    .accessibilityHidden(true)
                Text(pending.repoName)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(String(pending.currentSHA256.prefix(12)))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Text(pending.reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !pending.hookSummaries.isEmpty {
                Text(pending.hookSummaries.joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                approvingRepo = pending
            } label: {
                Text("Review & Trust Repo Hooks")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("hooks.trust.\(pending.repoName)")
        }
        .padding(.vertical, 4)
    }

    private func hookRow(_ row: CantripHookRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("\(row.events.joined(separator: ", ")) · \(row.action) · \(row.onError) · \(row.timeoutSeconds)s")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Toggle(row.name, isOn: Binding(
                    get: { row.enabled },
                    set: { value in
                        guard CantripSwipeTaps.allowsTap() else { return }
                        var payload: [String: Any] = ["id": row.hookID, "enabled": value]
                        if let repoPath = row.repoPath { payload["repoPath"] = repoPath }
                        post(["setHookEnabled": payload])
                    }
                ))
                .labelsHidden()
                .accessibilityIdentifier("hooks.toggle.\(row.hookID)")
            }
            if let desc = row.description, !desc.isEmpty {
                Text(desc).font(.caption).foregroundStyle(.secondary)
            } else if !row.summary.isEmpty {
                Text(row.summary).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(row.scope == "global" ? "Global" : "Repo: \(row.repoName ?? "")")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                if row.async {
                    Text("Async")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                Spacer()
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    testingRowID = row.id
                    var body: [String: Any] = [
                        "id": row.hookID,
                        "event": row.events.first ?? "PreToolUse",
                    ]
                    if let repoPath = row.repoPath { body["workdir"] = repoPath }
                    post(["testHook": body])
                } label: {
                    Text(testingRowID == row.id ? "Testing…" : "Test")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(testingRowID != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func logRow(_ entry: CantripHookLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: outcomeIcon(entry.outcome))
                    .font(.caption)
                    .foregroundStyle(outcomeColor(entry.outcome))
                    .accessibilityHidden(true)
                Text(entry.hookName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(outcomeLabel(entry.outcome)) · \(entry.durationMs)ms")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }
            Text("\(entry.event) · \(entry.backend) · \(entry.project)\(entry.tool.map { " · \($0)" } ?? "")")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let reason = entry.reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func outcomeLabel(_ outcome: String) -> String {
        switch outcome {
        case "skippedUntrusted": return "UNTRUSTED"
        default: return outcome.uppercased()
        }
    }

    private func outcomeIcon(_ outcome: String) -> String {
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

    private func outcomeColor(_ outcome: String) -> Color {
        switch outcome {
        case "pass", "notify": return semanticGreen
        case "block", "error": return semanticRed
        case "ask", "skippedUntrusted": return semanticAmber
        case "modify", "inject": return semanticBlue
        default: return .secondary
        }
    }

    private func load(forceReload: Bool = false) async {
        do {
            if forceReload {
                snapshot = try await remote.updateHooks(["reload": true])
            } else {
                snapshot = try await remote.hooks()
            }
            error = nil
        } catch CantripRemoteError.http(404, _) {
            error = "Update and reopen Cantrip on your Mac to manage Cantrip Hooks."
        } catch {
            self.error = error.localizedDescription
        }
        testingRowID = nil
    }

    private func post(_ payload: [String: Any]) {
        guard !saving else { return }
        saving = true
        Task {
            defer {
                saving = false
                testingRowID = nil
            }
            do {
                snapshot = try await remote.updateHooks(payload)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
