#if canImport(CantripCluster)
import AppKit
import CantripCluster
import Network
import SwiftUI

/// This Mac offering itself (design section 10.2): it announces a random name on the local network and
/// answers one main device at a time, until the window closes, the owner stops it or nobody came for 15
/// minutes. The code is only here, in the window, and sealed for the owner's iPhone: not in the log, the
/// settings API or an announcement.
@MainActor
final class AdoptionScreen: ObservableObject {
    static let shared = AdoptionScreen()

    enum State: Equatable { case off, ready, joining, joined(String), failed(String) }
    @Published private(set) var state = State.off
    @Published private(set) var code = ""
    @Published private(set) var expiresAt = Date()
    /// The owner confirmed on this Mac. A phone can start the offer, but doesn't put the code on this screen.
    @Published private(set) var confirmedHere = false
    /// The phone the code went to.
    @Published private(set) var sentTo: String?

    private var device: AdoptableDevice?
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var links: [ObjectIdentifier: AdoptionLink] = [:]
    static let maximumLinks = 4
    /// It never stays open unseen: this long after the owner last asked for it, it stops.
    static let offersFor: Int64 = 15 * 60_000
    private var asked: Int64 = 0, stopped: Int64 = 0
    /// Tests replace it.
    var now: () -> Int64 = { ClusterSettings.now() }
    /// Where it listens, once it does. Tests connect to it.
    private(set) var port: NWEndpoint.Port?

    let host: @MainActor () -> ClusterHost
    let member: @MainActor () -> ClusterMember

    init(host: @escaping @MainActor () -> ClusterHost = { ClusterSettings.host }, member: @escaping @MainActor () -> ClusterMember = { ClusterSettings.member }) {
        (self.host, self.member) = (host, member)
    }

    var publicKey: String? { device?.offer.publicKey }

    /// For the Devices page: "ready", "joining", or why it stopped a moment ago.
    var offering: String? {
        switch state {
        case .ready: return "ready"
        case .joining: return "joining"
        case .failed(let reason): return now() - stopped < Self.offersFor ? reason : nil
        case .off, .joined: return nil
        }
    }

    /// Why this Mac can't be adopted, or nil. Checked again for every connection.
    func refusal() -> String? {
        if let m = member().membership { return "This Mac is already in \(m.clusterName)." }
        if host().hasCluster { return "This Mac already coordinates your devices. Add the other one from here instead." }
        if member().hasPendingJoin, state != .joining { return "This Mac is already waiting to join." }
        if !ClusterAdoptable(folder: host().folder).allowed { return "Adopting is turned off for this Mac. Allow it in Settings › Devices on this Mac first." }
        return nil
    }

    /// The owner confirms first: whoever reads the code can take this Mac into their cluster, and a program
    /// running as the owner, or someone in a View Mac session, could press the button.
    func open() async throws {
        if listener == nil || !confirmedHere {
            try check()
            guard await ClusterSettings.confirmOwner("show a code that lets another device adopt this Mac") else {
                throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.")
            }
        }
        try start()
        confirmedHere = true
    }

    /// The code for an iPhone that proved itself (`ClusterAdoptionHost.sendCode`), good for long enough to type it elsewhere.
    func open(forPhone name: String) throws -> (code: String, expiresAt: Int64) {
        try start()
        guard let device else { throw ClusterAdoption.error("closed") }
        device.renew(ifUnder: 120_000, now())
        show()
        sentTo = name
        return (device.code, device.offer.expiresAt)
    }

    private func check() throws {
        if state == .joining { throw ClusterAdoption.error("busy") }
        if let reason = refusal() { throw SettingsManifestError(status: 409, message: reason) }
    }

