import Foundation

/// Whether the main device copies Home's conversation, tasks and memory to the others (docs/cluster.md, "Home's data on
/// every main device"), and the private tool servers the owner shares inside the cluster.
public extension ClusterKernel {
    var homeCopy: Bool { meta("home_copy") == "1" }
    /// Turned on by the device that has Home now.
    func setHomeCopy(_ on: Bool) throws {
        try setMeta("home_copy", on ? "1" : "0")
        if on { try setHomeCopyEpoch(coordinatorEpoch) }
    }

    /// The coordinator's epoch in which Home was last on the coordinator. An older one: a new coordinator hasn't opened its copy yet.
    var homeCopyEpoch: Int { Int(meta("home_copy_epoch") ?? "0") ?? 0 }
    func setHomeCopyEpoch(_ epoch: Int) throws { try setMeta("home_copy_epoch", String(epoch)) }

    /// The coordinator that this one took over from, until it is heard again.
    var deposedDevice: String? { deposedId }

    /// Never shared, whatever is asked for: passwords and forms with a person's numbers.
    static let neverShared: Set<String> = ["bitwarden", "forms"]
    /// Tool servers with private data that this cluster's other devices may use on the main one. Empty until the owner says so.
    var sharedPrivateServers: [String] { (meta("shared_private_servers") ?? "").split(separator: ",").map(String.init).filter { !Self.neverShared.contains($0) } }
    func setSharedPrivateServers(_ names: [String]) throws {
        let all = Set(names.map { $0.lowercased() })
        if let no = all.sorted().first(where: { Self.neverShared.contains($0) || $0.range(of: "^[a-z0-9._-]{1,64}$", options: .regularExpression) == nil }) {
            throw ClusterError(code: "never-shared", message: "\(no) can't be shared with other devices.", status: 409)
        }
        try setMeta("shared_private_servers", all.sorted().joined(separator: ","))
    }
}
