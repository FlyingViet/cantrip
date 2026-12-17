import Foundation

/// One tool call, normalized from whichever backend asked to run it.
struct CantripHomeActionRequest: Equatable {
    enum Kind: String { case shell, write, read, url, mcp, other }
    var kind: Kind
    var command = ""
    var cwd: String?
    var paths: [String] = []
    var url: String?
    var server: String?
    var tool: String?
    var mcpArguments: String?
    var readOnly = false
    /// Outer policy preflight only. The account broker repeats authorization on the resolved tool.
    var connectorDispatch = false
    var writesFiles = false
    /// Text typed into a task that's already running, so Cantrip can't tell which program reads it.
    var taskInput = false

    static func shell(_ command: String) -> Self { .init(kind: .shell, command: command) }
    static func write(_ path: String) -> Self { .init(kind: .write, paths: [path]) }

    /// Secret-looking keys whose values are masked before an MCP approval card shows arguments.
    private static let secretArgumentKeys = [
        "password", "passwd", "secret", "token", "apikey", "api_key", "otp", "pin",
        "passcode", "ssn", "cvv", "card_number", "credit_card", "authorization", "cookie", "private_key",
    ]
    /// High-signal argument keys shown first on approval cards (messages, recipients, totals).
    private static let priorityArgumentKeys = [
        "recipient", "to", "channel", "subject", "text", "message", "body", "content",
        "restaurant", "destination", "expected_max_total", "expected_max_price", "confirm", "url", "ref",
    ]

    static func sanitizedMCPValue(_ value: Any, depth: Int = 0) -> Any {
        guard depth < 32 else { return "[nested data omitted]" }
        if let object = value as? [String: Any] {
            var sanitized = [String: Any]()
            for (key, child) in object {
                let name = key.lowercased().replacingOccurrences(of: "-", with: "_")
                sanitized[key] = secretArgumentKeys.contains(where: name.contains)
                    ? "••••" : sanitizedMCPValue(child, depth: depth + 1)
            }
            return sanitized
        }
        if let children = value as? [Any] { return children.map { sanitizedMCPValue($0, depth: depth + 1) } }
        return value
    }

