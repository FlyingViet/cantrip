import Foundation
import Network

extension RemoteControlServer {
    private static let maxPairExchangeBodyBytes = 4 * 1024

    /// Computes a non-spoofable rate-limit client key from the actual TCP peer endpoint.
    /// Forwarding headers (`X-Forwarded-For`, `X-Real-IP`) are trusted ONLY when the direct TCP
    /// peer is loopback (`127.0.0.1` / `::1`, e.g., Tailscale Serve); direct LAN or remote peers
    /// can never bypass throttling by rotating spoofed proxy headers.
    static func rateLimitClientKey(peerEndpoint: NWEndpoint, headers: [String: String]) -> String {
        let peerIP: String
        switch peerEndpoint {
        case .hostPort(let host, _):
            let raw = "\(host)"
            // Strip IPv6 interface scope (e.g. "fe80::1%en0" -> "fe80::1")
            peerIP = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        default:
            peerIP = "unknown"
        }
        let isLoopback = peerIP == "127.0.0.1" || peerIP == "::1" || peerIP == "::ffff:127.0.0.1"
        if isLoopback {
            if let xff = headers["x-forwarded-for"]?
                .split(separator: ",")
                .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .last(where: { !$0.isEmpty }) {
                return "proxy:\(xff.prefix(64))"
            }
            if let realIP = headers["x-real-ip"]?.trimmingCharacters(in: .whitespacesAndNewlines), !realIP.isEmpty {
                return "proxy:\(realIP.prefix(64))"
            }
        }
        return "peer:\(peerIP.prefix(64))"
    }

    /// Single-use ephemeral QR pairing ticket exchange: `POST /api/v1/pair/exchange`.
    /// Accepts `{"ticket":"ctpt_..."}` without a prior Bearer header, atomically consumes the
    /// 5-minute single-use ticket, and returns the host's bearer token + visible LAN listener status
    /// exactly once. Never exposed on the Watch internet Funnel (`voiceOnly == true`).
    @MainActor
    func handlePairExchange(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection,
                            pairExchangeOnly: Bool = false) {
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard request.body.count <= Self.maxPairExchangeBodyBytes else {
            sendError(413, "pairing request body too large", on: connection)
            return
        }
        let parsedBody = json ?? request.json
        guard let ticket = parsedBody?["ticket"] as? String else {
            sendError(400, "missing pairing ticket", on: connection)
            return
        }
        if pairExchangeOnly {
            let trimmed = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
            let submittedFP = PairingTicketStore.tokenFingerprint(trimmed)
            guard let expectedFP = activePairLANTicketFingerprint, submittedFP == expectedFP else {
                sendError(401, "Invalid, expired, or already-used pairing ticket.", on: connection)
                return
            }
        }
        let clientKey = Self.rateLimitClientKey(peerEndpoint: connection.socket.endpoint, headers: request.headers)
        switch PairingTicketStore.shared.exchange(ticket: ticket, currentToken: token, clientKey: clientKey) {
        case .success(let bearerToken):
            // Tear down the ticket-specific LAN bootstrap listener immediately when its owning
            // ticket is consumed, even if other independent pairing tickets remain active.
            stopPairExchangeLANListenerIfOwned(byTicket: ticket)
            if PairingTicketStore.shared.activeCount() == 0 {
                stopPairExchangeLANListener()
            }
            let settings = AppSettings.shared
            let lanStatusText = RemoteLANStatusText.describe(
                settings.remoteLANStatus,
                pinnedPort: settings.remoteLANPort,
                addresses: RemoteLANAddresses.ipv4()
            )
            var payload: [String: Any] = [
                "token": bearerToken,
                "name": HostControl.hostName,
                "lanListening": activeLANPort != nil,
                "lanStatus": lanStatusText,
            ]
            if let lanPort = activeLANPort {
                payload["lanPort"] = lanPort
            }
            Log.write("remote-control: single-use QR pairing ticket exchanged")
            sendJSON(payload, status: 200, on: connection)
        case .failure(let error):
            sendError(error.httpStatus, error.message, on: connection)
        }
    }
}
