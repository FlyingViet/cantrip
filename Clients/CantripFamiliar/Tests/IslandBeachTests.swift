import simd
import XCTest
@testable import Hermes

final class IslandBeachTests: XCTestCase {
    // MARK: who plays where

    func testInviteFillsFreeSlotsThenBumpsTheFirstPlayer() {
        var play = IslandBeachPlay()
        XCTAssertEqual(play.invite("a", to: .volleyball), .init(toy: .volleyball, slot: 0, bumped: nil))
        XCTAssertEqual(play.invite("b", to: .volleyball), .init(toy: .volleyball, slot: 1, bumped: nil))
        XCTAssertNil(play.freeSlot(.volleyball))
        XCTAssertEqual(play.invite("c", to: .volleyball), .init(toy: .volleyball, slot: 0, bumped: "a"),
                       "a full court makes room for the bot you dragged the ball onto")
        XCTAssertEqual(play.players(.volleyball), ["c", "b"])
        XCTAssertNil(play.seat(of: "a"))
    }

    func testInvitingAgainMovesTheBotAndKeepsSlotsFixed() {
        var play = IslandBeachPlay()
        _ = play.invite("a", to: .volleyball)
        _ = play.invite("b", to: .volleyball)
        XCTAssertEqual(play.invite("b", to: .volleyball).slot, 1, "already playing: same spot")
        _ = play.invite("a", to: .swimRing)
        XCTAssertEqual(play.players(.volleyball), ["b"])
        XCTAssertEqual(play.seat(of: "b")?.slot, 1, "the other player keeps their side of the net")
        XCTAssertEqual(play.seat(of: "a")?.toy, .swimRing)
        play.leave("b")
        XCTAssertEqual(play.freeSlot(.volleyball), 0)
    }

    func testTagSaysWhoIsPlayingOrSaysItIsEmpty() {
        XCTAssertEqual(IslandBeachPlay.detail(.volleyball, names: ["Ledger", "Tinker"], night: false), "Ledger & Tinker · volleyball")
        XCTAssertEqual(IslandBeachPlay.detail(.sandcastle, names: [], night: false), "Nobody's playing · drag onto a bot")
        XCTAssertEqual(IslandBeachPlay.detail(.swimRing, names: ["Scribe"], night: true), "Resting till morning")
    }

    // MARK: the ball

    func testRallyCrossesTheNetAndEachSideHitsOnContact() throws {
        let a = SIMD3<Float>(0, 1, 0), b = SIMD3<Float>(4, 1, 0)
        let hits = [0: a, 1: b]
        XCTAssertEqual(try XCTUnwrap(IslandVolley.ball(0, hits: hits)), a)
        let mid = try XCTUnwrap(IslandVolley.ball(IslandVolley.crossing / 2, hits: hits))
        XCTAssertEqual(mid.x, 2, accuracy: 0.001)
        XCTAssertGreaterThan(mid.y, 2.1, "clears a 1.6 m net")
        XCTAssertEqual(try XCTUnwrap(IslandVolley.ball(IslandVolley.crossing, hits: hits)).x, 4, accuracy: 0.001)
        XCTAssertEqual(IslandVolley.hit(0, slot: 0, hits: hits), 1, accuracy: 0.001)
        XCTAssertEqual(IslandVolley.hit(0, slot: 1, hits: hits), 0)
        XCTAssertEqual(IslandVolley.hit(IslandVolley.crossing, slot: 1, hits: hits), 1, accuracy: 0.001)
    }

    func testOnePlayerKeepsTheBallUp() throws {
        let p = SIMD3<Float>(1, 1, 1)
        let top = try XCTUnwrap(IslandVolley.ball(IslandVolley.keepUp / 2, hits: [1: p]))
        XCTAssertEqual(top.x, 1)
        XCTAssertEqual(top.y, 2.1, accuracy: 0.001)
        XCTAssertEqual(IslandVolley.hit(0, slot: 1, hits: [1: p]), 1, accuracy: 0.001)
        XCTAssertNil(IslandVolley.ball(1, hits: [:]), "nobody playing: the ball rests")
    }

