import Foundation

/// Tabs decoded from the saved copy off the main thread, by part name.
struct CantripSavedTabs: @unchecked Sendable {
    var sessions: [String: CantripRemoteSession] = [:]
}

/// The saved copy holds up to sixteen tabs with their transcripts. A cold launch shows the tab
/// list and Home, so only those are decoded before the first frame; the tabs wait as bytes
/// (`pendingSavedTabs`) and are decoded off the main thread, or one at once when it is opened.
extension CantripRemoteModel {
    /// Keeps the saved tabs' bytes and starts decoding them away from the main thread. A tab that
    /// is already selected is decoded here, since it is on screen.
    func deferSavedTabs(_ bodies: [String: Data], pairing key: String) {
        pendingSavedTabs = bodies
        guard !bodies.isEmpty else { return }
        if let selectedSessionID, takeSavedTab(selectedSessionID), selectedSession == nil {
            selectedSession = detailCache[selectedSessionID]
        }
        let waiting = pendingSavedTabs
        guard !waiting.isEmpty else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let decoded = CantripSavedTabs(sessions: waiting.compactMapValues(CantripRemoteAPI.savedSession))
            await self?.drawSavedTabs(decoded, pairing: key)
        }
    }

    /// Caches the decoded tabs that are still waiting: not one that was opened, answered by the
    /// Mac or closed there meanwhile, and none after a switch of Macs.
    func drawSavedTabs(_ decoded: CantripSavedTabs, pairing key: String) {
        guard savedCopyPairing == key else { return }
        var drawn: [String] = []
        var parts: Set<String> = []
        for (name, session) in decoded.sessions where pendingSavedTabs[name] != nil {
            guard detailCache[session.id] == nil, Self.savedPart(forSession: session.id) == name else { continue }
            detailCache[session.id] = session
            drawn.append(session.id)
            parts.insert(name)
        }
        pendingSavedTabs = [:]
        guard !drawn.isEmpty else { return }
        // Oldest in the cache, as when they were decoded before everything else.
        cacheOrder.insert(contentsOf: drawn, at: 0)
        savedCopyParts.formUnion(parts)
        transcriptRevision += 1
    }

    /// Decodes one waiting tab now, for the caller about to show it. False when none was waiting.
    @discardableResult
    func takeSavedTab(_ id: String) -> Bool {
        guard !pendingSavedTabs.isEmpty else { return false }
        let name = CantripSavedCopy.Part.tab(id)
        guard let body = pendingSavedTabs.removeValue(forKey: name), detailCache[id] == nil,
              let session = CantripRemoteAPI.savedSession(body), session.id == id else { return false }
        detailCache[id] = session
        cacheOrder.insert(id, at: 0)
        savedCopyParts.insert(name)
        return true
    }

    /// The tab list from the Mac no longer has these tabs: they are dropped like cached ones.
    func dropSavedTabs(keeping ids: Set<String>) {
        guard !pendingSavedTabs.isEmpty else { return }
        pendingSavedTabs = pendingSavedTabs.filter { ids.contains(String($0.key.dropFirst("tab-".count))) }
    }
}
