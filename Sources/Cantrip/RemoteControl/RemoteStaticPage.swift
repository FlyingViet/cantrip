import Foundation

/// A page the host serves unchanged for as long as it runs: the browser client and Familiar's.
/// Its bytes, their gzip and their entity tag are made once, off the main thread, instead of on
/// every request (the browser client is about 770 KB before compression).
struct RemoteStaticPage: Sendable {
    static let contentType = "text/html; charset=utf-8"

    let body: Data
    /// Nil when gzip wouldn't be sent for a body like this one (too small, or no smaller).
    let gzipped: Data?
    let entityTag: String

    init(html: String) {
        let body = Data(html.utf8)
        self.body = body
        entityTag = HTTPEntityTag.tag(for: body)
        if body.count >= HTTPCompression.minimumBytes, body.count <= HTTPCompression.maximumBytes,
           let gzipped = HTTPCompression.gzip(body), gzipped.count < body.count {
            self.gzipped = gzipped
        } else {
            gzipped = nil
        }
        Self.counter.withLock { $0 += 1 }
    }

    static let webApp = RemoteStaticPage(html: RemoteControlServer.webApp)
    static let familiar = RemoteStaticPage(html: RemoteControlServer.familiarWebApp)

    /// How many pages were made since launch; each is made once.
    static var built: Int { counter.withLock { $0 } }
    private static let counter = Lock(0)

    private final class Lock: @unchecked Sendable {
        private var value: Int
        private let lock = NSLock()
        init(_ value: Int) { self.value = value }
        func withLock<T>(_ body: (inout Int) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    /// Makes both pages before the first request needs one. A request that arrives first waits
    /// for the same single build.
    static func prepare(on queue: DispatchQueue = .global(qos: .utility)) {
        queue.async {
            _ = webApp
            _ = familiar
        }
    }
}

extension RemoteControlServer {
    /// A page whose bytes, gzip and tag are already made. A client that names the tag it holds
    /// gets `304 Not Modified` and no body, as for the JSON reads.
    func send(page: RemoteStaticPage, policy: String = RemoteControlServer.pagePolicy(), on connection: RemoteRequestConnection) {
        send(status: 200, contentType: RemoteStaticPage.contentType, body: page.body, contentSecurityPolicy: policy, prepared: page, on: connection)
    }

    /// The Content-Security-Policy of the host's own pages. `connect`: more places a page may ask, each after a space.
    static func pagePolicy(connect: String = "", more: String = "") -> String {
        "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'\(connect); img-src 'self' https: data:; frame-ancestors 'none'\(more)"
    }
}