    @MainActor
    func testBallStaysWhereItWasLeftAcrossLaunches() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "island-beach-tests-\(UUID().uuidString)"))
        let beach = IslandBeach(defaults: defaults)
        let rest = beach.ballRest
        beach.update(clock: 0, volleyers: [])
        XCTAssertEqual(beach.ball.position.x, rest.x, accuracy: 0.001, "rests by the net before anyone plays")
        beach.update(clock: 1, volleyers: [0, 1])
        beach.update(clock: 2.3, volleyers: [0, 1])
        let inFlight = SIMD2(beach.ball.position.x, beach.ball.position.z)
        beach.update(clock: 2.4, volleyers: [])   // dusk: everyone leaves
        XCTAssertEqual(beach.ballRest.x, inFlight.x, accuracy: 0.001)
        XCTAssertEqual(beach.ballRest.y, inFlight.y, accuracy: 0.001)
        let reopened = IslandBeach(defaults: defaults)
        XCTAssertEqual(reopened.ballRest.x, inFlight.x, accuracy: 0.001, "still there after a relaunch")
        XCTAssertEqual(reopened.ballRest.y, inFlight.y, accuracy: 0.001)
    }

    // MARK: grass

    func testGrassTrailSpringsBackAfterWalkersPass() {
        var trail = IslandGrassTrail()
        let walking = IslandGrassTrail.Actor(id: "a", position: SIMD2(0, 0), moving: true)
        trail.advance(dt: 0.1, actors: [walking])
        trail.advance(dt: 0.1, actors: [.init(id: "a", position: SIMD2(0.1, 0), moving: true)])
        XCTAssertEqual(trail.points.count, 1, "a new point only every 25 cm")
        trail.advance(dt: 0.1, actors: [.init(id: "a", position: SIMD2(0.4, 0), moving: true)])
        XCTAssertEqual(trail.points.count, 2)
        XCTAssertTrue(trail.isSettling)
        let standing = [IslandGrassTrail.Actor(id: "a", position: SIMD2(0.4, 0), moving: false)]
        let pushes = trail.pushes(actors: standing)
        XCTAssertEqual(pushes.first, SIMD4(0.4, 0, 1, 0), "the walker presses at full strength")
        XCTAssertEqual(pushes[1].z, 0.85, accuracy: 0.001, "the newest trail point is fresh")
        XCTAssertLessThan(pushes[2].z, pushes[1].z, "older trail points have started springing back")
        trail.advance(dt: IslandGrassTrail.life, actors: standing)
        XCTAssertFalse(trail.isSettling, "flattened grass is back up after 2.5 s, so drawing can stop")
        XCTAssertEqual(trail.pushes(actors: standing).count, 1)
    }

    func testGrassPushListIsCappedForTheGPU() {
        var trail = IslandGrassTrail()
        for i in 0..<40 { trail.advance(dt: 0.01, actors: [.init(id: "a", position: SIMD2(Float(i), 0), moving: true)]) }
        let actors = (0..<5).map { IslandGrassTrail.Actor(id: "\($0)", position: .zero, moving: false) }
        let pushes = trail.pushes(actors: actors)
        XCTAssertEqual(pushes.count, IslandGrassTrail.maxPush)
        XCTAssertEqual(pushes.prefix(5).map(\.z), [1, 1, 1, 1, 1], "everyone standing on the grass comes first")
    }

    @MainActor
    func testGrassStaysOffPathsAndLots() {
        let mask = IslandGrass.clearMask(circles: [(SIMD2(5, 5), 1.9)], trails: [IslandTrail(from: SIMD2(-8, 0), to: SIMD2(-2, 0))])
        func cleared(_ x: Float, _ z: Float) -> Bool {
            let n = IslandGrass.maskSize, span = IslandGrass.maskSpan
            return mask[Int((z / span + 0.5) * Float(n)) * n + Int((x / span + 0.5) * Float(n))]
        }
        XCTAssertTrue(cleared(5, 5))
        XCTAssertTrue(cleared(6.5, 5))
        XCTAssertFalse(cleared(7.5, 5))
        XCTAssertTrue(cleared(-8, 0), "path start")
        XCTAssertFalse(cleared(-5, 3))
    }
}
