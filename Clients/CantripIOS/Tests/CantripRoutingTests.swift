import Foundation
import Network
import XCTest
@testable import Hermes

private final class RoutingTestConnections: @unchecked Sendable {
    // Accessed only on the test listener's serial queue.
    var values: [NWConnection] = []
}

@MainActor
final class CantripRoutingTests: XCTestCase {
    private let lan = CantripTransport.lan(.hostPort(host: "127.0.0.1", port: 8765))
    private let remote = CantripTransport.remote(URL(string: "https://cantrip.example")!)

    func testTailscaleIsFirstAndNeverProbesHealthyLAN() async throws {
        let router = CantripRemoteRouter()
        var now = Date()
        router.now = { now }
        router.available = [lan, remote]
        for _ in 0..<3 {
            _ = try await router.perform(readOnly: true) { route in
                XCTAssertEqual(route, self.remote)
                return 1
            }
            let probe = router.recoverTailscale { _ in XCTFail("Healthy Tailscale needs no probes") }
            XCTAssertNil(probe)
            now = now.addingTimeInterval(31)
            router.available = [remote]
            router.available = [lan, remote]
        }
        _ = try await router.perform(readOnly: false) { route in
            XCTAssertEqual(route, self.remote)
            return 1
        }
    }

    func testFailedTailscaleBacksOffAndLANRemainsFirstUntilProbed() async throws {
        let router = CantripRemoteRouter()
        var now = Date()
        router.now = { now }
        router.available = [lan, remote]
        var calls: [CantripTransport] = []
        let operation: (CantripTransport) async throws -> Int = { route in
            calls.append(route)
            if route == self.remote { throw CantripRemoteError.transport("Offline") }
            return 1
        }
        _ = try await router.perform(readOnly: true, operation: operation)
        XCTAssertEqual(calls, [remote, lan])
        calls = []
        router.available = [lan]
        router.available = [lan, remote]
        _ = try await router.perform(readOnly: true, operation: operation)
        now = now.addingTimeInterval(31)
        _ = try await router.perform(readOnly: true, operation: operation)
        XCTAssertEqual(calls, [lan, lan], "Route changes and cooldown expiry must not stall reads")
    }

