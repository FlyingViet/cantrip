import AudioToolbox
import SwiftUI
import UserNotifications

/// One countdown on this device. It counts from an end time, so it can't drift and nothing ticks for it.
struct FamiliarTimer: Codable, Equatable, Identifiable {
    var id: String
    var name: String?
    /// What it was set for; adding time doesn't change it, so Restart goes back to it.
    var duration: Int
    /// Nil while paused or done.
    var endsAt: Date?
    var remaining: Int
    var finishedAt: Date?

    var isDone: Bool { finishedAt != nil }
    var isPaused: Bool { !isDone && endsAt == nil }

    func left(_ now: Date = Date()) -> Int {
        if isDone { return 0 }
        guard let endsAt else { return remaining }
        return max(0, Int(endsAt.timeIntervalSince(now).rounded(.up)))
    }

    /// How much is left, 0...1, of the longer of what it was set for and what it now has.
    func fraction(_ now: Date = Date()) -> Double {
        let left = Double(left(now))
        return left / max(1, max(Double(duration), left))
    }

    var title: String { name ?? "Timer" }

    static func clock(_ seconds: Int) -> String {
        let (h, m, s) = (seconds / 3_600, seconds / 60 % 60, seconds % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func spoken(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// "10-minute", as it reads before "timer".
    static func adjective(_ seconds: Int) -> String {
        for (unit, name) in [(3_600, "hour"), (60, "minute")] where seconds >= unit && seconds % unit == 0 {
            return "\(seconds / unit)-\(name)"
        }
        return seconds < 60 ? "\(seconds)-second" : spoken(seconds)
    }
}

/// Schedules the alert that rings when this app isn't in front. Familiar's own local notifications:
/// nothing goes through the Mac or Cantrip Agent.
struct FamiliarTimerAlerts {
    var schedule: (FamiliarTimer, TimeInterval) -> Void
    var cancel: ([String]) -> Void
    /// Whether alerts are allowed, asking once if that was never decided.
    var authorize: () async -> Bool

    static let soundName = "FamiliarTimer.caf"
    static func identifier(_ id: String) -> String { "familiar.timer.\(id)" }

    static let live = FamiliarTimerAlerts(
        schedule: { timer, delay in
            let content = UNMutableNotificationContent()
            content.title = timer.name.map { "\($0) timer" } ?? "Timer"
            content.body = "\(FamiliarTimer.spoken(timer.duration)) is up."
            content.sound = UNNotificationSound(named: UNNotificationSoundName(soundName))
            let request = UNNotificationRequest(identifier: identifier(timer.id), content: content,
                                                trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false))
            UNUserNotificationCenter.current().add(request) { error in
                if let error { NSLog("familiar timer alert not scheduled: %@", error.localizedDescription) }
            }
        },
        cancel: { ids in
            let ids = ids.map(identifier)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        },
        authorize: {
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        })
}

/// Every timer on this device: started by voice or tap, kept across launches, several at once.
@MainActor
final class FamiliarTimers: ObservableObject {
    static let shared = FamiliarTimers()
    static let maximum = 8

    @Published private(set) var timers: [FamiliarTimer] = []
    /// Notifications are off, so a timer rings only while Familiar is open.
    @Published private(set) var alertsAreOff = false

    /// The open voice call: told of every change, and of a timer running out.
    var onChange: () -> Void = {}
    var onFinish: (FamiliarTimer) -> Void = { _ in }

    private let defaults: UserDefaults
    private let alerts: FamiliarTimerAlerts
    private let now: () -> Date
    private var wake: Timer?
    private static let key = "familiar.timers"

    init(defaults: UserDefaults = .standard, alerts: FamiliarTimerAlerts = .live, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.alerts = alerts
        self.now = now
        if let data = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode([FamiliarTimer].self, from: data) {
            // One that ended an hour ago has nothing left to say.
            timers = saved.filter { ($0.finishedAt ?? $0.endsAt ?? .distantFuture) > now().addingTimeInterval(-3_600) }
        }
        settle()
    }

    var running: [FamiliarTimer] { timers.filter { !$0.isDone } }

    /// The state of all of them in a few words, for a header.
    var summary: String {
        let going = running.filter { !$0.isPaused }.count, paused = running.count - going
        if going > 0 { return paused > 0 ? "\(going) running, \(paused) paused" : "\(going) running" }
        if paused > 0 { return timers.count == 1 ? "Paused" : "\(paused) paused" }
        return timers.isEmpty ? "None running" : "Done"
    }

    // MARK: Commands (voice sends them from the Mac, taps call them here)

    func run(_ command: [String: Any]) {
        let id = command["id"] as? String ?? ""
        let seconds = command["seconds"] as? Int ?? 0
        switch command["op"] as? String {
        case "start": start(id: id, name: command["name"] as? String, seconds: seconds)
        case "pause": pause(id)
        case "resume": resume(id)
        case "restart": restart(id)
        case "adjust": adjust(id, by: seconds)
        case "cancel": cancel(id)
        case "cancelAll": cancelAll()
        default: break
        }
    }

    func start(id: String = "local-\(UUID().uuidString.prefix(8))", name: String?, seconds: Int) {
        guard !id.isEmpty, seconds > 0, timers.count < Self.maximum || timers.contains(where: { $0.id == id || $0.isDone }) else { return }
        if timers.count >= Self.maximum, let done = timers.firstIndex(where: \.isDone) { timers.remove(at: done) }
        timers.removeAll { $0.id == id }
        timers.append(FamiliarTimer(id: id, name: name, duration: seconds, endsAt: now().addingTimeInterval(TimeInterval(seconds)),
                                    remaining: seconds))
        changed(id)
        Task {
            alertsAreOff = !(await alerts.authorize())
            // The first timer's alert can only be scheduled once the question is answered.
            if !alertsAreOff, let timer = timers.first(where: { $0.id == id }), let endsAt = timer.endsAt {
                alerts.schedule(timer, endsAt.timeIntervalSince(now()))
            }
        }
    }

    func pause(_ id: String) {
        edit(id) { timer in
            guard !timer.isDone, !timer.isPaused else { return }
            timer.remaining = timer.left(now())
            timer.endsAt = nil
        }
    }

    func resume(_ id: String) {
        edit(id) { timer in
            guard timer.isPaused else { return }
            timer.endsAt = now().addingTimeInterval(TimeInterval(timer.remaining))
        }
    }

    func restart(_ id: String) {
        edit(id) { timer in
            timer.finishedAt = nil
            timer.remaining = timer.duration
            timer.endsAt = now().addingTimeInterval(TimeInterval(timer.duration))
        }
    }

    /// Adds (or takes away) time. On one that's done it counts again from there.
    func adjust(_ id: String, by seconds: Int) {
        edit(id) { timer in
            let left = timer.left(now()) + seconds
            guard left > 0 else { return }
            timer.remaining = left
            if !timer.isPaused { timer.endsAt = now().addingTimeInterval(TimeInterval(left)) }
            timer.finishedAt = nil
        }
    }

    func cancel(_ id: String) {
        guard timers.contains(where: { $0.id == id }) else { return }
        timers.removeAll { $0.id == id }
        changed(id)
    }

    func cancelAll() {
        let ids = timers.map(\.id)
        timers = []
        alerts.cancel(ids)
        save()
    }

    /// For the Mac: what is counting now, so "how long is left" and "pause the pasta" are right.
    var snapshot: [String: Any] {
        ["type": "client.timers", "timers": running.map { timer -> [String: Any] in
            var object: [String: Any] = ["id": timer.id, "duration": timer.duration, "remaining": timer.left(now()), "paused": timer.isPaused]
            object["name"] = timer.name
            return object
        }]
    }

    // MARK: Time passing

    /// Marks the ones that ran out and waits for the next. Called when that moment comes and when
    /// the app returns to the front (it may have been asleep through several).
    func settle() {
        let moment = now()
        for index in timers.indices {
            guard let endsAt = timers[index].endsAt, endsAt <= moment else { continue }
            timers[index].finishedAt = endsAt
            timers[index].endsAt = nil
            timers[index].remaining = 0
            // The notification rings if it is allowed; otherwise this does, once, while the app is open.
            if alertsAreOff, moment.timeIntervalSince(endsAt) < 5 { AudioServicesPlayAlertSound(1_005) }
            onFinish(timers[index])
        }
        save()
    }

    private func edit(_ id: String, _ body: (inout FamiliarTimer) -> Void) {
        guard let index = timers.firstIndex(where: { $0.id == id }) else { return }
        var timer = timers[index]
        body(&timer)
        guard timer != timers[index] else { return }
        timers[index] = timer
        changed(id)
    }

    private func changed(_ id: String) {
        alerts.cancel([id])
        if let timer = timers.first(where: { $0.id == id }), let endsAt = timer.endsAt {
            alerts.schedule(timer, endsAt.timeIntervalSince(now()))
        }
        save()
    }

    private func save() {
        if timers.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(try? JSONEncoder().encode(timers), forKey: Self.key) }
        wake?.invalidate()
        wake = nil
        if let next = timers.compactMap(\.endsAt).min() {
            let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.settle() }
            }
            RunLoop.main.add(timer, forMode: .common)
            wake = timer
        }
        onChange()
    }
}

