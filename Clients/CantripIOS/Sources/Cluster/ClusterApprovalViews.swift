import SwiftUI

/// Join requests, devices to adopt and what the last approval did, at the top of Settings › Devices.
struct ClusterRequestSections: View {
    /// *Add a device* counts only while a found device waits in it.
    static func isRequest(_ section: SettingsProjection.ProjectedSection) -> Bool {
        section.wireSectionID == "joinRequests"
            || section.wireSectionID == "adoption" && section.section.fields.contains { $0.key.hasPrefix("cluster.adopt.") }
    }

    @ObservedObject var store: CantripSettingsStore
    let sections: [SettingsProjection.ProjectedSection]

    var body: some View {
        if let message = store.done {
            Section { Label(message, systemImage: "checkmark.circle").accessibilityIdentifier("cluster.done") }
        }
        if let message = store.enrolled {
            Section { Label(message, systemImage: "key").accessibilityIdentifier("cluster.enrolled") }
        }
        if let manifest = store.manifest {
            ForEach(sections) { SettingsManifestSectionView(store: store, manifest: manifest, section: $0.section) }
        }
    }
}

/// Another device's own settings, read and changed through the coordinator (`?device=`).
struct ClusterDeviceSettingsPage: View {
    let title: String
    let remote: CantripRemoteModel
    @StateObject private var store: CantripSettingsStore

    init(remote: CantripRemoteModel, device: String, title: String) {
        self.title = title
        self.remote = remote
        _store = StateObject(wrappedValue: CantripSettingsStore(device: device))
    }

    var body: some View {
        Form {
            if let manifest = store.manifest {
                Section {
                    Text("Only this device's own settings. Shared ones are on their usual pages, and what's locked can be changed only on the device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(manifest.pages) { page in
                    ForEach(page.sections) { SettingsManifestSectionView(store: store, manifest: manifest, section: $0) }
                }
            } else if let error = store.loadError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Retry") { Task { await store.load(force: true) } }.disabled(store.isLoading)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            store.attach(remote)
            await store.load()
        }
    }
}

/// What the owner is about to approve, then Face ID or Touch ID. The signature covers exactly what's
/// shown: the device, its roles, and the shared settings that go with it.
struct ClusterApprovalSheet: View {
    @ObservedObject var store: CantripSettingsStore
    let pending: CantripSettingsStore.PendingApproval
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var working = false
    @State private var error: String?
    @FocusState private var typing: Bool

    private var signed: ClusterSigned { pending.signed }
    private var needsCode: Bool { signed.needsCode == true }
    private var copy: ClusterApprovalCopy { ClusterApprovalCopy(signed, label: pending.field.label, value: pending.value.map { pending.field.display($0) }) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(copy.rows, id: \.0) { LabeledContent($0.0, value: $0.1) }
                    if let expires = signed.expiresAt {
                        LabeledContent("Expires", value: Date(timeIntervalSince1970: Double(expires) / 1000).formatted(date: .omitted, time: .shortened))
                    }
                } header: {
                    Text(copy.title).font(.headline).foregroundStyle(Color.primary).textCase(nil)
                } footer: {
                    Text(copy.detail)
                }
                if needsCode {
                    Section {
                        TextField("6-digit code", text: $code)
                            .font(.title2.monospacedDigit())
                            .focused($typing)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            #endif
                            .onSubmit { if ready { approve() } }
                            .accessibilityIdentifier("cluster.approval.code")
                        refusal
                    } header: {
                        Text("Code shown on \(signed.name ?? "the device")")
                    } footer: {
                        Text(copy.codeHelp)
                    }
                }
                if let also = signed.also, !also.isEmpty, signed.kind == "join" {
                    Section {
                        ForEach(also, id: \.key) { Text($0.label) }
                    } header: {
                        Text("Also shared with it")
                    } footer: {
                        Text("Sign-ins, credentials and private names stay where they are.")
                    }
                }
                Section {
                    Button(role: signed.isDestructive ? .destructive : nil, action: approve) {
                        HStack {
                            Text(buttonTitle).fontWeight(.semibold)
                            if working { ProgressView().controlSize(.small) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .disabled(!ready)
                    .accessibilityIdentifier("cluster.approval.confirm")
                    if !needsCode { refusal }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(copy.heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                #if os(iOS)
                // The number pad covers the button below and has no Return key.
                if needsCode {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(copy.action, action: approve).disabled(!ready).accessibilityIdentifier("cluster.approval.confirm.top")
                    }
                }
                #endif
            }
        }
        .interactiveDismissDisabled(working)
        .onAppear { typing = needsCode }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    /// Why it didn't go through: under the code while there is one, since the keyboard covers what's below the button.
    @ViewBuilder private var refusal: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cluster.approval.error")
        }
    }

