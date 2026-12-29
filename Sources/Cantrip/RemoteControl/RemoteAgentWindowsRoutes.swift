import Foundation

/// Background windows for a paired client: see them, look at one, bring it to the front, stop it.
/// Nothing here opens a window, acts in one or turns the feature on.
extension RemoteControlServer {
    private static let agentWindowsPath = "/api/v1/agent-windows"

    static func isAgentWindows(_ path: String) -> Bool { path == agentWindowsPath || path.hasPrefix(agentWindowsPath + "/") }

    @MainActor
    func handleAgentWindows(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.dropFirst(Self.agentWindowsPath.count).split(separator: "/").map(String.init)
        let windows = agentWindows
        func reply() {
            let status = windows.status()
            sendEncoded(on: connection) { try JSONEncoder().encode(status) }
        }
        func fail(_ error: Error) {
            sendError(409, (error as? AgentWindowError)?.message ?? "The app didn't answer.", on: connection)
        }
        switch (request.method, parts.count) {
        case ("GET", 0): reply()
        case ("POST", 1) where parts[0] == "stop":
            windows.stopAll()
            reply()
        case (_, 2):
            guard let id = UUID(uuidString: parts[0]) else { sendError(404, "not found", on: connection); return }
            switch (request.method, parts[1]) {
            case ("POST", "stop"):
                do { try windows.stop(id); reply() } catch { fail(error) }
            case ("POST", "show"):
                Task { do { try await windows.show(id); reply() } catch { fail(error) } }
            case ("GET", "picture"):
                let pairingToken = token
                Task {
                    do {
                        let picture = try await windows.picture(id)
                        guard self.token == pairingToken, !self.token.isEmpty else {
                            sendError(401, "Pairing changed during capture.", on: connection)
                            return
                        }
                        struct Picture: Encodable { let jpeg: String, width: Int, height: Int }
                        sendEncoded(on: connection) {
                            try JSONEncoder().encode(Picture(jpeg: picture.jpeg.base64EncodedString(), width: picture.width, height: picture.height))
                        }
                    } catch { fail(error) }
                }
            default: sendError(405, "method not allowed", on: connection)
            }
        default: sendError(404, "not found", on: connection)
        }
    }
}
