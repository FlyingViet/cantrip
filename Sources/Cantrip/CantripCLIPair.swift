import Foundation

extension CantripCLI {
    // MARK: - pair

    static func pair(_ arguments: [String]) throws {
        var url: String?, direct: String?, name: String?
        var wantsDirect = false, rotate = false, revokeTickets = false, legacyToken = false, showQR = true, json = false
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                throw Failure(message: "\(arguments[index - 1]) needs a value.")
            }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--url": url = try value()
            case "--name": name = try value()
            case "--direct":
                wantsDirect = true
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") { direct = try value() }
            case "--rotate": rotate = true
            case "--revoke-tickets": revokeTickets = true
            case "--legacy-token": legacyToken = true
            case "--no-qr": showQR = false
            case "--json": json = true
            default: throw Failure(message: "Unknown option \(arguments[index]).\n\n\(usage)")
            }
            index += 1
        }
        if revokeTickets {
            let reply = try request(["command": "pair", "revokeTickets": true])
            if json { return printJSON(reply) }
            let count = reply["revokedCount"] as? Int ?? 0
            print(count == 0 ? "No pending pairing tickets were active." : "Revoked \(count) pending pairing ticket(s).")
            return
        }
        let reply = try request(["command": "pair", "rotate": rotate, "legacyToken": legacyToken])
        let port = reply["port"] as? Int ?? 8765
        let lanPort = reply["lanPort"] as? Int
        let pairLanPort = reply["pairLanPort"] as? Int
        let label = name ?? reply["name"] as? String ?? "Cantrip"
        let tailscale = url == nil ? Tailscale.serveURL(forPort: port) : nil
        let baseURL = url ?? tailscale
        if let baseURL {
            guard let parsed = URL(string: baseURL), parsed.scheme == "https", parsed.host != nil else {
                throw Failure(message: "--url must be an https:// address that reaches this host.")
            }
        }
        let primaryLANIP = (reply["addresses"] as? [String])?.first
        if wantsDirect, direct == nil {
            guard let lanPort, let primaryLANIP else {
                throw Failure(message: "No direct address is available; pass one with --direct HOST:PORT.")
            }
            direct = "\(primaryLANIP):\(lanPort)"
        }
        let pairDirect: String?
        if let pairLanPort, let host = direct?.split(separator: ":").first.map(String.init) ?? primaryLANIP {
            pairDirect = "\(host):\(pairLanPort)"
        } else {
            pairDirect = nil
        }

        if legacyToken {
            guard let token = reply["token"] as? String else { throw Failure(message: "Cantrip returned no pairing token.") }
            let link = pairingLink(name: label, token: token, url: baseURL, direct: direct)
            if json {
                var object: [String: Any] = ["name": label, "token": token, "link": link, "port": port,
                                             "legacyToken": true,
                                             "fingerprint": reply["fingerprint"] ?? "", "tokenStore": reply["tokenStore"] ?? ""]
                object["url"] = baseURL
                object["direct"] = direct
                object["lanPort"] = lanPort
                return printJSON(object)
            }
            print("Pair Cantrip Agent or another Mac's Cantrip with \(label) (legacy long-lived token mode)\n")
            if showQR, let code = try? QRCode(text: link, correction: .low, maxVersion: 20) {
                let ansi = isatty(STDOUT_FILENO) != 0
                for line in code.terminalLines(quietZone: 2, ansi: ansi) { print("  " + line) }
                print("\nScan with the iPhone camera, or open this link on the device:")
            } else {
                print("Open this link on the device:")
            }
            print("  \(link)\n")
            print("WARNING: --legacy-token embeds the long-lived bearer token. Prefer default single-use tickets (`cantrip pair`).")
            print("  Pairing token    \(token)")
            if let baseURL { print("  Server URL       \(baseURL)\(tailscale != nil ? "  (Tailscale Serve)" : "")") }
            if let direct { print("  Direct address   \(direct)") }
            if let lanPort { print("  Local network    found automatically on the same network (port \(lanPort))") }
            let store = reply["tokenStore"] as? String == "file" ? RemoteTokenFile.url.path : "the Keychain"
            print("\nToken fingerprint \(reply["fingerprint"] ?? ""), stored in \(store).")
            print("Anyone with this token can control this host's agents. Replace it with `cantrip pair --rotate`.")
            if let error = reply["error"] as? String { print("\nRemote problem: \(error)") }
            return
        }

        guard let ticket = reply["ticket"] as? String else {
            throw Failure(message: "Cantrip returned no single-use pairing ticket.")
        }
        let expUnix = reply["ticketExpiresAtUnix"] as? Double ?? Date().addingTimeInterval(PairingTicketStore.defaultTTLSeconds).timeIntervalSince1970
        let expiresAt = Date(timeIntervalSince1970: expUnix)
        let link = pairingTicketLink(name: label, ticket: ticket, expiresAt: expiresAt, url: baseURL, direct: direct, pairDirect: pairDirect)
        if json {
            var object: [String: Any] = [
                "name": label,
                "ticket": ticket,
                "singleUse": true,
                "expiresInSeconds": Int(PairingTicketStore.defaultTTLSeconds),
                "link": link,
                "port": port,
                "fingerprint": reply["fingerprint"] ?? "",
                "tokenStore": reply["tokenStore"] ?? "",
            ]
            object["url"] = baseURL
            object["direct"] = direct
            object["pairDirect"] = pairDirect
            object["lanPort"] = lanPort
            object["lanStatus"] = reply["lanStatus"]
            return printJSON(object)
        }
        print("Pair Cantrip Agent or another Mac's Cantrip with \(label)\n")
        if showQR, let code = try? QRCode(text: link, correction: .low, maxVersion: 20) {
            let ansi = isatty(STDOUT_FILENO) != 0
            for line in code.terminalLines(quietZone: 2, ansi: ansi) { print("  " + line) }
            print("\nScan with the iPhone camera, or open this link on the device (expires in 5 minutes, single-use):")
        } else {
            print("Open this link on the device (expires in 5 minutes, single-use):")
        }
        print("  \(link)\n")
        print("This QR/link carries a short-lived single-use ticket (never your long-lived bearer token).")
        print("Revoke pending tickets immediately with `cantrip pair --revoke-tickets` or rotate token with `cantrip pair --rotate`.")
        print("For older clients that haven't upgraded yet, run `cantrip pair --legacy-token`.")
        if let baseURL {
            print("  Server URL       \(baseURL)\(tailscale != nil ? "  (Tailscale Serve)" : "")")
        } else {
            print("  Server URL       none. Over Tailscale, run `tailscale serve --bg \(port)`, then pair again;")
            print("                   or forward port \(port) over HTTPS and pass --url.")
        }
        if let direct { print("  Direct address   \(direct)") }
        if let pairDirect { print("  Direct bootstrap \(pairDirect) (TLS-PSK single-use ticket listener)") }
        if let lanStatus = reply["lanStatus"] as? String {
            print("  Local network    \(lanStatus)")
        } else if let lanPort {
            print("  Local network    found automatically on the same network (port \(lanPort))")
        }
        let store = reply["tokenStore"] as? String == "file" ? RemoteTokenFile.url.path : "the Keychain"
        print("\nToken fingerprint \(reply["fingerprint"] ?? ""), stored in \(store).")
        if let error = reply["error"] as? String { print("\nRemote problem: \(error)") }
    }

    static func pairingLink(name: String, token: String, url: String?, direct: String?) -> String {
        var components = URLComponents()
        components.scheme = "cantripagent"
        components.host = "pair"
        var items = [URLQueryItem(name: "v", value: "1"), URLQueryItem(name: "name", value: name),
                     URLQueryItem(name: "token", value: token)]
        if let url { items.append(URLQueryItem(name: "url", value: url)) }
        if let direct { items.append(URLQueryItem(name: "direct", value: direct)) }
        components.queryItems = items
        // `+` would read as a space in some parsers; tokens and URLs never need it raw.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.string ?? ""
    }

    /// Ephemeral single-use QR pairing link (`ticket=ctpt_...`) that never embeds the long-lived
    /// bearer token. Clients redeem `ticket` once via `POST /api/v1/pair/exchange` over `url`
    /// (HTTPS) or `pairDirect` (forward-secret LAN TLS-PSK keyed by `ticket`).
    static func pairingTicketLink(name: String, ticket: String, expiresAt: Date, url: String?, direct: String?,
                                  pairDirect: String? = nil) -> String {
        var components = URLComponents()
        components.scheme = "cantripagent"
        components.host = "pair"
        var items = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "ticket", value: ticket),
            URLQueryItem(name: "exp", value: String(Int(expiresAt.timeIntervalSince1970))),
        ]
        if let url { items.append(URLQueryItem(name: "url", value: url)) }
        if let direct { items.append(URLQueryItem(name: "direct", value: direct)) }
        if let pairDirect { items.append(URLQueryItem(name: "pairDirect", value: pairDirect)) }
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.string ?? ""
    }
}
