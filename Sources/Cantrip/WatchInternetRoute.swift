import Combine
import Foundation

/// The Apple Watch's optional internet route, off by default. When on, the voice API listens on
/// `127.0.0.1:8799` for signed watch requests only, and Tailscale Funnel publishes it at
/// `https://<this Mac>.<tailnet>.ts.net:10000`. Tailscale's config changes only when the setting
/// is switched; at launch Cantrip just restarts the listener and checks the Funnel is still there.
@MainActor
final class WatchInternetRoute: ObservableObject {
    static let shared = WatchInternetRoute()
    static let publicPort = 10_000
    static let defaultLocalPort = 8_799

    /// The public address while the route is on.
    @Published private(set) var url: String?
    /// What Settings says about the route, in words.
    @Published private(set) var status: String?
    @Published private(set) var working = false

    /// Runs the Tailscale CLI with these arguments; tests replace it.
    var run: (_ arguments: [String]) async -> (ok: Bool, output: String) = WatchInternetRoute.tailscale
    weak var server: RemoteControlServer?
    /// Where the voice-only listener runs on this Mac; tests use another port.
    var localPort = WatchInternetRoute.defaultLocalPort
    private var observers: Set<AnyCancellable> = []

    /// Follows the setting (and Remote control: the route needs it) from now on.
    func start(server: RemoteControlServer, settings: AppSettings = .shared) {
        self.server = server
        observers = []
        settings.$watchInternetRouteEnabled.removeDuplicates().dropFirst()
            .sink { [weak self] on in Task { @MainActor in await self?.apply(on: on && settings.remoteControlEnabled && !ClusterSettings.followsCoordinator, switched: true) } }
            .store(in: &observers)
        settings.$remoteControlEnabled.removeDuplicates().dropFirst()
            .sink { [weak self] remote in
                Task { @MainActor in await self?.apply(on: remote && settings.watchInternetRouteEnabled && !ClusterSettings.followsCoordinator, switched: false) }
            }
            .store(in: &observers)
        if settings.watchInternetRouteEnabled, settings.remoteControlEnabled, !ClusterSettings.followsCoordinator {
            Task { await apply(on: true, switched: false) }
        }
    }

    /// Watches talk to Home, which runs on the coordinator. A Mac that joins another's cluster stops publishing its own.
    func clusterChanged() {
        guard server != nil, ClusterSettings.followsCoordinator, url != nil || server?.internetVoiceURL != nil else { return }
        Task { await apply(on: false, switched: true) }
    }

