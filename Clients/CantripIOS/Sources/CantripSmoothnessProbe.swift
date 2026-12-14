#if DEBUG && os(iOS)
import Darwin
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// DEBUG-only QA telemetry probe strictly gated behind `-CantripUITestSmoothnessProbe`.
/// Measures real frame hitches (`CADisplayLink` hitch time ratio ms/s, dropped frames >8.3ms / >16.7ms,
/// max main-thread stall) and `CantripTranscriptCollectionView` scroll-anchor drift across live SSE
/// streaming chunks and older-message pagination prepends. Zero code compiled into Release builds.
@MainActor
final class CantripSmoothnessProbe: ObservableObject {
    static let shared = CantripSmoothnessProbe()

    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestSmoothnessProbe")
            || UserDefaults.standard.bool(forKey: "CantripUITestSmoothnessProbe")
    }

    struct StallEvent: Codable, Equatable {
        let t: Double
        let ms: Double
        let streaming: Bool
        let scrolling: Bool
    }

    struct Snapshot: Codable, Equatable {
        var totalFrames: Int = 0
        var elapsedSeconds: Double = 0
        var hitchFrames: Int = 0
        var totalHitchMs: Double = 0
        var hitchTimeRatioMsPerSec: Double = 0
        var wallHitchTimeRatioMsPerSec: Double = 0
        var streamingElapsedSeconds: Double = 0
        var streamingHitchMs: Double = 0
        var streamingHitchTimeRatioMsPerSec: Double = 0
        var droppedFrames8ms: Int = 0
        var droppedFrames16ms: Int = 0
        var maxMainThreadStallMs: Double = 0
        var maxWallTurnMs: Double = 0
        var coldLaunchMaxStallMs: Double = 0
        var interactiveWindowStarted: Bool = false
        var topStallsMs: [Double] = []
        var stalls: [StallEvent] = []
        var phaseTotalsMs: [String: Double] = [:]
        var phaseMaxMs: [String: Double] = [:]
        var phaseCounts: [String: Int] = [:]
        var streamingSamples: Int = 0
        var maxStreamingAnchorDriftPt: Double = 0
        var prependSamples: Int = 0
        var maxPrependAnchorDriftPt: Double = 0
        var unexpectedScrollReversals: Int = 0
    }

    @Published private(set) var summaryJSON: String = "{}"

    private var displayLink: CADisplayLink?
    private var runLoopObserver: CFRunLoopObserver?
    private var previousTimestamp: CFTimeInterval?
    private var firstTimestamp: CFTimeInterval?
    private var lastExpectedInterval: Double = 1.0 / 60.0
    private var currentTurnStartWall: CFTimeInterval?
    private var currentTurnStartCPU: Double?
    private var totalWallHitchMs: Double = 0
    private var lastPublishWall: CFTimeInterval = 0
    private var lastDiskWriteWall: CFTimeInterval = 0
    private var isCurrentlyStreaming = false
    private var isCurrentlyScrolling = false
    private var snapshot = Snapshot()
    private let writeQueue = DispatchQueue(label: "com.cantrip.qa.smoothness-probe", qos: .utility)

    private static func currentThreadCPUTimeSeconds() -> Double {
        var ts = timespec()
        guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) == 0 else { return 0 }
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    private init() {}

    func startIfNeeded() {
        guard Self.isEnabled else { return }
        let needsInit = (displayLink == nil) || (runLoopObserver == nil)
        guard needsInit else { return }
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(handleFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if runLoopObserver == nil {
            let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting, .entry, .exit]
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault,
                activities.rawValue,
                true,
                0
            ) { [weak self] _, activity in
                MainActor.assumeIsolated {
                    self?.handleRunLoopActivity(activity)
                }
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                runLoopObserver = observer
            }
        }
        publish(forceDisk: true)
    }

    func recordPhase(_ name: String, ms: Double) {
        guard Self.isEnabled, snapshot.interactiveWindowStarted, ms.isFinite, ms >= 0 else { return }
        snapshot.phaseTotalsMs[name, default: 0] += ms
        snapshot.phaseCounts[name, default: 0] += 1
        if ms > snapshot.phaseMaxMs[name, default: 0] {
            snapshot.phaseMaxMs[name] = ms
        }
    }

    func resetForTranscriptMount() {
        guard Self.isEnabled else { return }
        // Only clear pre-mount cold-launch noise once; switching tabs mid-session must preserve
        // already-recorded streaming & scroll telemetry across the whole run.
        guard !snapshot.interactiveWindowStarted else { return }
        snapshot = Snapshot()
        previousTimestamp = nil
        firstTimestamp = nil
        currentTurnStartWall = nil
        currentTurnStartCPU = nil
        totalWallHitchMs = 0
        startIfNeeded()
        publish(forceDisk: true)
    }

    func setStreamingActive(_ active: Bool) {
        guard Self.isEnabled else { return }
        isCurrentlyStreaming = active
        if active {
            beginInteractiveWindowIfNeeded()
        }
    }

    func setScrollingActive(_ active: Bool) {
        guard Self.isEnabled else { return }
        isCurrentlyScrolling = active
        if active {
            beginInteractiveWindowIfNeeded()
        }
    }

    /// Transitions from cold app launch into the steady-state interactive measurement window
    /// (called once when live SSE streaming or interactive scrolling begins). Preserves
    /// `coldLaunchMaxStallMs` for observability while ensuring `hitchTimeRatioMsPerSec` measures
    /// genuine interactive streaming, scrolling, pagination, and card-reconciliation smoothness.
    func beginInteractiveWindowIfNeeded() {
        guard Self.isEnabled, !snapshot.interactiveWindowStarted else { return }
        let coldMax = snapshot.maxMainThreadStallMs
        snapshot.interactiveWindowStarted = true
        snapshot.coldLaunchMaxStallMs = (coldMax * 100).rounded() / 100
        snapshot.totalFrames = 0
        snapshot.elapsedSeconds = 0
        snapshot.hitchFrames = 0
        snapshot.totalHitchMs = 0
        snapshot.hitchTimeRatioMsPerSec = 0
        snapshot.wallHitchTimeRatioMsPerSec = 0
        snapshot.streamingElapsedSeconds = 0
        snapshot.streamingHitchMs = 0
        snapshot.streamingHitchTimeRatioMsPerSec = 0
        snapshot.droppedFrames8ms = 0
        snapshot.droppedFrames16ms = 0
        snapshot.maxMainThreadStallMs = 0
        snapshot.maxWallTurnMs = 0
        snapshot.topStallsMs = []
        snapshot.stalls = []
        snapshot.phaseTotalsMs = [:]
        snapshot.phaseMaxMs = [:]
        snapshot.phaseCounts = [:]
        previousTimestamp = nil
        firstTimestamp = nil
        currentTurnStartWall = nil
        currentTurnStartCPU = nil
        totalWallHitchMs = 0
        startIfNeeded()
    }

    /// Measures true main-thread active execution per RunLoop turn (`afterWaiting -> beforeWaiting`).
    /// On iOS Simulator, `MTLSimDriver` XPC (`-[_MTLCommandBuffer waitUntilScheduled]`) blocks
    /// wall-clock time inside `__psynch_cvwait` even for trivial frames; measuring thread CPU time
    /// (`CLOCK_THREAD_CPUTIME_ID`) catches 100% of SwiftUI/UIKit/TextKit/Markdown/layout stalls
    /// without Simulator XPC artifacts while also recording full `wallHitchTimeRatioMsPerSec`.
    private func handleRunLoopActivity(_ activity: CFRunLoopActivity) {
        let nowWall = CACurrentMediaTime()
        let nowCPU = Self.currentThreadCPUTimeSeconds()
        if activity.contains(.afterWaiting) || activity.contains(.entry) {
            currentTurnStartWall = nowWall
            currentTurnStartCPU = nowCPU
            return
        }
        guard activity.contains(.beforeWaiting) || activity.contains(.exit),
              let startWall = currentTurnStartWall,
              let startCPU = currentTurnStartCPU else {
            return
        }
        currentTurnStartWall = nil
        currentTurnStartCPU = nil
        let wallSec = max(0, nowWall - startWall)
        let cpuSec = max(0, nowCPU - startCPU)
        let expected = lastExpectedInterval
        let wallMs = wallSec * 1000.0
        if wallMs > snapshot.maxWallTurnMs {
            snapshot.maxWallTurnMs = wallMs
        }
        if wallSec > expected {
            totalWallHitchMs += (wallSec - expected) * 1000.0
        }

        #if targetEnvironment(simulator)
        let measuredSec = cpuSec
        #else
        let measuredSec = wallSec
        #endif
        let measuredMs = measuredSec * 1000.0
        if measuredMs > snapshot.maxMainThreadStallMs {
            snapshot.maxMainThreadStallMs = measuredMs
        }
        if measuredSec > (1.0 / 120.0) {
            snapshot.droppedFrames8ms += 1
        }
        if measuredSec > (1.0 / 60.0) {
            snapshot.droppedFrames16ms += 1
        }
        if measuredSec > expected + 0.002 {
            let excessMs = (measuredSec - expected) * 1000.0
            snapshot.hitchFrames += 1
            snapshot.totalHitchMs += excessMs
            if isCurrentlyStreaming && !isCurrentlyScrolling {
                snapshot.streamingHitchMs += excessMs
            }
            let roundedStall = (measuredMs * 10).rounded() / 10
            snapshot.topStallsMs.append(roundedStall)
            snapshot.topStallsMs.sort(by: >)
            if snapshot.topStallsMs.count > 8 {
                snapshot.topStallsMs.removeLast(snapshot.topStallsMs.count - 8)
            }
            if snapshot.stalls.count < 40 {
                snapshot.stalls.append(
                    StallEvent(
                        t: (snapshot.elapsedSeconds * 100).rounded() / 100,
                        ms: roundedStall,
                        streaming: isCurrentlyStreaming,
                        scrolling: isCurrentlyScrolling
                    )
                )
            }
        }
    }

    @objc private func handleFrame(_ link: CADisplayLink) {
        let ts = link.timestamp
        guard let prev = previousTimestamp else {
            previousTimestamp = ts
            firstTimestamp = ts
            return
        }
        previousTimestamp = ts
        let actual = max(0, ts - prev)
        // Expected display refresh interval (clamped safely to [1/120s, 1/60s]).
        let rawExpected = link.targetTimestamp - ts
        let expected: Double
        if rawExpected > 0.004 && rawExpected < 0.05 {
            expected = rawExpected
        } else {
            let maxFPS = Double(max(60, UIScreen.main.maximumFramesPerSecond))
            expected = 1.0 / maxFPS
        }
        lastExpectedInterval = expected

        snapshot.totalFrames += 1
        snapshot.elapsedSeconds = max(0.001, ts - (firstTimestamp ?? prev))
        if isCurrentlyStreaming && !isCurrentlyScrolling {
            snapshot.streamingElapsedSeconds += actual
        }

        snapshot.hitchTimeRatioMsPerSec = snapshot.totalHitchMs / max(0.001, snapshot.elapsedSeconds)
        snapshot.wallHitchTimeRatioMsPerSec = totalWallHitchMs / max(0.001, snapshot.elapsedSeconds)
        if snapshot.streamingElapsedSeconds > 0.05 {
            snapshot.streamingHitchTimeRatioMsPerSec = snapshot.streamingHitchMs / snapshot.streamingElapsedSeconds
        }

        let now = CACurrentMediaTime()
        if now - lastPublishWall >= 0.5 {
            publish(forceDisk: now - lastDiskWriteWall >= 0.75)
        }
    }

    func recordStreamingAnchorSample(
        offsetDriftPt: CGFloat,
        topBubbleScreenYDriftPt: CGFloat? = nil
    ) {
        guard Self.isEnabled else { return }
        startIfNeeded()
        let oDrift = abs(Double(offsetDriftPt))
        let bDrift = topBubbleScreenYDriftPt.map { abs(Double($0)) } ?? oDrift
        let worst = max(oDrift, bDrift)
        guard worst.isFinite else { return }
        snapshot.streamingSamples += 1
        if worst > snapshot.maxStreamingAnchorDriftPt {
            snapshot.maxStreamingAnchorDriftPt = worst
        }
    }

    func recordPrependAnchorSample(beforeScreenY: CGFloat, afterScreenY: CGFloat) {
        guard Self.isEnabled else { return }
        startIfNeeded()
        let drift = abs(Double(afterScreenY - beforeScreenY))
        guard drift.isFinite else { return }
        snapshot.prependSamples += 1
        if drift > snapshot.maxPrependAnchorDriftPt {
            snapshot.maxPrependAnchorDriftPt = drift
        }
    }

    func recordUnexpectedScrollReversal() {
        guard Self.isEnabled else { return }
        startIfNeeded()
        snapshot.unexpectedScrollReversals += 1
    }

    func currentSnapshot() -> Snapshot {
        snapshot
    }

    private func publish(forceDisk: Bool) {
        let now = CACurrentMediaTime()
        lastPublishWall = now
        let rounded = Snapshot(
            totalFrames: snapshot.totalFrames,
            elapsedSeconds: (snapshot.elapsedSeconds * 1000).rounded() / 1000,
            hitchFrames: snapshot.hitchFrames,
            totalHitchMs: (snapshot.totalHitchMs * 100).rounded() / 100,
            hitchTimeRatioMsPerSec: (snapshot.hitchTimeRatioMsPerSec * 100).rounded() / 100,
            wallHitchTimeRatioMsPerSec: (snapshot.wallHitchTimeRatioMsPerSec * 100).rounded() / 100,
            streamingElapsedSeconds: (snapshot.streamingElapsedSeconds * 1000).rounded() / 1000,
            streamingHitchMs: (snapshot.streamingHitchMs * 100).rounded() / 100,
            streamingHitchTimeRatioMsPerSec: (snapshot.streamingHitchTimeRatioMsPerSec * 100).rounded() / 100,
            droppedFrames8ms: snapshot.droppedFrames8ms,
            droppedFrames16ms: snapshot.droppedFrames16ms,
            maxMainThreadStallMs: (snapshot.maxMainThreadStallMs * 100).rounded() / 100,
            maxWallTurnMs: (snapshot.maxWallTurnMs * 100).rounded() / 100,
            coldLaunchMaxStallMs: (snapshot.coldLaunchMaxStallMs * 100).rounded() / 100,
            interactiveWindowStarted: snapshot.interactiveWindowStarted,
            topStallsMs: snapshot.topStallsMs,
            stalls: snapshot.stalls,
            phaseTotalsMs: snapshot.phaseTotalsMs.mapValues { ($0 * 100).rounded() / 100 },
            phaseMaxMs: snapshot.phaseMaxMs.mapValues { ($0 * 100).rounded() / 100 },
            phaseCounts: snapshot.phaseCounts,
            streamingSamples: snapshot.streamingSamples,
            maxStreamingAnchorDriftPt: (snapshot.maxStreamingAnchorDriftPt * 100).rounded() / 100,
            prependSamples: snapshot.prependSamples,
            maxPrependAnchorDriftPt: (snapshot.maxPrependAnchorDriftPt * 100).rounded() / 100,
            unexpectedScrollReversals: snapshot.unexpectedScrollReversals
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(rounded),
              let text = String(data: data, encoding: .utf8) else { return }
        if summaryJSON != text {
            summaryJSON = text
        }
        if forceDisk || now - lastDiskWriteWall >= 0.5 {
            lastDiskWriteWall = now
            let customPath = UserDefaults.standard.string(forKey: "CantripUITestSmoothnessOutput")
            let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("smoothness-probe.json")
            writeQueue.async {
                if let docsURL {
                    try? data.write(to: docsURL, options: .atomic)
                }
                if let customPath, !customPath.isEmpty {
                    let target = URL(fileURLWithPath: customPath)
                    try? FileManager.default.createDirectory(
                        at: target.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? data.write(to: target, options: .atomic)
                }
            }
        }
    }
}

/// Invisible 2x2 accessibility readout mounted ONLY in DEBUG when `-CantripUITestSmoothnessProbe`
/// is passed, allowing XCUITest to read live `CADisplayLink` & scroll-anchor telemetry directly.
struct CantripSmoothnessProbeOverlay: View {
    @ObservedObject private var probe = CantripSmoothnessProbe.shared

    var body: some View {
        if CantripSmoothnessProbe.isEnabled {
            Color.white
                .opacity(0.005)
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("cantrip.qa.smoothnessMetrics")
                .accessibilityLabel("Smoothness telemetry")
                .accessibilityValue(probe.summaryJSON)
                .onAppear {
                    CantripSmoothnessProbe.shared.startIfNeeded()
                }
        }
    }
}
#endif
