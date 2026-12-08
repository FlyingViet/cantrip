#if DEBUG
import SwiftUI

/// Debug-only fixture screens for visually verifying Specialist Agents, Shared Rule Library,
/// and the AI Agent Creator on leased simulators via `Scripts/cantrip-verify` without real user data.
enum CantripAgentsFixtureMode: String {
    case sidebarExpanded = "-CantripUITestAgentsExpanded"
    case sidebarCollapsed = "-CantripUITestAgentsCollapsed"
    case ruleLibrary = "-CantripUITestRuleLibrary"
    case agentCreator = "-CantripUITestAgentCreator"
    case agentProfile = "-CantripUITestAgentProfile"

    static var current: CantripAgentsFixtureMode? {
        let args = ProcessInfo.processInfo.arguments
        for mode in [sidebarExpanded, sidebarCollapsed, ruleLibrary, agentCreator, agentProfile] {
            if args.contains(mode.rawValue) { return mode }
        }
        return nil
    }
}

struct CantripAgentsFixtureScreen: View {
    let mode: CantripAgentsFixtureMode
    @ObservedObject var remote: CantripRemoteModel
    @State private var selectedAgentID: String? = CantripAgentsDemoFixtures.travelID

    @MainActor
    init(mode: CantripAgentsFixtureMode, remote: CantripRemoteModel) {
        self.mode = mode
        self.remote = remote
        if remote.agents.isEmpty {
            remote.supportsSpecialistAgents = true
            remote.sharedRules = CantripAgentsDemoFixtures.sampleRules()
            remote.agents = CantripAgentsDemoFixtures.sampleAgents()
            remote.availableAgentMCPServers = ["personal", "homelab", "seats_aero", "kiwi"]
        }
    }

    var body: some View {
        Group {
            switch mode {
            case .sidebarExpanded, .sidebarCollapsed:
                sidebarPreview(expanded: mode == .sidebarExpanded)
            case .ruleLibrary:
                CantripSharedRuleLibraryView(remote: remote, onDismiss: {})
            case .agentCreator:
                CantripAgentCreatorView(
                    remote: remote,
                    initialDraft: sampleDraft,
                    initialTurns: sampleTurns,
                    onOpenRuleLibrary: {},
                    onDismiss: {}
                )
            case .agentProfile:
                CantripAgentProfileEditorView(
                    remote: remote,
                    agent: remote.agents.first ?? CantripAgentsDemoFixtures.sampleAgents()[0],
                    onDismiss: {}
                )
            }
        }
        .preferredColorScheme(.dark)
    }

    private func sidebarPreview(expanded: Bool) -> some View {
        let key = "fixture.agents.\(expanded ? "expanded" : "collapsed")"
        UserDefaults.standard.set(expanded, forKey: key)
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    CantripAgentsSectionView(
                        agents: remote.agents.isEmpty ? CantripAgentsDemoFixtures.sampleAgents() : remote.agents,
                        agentSessions: remote.agentSessions,
                        selectedAgentID: selectedAgentID,
                        defaultExpanded: expanded,
                        storageKey: key,
                        onSelectAgent: { selectedAgentID = $0 },
                        onOpenRuleLibrary: {},
                        onNewAgent: {}
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text("PROJECTS · 6")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                            .padding(.horizontal, 6)
                        ForEach(["Core Engine", "Mobile Client", "Docs Site", "Build Scripts"], id: \.self) { project in
                            HStack(spacing: 8) {
                                Circle().fill(CantripHomeTheme.idleDot).frame(width: 6, height: 6)
                                Text(project)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.88))
                                Spacer()
                                Text("2h")
                                    .font(.caption)
                                    .foregroundStyle(CantripHomeTheme.timestampText)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(14)
            }
        }
        .background(CantripHomeTheme.sidebarBackground.ignoresSafeArea())
    }

    private var sampleDraft: CantripAgentDraft {
        CantripAgentDraft(
            name: "Apartment Scout",
            subtitle: "Listings, lease comparison & tour scheduling",
            icon: "house",
            accent: "#5B7CFA",
            expertise: "Owns apartment search, neighborhood tradeoffs, listing filters, tour scheduling, and updating the Apartment Search Space.",
            sharedRuleLinks: [
                CantripAgentRuleLink(ruleID: CantripAgentsDemoFixtures.ruleSafetyID),
                CantripAgentRuleLink(ruleID: CantripAgentsDemoFixtures.ruleStyleID),
            ],
            customRules: [
                CantripAgentCustomRule(
                    instruction: "Prioritize in-unit laundry; exclude broker-fee listings above budget",
                    kind: .guidance,
                    category: "general",
                    enabled: true,
                    origin: "ai"
                ),
                CantripAgentCustomRule(
                    instruction: "Consult @Finance Coach before recommending rent above monthly cap",
                    kind: .guidance,
                    category: "finance",
                    enabled: true,
                    origin: "inter-agent"
                ),
                CantripAgentCustomRule(
                    instruction: "Include backup neighborhoods when primary inventory is low",
                    kind: .guidance,
                    category: "general",
                    enabled: false,
                    origin: "user"
                ),
            ],
            allowedMCPServers: ["personal"],
            ownedSpaceIDs: [],
            ownedTaskIDs: [],
            collaborateWithAgents: true,
            allowedCollaborators: [CantripAgentsDemoFixtures.financeID, CantripAgentsDemoFixtures.travelID],
            showInCantrip: true,
            canAccessCodingProjects: false,
            modelTier: "standard",
            privacyMode: "cloudAllowed",
            notificationTarget: .familiar
        )
    }

    private var sampleTurns: [CantripAgentDraftTurn] {
        [
            CantripAgentDraftTurn(
                role: "user",
                text: "Make an agent for my apartment search. Track listings, keep my rent cap strict, and coordinate with my Finance and Travel agents when planning visits."
            ),
            CantripAgentDraftTurn(
                role: "assistant",
                text: "Drafted Apartment Scout with 5 rules (2 attached from your Shared Library + 3 custom rules). Toggle, edit, or delete any rule on the right.",
                badges: ["+3 custom rules", "+2 library rules", "2 agent links"]
            ),
        ]
    }
}
#endif
