import Foundation

extension RemoteControlServer {
    @MainActor
    func handleBotControls(_ id: UUID, request: HTTPRequest, on connection: RemoteRequestConnection) {
        let bots = SpecialistAgentStore.shared
        do {
            switch request.method {
            case "GET": break
            case "POST":
                guard request.body.count <= 32_768 else { throw CantripHomeError(413, "Bot change too large.") }
                let change = try JSONDecoder().decode(FamiliarBotChange.self, from: request.body)
                try bots.applyBotChange(change, to: id, manager: manager)
            default: throw CantripHomeError(405, "Method not allowed.")
            }
            let panel = try bots.botPanel(id)
            sendEncoded(on: connection) { try JSONEncoder().encode(panel) }
        } catch let e as CantripHomeError {
            sendError(e.status, e.message, on: connection)
        } catch let e as SpecialistAgentError {
            sendError(e.status, e.localizedDescription, on: connection)
        } catch let e as EventTriggerError {
            sendError(e.status, e.message, on: connection)
        } catch is DecodingError {
            sendError(400, "Invalid bot change.", on: connection)
        } catch {
            Log.write("bots: could not process \(id): \(error.localizedDescription)")
            sendError(500, "The Mac couldn't save this change.", on: connection)
        }
    }
}

extension SpecialistAgentStore {
    func botPanel(_ id: UUID) throws -> FamiliarBotPanel {
        guard let agent = agent(id: id), agent.isFamiliarBot == true, let book = botNotebooks[id] else {
            throw CantripHomeError(404, "Bot not found.")
        }
        var routines = CantripHomeStore.shared.tasks.filter { $0.ownerAgentID == id && $0.isScheduled }.map {
            FamiliarBotPanel.Routine(id: $0.id, name: $0.title, detail: "\($0.schedule.summary) · \($0.state.rawValue)",
                                     enabled: $0.enabled, event: false)
        }
        for event in EventTriggerEngine.shared.list() where event.targetKind == "agent" && event.targetAgentID == id {
            routines.append(.init(id: event.id, name: event.name, detail: event.conditionSummary,
                                  enabled: event.enabled, event: true))
        }
        let pages = HomeSpaces.shared.all.filter { botCanReadPage($0, as: id) }.map {
            FamiliarBotPanel.Resource(id: $0.id, name: $0.name, owned: $0.ownerAgentID == id,
                                      readers: book.pageReaders[$0.id] ?? [])
        }
        let skills = botSkills(for: id).map { skill in
            let owned = book.skills.contains { $0.id == skill.id }
            return FamiliarBotPanel.Resource(id: skill.id, name: skill.name, owned: owned,
                                             readers: owned ? skill.readers : [], instructions: skill.instructions)
        }
        let linked = agent.allowedCollaborators.filter { canConsult(from: id, to: $0).allowed }
        return FamiliarBotPanel(id: id, revision: book.revision, memory: book.memory, routines: routines,
                                pages: pages, skills: skills, collaborators: Set(linked),
                                schedulerEnabled: AppSettings.shared.cantripHomeEnabled,
                                files: try FamiliarBotNotebook.files(for: id))
    }

