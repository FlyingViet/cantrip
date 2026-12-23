import Darwin
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// How much memory the agents' command-line programs take on this Mac, and its swap: every five minutes while it
/// shares its tabs with another device (design section 16, phase 2, item 8). Numbers only, kept 30 days on this Mac.
/// `cantrip cluster memory` compares the last 24 hours with the time when every tab worked here.
enum AgentMemory {
    struct Sample: Codable, Equatable {
        /// Seconds since 1970, bytes, programs, bytes of swap, tabs working here and on other devices.
        var t: Int
        var cli: Int
        var n: Int
        var swap: Int
        var here: Int
        var away: Int
    }

    struct Report: Equatable {
        /// Bytes per working tab, wherever it works: the same workload, however many tabs were busy.
        var before: Int?
        var now: Int?
        var swapPeak: Int
        var hours: Double
        var placed: Bool

        /// Percent less than before.
        var saved: Int? {
            guard let before, let now, before > 0 else { return nil }
            return Int((Double(before - now) / Double(before) * 100).rounded(.down))
        }
        /// The design's goal: 70 percent less and no swap over a whole day. Nil: too little measured to say.
        var holds: Bool? {
            guard hours >= 24, placed, let saved else { return nil }
            return saved >= 70 && swapPeak == 0
        }
    }

    static let everySeconds = 300, keepDays = 30
    nonisolated(unsafe) static var file = CantripPaths.appSupport("cluster/memory.jsonl")
    static let programs: Set<String> = ["claude", "codex", "copilot", "agy", "muse", "muse-cli"]
    @MainActor private static var timer: Timer?
    @MainActor static var isMeasuring: Bool { timer != nil }

    @MainActor static func run(_ on: Bool) {
        guard on != isMeasuring else { return }
        timer?.invalidate()
        timer = !on ? nil : Timer.scheduledTimer(withTimeInterval: Double(everySeconds), repeats: true) { _ in
            Task { @MainActor in await sample() }
        }
        timer?.tolerance = 30
    }

    @MainActor static func sample() async {
        let here = TabMoves.shared.runner.manager()?.sessions.filter(\.isStreaming).count ?? 0
        let away = TabPlacements.allAway.values.filter { $0.row["isStreaming"] as? Bool == true }.count
        await Task.detached(priority: .utility) {
            let (bytes, count) = measure(under: getpid())
            append(Sample(t: Int(Date().timeIntervalSince1970), cli: bytes, n: count, swap: swapUsed(), here: here, away: away))
        }.value
    }

    /// The agents' programs that `root` started, directly or not. A footprint counts compressed and swapped memory too.
    static func measure(under root: pid_t) -> (bytes: Int, count: Int) {
        guard let table = CopilotRuntimeActivity.processTable() else { return (0, 0) }
        var bytes = 0, count = 0
        for pid in table.keys where pid != root {
            var up = pid, steps = 0
            while up != root, let parent = table[up]?.parent, parent > 1, steps < 32 { (up, steps) = (parent, steps + 1) }
            guard up == root, let argv = CopilotRuntimeActivity.arguments(of: pid),
                  argv.prefix(2).contains(where: { programs.contains(($0 as NSString).lastPathComponent) }) else { continue }
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
            if ok == 0 { (bytes, count) = (bytes + Int(info.ri_phys_footprint), count + 1) }
        }
        return (bytes, count)
    }

    static func swapUsed() -> Int {
        var usage = xsw_usage(), size = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? Int(usage.xsu_used) : 0
    }

    static func append(_ sample: Sample) {
        var all = samples()
        all.append(sample)
        // Rewritten only now and then: a day past what is kept.
        let first = sample.t - keepDays * 86_400
        guard let line = try? JSONEncoder().encode(sample) + Data("\n".utf8) else { return }
        if let oldest = all.first, oldest.t < first - 86_400 {
            let kept = all.filter { $0.t >= first }.compactMap { try? JSONEncoder().encode($0) + Data("\n".utf8) }
            try? kept.reduce(Data(), +).write(to: file, options: .atomic)
        } else if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: file, options: .atomic)
        }
    }

    static func samples() -> [Sample] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Sample.self, from: $0) }
    }

    /// The last 24 hours against every sample in which no tab worked elsewhere.
    static func report(_ all: [Sample], now: Int) -> Report {
        func perTab(_ s: [Sample]) -> Int? {
            let tabs = s.reduce(0) { $0 + $1.here + $1.away }
            return tabs == 0 ? nil : s.filter { $0.here + $0.away > 0 }.reduce(0) { $0 + $1.cli } / tabs
        }
        let day = all.filter { $0.t > now - 86_400 - everySeconds && $0.t <= now }
        // What was measured, not how long ago it began: a gap doesn't count.
        let hours = zip(day, day.dropFirst()).reduce(0.0) { $0 + Double(min($1.1.t - $1.0.t, everySeconds + 60)) / 3_600 }
        let placed = day.contains { $0.away > 0 }
        return Report(before: perTab(all.filter { $0.away == 0 && !(placed && $0.t > now - 86_400) }), now: perTab(day),
                      swapPeak: day.map(\.swap).max() ?? 0, hours: (hours * 10).rounded() / 10, placed: placed)
    }

    static func describe(_ r: Report) -> String {
        func mb(_ bytes: Int) -> String { "\(bytes / 1_048_576) MB" }
        guard let now = r.now else { return "Nothing measured in the last 24 hours. This Mac measures every five minutes while it shares its tabs with another device." }
        var out = ["Last 24 hours (\(r.hours) h measured): agent programs here take \(mb(now)) per working tab, wherever it works; swap peaked at \(mb(r.swapPeak))."]
        if let before = r.before, let saved = r.saved, r.placed { out.append("With every tab here: \(mb(before)) per working tab. That is \(saved) percent less now.") }
        else { out.append(r.placed ? "There is no measurement from before tabs worked elsewhere to compare with." : "No tab worked on another device in that time.") }
        out.append(r.holds.map { $0 ? "Goal met: at least 70 percent less, and no swap." : "Goal not met: at least 70 percent less, and no swap." } ?? "The goal needs 24 hours with tabs working elsewhere.")
        return out.joined(separator: "\n")
    }
}
#endif
