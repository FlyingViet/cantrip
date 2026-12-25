import CryptoKit
import Foundation
import Network
import Security

enum RemoteLANProtocol {
    static let serviceType = "_cantrip-remote._tcp"
    static let remoteIdentity = "cantrip-remote-v1"
    static let ticketIdentity = "cantrip-ticket-v1"
    /// Before the ID of a paired client with a key of its own.
    static let clientIdentityPrefix = "cantrip-client-v1:"

    /// A paired client's connection with its own LAN key.
    static func parameters(client: String, secret: String) -> NWParameters {
        parameters(secret: secret, identity: clientIdentityPrefix + client, cipherSuites: [
            tls_ciphersuite_t(rawValue: UInt16(TLS_DHE_PSK_WITH_AES_128_GCM_SHA256))!,
        ])
    }

    static func parameters(token: String) -> NWParameters {
        parameters(secret: token, identity: remoteIdentity, cipherSuites: [
            tls_ciphersuite_t(rawValue: UInt16(TLS_DHE_PSK_WITH_AES_128_GCM_SHA256))!,
            tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!,
        ])
    }

    /// The host's listener also accepts ECDHE-PSK with ChaCha20-Poly1305, which BoringSSL
    /// clients (Electron, so the Windows app) support; they have neither the suite above nor
    /// the PSK-AES-GCM one Apple negotiates for it. Apple clients keep offering only the
    /// original suite, so their connections are unchanged.
    /// `clients`: the keys of a cluster's paired clients, by ID.
    static func listenerParameters(token: String, clients: [String: String] = [:]) -> NWParameters {
        parameters(secret: token, identity: remoteIdentity, others: clients.sorted { $0.key < $1.key }.map { (clientIdentityPrefix + $0.key, $0.value) }, cipherSuites: [
            tls_ciphersuite_t(rawValue: UInt16(TLS_DHE_PSK_WITH_AES_128_GCM_SHA256))!,
            tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!,
        ])
    }

    /// Ephemeral Direct-LAN TLS-PSK bootstrap parameters keyed strictly by a short-lived single-use
    /// pairing ticket (`identity = "cantrip-ticket-v1"`, `key = SHA256(ticket)`), allowing LAN-only
    /// clients to redeem `POST /api/v1/pair/exchange` over forward-secret TLS without prior knowledge
    /// of the long-lived bearer token.
    static func ticketParameters(ticket: String) -> NWParameters {
        parameters(secret: ticket, identity: ticketIdentity, cipherSuites: [
            tls_ciphersuite_t(rawValue: UInt16(TLS_DHE_PSK_WITH_AES_128_GCM_SHA256))!,
            tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!,
        ])
    }

    static func ticketListenerParameters(ticket: String) -> NWParameters {
        ticketParameters(ticket: ticket)
    }

    private static func parameters(secret: String, identity: String, others: [(identity: String, secret: String)] = [], cipherSuites: [tls_ciphersuite_t]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        for (identityString, secret) in [(identity, secret)] + others {
            let derivedKey = Data(SHA256.hash(data: Data(secret.utf8)))
            let key = derivedKey.withUnsafeBytes { DispatchData(bytes: $0) }
            let identity = Data(identityString.utf8).withUnsafeBytes {
                DispatchData(bytes: $0)
            }
            sec_protocol_options_add_pre_shared_key(
                tls.securityProtocolOptions,
                key as dispatch_data_t,
                identity as dispatch_data_t
            )
        }
        sec_protocol_options_set_min_tls_protocol_version(
            tls.securityProtocolOptions,
            .TLSv12
        )
        sec_protocol_options_set_max_tls_protocol_version(
            tls.securityProtocolOptions,
            .TLSv12
        )
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        for suite in cipherSuites {
            sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, suite)
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        return NWParameters(tls: tls, tcp: tcpOptions)
    }

    static func tokenFingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

enum RemoteLANAddresses {
    /// This Mac's IPv4 addresses on Wi-Fi/Ethernet (en*), for showing its direct address.
    static func ipv4() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if !value.hasPrefix("169.254."), !addresses.contains(value) { addresses.append(value) }
            }
        }
        return addresses
    }
}