    /// Formats MCP tool arguments for approval cards, keeping high-signal fields first and masking secrets.
    static func formatMCPArguments(_ raw: Any?) -> String? {
        let dict: [String: Any]
        if let object = raw as? [String: Any] {
            dict = object
        } else if let text = raw as? String,
                  let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            dict = object
        } else {
            return nil
        }
        guard !dict.isEmpty else { return nil }
        let priority = Dictionary(uniqueKeysWithValues: priorityArgumentKeys.enumerated().map { ($0.element, $0.offset) })
        let sortedKeys = dict.keys.sorted { a, b in
            let pa = priority[a.lowercased()] ?? Int.max
            let pb = priority[b.lowercased()] ?? Int.max
            return pa != pb ? pa < pb : a < b
        }
        var lines: [String] = []
        var budget = 1_200
        for key in sortedKeys.prefix(12) {
            guard let rawValue = dict[key], !(rawValue is NSNull) else { continue }
            let lowerKey = key.lowercased()
            let formatted: String
            if secretArgumentKeys.contains(where: { lowerKey.contains($0) }) {
                formatted = "••••"
            } else if let text = rawValue as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                formatted = trimmed.count > 400 ? String(trimmed.prefix(400)) + "…" : trimmed
            } else if let number = rawValue as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    formatted = number.boolValue ? "true" : "false"
                } else {
                    formatted = number.stringValue
                }
            } else if JSONSerialization.isValidJSONObject(rawValue),
                      let data = try? JSONSerialization.data(withJSONObject: sanitizedMCPValue(rawValue), options: [.sortedKeys]) {
                let text = String(decoding: data, as: UTF8.self)
                formatted = text.count > 400 ? String(text.prefix(400)) + "…" : text
            } else {
                let text = String(describing: rawValue)
                formatted = text.count > 400 ? String(text.prefix(400)) + "…" : text
            }
            let line = "\(key): \(formatted)"
            if line.count > budget {
                if lines.isEmpty { lines.append(String(line.prefix(budget)) + "…") }
                break
            }
            lines.append(line)
            budget -= line.count + 1
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Built-in Home on-demand MCP proxy identifiers (kept self-contained for standalone policy tests).
    private static let homeLazyMCPServer = "cantrip_home_mcp"
    private static let homeLazyMCPCallTool = "call_deferred_tool"
    private static let homeLazyMCPListTool = "list_deferred_tools"

    /// Unwraps `cantrip_home_mcp.call_deferred_tool(server, tool, arguments)` into the target MCP
    /// server/tool so Agent Policy rules (such as Bitwarden `askEveryTime` approvals and Privacy
    /// Gate restrictions) evaluate identically to direct MCP calls.
    init(mcpServer rawServer: String?, tool rawTool: String?, rawArguments: Any?, readOnly: Bool = false) {
        let trimmedServer = rawServer?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTool = rawTool?.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedServer?.lowercased() == Self.homeLazyMCPServer || trimmedServer?.lowercased() == "cantrip_connectors" {
            if trimmedTool == Self.homeLazyMCPListTool {
                self.init(
                    kind: .mcp,
                    server: trimmedServer,
                    tool: trimmedTool,
                    mcpArguments: Self.formatMCPArguments(rawArguments),
                    readOnly: true
                )
                return
            }
            if trimmedTool == Self.homeLazyMCPCallTool,
               let dict = Self.decodeMCPArgumentDictionary(rawArguments),
               let targetServer = (dict["server"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !targetServer.isEmpty,
               let targetTool = (dict["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !targetTool.isEmpty {
                let targetArgs = dict["arguments"] ?? dict["args"]
                self.init(
                    kind: .mcp,
                    server: targetServer,
                    tool: targetTool,
                    mcpArguments: Self.formatMCPArguments(targetArgs),
                    readOnly: false
                )
                connectorDispatch = trimmedServer?.lowercased() == "cantrip_connectors"
                return
            }
        }
        self.init(
            kind: .mcp,
            server: trimmedServer,
            tool: trimmedTool,
            mcpArguments: Self.formatMCPArguments(rawArguments),
            readOnly: readOnly
        )
    }

    private static func decodeMCPArgumentDictionary(_ raw: Any?) -> [String: Any]? {
        if let dict = raw as? [String: Any] { return dict }
        if let text = raw as? String,
           let data = text.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return dict
        }
        return nil
    }

    /// The bridge's summary of a Copilot SDK permission request.
    init?(copilotJSON text: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let raw = object["kind"] as? String else { return nil }
        let kind = Kind(rawValue: raw) ?? .other
        if kind == .mcp {
            self.init(
                mcpServer: object["serverName"] as? String,
                tool: object["toolName"] as? String,
                rawArguments: object["args"] ?? object["arguments"],
                readOnly: object["readOnly"] as? Bool ?? false
            )
            command = object["fullCommandText"] as? String ?? ""
            paths = (object["possiblePaths"] as? [String] ?? [])
                + [object["fileName"] as? String, object["path"] as? String].compactMap { $0 }
            url = object["url"] as? String
            writesFiles = object["hasWriteFileRedirection"] as? Bool ?? false
            return
        }
        self.init(kind: kind)
        command = object["fullCommandText"] as? String ?? ""
        paths = (object["possiblePaths"] as? [String] ?? [])
            + [object["fileName"] as? String, object["path"] as? String].compactMap { $0 }
        url = object["url"] as? String
        server = object["serverName"] as? String
        tool = object["toolName"] as? String
        mcpArguments = Self.formatMCPArguments(object["args"] ?? object["arguments"])
        readOnly = object["readOnly"] as? Bool ?? false
        writesFiles = object["hasWriteFileRedirection"] as? Bool ?? false
    }

    init(kind: Kind, command: String = "", cwd: String? = nil, paths: [String] = [],
         url: String? = nil, server: String? = nil, tool: String? = nil,
         mcpArguments: String? = nil, readOnly: Bool = false, writesFiles: Bool = false) {
        self.kind = kind
        self.command = command
        self.cwd = cwd
        self.paths = paths
        self.url = url
        self.server = server
        self.tool = tool
        self.mcpArguments = mcpArguments
        self.readOnly = readOnly
        self.writesFiles = writesFiles
    }

    /// A Claude Code `can_use_tool` request.
    init(claudeTool name: String, input: [String: Any]) {
        switch name {
        case "Bash":
            self.init(kind: .shell, command: input["command"] as? String ?? "")
        case "Write", "Edit", "MultiEdit", "NotebookEdit":
            let path = input["file_path"] as? String ?? input["notebook_path"] as? String ?? input["path"] as? String ?? ""
            self.init(kind: .write, paths: path.isEmpty ? [] : [path])
        case "WebFetch", "WebSearch":
            self.init(kind: .url, url: input["url"] as? String ?? input["query"] as? String, tool: name)
        case "Read", "Glob", "Grep", "LS":
            let path = input["file_path"] as? String ?? input["path"] as? String ?? ""
            self.init(kind: .read, paths: path.isEmpty ? [] : [path], tool: name, readOnly: true)
        case let tool where tool.hasPrefix("mcp__"):
            let parts = tool.components(separatedBy: "__")
            self.init(
                mcpServer: parts.count > 1 ? parts[1] : nil,
                tool: parts.count > 2 ? parts[2...].joined(separator: "__") : tool,
                rawArguments: input
            )
        default:
            self.init(kind: .other, tool: name)
        }
    }

    /// An Antigravity `PreToolUse` hook request (`toolCall.name` and `toolCall.args`).
    init(antigravityTool name: String, input: [String: Any]) {
        switch name {
        case "run_command":
            let cwd = (input["Cwd"] as? String).flatMap {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            self.init(kind: .shell, command: input["CommandLine"] as? String ?? "", cwd: cwd)
        case "write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content":
            let path = input["Path"] as? String ?? input["TargetFile"] as? String ?? ""
            self.init(kind: .write, paths: path.isEmpty ? [] : [path])
        case "read_file", "view_file", "list_dir", "find_by_name", "grep_search":
            let path = input["Path"] as? String
                ?? input["AbsolutePath"] as? String
                ?? input["DirectoryPath"] as? String
                ?? input["SearchDirectory"] as? String
                ?? input["SearchPath"] as? String ?? ""
            self.init(kind: .read, paths: path.isEmpty ? [] : [path], tool: name, readOnly: true)
        case "read_url_content", "search_web":
            self.init(kind: .url, url: input["Url"] as? String ?? input["query"] as? String,
                      tool: name, readOnly: true)
        case "call_mcp_tool":
            let rawArgs = input["Arguments"] ?? input["arguments"] ?? input["Args"] ?? input["args"]
            self.init(mcpServer: input["ServerName"] as? String, tool: input["ToolName"] as? String, rawArguments: rawArgs)
        case "manage_task" where (input["Action"] as? String)?.lowercased() == "send_input":
            // Input for a background task (a shell started with RunPersistent, say) runs like a command.
            self.init(kind: .shell, command: input["Input"] as? String ?? "")
            taskInput = true
        case "invoke_subagent":
            self.init(kind: .other, tool: name)
        case let tool where tool.hasPrefix("mcp_cantrip_connectors_"):
            self.init(mcpServer: "cantrip_connectors", tool: String(tool.dropFirst("mcp_cantrip_connectors_".count)), rawArguments: input)
        case let tool where tool.hasPrefix("mcp__") || tool.hasPrefix("mcp_"):
            let sep = tool.hasPrefix("mcp__") ? "__" : "_"
            let parts = tool.components(separatedBy: sep)
            self.init(
                mcpServer: parts.count > 1 ? parts[1] : nil,
                tool: parts.count > 2 ? parts[2...].joined(separator: sep) : tool,
                rawArguments: input
            )
        default:
            self.init(kind: .other, tool: name)
        }
    }

    /// A generic Agent Client Protocol (ACP) `session/request_permission` tool call.
    /// Fails closed: unknown or omitted `kind` maps to `.other` so it is always checked by policy.
    init(acpTool tool: [String: Any]) {
        let raw = tool["rawInput"] as? [String: Any] ?? [:]
        var paths = ((tool["locations"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
        for key in ["path", "filePath", "file_path", "fileName", "target", "destination"] {
            if let p = raw[key] as? String, !p.isEmpty { paths.append(p) }
        }
        let kind = (tool["kind"] as? String ?? "").lowercased()
        let title = tool["title"] as? String ?? ""
        switch kind {
        case "execute":
            let command = raw["command"] as? String
                ?? raw["fullCommandText"] as? String
                ?? raw["cmd"] as? String
                ?? title
            let cwd = (raw["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self.init(kind: .shell, command: command, cwd: cwd, paths: paths)
        case "edit", "move":
            self.init(kind: .write, paths: paths, tool: title.isEmpty ? kind : title, writesFiles: true)
        case "delete":
            let cmd = paths.isEmpty
                ? (raw["command"] as? String ?? title)
                : "rm -- " + paths.map { "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: " ")
            self.init(kind: .shell, command: cmd, paths: paths, writesFiles: true)
        case "read", "search":
            self.init(kind: .read, paths: paths, tool: title.isEmpty ? kind : title, readOnly: true)
        case "fetch":
            let url = raw["url"] as? String ?? raw["uri"] as? String ?? raw["query"] as? String
            self.init(kind: .url, url: url, tool: title.isEmpty ? "fetch" : title, readOnly: true)
        default:
            if !title.isEmpty {
                let parts = title.components(separatedBy: "__")
                if parts.count >= 3, parts[0] == "mcp" {
                    self.init(
                        mcpServer: parts[1],
                        tool: parts[2...].joined(separator: "__"),
                        rawArguments: raw
                    )
                } else {
                    self.init(kind: .mcp, tool: title, mcpArguments: Self.formatMCPArguments(raw))
                }
            } else {
                self.init(kind: .other, paths: paths, tool: kind.isEmpty ? "acp_tool" : kind)
            }
        }
    }
}
