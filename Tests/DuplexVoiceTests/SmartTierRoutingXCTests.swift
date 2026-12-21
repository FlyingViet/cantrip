import Foundation
import XCTest
@testable import Cantrip

/// Smart tier routing applies to automated turns (handoffs, child tabs, scheduled steps) and to
/// inherited pins, respects the owner's own pin, and skips a model at its own usage limit.
@MainActor
final class SmartTierRoutingXCTests: XCTestCase {
    private var saved: (BackendKind, Bool, ModelTierMap, [CopilotModelInfo], String, String)!
    private let handoffPrompt = """
    (Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)
    Goal: Implement the multi-file sync engine and debug the race condition in the merge path.
    """

    override func setUp() async throws {
        let settings = AppSettings.shared
        saved = (settings.backend, settings.smartTierRoutingEnabled, settings.modelTiers,
                 settings.claudeModelCatalog, settings.claudeModel, settings.claudeEffort)
        settings.backend = .claudeCode
        settings.smartTierRoutingEnabled = true
        settings.claudeModel = "opus"
        settings.claudeEffort = ""
        settings.claudeModelCatalog = ["default", "opus", "sonnet", "haiku", "fable[1m]", "claude-fable-5-2"].map {
            CopilotModelInfo(id: $0, reasoningEfforts: ["low", "medium", "high", "xhigh", "max"])
        }
        var tiers = ModelTierMap()
        tiers.set([.init(model: "opus", effort: "xhigh"), .init(model: "fable[1m]", effort: "xhigh")],
                  for: .deep, on: .claudeCode)
        settings.modelTiers = tiers
        BackendLimitTracker.shared.clear()
    }

    override func tearDown() async throws {
        let settings = AppSettings.shared
        settings.backend = saved.0
        settings.smartTierRoutingEnabled = saved.1
        settings.modelTiers = saved.2
        settings.claudeModelCatalog = saved.3
        settings.claudeModel = saved.4
        settings.claudeEffort = saved.5
        BackendLimitTracker.shared.clear()
    }