// MARK: - Views

/// The time left, redrawn once a second by the clock and only while it is counting.
struct FamiliarCountdown<Content: View>: View {
    let timer: FamiliarTimer
    @ViewBuilder let content: (_ left: Int, _ fraction: Double) -> Content

    var body: some View {
        if let endsAt = timer.endsAt {
            // Aligned to the end time, so every countdown changes exactly on its own second.
            TimelineView(.periodic(from: endsAt.addingTimeInterval(-TimeInterval(timer.left() + 1)), by: 1)) { context in
                content(timer.left(context.date), timer.fraction(context.date))
            }
        } else {
            content(timer.left(), timer.fraction())
        }
    }
}

struct FamiliarTimerRing: View {
    let fraction: Double
    let tint: Color
    let track: Color
    let width: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(track, lineWidth: width)
            Circle().trim(from: 0, to: fraction).stroke(tint, style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(width / 2)
        .accessibilityHidden(true)
    }
}

/// Pause, add time, restart and cancel, the same everywhere a timer shows.
struct FamiliarTimerActions: View {
    let timer: FamiliarTimer
    @ObservedObject var timers: FamiliarTimers

    var body: some View {
        if timer.isPaused {
            Button("Resume", systemImage: "play.fill") { timers.resume(timer.id) }
        } else if !timer.isDone {
            Button("Pause", systemImage: "pause.fill") { timers.pause(timer.id) }
        }
        Button("Add 1 minute", systemImage: "plus") { timers.adjust(timer.id, by: 60) }
        if !timer.isDone, timer.left() > 60 {
            Button("Remove 1 minute", systemImage: "minus") { timers.adjust(timer.id, by: -60) }
        }
        Button("Restart", systemImage: "arrow.counterclockwise") { timers.restart(timer.id) }
        Button(timer.isDone ? "Clear" : "Cancel timer", systemImage: "xmark", role: .destructive) { timers.cancel(timer.id) }
    }
}

