import Foundation

/// Owner-only controls. Credentials are never part of this contract.
struct FamiliarBotPanel: Codable, Equatable, Sendable {
    struct File: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let text: String
    }
    struct Routine: Codable, Equatable, Identifiable, Sendable {
        var id: UUID
        var name: String
        var detail: String
        var enabled: Bool
        var event: Bool
    }
    struct Resource: Codable, Equatable, Identifiable, Sendable {
        var id: UUID
        var name: String
        var owned: Bool
        var readers: Set<UUID>
        var instructions: String? = nil
    }
    var id: UUID
    var revision: UUID
    var memory: String
    var routines: [Routine]
    var pages: [Resource]
    var skills: [Resource]
    var collaborators: Set<UUID>
    var schedulerEnabled: Bool
    var files: [File] = []
}

struct FamiliarBotChange: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case memory, skill, removeSkill, runSkill, sharePage, link, handoff
        case schedule, watch, toggleSchedule, toggleWatch, removeSchedule, removeWatch
    }
    let action: Action
    var revision: UUID? = nil
    var id: UUID? = nil
    var name: String? = nil
    var text: String? = nil
    var readers: Set<UUID>? = nil
    var enabled: Bool? = nil
    var hour: Int? = nil
    var minute: Int? = nil
    var timeZone: String? = nil
    var weekdaysOnly: Bool? = nil
    var diskThresholdGB: Int? = nil
}
