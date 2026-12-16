#if DEBUG && os(iOS)
import SwiftUI

/// Same public recommendations as the Mac. No pairing, actions, sample accounts or external calls.
struct ConnectorPreviewScreen: View {
    let screen: String
    private static let linear = ConnectorListing(
        id: "app.linear/linear", provider: "registry", title: "Linear",
        summary: "Find issues, check sprint progress and plan projects.", category: "Projects",
        symbol: "circle.lefthalf.filled", endpoint: "https://mcp.linear.app/mcp",
        readOnlyEndpoint: "https://mcp.linear.app/mcp/readonly", recommended: true
    )
    private static let snapshot = CantripMCPSnapshot(servers: [], supportsConnectors: true, directory: [
        linear,
        .init(id: "com.notion/mcp", provider: "registry", title: "Notion",
              summary: "Find pages, meeting notes and team documents.", category: "Knowledge",
              symbol: "doc.text.fill", endpoint: "https://mcp.notion.com/mcp", recommended: true),
        .init(id: "com.figma.mcp/mcp", provider: "registry", title: "Figma",
              summary: "Explore designs, components and layout details.", category: "Design",
              symbol: "square.on.circle.fill", endpoint: "https://mcp.figma.com/mcp", recommended: true)
    ], connectorAgents: [], composioConfigured: false, sharingEnabled: true)

    var body: some View {
        if screen == "review" {
            ConnectorReview(store: ConnectorsStore(preview: Self.snapshot), target: .add(Self.linear))
        } else {
            NavigationStack {
                ConnectorsView(preview: Self.snapshot)
            }
        }
    }
}
#endif
