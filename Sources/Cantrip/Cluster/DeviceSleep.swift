import Foundation
import IOKit.pwr_mgt
#if canImport(CantripCluster)

/// A lid that closes on a device that runs tabs (design section 9.4): macOS waits up to 30 seconds before
/// it sleeps, so the working tabs are handed to the main device first. One that doesn't make it goes on
/// there from its last copy, like that of a lost device.
final class DeviceSleep: @unchecked Sendable {
    static let shared = DeviceSleep()

    /// Leaves macOS a few of its 30 seconds.
    static let seconds = 24.0
    // `iokit_common_msg(0x270)` and `(0x280)`: macros Swift doesn't import.
    private static let maySleep: UInt32 = 0xE000_0270, willSleep: UInt32 = 0xE000_0280

    private let lock = NSLock()
    private var root: io_connect_t = 0
    private var port: IONotificationPortRef?, notifier: io_object_t = 0

    /// Only in a cluster: a member hands its tabs over, the main device tells the member that watches it. Without one
    /// Cantrip never delays sleep.
    func start() {
        lock.withLock {
            guard root == 0 else { return }
            let me = Unmanaged.passUnretained(self).toOpaque()
            root = IORegisterForSystemPower(me, &port, { context, _, message, argument in
                guard let context else { return }
                Unmanaged<DeviceSleep>.fromOpaque(context).takeUnretainedValue().heard(message, Int(bitPattern: argument))
            }, &notifier)
            if root != 0, let port { IONotificationPortSetDispatchQueue(port, .global(qos: .userInitiated)) }
        }
    }

    func stop() {
        lock.withLock {
            guard root != 0 else { return }
            IODeregisterForSystemPower(&notifier)
            IOServiceClose(root)
            if let port { IONotificationPortDestroy(port) }
            (root, port, notifier) = (0, nil, 0)
        }
    }

    private func heard(_ message: UInt32, _ argument: Int) {
        let root = lock.withLock { self.root }
        guard message == Self.maySleep || message == Self.willSleep else { return }
        guard message == Self.willSleep else { _ = IOAllowPowerChange(root, argument); return }
        Task.detached(priority: .userInitiated) {
            guard await ClusterSettings.member.membership != nil else {
                await ClusterSettings.host.headWatch.leaves(.sleep)
                _ = IOAllowPowerChange(root, argument)
                return
            }
            async let said = ClusterSettings.member.leaves(.sleep)
            await ClusterLink.shared.handOver(seconds: Self.seconds)
            _ = await said
            _ = IOAllowPowerChange(root, argument)
        }
    }
}
#endif