/// One timer as a small pill; a tap offers its controls.
struct FamiliarTimerChip: View {
    let timer: FamiliarTimer
    @ObservedObject var timers: FamiliarTimers
    /// In a call: puts the timers on the screen.
    var show: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        let tint = timer.isDone ? p.good : (timer.isPaused ? p.secondary : p.accent)
        Menu {
            if let show { Button("Show large", systemImage: "arrow.up.left.and.arrow.down.right", action: show) }
            FamiliarTimerActions(timer: timer, timers: timers)
        } label: {
            FamiliarCountdown(timer: timer) { left, fraction in
                HStack(spacing: 8) {
                    if timer.isDone {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(tint).frame(width: 20, height: 20)
                    } else {
                        FamiliarTimerRing(fraction: fraction, tint: tint, track: p.rule, width: 3).frame(width: 20, height: 20)
                    }
                    if let name = timer.name { Text(name).familiarFont(14, .medium).lineLimit(1) }
                    Text(timer.isDone ? "Done" : FamiliarTimer.clock(left))
                        .familiarFont(14, .semibold, digits: true)
                    if timer.isPaused { Image(systemName: "pause.fill").font(.system(size: 10)) }
                }
                .foregroundStyle(p.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.regularMaterial, in: Capsule())
                .contentShape(Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(timer.title), " + (timer.isDone ? "done" : FamiliarTimer.spoken(left) + (timer.isPaused ? " left, paused" : " left")))
            }
        }
        .accessibilityIdentifier("familiar.timer.chip")
    }
}

/// Timers above the page while voice mode is closed, so one started by voice stays in sight.
struct FamiliarTimerStrip: View {
    @ObservedObject var timers: FamiliarTimers

    var body: some View {
        if !timers.timers.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) { ForEach(timers.timers) { FamiliarTimerChip(timer: $0, timers: timers) } }
                    .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            .accessibilityIdentifier("familiar.timer.strip")
        }
    }
}

