import Foundation

/// Each shown tab's neighbours in a tab list, for VoiceOver's Move Tab Up and Move Tab Down.
///
/// A list works this out once per pass and hands each row its own. Rows used to ask for the whole
/// shown order themselves, which regrouped every tab once per row.
struct CantripTabMoveTargets {
    struct Neighbours: Equatable {
        /// The tab shown just above, to move before; nil for the first.
        let above: String?
        /// The tab shown just below, to move after; nil for the last.
        let below: String?
    }

    private let byID: [String: Neighbours]

    /// No tab can move (search results, or a list that isn't reorderable).
    static let none = CantripTabMoveTargets(ids: [])

    init(_ order: [CantripRemoteSession]) {
        self.init(ids: order.map(\.id))
    }

    init(ids: [String]) {
        var byID: [String: Neighbours] = [:]
        byID.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() where byID[id] == nil {
            // A tab listed twice counts where it first shows, as `firstIndex` found it.
            byID[id] = Neighbours(above: index > 0 ? ids[index - 1] : nil,
                                  below: index < ids.count - 1 ? ids[index + 1] : nil)
        }
        self.byID = byID
    }

    subscript(id: String) -> Neighbours? { byID[id] }
}
