import Foundation

extension ChatSession {
    struct ScopedTurn {
        let run: UUID
        let config: ScopedContext
        let grant: ScopedContext.Grant
        let vault: String
        let backend: BackendKind
        var memoryEnabled = true
        let permittedSkills: [String]
    }

    var allowsPersonalAmbient: Bool {
        !ScopedContext.enabled || ((isCantripHome || isFamiliar) && !isPrivate && !isFamiliarBot)
    }

    /// Approval and TurnStart hooks can outlive the grant that prepared a request.
    func scopedDispatchAllowed() -> Bool {
        guard let turn = scopedTurn else { return true }
        guard currentRunID == turn.run, settings.memoryEnabled == turn.memoryEnabled, settings.memoryPath == turn.vault,
              let role = scopedRole, ScopedContext.current() == turn.config,
              turn.config.grant(for: role) == turn.grant else { return false }
        if !turn.memoryEnabled { return true }
        return turn.config.permittedSkills(turn.grant, backend: turn.backend, library: .init()) == turn.permittedSkills
    }

    func checkScopedDispatch() -> Bool {
        guard scopedDispatchAllowed() else {
            cancel(keepQueue: true)
            deliveryStatus = "Not sent: context permissions changed. Send again to use the current permissions."
            return false
        }
        return true
    }

    func selectInitialProject(for request: String) {
        guard ScopedContext.enabled, isCodingProjectTab, messages.isEmpty, !isStreaming, queued.isEmpty,
              currentRunID == nil, restoredRun == nil, lastRunOutcome == nil,
              workdir == NSHomeDirectory(), UserDefaults.standard.object(forKey: TabDefaults.workdir(id)) == nil,
              let title = tabMetadata.customTitle, ChildTabStore.shared.record(id) == nil,
              SpecialistAgentRuntimeRegistry.consultScope(forChildID: id) == nil,
              let folder = ScopedContext.current()?.initialDirectory(title: title, request: request, tab: id)
        else { return }
        workdir = folder
    }

    var scopedRole: ScopedContext.Role? {
        guard !isPrivate, !isLocalPrivate, !isFamiliarBot, privateStorageError == nil,
              cantripHomeShadow == nil, !activeConsolidationRequiresLocalOnly,
              SpecialistAgentRuntimeRegistry.consultScope(forChildID: id) == nil else { return nil }
        if isCantripHome { return .home }
        if isFamiliar { return .familiar }
        if isCantripHomeBackground {
            guard let task = cantripHomeTask else { return nil }
            if let owner = effectiveSpecialistAgentID {
                guard let agent = SpecialistAgentStore.shared.agent(id: owner), agent.isFamiliarBot != true else { return nil }
                return .task(task.id, owner: owner, coding: agent.canAccessCodingProjects)
            }
            return .task(task.id, owner: nil, coding: false)
        }
        if let agent = specialistAgent { return .specialist(agent.id, coding: agent.canAccessCodingProjects) }
        guard isCodingProjectTab else { return nil }
        return .project(id, directory: workdir, child: ChildTabStore.shared.record(id) != nil)
    }

    func learnScopedProcedure(run: UUID, snapshot: (HarnessTurnProfile, HarnessAcceptance)?, now: Date) {
        guard let turn = scopedTurn, turn.run == run, ScopedContext.enabled, settings.memoryEnabled, turn.memoryEnabled,
              turn.vault == settings.memoryPath, turn.grant.learningKey != nil,
              let role = scopedRole, turn.config.grant(for: role) == turn.grant,
              let route = promptRoute, !route.restricted, route.backend != .localModel,
              let (profile, acceptance) = snapshot,
              let reply = messages.last(where: { $0.role == .assistant && $0.runID == run }) else { return }
        let witness = ContextKnowledge.Witness(run: run, tab: id, date: now, proof: profile.observed)
        let skills = ContextKnowledge.usedSkills(in: reply.activities, permitted: turn.permittedSkills)
        let text = reply.text
        ContextKnowledge.writes.async {
            guard ScopedContext.current() == turn.config, !HomeRole.memoryIsCopy else { return }
            do {
                try ContextKnowledge(vault: turn.vault, now: now).record(
                    turn.grant, config: turn.config, reply: text, skills: skills, witness: witness, acceptance: acceptance)
            } catch { Log.write("scoped context: could not persist verified procedure") }
        }
    }
}
