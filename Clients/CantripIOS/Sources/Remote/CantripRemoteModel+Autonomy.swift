import Foundation

@MainActor
extension CantripRemoteModel {
    func resetAutonomyState() {
        homeGoals = []
        homeGoalsSupported = false
        homeGoalsError = nil
        homeGoalChangingID = nil
        homeGoalsFetched = nil
        homeGoalsRefreshInFlight = false

        homeLeases = []
        homeLeaseDefinitions = []
        homeLeaseMemory = nil
        homeLeasesSupported = false
        homeLeasesError = nil
        homeLeaseChangingID = nil
        homeLeasesFetched = nil
        homeLeasesRefreshInFlight = false

        homeDecisions = []
        homeDecisionsSupported = false
        homeDecisionsError = nil
        homeDecisionResolvingID = nil
        homeDecisionsFetched = nil
        homeDecisionsRefreshInFlight = false
    }

    func refreshHomeGoals(force: Bool = false) async {
        guard isConfigured, !homeGoalsRefreshInFlight, homeGoalChangingID == nil else { return }
        let targetRev = hostHomeRevisions?.goals
        if !force, let targetRev, syncedHomeRevisions.goals == targetRev { return }
        homeGoalsRefreshInFlight = true
        defer { homeGoalsRefreshInFlight = false }
        let revision = force ? nil : homeGoalsFetched.flatMap { $0.goals == homeGoals ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeGoals(ifChangedFrom: revision) }
            if let snapshot {
                applyGoalsSnapshot(snapshot)
            }
            if let targetRev { syncedHomeRevisions.goals = targetRev }
            if !homeGoalsSupported { homeGoalsSupported = true }
            if homeGoalsError != nil { homeGoalsError = nil }
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            homeGoalsSupported = false
            homeGoals = []
            homeGoalsFetched = nil
            homeGoalsError = nil
        } catch {
            if homeGoalsSupported {
                homeGoalsError = error.localizedDescription
            }
        }
    }

    func refreshHomeLeases(force: Bool = false) async {
        guard isConfigured, !homeLeasesRefreshInFlight, homeLeaseChangingID == nil else { return }
        let targetRev = hostHomeRevisions?.leases
        if !force, let targetRev, syncedHomeRevisions.leases == targetRev { return }
        homeLeasesRefreshInFlight = true
        defer { homeLeasesRefreshInFlight = false }
        let revision = force ? nil : homeLeasesFetched.flatMap { $0.leases == homeLeases ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeLeases(ifChangedFrom: revision) }
            if let snapshot {
                applyLeasesSnapshot(snapshot)
            }
            if let targetRev { syncedHomeRevisions.leases = targetRev }
            if !homeLeasesSupported { homeLeasesSupported = true }
            if homeLeasesError != nil { homeLeasesError = nil }
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            homeLeasesSupported = false
            homeLeases = []
            homeLeaseDefinitions = []
            homeLeaseMemory = nil
            homeLeasesFetched = nil
            homeLeasesError = nil
        } catch {
            if homeLeasesSupported {
                homeLeasesError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func pauseGoal(id: String) async -> Bool {
        await performGoalAction(id: id, action: "pause")
    }

    @discardableResult
    func resumeGoal(id: String) async -> Bool {
        await performGoalAction(id: id, action: "resume")
    }

    @discardableResult
    func cancelGoal(id: String) async -> Bool {
        await performGoalAction(id: id, action: "cancel")
    }

    @discardableResult
    func evaluateGoal(id: String) async -> Bool {
        await performGoalAction(id: id, action: "evaluate")
    }

    @discardableResult
    func captureGoalTelemetry(id: String, milestoneID: String? = nil) async -> Bool {
        guard homeGoalChangingID == nil else { return false }
        homeGoalChangingID = id
        defer { homeGoalChangingID = nil }
        do {
            let snapshot = try await performIndependentWrite { api in
                try await api.captureGoalTelemetry(id: id, milestoneID: milestoneID)
            }
            applyGoalsSnapshot(snapshot)
            homeGoalsError = nil
            await refreshHomeDecisions(force: true)
            return true
        } catch is CancellationError {
            return false
        } catch {
            homeGoalsError = error.localizedDescription
            return false
        }
    }

    func refreshHomeDecisions(force: Bool = false) async {
        guard isConfigured, !homeDecisionsRefreshInFlight, homeDecisionResolvingID == nil else { return }
        let targetRev = hostHomeRevisions?.decisions
        if !force, let targetRev, syncedHomeRevisions.decisions == targetRev { return }
        homeDecisionsRefreshInFlight = true
        defer { homeDecisionsRefreshInFlight = false }
        let revision = force ? nil : homeDecisionsFetched.flatMap { $0.decisions == homeDecisions ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeDecisions(ifChangedFrom: revision) }
            if let snapshot {
                applyDecisionsSnapshot(snapshot)
            }
            if let targetRev { syncedHomeRevisions.decisions = targetRev }
            if !homeDecisionsSupported { homeDecisionsSupported = true }
            if homeDecisionsError != nil { homeDecisionsError = nil }
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            homeDecisionsSupported = false
            homeDecisions = []
            homeDecisionsFetched = nil
            homeDecisionsError = nil
        } catch {
            if homeDecisionsSupported {
                homeDecisionsError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func resolveDecision(id: String, optionID: String, source: String) async -> Bool {
        guard homeDecisionResolvingID == nil else { return false }
        homeDecisionResolvingID = id
        defer { homeDecisionResolvingID = nil }
        do {
            let snapshot = try await performIndependentWrite { api in
                try await api.resolveDecision(id: id, optionID: optionID, source: source)
            }
            applyDecisionsSnapshot(snapshot)
            homeDecisionsError = nil
            await refreshHomeGoals(force: true)
            await refreshHomeLeases(force: true)
            return true
        } catch is CancellationError {
            return false
        } catch {
            homeDecisionsError = error.localizedDescription
            return false
        }
    }

    private func applyDecisionsSnapshot(_ snapshot: CantripDecisionsSnapshot) {
        if homeDecisions != snapshot.decisions {
            homeDecisions = snapshot.decisions
        }
        if let rev = snapshot.revision {
            homeDecisionsFetched = (rev, snapshot.decisions)
        }
    }

    private func performGoalAction(id: String, action: String) async -> Bool {
        guard homeGoalChangingID == nil else { return false }
        homeGoalChangingID = id
        defer { homeGoalChangingID = nil }
        do {
            let snapshot = try await performIndependentWrite { api in
                try await api.goalAction(id: id, action: action)
            }
            applyGoalsSnapshot(snapshot)
            homeGoalsError = nil
            // Goal transitions may acquire or release resource leases immediately.
            await refreshHomeLeases(force: true)
            return true
        } catch is CancellationError {
            return false
        } catch {
            homeGoalsError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func releaseResourceLease(id: String) async -> Bool {
        guard homeLeaseChangingID == nil else { return false }
        homeLeaseChangingID = id
        defer { homeLeaseChangingID = nil }
        do {
            let snapshot = try await performIndependentWrite { api in
                try await api.releaseLease(id: id)
            }
            applyLeasesSnapshot(snapshot)
            homeLeasesError = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            homeLeasesError = error.localizedDescription
            return false
        }
    }

    private func applyGoalsSnapshot(_ snapshot: CantripGoalsSnapshot) {
        if homeGoals != snapshot.goals {
            homeGoals = snapshot.goals
        }
        if let rev = snapshot.revision {
            homeGoalsFetched = (rev, snapshot.goals)
        }
    }

    private func applyLeasesSnapshot(_ snapshot: CantripLeasesSnapshot) {
        if homeLeases != snapshot.leases {
            homeLeases = snapshot.leases
        }
        if homeLeaseDefinitions != snapshot.definitions {
            homeLeaseDefinitions = snapshot.definitions
        }
        if homeLeaseMemory != snapshot.memory {
            homeLeaseMemory = snapshot.memory
        }
        if homeHardwareGates != snapshot.hardwareGates {
            homeHardwareGates = snapshot.hardwareGates
        }
        if let rev = snapshot.revision {
            homeLeasesFetched = (rev, snapshot.leases)
        }
    }
}