    private func emptyStore() -> HarnessTelemetryStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smart-tier-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return HarnessTelemetryStore(fileURL: root.appendingPathComponent("t.jsonl"),
                                     keyURL: root.appendingPathComponent("t.key"))
    }

    func testSmartTierChildTabInheritsOwnerPinAsInheritedAndRoundTrips() {
        let owner = SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: "")
        XCTAssertTrue(owner.isOwnerPinnedModel)
        let inherited = ChildTabCoordinator.inheritedModelSelection(owner)
        XCTAssertEqual(inherited?.model, "claude-fable-5-2")
        XCTAssertEqual(inherited?.inherited, true)
        XCTAssertFalse(inherited?.isOwnerPinnedModel ?? true)
        // A grandchild doesn't inherit a pin the owner never made on its parent.
        XCTAssertNil(ChildTabCoordinator.inheritedModelSelection(inherited))
        // Tiers pass through unchanged.
        let tier = SessionModelSelection(model: "deep", effort: "", contextTier: "")
        XCTAssertEqual(ChildTabCoordinator.inheritedModelSelection(tier), tier)

        let defaults = UserDefaults(suiteName: "smart-tier-\(UUID().uuidString)")!
        let id = UUID()
        var metadata = SessionTabMetadata()
        metadata.claudeModelSettings = inherited
        metadata.modelSettings = owner
        metadata.save(id: id, defaults: defaults)
        let loaded = SessionTabMetadata.load(id: id, defaults: defaults)
        XCTAssertEqual(loaded.claudeModelSettings?.inherited, true)
        XCTAssertNil(loaded.modelSettings?.inherited, "An owner pin stays an owner pin after a reload")
    }

    func testSmartTierAutomatedChildTabTurnWithInheritedPinIsRouted() throws {
        let child = ChatSession(id: UUID())
        defer { child.cancel() }
        let parentPin = SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: "")
        try child.saveModelSelection(ChildTabCoordinator.inheritedModelSelection(parentPin), for: .claudeCode)

        // The handoff is the child's first, automated turn; nothing skips routing for it any more.
        let decision = child.prepareSmartTierRouting(prompt: handoffPrompt, backend: .claudeCode,
                                                     hasBackup: false, isResume: false)
        XCTAssertEqual(decision?.smartRouted, true, "An inherited pin on a child tab is smart-routed")
        XCTAssertEqual(decision?.effectiveTier, .deep, "First-pass implementation keeps the deep tier")
        XCTAssertEqual(decision?.resolution?.model, "opus")
        XCTAssertEqual(child.ownRunSelection(for: .claudeCode)?.model, "opus")
        XCTAssertEqual(child.currentRunSmartRouting?.smartRouted, true)

        // Resumes and backups still keep the run's own model.
        XCTAssertNil(child.prepareSmartTierRouting(prompt: handoffPrompt, backend: .claudeCode, hasBackup: false, isResume: true))
        XCTAssertNil(child.prepareSmartTierRouting(prompt: handoffPrompt, backend: .claudeCode, hasBackup: true, isResume: false))
    }

    func testSmartTierOwnerPinnedTabIsNotRouted() throws {
        let tab = ChatSession(id: UUID())
        defer { tab.cancel() }
        try tab.saveModelSelection(SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: ""),
                                   for: .claudeCode)
        let decision = tab.prepareSmartTierRouting(prompt: handoffPrompt, backend: .claudeCode,
                                                   hasBackup: false, isResume: false)
        XCTAssertNil(decision)
        XCTAssertEqual(tab.currentRunSmartRouting?.smartRouted, false)
        XCTAssertEqual(tab.ownRunSelection(for: .claudeCode)?.model, "claude-fable-5-2")
        // Even a lookup that would route an unpinned tab to Fast stays on the owner's pin.
        XCTAssertNil(tab.prepareSmartTierRouting(prompt: "List open tabs", backend: .claudeCode,
                                                 hasBackup: false, isResume: false))
    }

    func testSmartTierSkipsModelUnderUsageLimitOnSameBackend() {
        let settings = AppSettings.shared
        let store = emptyStore()
        let context = SmartTierTurnContext(prompt: handoffPrompt, isFirstTurnInConversation: true,
                                           unpinnedModel: "opus", unpinnedEffort: "")
        // Not limited: a first-pass implementation turn on the Mac's default stays on it.
        let unchanged = settings.resolveSmartTier(requestedTier: nil, on: .claudeCode, context: context,
                                                  telemetryStore: store)
        XCTAssertFalse(unchanged.smartRouted)
        XCTAssertNil(unchanged.resolution)

        BackendLimitTracker.shared.markLimited(
            .claudeCode, model: "opus", message: "rate_limit",
            report: UsageLimitReport(code: "rate_limit", resetsAt: Date().addingTimeInterval(3_600), scope: "opus"))
        XCTAssertNotNil(BackendLimitTracker.shared.routingBlock(.claudeCode, model: "opus"))
        XCTAssertNil(BackendLimitTracker.shared.routingBlock(.claudeCode), "Only Opus's own quota is used up")

        let limited = settings.resolveSmartTier(requestedTier: nil, on: .claudeCode, context: context,
                                                telemetryStore: store)
        XCTAssertTrue(limited.smartRouted)
        XCTAssertEqual(limited.effectiveTier, .deep, "The limit never downgrades a complex turn")
        XCTAssertEqual(limited.resolution?.backend, .claudeCode, "Same backend first, before the backup chain")
        XCTAssertEqual(limited.resolution?.model, "fable[1m]")
        XCTAssertTrue(limited.reason?.contains("usage limit") == true, limited.reason ?? "")

        // An owner's pin is left to the backup chain, never swapped by the router.
        let pinned = settings.resolveSmartTier(
            requestedTier: nil, on: .claudeCode,
            context: SmartTierTurnContext(prompt: handoffPrompt, isFirstTurnInConversation: true,
                                          hasExplicitConcreteTabModel: true),
            telemetryStore: store)
        XCTAssertFalse(pinned.smartRouted)
    }
}
