import Foundation

/// One voting host's part in who coordinates (design section 6.4), one step at a time: it renews its own lease, or
/// follows the log and takes over when the lease runs out. Mirrors seat.ts. No timer and no thread of its own, so the
/// simulation runs exactly this.
public final class CoordinatorSeat {
    public enum Event: Equatable, Sendable {
        case none
        /// The lease is this device's, in this epoch: `become` next, with a copy that has everything.
        case took(epoch: Int)
        /// Another device has the lease: this one stops coordinating.
        case deposed
        /// The store was closed: the cluster goes on without voters. Its last coordinator keeps the records.
        case closed
    }

    public let store: KernelStore
    public private(set) var lease: CoordinatorLease
    private let me: String
    private let clock: () -> Double
    private let lock = NSLock()
    /// Takeovers in a row that failed, and until when this device leaves the lease to the others.
    private var failures = 0, restsUntil = -Double.infinity
    /// Why this device's copy doesn't follow the store, or couldn't be used; nil while all is well.
    public private(set) var problem: String?
    static let tries = 3, rest = 3 * CoordinatorLease.length

    public init(_ store: KernelStore, me: String, clock: @escaping () -> Double) {
        (self.store, self.me, self.clock) = (store, me, clock)
        lease = CoordinatorLease(me: me, place: nil)
    }

    /// May this device act as the coordinator right now? Asked before every write, from any thread.
    public var leads: Bool { lock.withLock { lease.leads(clock()) } }

    /// Another device renewed it just now.
    public var isRenewed: Bool { lock.withLock { lease.isRenewed(clock()) } }

    private func change(_ body: (inout CoordinatorLease) -> Void) { lock.withLock { body(&lease) } }

    /// The coordinator's step. Its kernel says in which epoch it coordinates.
    public func hold(epoch: Int) -> Event {
        if lock.withLock({ lease.epoch }) == epoch, lock.withLock({ lease.next(clock()) }) == .wait { return .none }
        let sent = clock()
        guard let kept = try? store.renew(epoch: epoch, holder: me) else { return .none } // `leads` runs out by itself.
        if kept {
            change { $0.held(epoch: epoch, sent: sent) }
            return .none
        }
        change { $0.lost() }
        guard let row = try? store.row(agreed: true) else { return .none } // Asked again; nothing is written until then.
        // Only this device can close the store in its own epoch. A later one means that another took over first.
        if row.holder.isEmpty { return row.epoch == epoch + 1 ? .closed : .deposed }
        return row.epoch == epoch && row.holder == me ? .none : .deposed
    }

    /// Voluntarily hands the lease to `target` at `epoch + 1`, giving up leadership at once if committed.
    public func handOver(epoch: Int, to target: String) throws -> Bool {
        guard !target.isEmpty, target != me else { return false }
        let moved = try store.transfer(epoch: epoch, from: me, to: target)
        if moved { change { $0.lost() } }
        return moved
    }

    /// Any other voting host's step. `place` is its turn, nil when it can't coordinate; `copy` is its own copy.
    public func watch(_ copy: ClusterKernel, trust: StoreTrust, place: Int?) -> Event {
        change { $0.follows() }
        do { try copy.follow(store, trust: trust); problem = nil } catch { problem = (error as? ClusterError)?.message ?? "\(error)" }
        guard let row = try? store.row() else { return .none }
        if row.holder.isEmpty { return .closed }
        let now = clock()
        change { $0.place = place; $0.saw(row, now) }
        guard place != nil, copy.copied?.log == ClusterKernel.storeLog, now >= restsUntil else { return .none }
        if row.holder == me {
            // Taken before, but the answer or this process got lost.
            let sent = clock()
            guard (try? store.renew(epoch: row.epoch, holder: me)) == true else { return .none }
            return taken(copy, trust, epoch: row.epoch, sent: sent)
        }
        guard case .take(let seen) = lock.withLock({ lease.next(now) }) else { return .none }
        let sent = clock()
        guard (try? store.take(from: seen, holder: me)) == true else { return .none }
        return taken(copy, trust, epoch: seen.epoch + 1, sent: sent)
    }

    /// From here on nobody else can write, so what the store has now is all there will be.
    private func taken(_ copy: ClusterKernel, _ trust: StoreTrust, epoch: Int, sent: Double) -> Event {
        do {
            try copy.follow(store, trust: trust, agreed: true)
            guard copy.isCurrent(trust) else { throw ClusterError(code: "old-copy", message: "The store has only records from before the coordinator this device last followed.") }
        } catch {
            // Keeping the lease anyway would shut out a device whose copy is good.
            problem = (error as? ClusterError)?.message ?? "\(error)"
            failed()
            return .none
        }
        change { $0.held(epoch: epoch, sent: sent) }
        return .took(epoch: epoch)
    }

    /// The copy became the kernel.
    public func succeeded() { failures = 0 }

    /// The copy couldn't become the kernel: this device doesn't coordinate after all. It tries again a few times, then
    /// lets the lease run out, or nobody could ever take it.
    public func failed() {
        change { $0.lost() }
        failures += 1
        if failures >= Self.tries { (failures, restsUntil) = (0, clock() + Self.rest) }
    }
}
