import SwiftUI

/// The device that coordinates is gone and another one could take its place: in the chat's notices and at the top of
/// Settings › Devices. Without this device's approval key it says where else to do it.
struct ClusterTakeoverNotice: View {
    let remote: CantripRemoteModel
    let takeover: CantripClusterTakeover
    var key = ClusterApprovalKey()
    @State private var approves: Bool?
    @State private var asking: CantripClusterTakeover?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { words.fixedSize(horizontal: false, vertical: true); Spacer(minLength: 0); button.fixedSize() }
            VStack(alignment: .leading, spacing: 8) { words; button.fixedSize(horizontal: false, vertical: true) } // wraps at the largest text
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { approves = key.approver(name: "") != nil }
        .onChange(of: asking) { remote.takeoverOpen = asking } // Keeps this notice, and so the sheet, when the offer ends meanwhile.
        .onDisappear { if asking != nil { remote.takeoverOpen = nil } }
        .sheet(item: $asking) { ClusterTakeoverSheet(remote: remote, takeover: $0, key: key) }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(takeover.fromName) isn't answering").font(.subheadline.weight(.semibold))
            Text(Self.detail(takeover, approves: approves ?? true)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cluster.takeover")
    }

    @ViewBuilder private var button: some View {
        if approves != false {
            Button("Take Over…") { asking = takeover }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .controlSize(.large)
                .accessibilityIdentifier("cluster.takeover.open")
        }
    }

    static func detail(_ takeover: CantripClusterTakeover, approves: Bool) -> String {
        approves ? "\(takeover.name) has a copy and can take over."
            : "\(takeover.name) can take over, but this device isn't set up to approve it. Use a device that is, or run this in Terminal on \(takeover.name):\ncantrip cluster promote"
    }
}

/// What happens, then Face ID or Touch ID. The signature covers exactly this change, for five minutes.
struct ClusterTakeoverSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let takeover: CantripClusterTakeover
    var key = ClusterApprovalKey()
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var error: String?

    private var copy: ClusterApprovalCopy {
        ClusterApprovalCopy(ClusterSigned(kind: "takeOver", name: takeover.fromName, host: takeover.name), label: "", value: nil)
    }

    private var over: String? { Self.over(takeover, offer: remote.clusterTakeover, working: working, follows: remote.followedDevice) }

    var body: some View {
        NavigationStack {
            Form {
                if let over {
                    // What it asked no longer holds, so only this is left to read.
                    Section { Text(over).accessibilityIdentifier("cluster.takeover.over") }
                } else {
                    Section {
                        LabeledContent("Takes over", value: takeover.name)
                        LabeledContent("Isn't answering", value: takeover.fromName)
                    } header: {
                        Text(copy.title).font(.headline).foregroundStyle(Color.primary).textCase(nil)
                    }
                    Section { Text(copy.detail) }
                }
                if over == nil || error != nil {
                    Section {
                        if over == nil {
                            Button(action: approve) {
                                HStack {
                                    Text("\(copy.action) with \(ClusterApprovalKey.gateName)").fontWeight(.semibold)
                                    if working { ProgressView().controlSize(.small) }
                                }
                                .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            .disabled(working)
                            .accessibilityIdentifier("cluster.takeover.confirm")
                        }
                        if let error {
                            Label { Text(error) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("cluster.takeover.error")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(copy.heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(over == nil ? "Cancel" : "Close") { dismiss() }.disabled(working) }
            }
        }
        .interactiveDismissDisabled(working)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 320)
        #endif
    }

    /// The offer ended while the sheet was open: the device is back, or another one was let take over.
    static func over(_ takeover: CantripClusterTakeover, offer: CantripClusterTakeover?, working: Bool, follows: String?) -> String? {
        working || offer == takeover ? nil : "\(follows ?? takeover.fromName) is answering now, so there's nothing to take over. Nothing was changed here."
    }

    private func approve() {
        (working, error) = (true, nil)
        Task {
            error = await remote.approveTakeover(takeover, key: key)
            working = false
            if error == nil { dismiss() }
        }
    }
}

#if DEBUG
#Preview("Takeover notice") {
    let takeover = CantripClusterTakeover(id: "desk-b", name: "Studio", from: "desk-a", fromName: "Mac mini")
    Form { ClusterTakeoverNotice(remote: CantripRemoteModel(), takeover: takeover) }.formStyle(.grouped)
}

#Preview("Takeover sheet") {
    let remote = CantripRemoteModel(), takeover = CantripClusterTakeover(id: "desk-b", name: "Studio", from: "desk-a", fromName: "Mac mini")
    let _ = remote.clusterTakeover = takeover
    ClusterTakeoverSheet(remote: remote, takeover: takeover)
}
#endif