    func applyBotChange(_ change: FamiliarBotChange, to id: UUID, manager: SessionManager?) throws {
        guard let bot = agent(id: id), bot.isFamiliarBot == true, var book = botNotebooks[id] else {
            throw CantripHomeError(404, "Bot not found.")
        }
        let unavailable = CantripHomeError(404, "This item is no longer available to this bot.")
        let invalid = CantripHomeError(422, "Check the details and try again.")
        let name = (change.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (change.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let home = CantripHomeStore.shared
        let events = EventTriggerEngine.shared
        switch change.action {
        case .memory, .skill, .removeSkill, .sharePage:
            guard let revision = change.revision else { throw invalid }
            switch change.action {
            case .memory:
                guard change.text != nil else { throw invalid }
                book.memory = text
            case .skill:
                let skill = FamiliarBotNotebook.Skill(id: change.id ?? UUID(), name: name, instructions: text,
                                                      readers: change.readers ?? [])
                if change.id != nil {
                    guard let i = book.skills.firstIndex(where: { $0.id == skill.id }) else { throw unavailable }
                    book.skills[i] = skill
                } else {
                    book.skills.append(skill)
                }
            case .removeSkill:
                guard let i = book.skills.firstIndex(where: { $0.id == change.id }) else { throw unavailable }
                book.skills.remove(at: i)
            case .sharePage:
                guard let pageID = change.id, HomeSpaces.shared.find(pageID)?.ownerAgentID == id,
                      let readers = change.readers else { throw unavailable }
                book.pageReaders[pageID] = readers.isEmpty ? nil : readers
            default: throw invalid
            }
            try saveBotNotebook(book, for: id, replacing: revision)
        case .link:
            guard let target = change.id, target != id, let other = agent(id: target),
                  other.isFamiliarBot == true, let enabled = change.enabled else { throw unavailable }
            if enabled && (!bot.collaborateWithAgents || !other.collaborateWithAgents) {
                throw CantripHomeError(403, "Enable collaboration in both bot profiles first.")
            }
            func links(_ agent: SpecialistAgent, _ peer: UUID) -> SpecialistAgentPatch {
                let rest = agent.allowedCollaborators.filter { $0 != peer }
                return SpecialistAgentPatch(allowedCollaborators: enabled ? rest + [peer] : rest)
            }
            try batchUpdate([(id, links(bot, target)), (target, links(other, id))])
        case .handoff, .runSkill:
            guard let manager, let item = change.id else { throw unavailable }
            let target: SpecialistAgent
            let prompt: String
            if change.action == .handoff {
                guard let peer = agent(id: item), canConsult(from: id, to: item).allowed else { throw unavailable }
                guard !text.isEmpty, text.count <= 4_000 else { throw invalid }
                target = peer
                prompt = "Handoff from \(bot.name) (only this brief was shared):\n\(text)"
            } else {
                guard let skill = botSkills(for: id).first(where: { $0.id == item }) else { throw unavailable }
                target = bot
                prompt = "Run skill: \(skill.name)\n\(skill.instructions)"
            }
            let session = manager.ensureAgentSession(for: target)
            try session.validateBotMessage(prompt)
            guard session.privateStorageError == nil else { throw CantripHomeError(503, "Conversation storage unavailable.") }
            session.submitRemote(prompt, mode: .queue)
            if change.action == .handoff {
                recordComms(.init(kind: .handoff, fromID: id, fromLabel: bot.name, toID: target.id,
                                  toLabel: target.name, summary: "Owner-approved brief", status: "submitted"))
            }
        case .schedule:
            guard let hour = change.hour, let minute = change.minute, (0...23).contains(hour), (0...59).contains(minute),
                  let zone = change.timeZone, TimeZone(identifier: zone) != nil else { throw invalid }
            try FamiliarBotNotebook.checkText(name + "\n" + text)
            let weekdays = change.weekdaysOnly == true
            let schedule = CantripHomeSchedule(kind: .weekdays, summary: "", timeZone: zone,
                                               weekdays: weekdays ? [2, 3, 4, 5, 6] : Array(1...7), hour: hour, minute: minute)
            var proposal = CantripHomeTaskProposal(id: nil, title: name, prompt: text, schedule: schedule)
            proposal.ownerAgentID = id
            _ = try home.create(proposal)
        case .toggleSchedule, .removeSchedule:
            guard let task = home.tasks.first(where: { $0.id == change.id && $0.ownerAgentID == id && $0.isScheduled }) else {
                throw unavailable
            }
            guard task.state != .running else { throw CantripHomeError(409, "Wait until this run finishes.") }
            if change.action == .removeSchedule { try home.delete(id: task.id) }
            else if let enabled = change.enabled { _ = try home.update(id: task.id, update: .init(title: nil, prompt: nil, enabled: enabled)) }
            else { throw invalid }
        case .watch:
            guard let threshold = change.diskThresholdGB, (1...10_000).contains(threshold) else { throw invalid }
            try FamiliarBotNotebook.checkText(name)
            _ = try events.add(.init(name: name, kind: .metricThreshold, targetKind: "agent", targetAgentID: id,
                                     cooldownSeconds: 3600, dedupeWindowSeconds: 3600, watchPath: nil, jsonFieldPath: nil,
                                     matchOperator: "lt", expectedValue: nil, watchPID: nil, containerName: nil,
                                     metricKind: "free_disk_gb", thresholdValue: Double(threshold)))
        case .toggleWatch, .removeWatch:
            guard let event = events.list().first(where: { $0.id == change.id && $0.targetKind == "agent" && $0.targetAgentID == id }) else {
                throw unavailable
            }
            if change.action == .removeWatch { try events.remove(id: event.id) }
            else if let enabled = change.enabled { _ = try events.setEnabled(id: event.id, enabled: enabled) }
            else { throw invalid }
        }
    }
}
