import Foundation

/// Names long steps of the engine's own work on the main thread, in the log:
/// `main-work: step=<name> ms=<duration>`.
///
/// A stack sample taken once a stall is noticed can miss what caused it: the stall at 3:34 AM on
/// 2026-12-21 lasted 2.16 s, was noticed after 2 s, and its sample caught only what ran next. The
/// steps that follow a Home background run are timed here instead, so the next one has a name.
/// A step under the limit costs two clock reads and logs nothing.
enum MainThreadWork {
    static let limit: TimeInterval = 0.25
    /// Tests replace it.
    static var report: (_ step: StaticString, _ milliseconds: Int) -> Void = { step, milliseconds in
        Log.write("main-work: step=\(step) ms=\(milliseconds)")
    }

    /// Runs `body`; on the main thread, a run of `limit` or longer is reported. Steps can nest, and
    /// the outer one's time includes the inner one's.
    static func step<T>(_ name: StaticString, limit: TimeInterval = MainThreadWork.limit,
                        _ body: () throws -> T) rethrows -> T {
        guard Thread.isMainThread else { return try body() }
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            if Double(elapsed) / 1e9 >= limit { report(name, Int(elapsed / 1_000_000)) }
        }
        return try body()
    }
}
