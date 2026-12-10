import Foundation

/// Keychain-stored Cloudflare Access Service Token (`CF-Access-Client-Id` + `CF-Access-Client-Secret`).
/// Redacts itself in all string/debug representations so secrets never reach logs or diagnostics.
struct CantripAccessServiceToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let maximumFieldLength = 512

    let clientID: String
    let clientSecret: String

    var description: String { "<redacted-access-token>" }
    var debugDescription: String { "<redacted-access-token>" }

    /// Validates an optional client ID + client secret pair. Returns `nil` when both are blank;
    /// throws if only one is supplied, if control characters are present, or if oversized.
    static func validated(clientID rawID: String?, clientSecret rawSecret: String?) throws -> CantripAccessServiceToken? {
        let id = (rawID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = (rawSecret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty && secret.isEmpty { return nil }
        guard !id.isEmpty && !secret.isEmpty else {
            throw ServerConfigurationError(
                message: "Enter both the Access Client ID and Access Client Secret, or leave both blank."
            )
        }
        guard id.count <= maximumFieldLength, secret.count <= maximumFieldLength else {
            throw ServerConfigurationError(message: "Access Service Token values must be 512 characters or fewer.")
        }
        let isVisibleASCII: (String) -> Bool = { value in
            value.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
        }
        guard isVisibleASCII(id), isVisibleASCII(secret) else {
            throw ServerConfigurationError(message: "Access Service Token values must contain only visible ASCII characters (no spaces, line breaks, or control characters).")
        }
        return CantripAccessServiceToken(clientID: id, clientSecret: secret)
    }
}

/// Binds a `CantripAccessServiceToken` to one exact HTTPS origin `(scheme == "https", host, port)`
/// so `CF-Access-Client-Id` / `CF-Access-Client-Secret` headers are NEVER sent to LAN, other profiles,
/// plaintext HTTP, or any mismatched/redirected origin.
struct CantripScopedAccessToken: Equatable, Sendable {
    let targetOrigin: URL
    let token: CantripAccessServiceToken

    func matches(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              targetOrigin.scheme?.lowercased() == "https",
              let targetHost = targetOrigin.host?.lowercased(), !targetHost.isEmpty,
              let requestHost = url.host?.lowercased(), !requestHost.isEmpty,
              targetHost == requestHost else {
            return false
        }
        let targetPort = targetOrigin.port ?? 443
        let requestPort = url.port ?? 443
        return targetPort == requestPort
    }

    func headers(for requestURL: URL) -> [String: String] {
        guard matches(requestURL) else { return [:] }
        return [
            "CF-Access-Client-Id": token.clientID,
            "CF-Access-Client-Secret": token.clientSecret,
        ]
    }
}

/// Prevents `URLSession` from following HTTP 30x redirects automatically so bearer pairing tokens
/// and `CF-Access-Client-*` headers never cross origins, and Cloudflare Access 302 sign-in
/// redirects surface cleanly as actionable auth errors.
final class CantripNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = CantripNoRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Detects Cloudflare Access login redirects (302), 403 denials, and HTML sign-in pages so clients
/// report a clear actionable Access Service Token error instead of a cryptic JSON decode failure.
enum CantripCloudflareAccessDetector {
    static func accessError(
        http: HTTPURLResponse,
        data: Data,
        isFallbackOrAccessScoped: Bool,
        isArtifactDownload: Bool = false
    ) -> CantripRemoteError? {
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let location = (http.value(forHTTPHeaderField: "Location") ?? "").lowercased()
        let hasCloudflareHeader = http.value(forHTTPHeaderField: "CF-RAY") != nil
            || http.value(forHTTPHeaderField: "cf-ray") != nil
            || http.value(forHTTPHeaderField: "CF-Access-Domain") != nil
            || http.value(forHTTPHeaderField: "cf-access-domain") != nil
        let snippet = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        let looksLikeAccessLogin = location.contains("cloudflareaccess.com")
            || location.contains("/cdn-cgi/access/")
            || snippet.contains("cloudflareaccess.com")
            || snippet.contains("/cdn-cgi/access/")
            || snippet.contains("cloudflare access")

        if [301, 302, 303, 307, 308].contains(http.statusCode) {
            if looksLikeAccessLogin || isFallbackOrAccessScoped {
                return .accessAuthentication(
                    "Cloudflare Access redirected this request to a sign-in page. Check or renew your Access Service Token in Settings › Macs."
                )
            }
            return nil
        }

        if http.statusCode == 403 {
            // Preserve genuine Cantrip JSON 403 responses (e.g. macContext or policy error JSON).
            let isCantripJSON = contentType.contains("application/json")
                && (try? JSONDecoder().decode(CantripErrorResponse.self, from: data)) != nil
            if !isCantripJSON && (hasCloudflareHeader || looksLikeAccessLogin || contentType.contains("text/html") || isFallbackOrAccessScoped) {
                return .accessAuthentication(
                    "Cloudflare Access rejected this request (HTTP 403). Check your Access Service Token (Client ID and Secret) in Settings › Macs."
                )
            }
            return nil
        }

        if (200..<300).contains(http.statusCode),
           contentType.contains("text/html") {
            let hasAttachmentDisposition = (http.value(forHTTPHeaderField: "Content-Disposition") ?? "")
                .lowercased().contains("attachment")
            if isArtifactDownload && hasAttachmentDisposition {
                return nil
            }
            if looksLikeAccessLogin || (!isArtifactDownload && isFallbackOrAccessScoped) {
                return .accessAuthentication(
                    "Cloudflare Access returned a sign-in page instead of Cantrip data. Check your Access Service Token in Settings › Macs."
                )
            }
        }

        return nil
    }
}
