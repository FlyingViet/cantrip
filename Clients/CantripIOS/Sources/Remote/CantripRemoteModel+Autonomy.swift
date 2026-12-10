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
    }

    func refreshHomeGoals(force: Bool = false) async {
        guard isConfigured, !homeGoalsRefreshInFlight, homeGoalChangingID == nil else { return }
        homeGoalsRefreshInFlight = true
        defer { homeGoalsRefreshInFlight = false }
        let revision = force ? nil : homeGoalsFetched.flatMap { $0.goals == homeGoals ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeGoals(ifChangedFrom: revision) }
            if let snapshot {
                applyGoalsSnapshot(snapshot)
            }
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
        homeLeasesRefreshInFlight = true
        defer { homeLeasesRefreshInFlight = false }
        let revision = force ? nil : homeLeasesFetched.flatMap { $0.leases == homeLeases ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeLeases(ifChangedFrom: revision) }
            if let snapshot {
                applyLeasesSnapshot(snapshot)
            }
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
        if let rev = snapshot.revision {
            homeLeasesFetched = (rev, snapshot.leases)
        }
    }
}