    private var ready: Bool { !working && (!needsCode || code.filter(\.isNumber).count == 6) }

    /// Enrolling only makes a key; the host's own window asks for Touch ID or Windows Hello itself.
    private var buttonTitle: String {
        signed.kind == "enroll" || signed.byHost == true ? copy.action : "\(copy.action) with \(ClusterApprovalKey.gateName)"
    }

    private func approve() {
        working = true
        error = nil
        Task {
            error = await store.approve(pending, code: code.filter(\.isNumber))
            working = false
            // Out of the way, so the reason can be read.
            if error == nil { dismiss() } else { typing = false }
        }
    }
}

/// The approval sheet's words for each kind of change.
struct ClusterApprovalCopy: Equatable {
    var heading = "Approve"
    var title = ""
    var detail = ""
    var action = "Approve"
    /// Why the sheet asks for a code.
    var codeHelp = "This request didn't come over Tailscale, so the code proves it's your device."
    var rows: [(String, String)] = []

    static func == (a: Self, b: Self) -> Bool {
        a.heading == b.heading && a.title == b.title && a.detail == b.detail && a.action == b.action && a.codeHelp == b.codeHelp && a.rows.elementsEqual(b.rows, by: ==)
    }

    private static let roles = ["coordinator": "Coordinator", "runner": "AI sessions", "executor": "Jobs", "service": "Services", "storage": "Storage"]

    init(_ signed: ClusterSigned, label: String, value: String?) {
        let name = signed.name ?? "this device"
        switch signed.kind {
        case "join":
            heading = "Join Request"
            title = "Let \(name) join?"
            detail = "It can then do the work listed here for your other devices. You can remove it at any time."
            rows = [("Device", name), ("Type", signed.tier == "linux-member" ? "Linux member" : "Full member"),
                    ("Does", (signed.roles ?? []).map { Self.roles[$0] ?? $0 }.joined(separator: ", ")),
                    ("Identity", signed.tailnetNode?.isEmpty == false ? "Verified by Tailscale" : signed.adopt == true ? "Checked by the code" : "Not verified")]
            if signed.adopt == true {
                heading = "Adopt Device"
                title = "Adopt \(name)?"
                action = "Adopt"
                codeHelp = "The code is on that device's screen, under Ready to adopt. It proves each device to the other."
            }
        case "remove":
            heading = signed.lost == true ? "Lost or Stolen" : "Remove Device"
            title = "Remove \(name)?"
            detail = signed.lost == true
                ? "Its key stops working within seconds. You then get the list of secrets it could read, to change where they were issued."
                : "Its key stops working within seconds, and it can't come back without a new approval."
            action = "Remove"
        case "revoke":
            heading = "Stop Approving"
            title = "Stop \(name) from approving?"
            detail = "Its key can't approve anything from now on. What it approved before stays."
            action = "Stop"
        case "enroll":
            heading = "Approve From Here"
            title = "Use this device to approve?"
            detail = "This device makes a key that only \(ClusterApprovalKey.gateName) unlocks and that never leaves it. Then confirm it once in Cantrip on \(signed.host ?? "the coordinator")."
            action = "Continue"
        case "share":
            heading = "Share Changes"
            title = "Share these with all your devices?"
            detail = "Sign-ins, credentials and private names stay where they are."
            action = "Share"
            rows = (signed.also ?? []).map { ($0.label, "Changed") }
        default:
            heading = "Change for All Devices"
            title = "Change this on all your devices?"
            detail = "Every device checks this approval before it uses the new value."
            action = "Change"
            rows = [(label, value ?? "")]
        }
    }
}
