import Foundation

// MARK: - `cantrip tab model` and the `cantrip-tab-control` "model" action

/// A tab's model choice as `cantrip tab model` reads it, or after it changed it.
struct TabModelResult {
    let tabID: UUID
    let tabTitle: String
    /// The backend the tab runs on, and its own one (nil follows the Mac's).
    let backend: String
    let ownBackend: String?
    /// The model and effort the tab asks for ("" model: the backend's default).
    let model: String
    let effort: String
    /// pinned | inherited | tier | default (`ChatSession.ModelRouting`).
    let routing: String
    /// Smart tier routing chooses this tab's model per turn.
    let routed: Bool
    let routingLabel: String
    let smartRoutingEnabled: Bool
    /// What smart routing picked for the tab's latest turn, when it picked something else.
    let lastRoutedModel: String?
    let lastRoutedReason: String?
    let revision: String
    /// Set after a change: what changed, in one line.
    var changed: String?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "ok": true, "action": "model", "tabID": tabID.uuidString, "tabTitle": tabTitle,
            "backend": backend, "model": model, "effort": effort, "routing": routing, "routed": routed,
            "routingLabel": routingLabel, "smartRoutingEnabled": smartRoutingEnabled, "revision": revision,
            "text": text,
        ]
        obj["ownBackend"] = ownBackend
        obj["lastRoutedModel"] = lastRoutedModel
        obj["lastRoutedReason"] = lastRoutedReason
        obj["changed"] = changed
        return obj
    }

    var text: String {
        var lines: [String] = []
        if let changed { lines.append(changed) }
        lines.append("“\(tabTitle)” (\(tabID.uuidString))")
        lines.append("Backend: \(backend)" + (ownBackend == nil ? " (the Mac's)" : ""))
        lines.append("Model: \(model.isEmpty ? "backend default" : model)" + (effort.isEmpty ? "" : " · effort \(effort)"))
        lines.append("Choice: \(routingLabel)" + (smartRoutingEnabled ? "" : " (Smart tier routing is off)"))
        if let lastRoutedModel {
            lines.append("Latest turn: \(lastRoutedReason ?? "Smart routing picked \(lastRoutedModel)")")
        }
        return lines.joined(separator: "\n")
    }
}

extension TabControlService {
    /// `cantrip tab model TAB [MODEL|TIER|default] [--effort E] [--backend NAME]`: with no change, the
    /// tab's backend, model, effort and whether it's pinned or routed; otherwise saves through the
    /// same revision-checked `updateModelSettings` the Remote API uses. A model named here is the
    /// owner's own pin; `default` or a tier hands the choice back to the Mac and smart routing.
    @MainActor
    static func model(
        tabReference: String,
        model rawModel: String?,
        effort rawEffort: String?,
        backend rawBackend: String?,
        revision: String? = nil,
        from callerID: UUID?,
        manager: SessionManager
    ) throws -> TabModelResult {
        let target = try resolveTab(reference: tabReference, from: callerID, manager: manager)
        guard !target.isLocalPrivate else {
            throw TabControlError(409, "Private Local cannot use cloud models. Open Private Local Settings.")
        }
        guard !target.isPrivate || callerID == nil || callerID == target.id else {
            throw TabControlError(403, "A private tab's model changes only in its own Tab Settings.")
        }
        guard !target.isCantripHomeBackground else {
            throw TabControlError(409, "Background runs use Cantrip Home's model. Change it in Home.")
        }
        let model = rawModel?.trimmingCharacters(in: .whitespaces)
        let effort = rawEffort?.trimmingCharacters(in: .whitespaces).lowercased()
        let backendChange = try rawBackend.map(Self.backendChange) ?? .unchanged
        guard model != nil || effort != nil || backendChange != .unchanged else {
            return snapshot(of: target)
        }
        let current = revision ?? target.modelSettingsRevision
        do {
            if model == nil, effort == nil {
                try target.updateModelSettings(nil, revision: current, backend: backendChange, keepsSelection: true)
            } else {
                let selection: SessionModelSelection?
                switch model?.lowercased() {
                case "default", "mac", "auto":
                    guard effort == nil else {
                        throw TabControlError(400, "`default` follows the Mac's model and effort; leave out --effort.")
                    }
                    selection = nil
                case nil:
                    // Only the effort changes: on the tab's own model, or the Mac's.
                    var kept = target.tabMetadata.modelSettings(for: Self.modelBackend(of: target, change: backendChange))
                        ?? target.settings.tabModelDefaults(for: Self.modelBackend(of: target, change: backendChange))
                    kept.effort = effort ?? ""
                    selection = kept
                case .some(let name):
                    let tier = ModelTier(model: name)
                    selection = SessionModelSelection(model: tier?.rawValue ?? name, effort: effort ?? "", contextTier: "")
                }
                try target.updateModelSettings(selection, revision: current, backend: backendChange)
            }
        } catch let error as SessionModelSettingsError {
            throw TabControlError(error.status, error.message)
        }
        var result = snapshot(of: target)
        result.changed = "Saved “\(target.title)”: \(result.routingLabel.lowercased()) on \(result.backend)."
        Log.write("tab-model: \(callerID == nil ? "terminal" : callerID == ChatSession.cantripHomeID ? "home" : "tab") set "
                  + "\(target.id.uuidString.prefix(8)) to \(result.routing) \(result.model.isEmpty ? "default" : result.model)")
        return result
    }

    @MainActor
    static func snapshot(of tab: ChatSession) -> TabModelResult {
        let kind = tab.modelSettingsBackend
        let own = tab.tabMetadata.modelSettings(for: kind)
        let selection = own ?? tab.settings.tabModelDefaults(for: kind)
        let smart = tab.currentRunSmartRouting.flatMap { $0.smartRouted ? $0 : nil }
        return TabModelResult(
            tabID: tab.id, tabTitle: tab.title, backend: tab.effectiveBackendKind.rawValue,
            ownBackend: tab.tabMetadata.backend?.rawValue,
            model: tab.settings.effectiveModel(kind, chosen: selection.model), effort: selection.effort,
            routing: tab.modelRouting(own).rawValue, routed: tab.isModelRouted(own),
            routingLabel: tab.modelRoutingLabel(own), smartRoutingEnabled: tab.settings.smartTierRoutingEnabled,
            lastRoutedModel: smart?.resolution?.model, lastRoutedReason: smart?.reason,
            revision: tab.modelSettingsRevision
        )
    }

    /// "mac" (or "default") for the Mac's backend, else a tab backend by name or short name.
    static func backendChange(_ raw: String) throws -> TabBackendChange {
        let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if ["mac", "default"].contains(name) { return .mac }
        let aliases: [String: BackendKind] = [
            "claude": .claudeCode, "claude-code": .claudeCode, "claudecode": .claudeCode,
            "copilot": .copilot, "gh": .copilot, "codex": .codex, "openai": .codex,
            "agy": .antigravity, "antigravity": .antigravity, "acp": .acp,
        ]
        let kind = aliases[name] ?? AppSettings.tabBackends.first { $0.rawValue.lowercased() == name }
        guard let kind, AppSettings.tabBackends.contains(kind) else {
            throw TabControlError(400, "--backend takes mac, copilot, claude, codex, antigravity or acp.")
        }
        return .backend(kind)
    }

    @MainActor
    private static func modelBackend(of tab: ChatSession, change: TabBackendChange) -> BackendKind {
        switch change {
        case .unchanged: return tab.modelSettingsBackend
        case .mac: return AppSettings.tabModelBackend(for: tab.settings.backend)
        case .backend(let kind): return AppSettings.tabModelBackend(for: kind)
        }
    }
}
