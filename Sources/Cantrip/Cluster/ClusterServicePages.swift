import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// Service pages (design section 19.7): in a cluster, what belongs to a service is on that
/// service's page and not on a device's. On one device every field stays where it was.
extension ClusterSettings {
    static let watchRoute = "watch-route"

    /// This Mac takes its shared settings, and Home, from another.
    static var followsCoordinator: Bool { membership != nil }

    static func isServiceField(_ key: String) -> Bool { service(of: key) != nil }

    private static func service(of key: String) -> String? {
        if key == "watchInternetRouteEnabled" { return watchRoute }
        return key.contains("OpenAIEndpoint") || key.hasPrefix("openAIEndpoint") ? ClusterServices.modelAPI : nil
    }

    /// Moves those fields to their service's page, after the members and the services that have one.
    static func withServices(_ all: [[String: Any]], membership own: ClusterMember.Membership?, device: String) -> [[String: Any]] {
        var pages = all, moved: [String: [[String: Any]]] = [:]
        for p in pages.indices {
            var sections = pages[p]["sections"] as? [[String: Any]] ?? []
            for i in sections.indices {
                var kept: [[String: Any]] = []
                for field in sections[i]["fields"] as? [[String: Any]] ?? [] {
                    guard let key = field["key"] as? String, let name = service(of: key) else { kept.append(field); continue }
                    moved[name, default: []].append(field)
                }
                sections[i]["fields"] = kept
            }
            pages[p]["sections"] = sections.filter { !($0["fields"] as? [[String: Any]] ?? []).isEmpty }
        }
        guard let p = pages.firstIndex(where: { $0["id"] as? String == "macs" }) else { return all }
        var sections = pages[p]["sections"] as? [[String: Any]] ?? []
        for (name, title) in [(ClusterServices.modelAPI, "OpenAI-compatible API"), (watchRoute, "Apple Watch over the internet")] {
            guard let fields = moved[name] else { continue }
            let id = "service.\(name)"
            func info(_ key: String, _ label: String, _ value: String) -> [String: Any] { ["key": "cluster.\(id).\(key)", "type": "info", "label": label, "value": value] }
            if let i = sections.firstIndex(where: { $0["id"] as? String == id }) { // It runs, so its own rows are there.
                sections[i]["fields"] = (sections[i]["fields"] as? [[String: Any]] ?? []) + fields.filter { $0["key"] as? String != "openAIEndpointStatus" }
                continue
            }
            let on = fields.contains { ($0["key"] as? String).map { ["openAIEndpointEnabled", "watchInternetRouteEnabled"].contains($0) } == true && $0["value"] as? Bool == true }
            let place = name == watchRoute ? "\(own?.coordinatorName ?? device), where Home runs" : "Any device that has Cantrip on a Mac"
            let section: [String: Any] = ["id": id, "title": title, "scopeLabel": "All devices", "link": true, "summary": on ? "On" : "Off",
                                          "fields": [info("runsOn", "Runs on", place)] + fields]
            let at = (sections.lastIndex { ($0["id"] as? String).map { $0.hasPrefix("service.") || $0.hasPrefix("member.") || $0 == "cluster" } == true } ?? -1) + 1
            sections.insert(section, at: at)
        }
        pages[p]["sections"] = sections
        return pages
    }
}

extension ServiceKeeper {
    /// What the service pages show.
    func view() -> [DevicesView.Service] {
        let all = definitions(), names = names()
        guard !all.isEmpty, let (rows, me) = ClusterSettings.host.withKernel({ ($0.services(), $0.coordinatorId ?? "") }) else { return [] }
        return rows.compactMap { p in
            guard let d = all[p.name] else { return nil }
            let choice = choose(p.name, d, me: me)
            let others = names.keys.filter { $0 != p.deviceId }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            return .init(p, d, portProblem: portProblems[p.name] ?? "", targets: others.filter { choice.reasons[$0] == nil },
                         refusals: others.compactMap { id in choice.reasons[id].map { .init(name: names[id] ?? id, reason: $0) } })
        }
    }
}
#endif