    /// `switched` is the user flipping the setting; only then does Cantrip change Tailscale's
    /// config (turning Funnel on or off). Otherwise it restarts or stops the listener and, when
    /// on, puts the Funnel back if it's missing.
    func apply(on: Bool, switched: Bool) async {
        working = true
        defer { working = false }
        guard on else {
            server?.stopVoiceListener()
            server?.internetVoiceURL = nil
            url = nil
            Log.write("watch-internet-route: stopped listener on 127.0.0.1:\(localPort) (switched=\(switched))")
            if switched {
                let result = await run(["funnel", "--yes", "--https=\(Self.publicPort)", "off"])
                if result.ok || result.output.lowercased().contains("not found") {
                    status = "Off. Port \(Self.publicPort) is no longer published."
                    Log.write("watch-internet-route: turned off Funnel on port \(Self.publicPort)")
                } else {
                    let detail = Self.firstLine(result.output)
                    status = "Couldn't turn off the Funnel: \(detail). Run `tailscale funnel --https=\(Self.publicPort) off`."
                    Log.write("watch-internet-route: failed to turn off Funnel on port \(Self.publicPort): \(detail)")
                }
            } else {
                status = nil
            }
            return
        }
        do {
            try server?.startVoiceListener(port: localPort)
        } catch {
            status = "Couldn't listen on 127.0.0.1:\(localPort): \(error.localizedDescription)"
            Log.write("watch-internet-route: failed to bind 127.0.0.1:\(localPort): \(error.localizedDescription)")
            return
        }
        let state = await run(["serve", "status", "--json"])
        if !state.ok {
            Log.write("watch-internet-route: tailscale serve status failed: \(Self.firstLine(state.output))")
        }
        let target = "http://127.0.0.1:\(localPort)"
        let current = Self.funnel(in: state.output, port: Self.publicPort)
        var replaced: String?
        if current.proxy != target || !current.funnel {
            replaced = current.proxy.flatMap { $0 == target ? nil : $0 }
            Log.write("watch-internet-route: publishing port \(Self.publicPort) -> \(target) via tailscale funnel (previous=\(current.proxy ?? "none"), funnel=\(current.funnel), switched=\(switched))")
            let result = await run(["funnel", "--bg", "--yes", "--https=\(Self.publicPort)", target])
            guard result.ok else {
                let detail = Self.firstLine(result.output)
                server?.stopVoiceListener()
                server?.internetVoiceURL = nil
                url = nil
                status = "Couldn't publish port \(Self.publicPort) with Tailscale Funnel: \(detail). "
                    + "Funnel must be allowed for this Mac in your tailnet's policy."
                Log.write("watch-internet-route: tailscale funnel failed (\(detail)); stopped listener on 127.0.0.1:\(localPort)")
                return
            }
        }
        let dnsResult = await run(["status", "--json"])
        guard let host = Self.dnsName(in: dnsResult.output) else {
            let detail = dnsResult.ok ? "missing Self.DNSName" : Self.firstLine(dnsResult.output)
            status = "Funnel is on, but Cantrip couldn't read this Mac's Tailscale name."
            Log.write("watch-internet-route: Funnel is active on port \(Self.publicPort), but tailscale status failed to provide DNSName (\(detail))")
            return
        }
        let address = "https://\(host):\(Self.publicPort)"
        url = address
        server?.internetVoiceURL = address
        status = "On: \(address) answers signed requests from your watches only."
            + (replaced.map { " It replaced the earlier Serve on that port (\($0))." } ?? "")
        Log.write("watch-internet-route: active at \(address) -> \(target)")
    }

    /// The proxy target served at `/` on `port`, and whether Funnel publishes it, from
    /// `tailscale serve status --json`.
    static func funnel(in json: String, port: Int) -> (proxy: String?, funnel: Bool) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return (nil, false) }
        let web = object["Web"] as? [String: Any] ?? [:]
        let key = web.keys.first { $0.hasSuffix(":\(port)") }
        let handlers = key.flatMap { (web[$0] as? [String: Any])?["Handlers"] as? [String: Any] }
        let proxy = (handlers?["/"] as? [String: Any])?["Proxy"] as? String
        let allowed = (object["AllowFunnel"] as? [String: Bool] ?? [:]).contains { $0.key.hasSuffix(":\(port)") && $0.value }
        return (proxy, allowed)
    }

    /// This Mac's MagicDNS name from `tailscale status --json`, without the trailing dot.
    static func dnsName(in json: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let name = (object["Self"] as? [String: Any])?["DNSName"] as? String, !name.isEmpty else { return nil }
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "no answer" : String(line.prefix(200))
    }

    nonisolated static let cliCandidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
                                            "/usr/local/bin/tailscale"]

    /// `/Applications/Tailscale.app/Contents/MacOS/Tailscale` is a dual GUI/CLI binary: without
    /// `SHLVL` (e.g. when spawned from a launchd agent or Finder) it starts in GUI mode and hangs
    /// forever unless `TAILSCALE_BE_CLI=1` is set.
    nonisolated static func cliEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        env["TAILSCALE_BE_CLI"] = "1"
        return env
    }

    static let tailscale: (_ arguments: [String]) async -> (ok: Bool, output: String) = { arguments in
        await Task.detached {
            guard let cli = cliCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return (false, "Tailscale isn't installed on this Mac")
            }
            do {
                let result = try ProcessRunner.run(
                    cli,
                    arguments,
                    environment: cliEnvironment(),
                    errorOutput: .merge,
                    timeout: 30
                )
                if result.timedOut {
                    return (false, "timed out after 30 s")
                }
                return (result.succeeded, result.text)
            } catch {
                return (false, error.localizedDescription)
            }
        }.value
    }
}