    private func start() throws {
        try check()
        asked = now()
        if listener != nil { return }
        let host = host(), name = host.ownName, v = ProcessInfo.processInfo.operatingSystemVersion
        let device = AdoptableDevice(offer: AdoptionOffer(deviceId: ClusterHost.deviceID(name), name: String(name.prefix(64)), system: "macOS \(v.majorVersion).\(v.minorVersion)",
                                                          publicKey: try host.deviceKey().publicKey, nonce: "", expiresAt: 0),
                                     now: now()) { try host.sign($0) }
        device.onChange = { [weak self] in self?.show() }
        let listener = try NWListener(using: LocalNetwork.parameters())
        listener.service = NWListener.Service(name: UUID().uuidString.prefix(8).lowercased(), type: ClusterAdoption.service)
        listener.newConnectionHandler = { [weak self] c in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(c) } }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                if case .ready = s { self.port = listener.port }
                if case .failed = s { self.stop(.failed("This Mac couldn't announce itself on the network. Check Wi-Fi or Ethernet, then try again.")) }
            } }
        }
        (self.device, self.listener, state) = (device, listener, .ready)
        show()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        self.timer = timer
        timer.resume()
        listener.start(queue: .main)
        Log.write("cluster: showing Ready to adopt")
    }

    /// Every second while it offers itself.
    func tick() {
        guard let device else { return }
        if !device.isBusy, state == .ready, now() - asked >= Self.offersFor {
            Log.write("cluster: stopped showing Ready to adopt after 15 minutes")
            stop(.off)
            ClusterSettings.refresh()
        } else {
            device.refresh(now())
        }
    }

    private func show() {
        guard let device else { return }
        code = device.code
        expiresAt = Date(timeIntervalSince1970: Double(device.offer.expiresAt) / 1000)
        if !device.isOpen, state == .ready {
            stop(.failed("Too many wrong codes, so this Mac stopped offering itself. Someone else on your network may be trying."))
        }
    }

    func close() { stop(.off) }

    private func stop(_ next: State) {
        timer?.cancel()
        listener?.newConnectionHandler = nil
        listener?.cancel()
        if next != .joining { for link in links.values { link.close() }; links = [:] }
        (timer, listener, device, port, code) = (nil, nil, nil, nil, "")
        (confirmedHere, sentTo, stopped) = (false, nil, now())
        state = next
    }

    private func accept(_ connection: NWConnection) {
        guard let device, links.count < Self.maximumLinks, refusal() == nil else { return connection.cancel() }
        let link = AdoptionLink(connection)
        links[ObjectIdentifier(link)] = link
        Task { @MainActor in
            await serve(link, device)
            links[ObjectIdentifier(link)] = nil
        }
    }

    private func serve(_ link: AdoptionLink, _ device: AdoptableDevice) async {
        let attempt = device.attempt()
        var accepted = false
        defer { attempt.end(ClusterSettings.now()) }
        do {
            try await link.open()
            while !attempt.isDone {
                let (reply, close) = attempt.receive(try await link.receive(within: ClusterAdoption.timeout), now: ClusterSettings.now())
                if let reply { try await link.send(reply) }
                if close { break }
                if let invitation = attempt.invitation, !accepted {
                    do {
                        try await member().expectAdmission(invitation, deviceId: device.offer.deviceId)
                    } catch {
                        try await link.send(attempt.refuse((error as? ClusterError)?.code ?? "", now: ClusterSettings.now()))
                        state = .failed("\(error)")
                        break
                    }
                    accepted = true
                    state = .joining
                    try await link.send(attempt.accept())
                }
            }
        } catch {}
        accepted ? link.close() : link.finish()
        if accepted { await finish() }
    }

    /// Asks the main device over its encrypted address, as after `cantrip cluster join`.
    private func finish() async {
        stop(.joining)
        let member = member()
        for _ in 0..<30 {
            let answer = (try? await member.pollJoin(adopted: true)) ?? "pending"
            if answer == "admitted", let m = member.membership {
                state = .joined(m.coordinatorName)
                Log.write("cluster: adopted by \(m.coordinatorId)")
                ClusterSettings.refresh()
                return
            }
            if answer != "pending" { break }
            try? await Task.sleep(for: .seconds(1)) // check:allow-timer: at most 30 asks, only right after an adoption
        }
        member.forgetPendingJoin()
        state = .failed("The other device didn't finish adding this Mac. Try again.")
    }
}

/// The window with the code. A real window of this app: no other device or agent interface can open or read it.
@MainActor
enum AdoptionWindow {
    private static var window: NSWindow?
    private static var closing: NSObjectProtocol?

    static let title = ScreenCapture.neverCapturedTitles.first!

    static func show() {
        let w = window ?? {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 340), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = title
            w.isReleasedWhenClosed = false
            // Keeps it out of older capture methods; ScreenCaptureKit ignores this, so our own captures leave it out by title.
            w.sharingType = .none
            w.contentViewController = NSHostingController(rootView: AdoptionScreenView(screen: .shared) { window?.close() })
            w.center()
            closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
                MainActor.assumeIsolated { if AdoptionScreen.shared.state != .joining { AdoptionScreen.shared.close() } }
            }
            window = w
            return w
        }()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct AdoptionScreenView: View {
    @ObservedObject var screen: AdoptionScreen
    let close: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            switch screen.state {
            case .ready where !screen.confirmedHere:
                Text("Ready to adopt").font(.title2.weight(.semibold))
                Text("The code went to \(screen.sentTo ?? "your iPhone").").foregroundStyle(.secondary)
                Button("Show the Code Here…") { Task { try? await screen.open() } }
            case .ready:
                Text("Ready to adopt").font(.title2.weight(.semibold))
                Text("On the device this Mac should join, open Settings › Devices, choose this Mac and type this code.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text(screen.code.prefix(3) + " " + screen.code.suffix(3))
                    .font(.system(size: 52, weight: .semibold, design: .rounded).monospacedDigit())
                    .accessibilityLabel("Code \(screen.code.map(String.init).joined(separator: " "))")
                    .accessibilityIdentifier("adoption.code")
                HStack(spacing: 4) {
                    Text("New code in")
                    Text(timerInterval: Date()...max(Date(), screen.expiresAt), countsDown: true).monospacedDigit()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                Text("Both have to be on the same network. It stops when you close this window, or after 15 minutes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .joining:
                ProgressView()
                Text("Joining…").font(.title3)
            case .joined(let name):
                Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green).accessibilityHidden(true)
                Text("Joined").font(.title2.weight(.semibold))
                Text("This Mac now works with \(name). Shared settings come from there.").multilineTextAlignment(.center).foregroundStyle(.secondary)
            case .failed(let reason):
                Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(.orange).accessibilityHidden(true)
                Text(reason).multilineTextAlignment(.center)
                Button("Try Again") { Task { try? await screen.open() } }
            case .off:
                Text("This Mac isn't offering itself.").foregroundStyle(.secondary)
                Button("Try Again") { Task { try? await screen.open() } }
            }
            Button(screen.state == .ready ? "Cancel" : "Close", action: close)
                .keyboardShortcut(.cancelAction)
        }
        .padding(28)
        .frame(width: 440)
        .frame(minHeight: 320)
    }
}
#endif