/// The timer display: every timer large, with its controls as buttons.
struct FamiliarTimersBoard: View {
    @ObservedObject var timers: FamiliarTimers
    /// The space it has, so one timer on the unfolded Duo is as large as it can be.
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(spacing: 14) {
            if timers.timers.isEmpty {
                Text("No timers running").familiarFont(17, .medium).foregroundStyle(p.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else if timers.timers.count == 1, !typeSize.isAccessibilitySize {
                large(timers.timers[0], p)
            } else {
                ForEach(timers.timers) { row($0, p) }
            }
            if timers.alertsAreOff, !timers.running.isEmpty {
                Label("Notifications are off, so timers only ring while Familiar is open.", systemImage: "bell.slash")
                    .familiarFont(13).foregroundStyle(p.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func tint(_ timer: FamiliarTimer, _ p: FamiliarPalette) -> Color {
        timer.isDone ? p.good : (timer.isPaused ? p.secondary : p.accent)
    }

    private func state(_ timer: FamiliarTimer) -> String {
        if timer.isDone { return "Time's up" }
        if timer.isPaused { return "Paused" }
        return timer.endsAt.map { "Ends at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
    }

    private func large(_ timer: FamiliarTimer, _ p: FamiliarPalette) -> some View {
        let size = min(320, max(200, width - 64))
        return VStack(spacing: 18) {
            FamiliarCountdown(timer: timer) { left, fraction in
                ZStack {
                    FamiliarTimerRing(fraction: fraction, tint: tint(timer, p), track: p.rule, width: 12)
                    VStack(spacing: 4) {
                        if let name = timer.name { Text(name).familiarFont(17, .medium).foregroundStyle(p.secondary) }
                        Text(FamiliarTimer.clock(left))
                            .font(FamiliarType.rounded(left >= 3_600 ? 46 : 60, .semibold).monospacedDigit()).foregroundStyle(p.ink)
                            .accessibilityLabel(FamiliarTimer.spoken(left) + " left")
                            .accessibilityIdentifier("familiar.timer.left")
                        Text(state(timer)).familiarFont(14).foregroundStyle(p.secondary)
                    }
                }
                .frame(width: size, height: size)
            }
            controls(timer, p)
        }
        .frame(maxWidth: .infinity)
        .familiarGlass()
    }

    private func row(_ timer: FamiliarTimer, _ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            FamiliarCountdown(timer: timer) { left, fraction in
                HStack(spacing: 14) {
                    FamiliarTimerRing(fraction: fraction, tint: tint(timer, p), track: p.rule, width: 6).frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(timer.title).familiarFont(17, .semibold).foregroundStyle(p.ink)
                        Text(state(timer)).familiarFont(13).foregroundStyle(p.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(FamiliarTimer.clock(left)).familiarFont(30, .semibold, digits: true).foregroundStyle(p.ink)
                        .accessibilityLabel(FamiliarTimer.spoken(left) + " left")
                }
            }
            controls(timer, p)
        }
        .familiarGlass()
    }

    private func controls(_ timer: FamiliarTimer, _ p: FamiliarPalette) -> some View {
        HStack(spacing: 10) {
            if timer.isDone {
                button("Restart", "arrow.counterclockwise", p) { timers.restart(timer.id) }
            } else if timer.isPaused {
                button("Resume", "play.fill", p, prominent: true) { timers.resume(timer.id) }
            } else {
                button("Pause", "pause.fill", p, prominent: true) { timers.pause(timer.id) }
            }
            button("1 min", "plus", p) { timers.adjust(timer.id, by: 60) }
            Menu {
                FamiliarTimerActions(timer: timer, timers: timers)
            } label: {
                Image(systemName: "ellipsis").frame(width: 48, height: 48).background(p.rule, in: Circle()).foregroundStyle(p.ink)
            }
            .accessibilityLabel("More for \(timer.title)")
            button(nil, "xmark", p) { timers.cancel(timer.id) }
                .accessibilityLabel(timer.isDone ? "Clear \(timer.title)" : "Cancel \(timer.title)")
        }
        .frame(maxWidth: .infinity)
    }

    private func button(_ title: String?, _ symbol: String, _ p: FamiliarPalette, prominent: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                if let title { Text(title).lineLimit(1) }
            }
            .familiarFont(15, .semibold)
            .foregroundStyle(prominent ? p.onAccent : p.ink)
            .frame(minWidth: 48, minHeight: 48)
            .padding(.horizontal, title == nil ? 0 : 14)
            .background(prominent ? p.accent : p.rule, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("familiar.timer.\(title?.lowercased() ?? "cancel")")
    }
}
