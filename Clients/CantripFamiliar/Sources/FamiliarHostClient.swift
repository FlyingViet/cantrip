import Foundation

/// What a Mac says about Familiar's suggestion actions beyond the shared list.
struct FamiliarSuggestionCapabilities: Decodable, Equatable {
    /// The Mac runs an edited prompt when Approve sends one. Older Macs ignore the field and would
    /// run the original, so Familiar only offers in-place editing when this is true.
    var supportsEditedApproval: Bool?
}

extension CantripRemoteModel {
    /// Approves a suggestion: the Mac starts its work (an edited prompt replaces the suggested one
    /// for `ask` suggestions on Macs that support it).
    func approveFamiliarSuggestion(id: String, editedPrompt: String?) async throws -> CantripSuggestionAcceptResult {
        var object: [String: Any] = [:]
        if let editedPrompt { object["prompt"] = editedPrompt }
        let body = try JSONSerialization.data(withJSONObject: object)
        let path = try CantripRemoteAPI.homeSuggestionPath(id, "accept")
        return try await performIndependentWrite { try await $0.request(path: path, method: "POST", body: body) }
    }

    func familiarSuggestionCapabilities() async throws -> FamiliarSuggestionCapabilities {
        try await performHistoryRead { try await $0.request(path: "/api/v1/home/suggestions") }
    }

    /// Home's tasks with their records, read-only, for the dashboard.
    func familiarDashboardTasks(ifChangedFrom revision: String?) async throws -> CantripHomeTasksSnapshot? {
        try await performHistoryRead { try await $0.homeTasks(ifChangedFrom: revision) }
    }

    /// Home's Upcoming list (what the Mac will run later), read-only; changes go through
    /// `cancelHomeUpcoming` / `resumeHomeUpcoming`.
    func familiarUpcoming(ifChangedFrom revision: String?) async throws -> CantripHomeUpcomingSnapshot? {
        try await performHistoryRead { try await $0.homeUpcoming(ifChangedFrom: revision) }
    }
}
