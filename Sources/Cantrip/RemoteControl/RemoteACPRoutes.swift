import Foundation

extension RemoteControlServer {
    /// Authenticated `GET/POST /api/v1/acp/profiles`: manages generic Agent Client Protocol (ACP)
    /// coding agent profiles (display name, executable, args, optional env/working-dir, and
    /// built-in preset auto-detection for OpenCode, Gemini CLI, Cursor Agent, Kiro).
    @MainActor
    func handleACPProfiles(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let store = ACPAgentProfileStore.shared
        let settings = AppSettings.shared

        func buildPayload(message: String? = nil) -> [String: Any] {
            let effective = store.effectiveProfiles()
            let profilesJSON = effective.map { profile -> [String: Any] in
                let resolved = ACPAgentProfileStore.resolveExecutable(profile.executable)
                return profile.remoteSnapshot(resolvedExecutable: resolved)
            }
            let presetsJSON: [[String: Any]] = ACPAgentProfileStore.builtInPresets.map { preset in
                let resolved = preset.binaryNames.lazy.compactMap { ACPAgentProfileStore.resolveExecutable($0) }.first
                var obj: [String: Any] = [
                    "id": preset.id,
                    "name": preset.name,
                    "executable": preset.binaryNames.first ?? preset.id,
                    "arguments": preset.arguments,
                    "installHint": preset.installHint,
                    "installed": resolved != nil,
                ]
                if let resolved { obj["resolvedExecutable"] = resolved }
                return obj
            }
            var payload: [String: Any] = [
                "profiles": profilesJSON,
                "presets": presetsJSON,
                "defaultProfileID": settings.acpDefaultProfileID,
            ]
            if let message { payload["message"] = message }
            return payload
        }

        switch request.method {
        case "GET":
            sendJSON(buildPayload(), on: connection)

        case "POST":
            guard request.body.count <= 65_536, let json,
                  let action = json["action"] as? String else {
                sendError(400, "Send a JSON object with `action` (`upsert`, `delete`, `setDefault`, or `detect`).", on: connection)
                return
            }
            do {
                switch action {
                case "detect":
                    let res = try store.mergeDetectedPresets()
                    settings.reloadACPProfiles()
                    if settings.acpDefaultProfileID.isEmpty, let first = store.effectiveProfiles().first {
                        settings.acpDefaultProfileID = first.id
                    }
                    publishMVCCSnapshot()
                    let msg = res.added == 0
                        ? "Checked PATH for OpenCode, Gemini CLI, Cursor Agent, and Kiro — no new ACP agents found."
                        : "Added \(res.added) detected ACP agent profile(s)."
                    sendJSON(buildPayload(message: msg), on: connection)

                case "setDefault":
                    let id = (json["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !id.isEmpty, !store.effectiveProfiles().contains(where: { $0.id == id }) {
                        throw ACPProfileError(404, "ACP profile not found.")
                    }
                    settings.acpDefaultProfileID = id
                    publishMVCCSnapshot()
                    sendJSON(buildPayload(message: id.isEmpty ? "Default ACP agent set to automatic." : "Updated default ACP agent."), on: connection)

                case "delete":
                    guard let id = json["id"] as? String, !id.isEmpty else {
                        throw ACPProfileError(400, "Provide the profile `id` to delete.")
                    }
                    _ = try store.delete(id: id)
                    settings.reloadACPProfiles()
                    if settings.acpDefaultProfileID == id {
                        settings.acpDefaultProfileID = ""
                    }
                    publishMVCCSnapshot()
                    sendJSON(buildPayload(message: "Removed ACP agent profile."), on: connection)

                case "upsert":
                    guard let raw = json["profile"] as? [String: Any],
                          let name = raw["name"] as? String,
                          let executable = raw["executable"] as? String else {
                        throw ACPProfileError(400, "Provide `profile` with `name` and `executable`.")
                    }
                    let id = (raw["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
                    let args: [String]
                    if let list = raw["arguments"] as? [String] {
                        args = list
                    } else if let line = raw["arguments"] as? String {
                        args = line.split(whereSeparator: \.isWhitespace).map(String.init)
                    } else {
                        args = []
                    }
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedExecutable = executable.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Only carry forward hidden existing env secrets when executable identity (binary + args)
                    // is unchanged — prevents retargeting stored secrets to a different executable.
                    let existing = store.loadProfiles().first(where: { $0.id == id })
                    let identityChanged = existing.map {
                        $0.executable != trimmedExecutable || $0.arguments != args
                    } ?? false
                    let clearedSecrets = identityChanged && !(existing?.environment.isEmpty ?? true)
                    var env: [String: String] = identityChanged ? [:] : (existing?.environment ?? [:])
                    if let rawEnv = raw["environment"] as? [String: String] {
                        for (k, v) in rawEnv {
                            if v.isEmpty {
                                env.removeValue(forKey: k)
                            } else {
                                env[k] = v
                            }
                        }
                    }
                    if let removeKeys = raw["removeEnvKeys"] as? [String] {
                        for k in removeKeys { env.removeValue(forKey: k) }
                    }
                    let workdir = (raw["workingDirectory"] as? String).flatMap {
                        let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    let presetID = raw["presetID"] as? String
                    let enabled = (raw["enabled"] as? Bool) ?? true
                    let profile = ACPAgentProfile(
                        id: id,
                        name: trimmedName,
                        executable: trimmedExecutable,
                        arguments: args,
                        environment: env,
                        workingDirectory: workdir,
                        presetID: presetID,
                        enabled: enabled
                    )
                    _ = try store.upsert(profile)
                    settings.reloadACPProfiles()
                    if (json["setDefault"] as? Bool) == true || settings.acpDefaultProfileID.isEmpty {
                        settings.acpDefaultProfileID = profile.id
                    }
                    publishMVCCSnapshot()
                    let msg = clearedSecrets
                        ? "Saved ACP agent “\(profile.name)”. Previous hidden environment variables were cleared because the executable or arguments changed."
                        : "Saved ACP agent “\(profile.name)”."
                    sendJSON(buildPayload(message: msg), on: connection)

                default:
                    sendError(400, "Unsupported ACP profile action '\(action)'.", on: connection)
                }
            } catch let err as ACPProfileError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not update ACP profiles: \(error.localizedDescription)", on: connection)
            }

        default:
            sendError(405, "method not allowed", on: connection)
        }
    }
}