    func testMutationIsNotReplayedAndNextReadUsesLAN() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan, remote]
        var calls: [CantripTransport] = []
        do {
            _ = try await router.perform(readOnly: false) { route in
                calls.append(route)
                throw CantripRemoteError.transport("Response lost")
            }
            XCTFail("Mutation must report an uncertain failure")
        } catch {}
        XCTAssertEqual(calls, [remote])
        _ = try await router.perform(readOnly: true) { route in
            calls.append(route)
            return 1
        }
        XCTAssertEqual(calls, [remote, lan])
    }

    func testIndependentHistoryReaderKeepsHealthyRouteAndIsolatesFailures() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan, remote]
        _ = try await router.perform(readOnly: true) { route in
            if route == self.remote { throw CantripRemoteError.transport("Offline") }
            return 1
        }
        let reader = router.independentReader()
        XCTAssertEqual(reader.preferred, lan)
        do {
            _ = try await reader.perform(readOnly: true) { route in
                XCTAssertEqual(route, self.lan, "Do not retry a known-failing Tailscale route for every history page")
                throw CantripRemoteError.transport("Large page timed out")
            }
            XCTFail("A failed history download must surface its error")
        } catch CantripRemoteError.transport {}
        _ = try await router.perform(readOnly: true) { route in
            XCTAssertEqual(route, self.lan, "A large history failure must not demote the working polling route")
            return 1
        }
    }

    func testMutationPreparationFallsBackBeforeWritingOnlyToTheValidatedRoute() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan, remote]
        var reads: [CantripTransport] = []
        var writes: [CantripTransport] = []
        let result = try await router.performMutation(prepare: { route in
            reads.append(route)
            if route == self.remote { throw CantripRemoteError.transport("Offline") }
            return route
        }, operation: { route, prepared in
            XCTAssertEqual(route, prepared)
            writes.append(route)
            return 42
        })
        XCTAssertEqual(result, 42)
        XCTAssertEqual(reads, [remote, lan])
        XCTAssertEqual(writes, [lan])
        XCTAssertEqual(router.preferred, lan)
    }

    func testHealthyMutationPreparationNeverTouchesLAN() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan, remote]
        try await router.performMutation(prepare: { route in
            XCTAssertEqual(route, self.remote)
        }, operation: { route, _ in
            XCTAssertEqual(route, self.remote)
        })
        XCTAssertEqual(router.preferred, remote)
    }

    func testMutationProbesCoolingRoutesWithoutWaitingForPolling() async throws {
        for routes in [[lan], [remote], [remote, lan]] {
            let router = CantripRemoteRouter()
            router.available = routes
            do {
                _ = try await router.perform(readOnly: true) { _ in
                    throw CantripRemoteError.transport("Offline")
                }
                XCTFail("Expected routes to enter cooldown")
            } catch {}
            var reads: [CantripTransport] = []
            var writes: [CantripTransport] = []
            try await router.performMutation(prepare: { route in
                reads.append(route)
                if routes.count > 1, route == self.remote {
                    throw CantripRemoteError.transport("Still offline")
                }
            }, operation: { route, _ in
                writes.append(route)
            })
            XCTAssertEqual(reads, routes)
            XCTAssertEqual(writes, [routes.last!])
        }
    }

    func testPreparationCanUseCoolingBackupAfterTheHealthyRouteFails() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan]
        do {
            _ = try await router.perform(readOnly: true) { _ in
                throw CantripRemoteError.transport("LAN was offline")
            }
            XCTFail("Expected cooldown")
        } catch {}
        router.available = [remote, lan]
        var reads: [CantripTransport] = []
        try await router.performMutation(prepare: { route in
            reads.append(route)
            if route == self.remote { throw CantripRemoteError.transport("Tailscale offline") }
        }, operation: { route, _ in
            XCTAssertEqual(route, self.lan)
        })
        XCTAssertEqual(reads, [remote, lan])
    }

    func testFailedPreparationAndMissingRoutesAreDefiniteNonDelivery() async throws {
        for routes in [[], [remote, lan]] {
            let router = CantripRemoteRouter()
            router.available = routes
            var reads: [CantripTransport] = []
            do {
                try await router.performMutation(prepare: { route in
                    reads.append(route)
                    throw CantripRemoteError.transport("Offline")
                }, operation: { _, _ in
                    XCTFail("Preparation did not succeed")
                })
                XCTFail("Expected not sent")
            } catch CantripRemoteError.notSent(let reason) {
                XCTAssertTrue(reason.contains(routes.isEmpty ? "No healthy route" : "Offline"))
            }
            XCTAssertEqual(reads, routes)
        }
    }

    func testMutationHostRejectionsDoNotFallBackOrWrite() async throws {
        let errors: [CantripRemoteError] = [
            .authentication, .http(409, "Busy"), .decoding, .autoDeliveryUnsupported,
            .imagesUnsupported, .tabMetadataUnsupported, .queueRemovalUnsupported, .queueSendNowUnsupported,
            .startFreshUnsupported
        ]
        for error in errors {
            let router = CantripRemoteRouter()
            router.available = [remote, lan]
            var reads: [CantripTransport] = []
            do {
                try await router.performMutation(prepare: { route in
                    reads.append(route)
                    throw error
                }, operation: { _, _ in
                    XCTFail("Rejected preparation must not write")
                })
                XCTFail("Expected host rejection")
            } catch let received as CantripRemoteError {
                XCTAssertEqual(received.localizedDescription, error.localizedDescription)
            }
            XCTAssertEqual(reads, [remote])
        }
    }

    func testPreparedMutationIsNeverReplayedAfterAnUncertainResponse() async throws {
        for error in [CantripRemoteError.transport("Lost response"), .http(502, "Bad gateway"), .decoding] {
            let router = CantripRemoteRouter()
            router.available = [remote, lan]
            var reads: [CantripTransport] = []
            var writes: [CantripTransport] = []
            do {
                try await router.performMutation(prepare: { route in
                    reads.append(route)
                }, operation: { route, _ in
                    writes.append(route)
                    throw error
                })
                XCTFail("Expected write failure")
            } catch let received as CantripRemoteError {
                XCTAssertEqual(received.localizedDescription, error.localizedDescription)
            }
            XCTAssertEqual(reads, [remote])
            XCTAssertEqual(writes, [remote])
        }
    }

    func testPreparedMutationStaysPinnedWhenPreferredRouteChanges() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan]
        try await router.performMutation(prepare: { route in
            XCTAssertEqual(route, self.lan)
            router.available = [remote, lan]
            _ = try await router.perform(readOnly: true) { recovered in
                XCTAssertEqual(recovered, self.remote)
                return 1
            }
        }, operation: { route, _ in
            XCTAssertEqual(router.preferred, self.remote)
            XCTAssertEqual(route, self.lan)
        })
        XCTAssertEqual(router.preferred, remote, "A pinned write must not undo confirmed recovery")
    }

    func testResetOrRouteRemovalDuringPreparationPreventsWriting() async throws {
        for reset in [false, true] {
            let router = CantripRemoteRouter()
            router.available = [remote]
            do {
                try await router.performMutation(prepare: { _ in
                    if reset { router.reset() } else { router.available = [] }
                }, operation: { _, _ in
                    XCTFail("Stale preparation must not write")
                })
                XCTFail("Expected stale preparation failure")
            } catch is CancellationError {
                XCTAssertTrue(reset)
            } catch CantripRemoteError.notSent {
                XCTAssertFalse(reset)
            }
        }
    }

    func testCancelledPreparationCannotWriteOrFallBack() async throws {
        let router = CantripRemoteRouter()
        router.available = [remote, lan]
        var reads: [CantripTransport] = []
        do {
            try await router.performMutation(prepare: { route in
                reads.append(route)
                throw CancellationError()
            }, operation: { _, _ in
                XCTFail("Cancelled preparation must not write")
            })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(reads, [remote])
    }

    func testAuthenticationAndApplicationErrorsDoNotSwitchRoutes() async throws {
        for error in [CantripRemoteError.authentication, .http(409, "Busy"), .decoding] {
            let router = CantripRemoteRouter()
            router.available = [lan, remote]
            var calls = 0
            do {
                _ = try await router.perform(readOnly: true) { _ in
                    calls += 1
                    throw error
                }
                XCTFail("Expected host error")
            } catch {}
            XCTAssertEqual(calls, 1)
        }
    }

    func testClearCooldownsAndNoteSuccessSpeedUpResumeRecovery() async throws {
        let router = CantripRemoteRouter()
        var now = Date()
        router.now = { now }
        router.available = [remote, lan]

        // Remote fails and enters 15s cooldown; LAN takes over.
        _ = try await router.perform(readOnly: true) { route in
            if route == self.remote { throw CantripRemoteError.transport("Socket closed") }
            return 1
        }
        XCTAssertEqual(router.preferred, lan)

        // Clearing cooldowns on foreground resume allows immediate retry of remote when LAN is unavailable.
        router.available = [remote]
        router.clearCooldowns()
        var retried = false
        _ = try await router.perform(readOnly: true) { route in
            retried = true
            XCTAssertEqual(route, self.remote)
            return 2
        }
        XCTAssertTrue(retried)
        XCTAssertEqual(router.preferred, remote)

        // Independent reader success promotes a working route without demoting on failure.
        let fresh = CantripRemoteRouter()
        fresh.available = [remote, lan]
        fresh.noteSuccess(remote)
        XCTAssertEqual(fresh.preferred, remote)
    }

    func testRecoveryProbeDoesNotBlockLANAndPromotesTailscaleOnlyAfterSuccess() async throws {
        let router = CantripRemoteRouter()
        var now = Date()
        router.now = { now }
        router.available = [lan]
        _ = try await router.perform(readOnly: true) { _ in 1 }
        router.available = [lan, remote]
        let started = expectation(description: "Read-only recovery starts")
        var resume: CheckedContinuation<Void, Never>?
        let probe = router.recoverTailscale { route in
            XCTAssertEqual(route, self.remote)
            await withCheckedContinuation { continuation in
                resume = continuation
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 1)
        _ = try await router.perform(readOnly: true) { route in
            XCTAssertEqual(route, self.lan)
            return 1
        }
        XCTAssertEqual(router.preferred, lan)
        resume?.resume()
        await probe?.value
        XCTAssertEqual(router.preferred, lan, "One successful response is not stable recovery")
        XCTAssertNil(router.recoverTailscale { _ in XCTFail("Space out recovery confirmations") })
        now = now.addingTimeInterval(4)
        let confirmation = router.recoverTailscale { _ in }
        await confirmation?.value
        XCTAssertEqual(router.preferred, remote)
        _ = try await router.perform(readOnly: false) { route in
            XCTAssertEqual(route, self.remote)
            return 1
        }
    }

    func testFailedProbeLeavesLANHealthyAndBacksOff() async throws {
        for error in [CantripRemoteError.transport("Offline"), .authentication, .decoding] {
            let router = CantripRemoteRouter()
            var now = Date()
            router.now = { now }
            router.available = [lan]
            _ = try await router.perform(readOnly: true) { _ in 1 }
            router.available = [lan, remote]
            let probe = router.recoverTailscale { _ in throw error }
            await probe?.value
            XCTAssertEqual(router.preferred, lan)
            let retry = router.recoverTailscale { _ in XCTFail("Must back off failed probe") }
            XCTAssertNil(retry)
            now = now.addingTimeInterval(16)
            let recovered = router.recoverTailscale { route in
                XCTAssertEqual(route, self.remote)
            }
            await recovered?.value
            XCTAssertEqual(router.preferred, lan)
            now = now.addingTimeInterval(4)
            let confirmation = router.recoverTailscale { _ in }
            await confirmation?.value
            XCTAssertEqual(router.preferred, remote)
        }
    }

    func testCancelledRecoveryCannotPromoteAnOldRoute() async throws {
        for reset in [false, true] {
            let router = CantripRemoteRouter()
            router.available = [lan]
            _ = try await router.perform(readOnly: true) { _ in 1 }
            router.available = [lan, remote]
            let started = expectation(description: "Recovery starts before cancellation")
            var resume: CheckedContinuation<Void, Never>?
            let probe = router.recoverTailscale { _ in
                await withCheckedContinuation { continuation in
                    resume = continuation
                    started.fulfill()
                }
            }
            await fulfillment(of: [started], timeout: 1)
            if reset { router.reset() } else { router.cancelProbe() }
            resume?.resume()
            await probe?.value
            XCTAssertEqual(router.preferred, reset ? nil : lan)
        }
    }

    func testConfigurationResetRejectsOldCompletionAndClearsCooldown() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan]
        do {
            _ = try await router.perform(readOnly: true) { _ in
                router.reset()
                return 1
            }
            XCTFail("Old configuration must be cancelled")
        } catch is CancellationError {}
        XCTAssertNil(router.preferred)
        router.available = [remote]
        _ = try await router.perform(readOnly: true) { route in
            XCTAssertEqual(route, self.remote)
            return 1
        }
    }

    func testTailscaleOnlyHasNoLANRequestsOrProbes() async throws {
        let router = CantripRemoteRouter()
        router.available = [remote]
        _ = try await router.perform(readOnly: true) { route in
            XCTAssertEqual(route, self.remote)
            return 1
        }
        let probe = router.recoverTailscale { _ in XCTFail("Already using Tailscale") }
        XCTAssertNil(probe)
    }

    func testLANOnlyStillWorksWithoutTailscaleProbes() async throws {
        let router = CantripRemoteRouter()
        router.available = [lan]
        _ = try await router.perform(readOnly: true) { route in
            XCTAssertEqual(route, self.lan)
            return 1
        }
        let probe = router.recoverTailscale { _ in XCTFail("No Tailscale URL is saved") }
        XCTAssertNil(probe)
    }

    func testReadRetriesWhenEveryRouteIsCoolingDownButMutationDoesNot() async throws {
        for routes in [[lan], [remote], [remote, lan]] {
            let router = CantripRemoteRouter()
            router.available = routes
            do {
                _ = try await router.perform(readOnly: true) { _ in
                    throw CantripRemoteError.transport("Offline")
                }
                XCTFail("Both routes must fail")
            } catch {}
            do {
                _ = try await router.perform(readOnly: false) { _ in
                    XCTFail("Do not send on an unconfirmed failed route")
                }
                XCTFail("Mutation must wait for a healthy route")
            } catch {}
            _ = try await router.perform(readOnly: true) { route in
                XCTAssertEqual(route, routes.first)
                return 1
            }
            XCTAssertEqual(router.preferred, routes.first, "Do not lock LAN-only recovery out for 30 seconds")
        }
    }

    func testIntermittentRecoveryRequiresConsecutiveSuccessfulProbes() async throws {
        let router = CantripRemoteRouter()
        var now = Date()
        router.now = { now }
        router.available = [lan]
        _ = try await router.perform(readOnly: true) { _ in 1 }
        router.available = [lan, remote]
        for (index, succeeds) in [true, false, true, true].enumerated() {
            let probe = router.recoverTailscale { _ in
                if !succeeds { throw CantripRemoteError.transport("Intermittent") }
            }
            XCTAssertNotNil(probe)
            await probe?.value
            XCTAssertEqual(router.preferred, index == 3 ? remote : lan)
            now = now.addingTimeInterval(16)
        }
        XCTAssertEqual(router.preferred, remote)
    }

    func testLateFailureCannotDemoteANewerSuccessfulRequest() async throws {
        let router = CantripRemoteRouter()
        router.available = [remote, lan]
        let started = expectation(description: "Old request starts")
        var resume: CheckedContinuation<Void, Never>?
        let old = Task {
            try await router.perform(readOnly: true) { route in
                guard route == self.remote else {
                    XCTFail("A stale failure must not start LAN fallback")
                    throw CantripRemoteError.transport("Unexpected LAN request")
                }
                await withCheckedContinuation { continuation in
                    resume = continuation
                    started.fulfill()
                }
                throw CantripRemoteError.transport("Late failure")
            }
        }
        await fulfillment(of: [started], timeout: 1)
        _ = try await router.perform(readOnly: true) { _ in 1 }
        resume?.resume()
        do { _ = try await old.value; XCTFail("Old request is superseded") } catch is CancellationError {}
        XCTAssertEqual(router.preferred, remote)
        _ = try await router.perform(readOnly: false) { _ in 1 }
    }

    func testUnresponsiveHTTPSReadHasABoundedTotalDeadline() async throws {
        let listener = try NWListener(using: .tcp)
        let ready = expectation(description: "HTTPS blackhole ready")
        let connections = RoutingTestConnections()
        let queue = DispatchQueue(label: "cantrip-https-routing-test")
        listener.newConnectionHandler = { connection in
            connections.values.append(connection)
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            queue.sync { connections.values.forEach { $0.cancel() } }
        }
        await fulfillment(of: [ready], timeout: 2)
        let port = try XCTUnwrap(listener.port)
        let start = Date()
        do {
            _ = try await CantripRemoteAPI(
                transport: .remote(try XCTUnwrap(URL(string: "https://127.0.0.1:\(port)"))),
                token: "test-token"
            ).sessions()
            XCTFail("Stalled HTTPS must fail")
        } catch {
            XCTAssertTrue(CantripRemoteError.isRouteFailure(error))
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, CantripRemoteAPI.Limits.readStall - 0.5,
                                    "Exercise the deadline, not an immediate setup failure")
        XCTAssertLessThan(elapsed, CantripRemoteAPI.Limits.readStall + 1.5)
    }

    func testUnresponsiveLANReadTimesOutBeforeConnectionStales() async throws {
        let listener = try NWListener(using: .tcp)
        let ready = expectation(description: "Local blackhole ready")
        let connections = RoutingTestConnections()
        let queue = DispatchQueue(label: "cantrip-routing-test")
        listener.newConnectionHandler = { connection in
            connections.values.append(connection)
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            queue.sync { connections.values.forEach { $0.cancel() } }
        }
        await fulfillment(of: [ready], timeout: 2)
        let port = try XCTUnwrap(listener.port)
        let start = Date()
        do {
            _ = try await CantripRemoteAPI(
                transport: .lan(.hostPort(host: "127.0.0.1", port: port)),
                token: "test-token"
            ).sessions()
            XCTFail("Stalled TLS must fail")
        } catch {
            XCTAssertTrue(CantripRemoteError.isRouteFailure(error))
        }
        // A host:port endpoint is a saved direct address, which gets the HTTPS route's 3s deadline.
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.5)
        let mutationStart = Date()
        do {
            _ = try await CantripRemoteAPI(
                transport: .lan(.hostPort(host: "127.0.0.1", port: port)),
                token: "test-token"
            ).createSession()
            XCTFail("A mutation must not wait 12 seconds for stalled TLS")
        } catch {
            XCTAssertTrue(CantripRemoteError.isRouteFailure(error))
        }
        XCTAssertLessThan(Date().timeIntervalSince(mutationStart), 4.5)
    }

    func testPerformHedgedFailsOverWhenPrimaryStallsCancelsLoserAndUpdatesPreferred() async throws {
        let fallback = CantripTransport.fallbackRemote(URL(string: "https://fallback.cantrip.example")!)
        let router = CantripRemoteRouter()
        router.available = [remote, fallback]
        router.hedgeDelay = .milliseconds(80)

        let cancelled = expectation(description: "Stalled primary route is cancelled when hedge wins")
        var attempts: [CantripTransport] = []
        let start = Date()
        let result: String = try await router.performHedged { route in
            await MainActor.run { attempts.append(route) }
            if route == self.remote {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    cancelled.fulfill()
                    throw CancellationError()
                }
                return "primary"
            }
            return "fallback"
        }

        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertEqual(result, "fallback")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "Hedge must not wait 12s for black-holed primary")
        XCTAssertEqual(attempts, [remote, fallback])
        XCTAssertEqual(router.preferred, fallback, "Winning hedged route must become preferred")

        // Subsequent send goes directly to the promoted fallback route without touching stalled primary.
        let next: String = try await router.performHedged { route in
            XCTAssertEqual(route, fallback)
            return "direct-fallback"
        }
        XCTAssertEqual(next, "direct-fallback")
    }

    func testPerformHedgedNeverHedgesOnDefinitiveAuthErrorsOrFastPrimary() async throws {
        let fallback = CantripTransport.fallbackRemote(URL(string: "https://fallback.cantrip.example")!)
        for authError in [
            CantripRemoteError.authentication,
            CantripRemoteError.accessAuthentication("Access service token expired"),
        ] {
            let router = CantripRemoteRouter()
            router.available = [remote, fallback]
            router.hedgeDelay = .milliseconds(80)
            var attempts: [CantripTransport] = []
            do {
                let _: Int = try await router.performHedged { route in
                    await MainActor.run { attempts.append(route) }
                    throw authError
                }
                XCTFail("Expected auth error")
            } catch {
                XCTAssertEqual(attempts, [remote], "401 / tunnel Access auth errors must never hedge to another route")
            }
        }

        // Fast primary answer never launches fallback.
        let router = CantripRemoteRouter()
        router.available = [remote, fallback]
        router.hedgeDelay = .milliseconds(150)
        var fastAttempts: [CantripTransport] = []
        let value: Int = try await router.performHedged { route in
            await MainActor.run { fastAttempts.append(route) }
            return 99
        }
        XCTAssertEqual(value, 99)
        XCTAssertEqual(fastAttempts, [remote])
        XCTAssertEqual(router.preferred, remote)
    }
}
