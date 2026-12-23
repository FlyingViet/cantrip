import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Opt-in loopback companion to FamiliarLiveVoiceUITests, started by `Scripts/cantrip-verify`: the real
/// gateway and display handling with live weather. Only the speech worker and the model are scripted.
@MainActor
final class VoiceDisplaySimulatorHost: XCTestCase {
    private final class Brain: DuplexVoiceBrain, @unchecked Sendable {
        var modelLabel: String { "scripted" }
        func warmUp() {}
        func respond(utterance: String, epoch: Int, onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
            // Only the user's own words: the prompt carries earlier turns before them and notes after.
            let asked = (utterance.components(separatedBy: "User says: ").last ?? "").components(separatedBy: "\n")[0]
            let reply = asked.contains("recipe") ? VoiceDisplaySimulatorHost.recipe
                : asked.contains("Toronto") ? "Let me look that up. [[DELEGATE: Things to do in Toronto this weekend, with times and links]]"
                : asked.contains("compare") ? VoiceDisplaySimulatorHost.comparison : "I only know a recipe and a comparison here."
            DispatchQueue.global().async {
                for line in reply.split(separator: "\n", omittingEmptySubsequences: false) { onEvent(.delta(line + "\n")) }
                onEvent(.finished)
            }
        }
        func summarizeDelegation(prompt: String, ok: Bool, spoken: String, summary: String, epoch: Int,
                                 onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
            onEvent(.delta("The Distillery market is the big one on Saturday, and there's a skate on Sunday. The rest is on your screen."))
            onEvent(.finished)
        }
        func abortCurrentTurn() {}
        func stop() {}
    }

    nonisolated static let recipe = """
    Garlic butter pasta, about twenty minutes. Start by boiling salted water.
    [[SHOW: steps | Garlic butter pasta | Serves 2 · 20 minutes
    ingredient: Spaghetti | 200 g
    ingredient: Butter | 3 tbsp
    ingredient: Garlic, thinly sliced | 4 cloves
    ingredient: Parmesan, grated | 40 g
    ingredient: Parsley, chopped | 2 tbsp
    ingredient: Lemon | half
    step: Bring a large pot of salted water to a boil.
    step: Cook the spaghetti until just tender, then keep a cup of the water. | 10 minutes | Pasta
    step: Melt the butter over low heat and cook the garlic until it smells sweet, not brown. | 3 minutes | Garlic
    step: Toss the pasta in the butter with a splash of the water until it turns glossy.
    step: Take it off the heat, then add the parmesan, parsley and a squeeze of lemon.
    ]]
    """

    nonisolated static let comparison = """
    The train is slower but drops you downtown.
    [[SHOW: compare | Train or plane | Portland to Seattle
    columns: | Train | Plane
    row: Time | 3 h 30 min | 55 min
    row: Arrives | Downtown | Airport
    ]]
    """

    func testPairedSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CANTRIP_FIXTURE_PORT"].flatMap(Int.init),
              let key = env["CANTRIP_FIXTURE_TOKEN"], UUID(uuidString: key) != nil,
              let home = env["CFFIXED_USER_HOME"], env["HOME"] == home, !home.isEmpty else {
            throw XCTSkip("Run it through Scripts/cantrip-verify: it needs a scratch HOME, a port and a random key.")
        }
        let gateway = DuplexVoiceGateway.shared
        gateway.resetForTests()
        let worker = XCTLocalMockSpeechIOWorker()
        let workerPort = try await worker.start()
        gateway.readConfig = { (true, "http://127.0.0.1:\(workerPort)") }
        gateway.writeConfig = { _, _ in }
        gateway.locationLabelProvider = { nil }
        gateway.readMemoryConfig = { (false, "") }
        gateway.brainFactory = { _ in Brain() }
        // Slow enough to see the loading frame, as the real site is.
        VoiceFoodTools.current = .init(run: { call in
            try? await Task.sleep(for: .milliseconds(1_200)) // check:allow-timer: stands in for the site's own time
            return VoiceFoodSample.output(call)
        }, image: { await VoiceFoodSample.photo($0) })
        // Cantrip Home's own part is scripted: the answer it once wrote, then its map a moment later.
        gateway.delegationExecutor = { request, _ in
            .init(callID: request.callID, ok: true, spoken: "Here are the best picks.", summary: "Here are the best picks.", error: nil,
                  reply: AnswerDisplayXCTests.weekend, lateCards: .init {
                      try? await Task.sleep(for: .milliseconds(800)) // check:allow-timer: stands in for the map search's own time
                      return [AnswerDisplayXCTests.map.document]
                  })
        }
        // The script asks through buttons, whose words never say where the user is: the chat before the call did.
        let manager = SessionManager()
        AppSettings.shared.cantripHomeEnabled = true
        var weekend = ChatMessage(role: .assistant, text: AnswerDisplayXCTests.weekend)
        weekend.placeCard = AnswerDisplayXCTests.map
        manager.familiarSession.messages = [ChatMessage(role: .user, text: "I'm in San Jose"), ChatMessage(role: .assistant, text: "Noted."),
                                            ChatMessage(role: .user, text: "Find fun things to do this weekend, with times and where to go."), weekend]
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        server.start(port: port, token: key, servesLAN: false)
        defer {
            server.stop()
            worker.stop()
            gateway.resetForTests()
        }
        let deadline = Date().addingTimeInterval(1_500)
        let stop = URL(fileURLWithPath: home).appendingPathComponent("finish")
        while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: waits for the driver's stop file
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path), "Fixture lifetime expired.")
    }
}
