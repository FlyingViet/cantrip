import Combine
import SwiftUI

/// One published value of a long-lived model, for a view that must not redraw on the model's other
/// changes. `CantripRemoteModel` publishes over a hundred properties and several of them change on
/// every poll, so a transcript row that holds it with `@ObservedObject` re-runs its body each time.
/// A row holds the model with `let` instead and reads the one value it shows through this:
///
///     CantripPublishedValue(remote.$usageIdentity, initial: remote.usageIdentity) { identity in … }
///
/// `content` re-runs only when the value itself changes.
struct CantripPublishedValue<Value: Equatable, Content: View>: View {
    @StateObject private var box: CantripPublishedValueBox<Value>
    private let content: (Value) -> Content

    init<P: Publisher>(_ publisher: P, initial: Value, @ViewBuilder content: @escaping (Value) -> Content)
    where P.Output == Value, P.Failure == Never {
        _box = StateObject(wrappedValue: CantripPublishedValueBox(publisher, initial: initial))
        self.content = content
    }

    var body: some View { content(box.value) }
}

final class CantripPublishedValueBox<Value: Equatable>: ObservableObject {
    @Published private(set) var value: Value
    private var subscription: AnyCancellable?

    init<P: Publisher>(_ publisher: P, initial: Value) where P.Output == Value, P.Failure == Never {
        value = initial
        // `@Published` sends the new value from `willSet`, and its current one on subscribing.
        subscription = publisher.sink { [weak self] next in
            guard let self, self.value != next else { return }
            self.value = next
        }
    }
}

/// `.task(id:)` keyed by the Mac a view's images come from (`usageIdentity`) and its own `id`, for
/// views that hold the model without observing it. The task's id is `"<usageIdentity>/<id>"`.
private struct CantripUsageTask: ViewModifier {
    let remote: CantripRemoteModel
    let id: String
    let action: @MainActor @Sendable () async -> Void

    func body(content: Content) -> some View {
        CantripPublishedValue(remote.$usageIdentity, initial: remote.usageIdentity) { identity in
            content.task(id: "\(identity)/\(id)") { await action() }
        }
    }
}

extension View {
    func cantripUsageTask(_ remote: CantripRemoteModel, id: String,
                          _ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(CantripUsageTask(remote: remote, id: id, action: action))
    }
}
