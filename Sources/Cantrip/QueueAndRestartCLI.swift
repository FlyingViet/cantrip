import Foundation

extension CantripCLI {
    static let queueUsage = """
    Usage:
      cantrip queue list [TAB_ID] [--full] [--json]
          Show queued prompts and queued handoffs (with item IDs, handoff IDs, and dependencies)
      cantrip queue edit TAB_ID ITEM_OR_HANDOFF_ID (--text "PROMPT" | --stdin | "PROMPT") [--summary "LABEL"] [--json]
          Replace a queued prompt or queued handoff's text in place (keeps position and syncs handoff metadata)
      cantrip queue merge TAB_ID ID1 ID2 [ID3...] [--text "PROMPT" | --stdin] [--summary "LABEL"] [--clear-depends-on] [--json]
          Consolidate 2+ queued prompts/handoffs into one prompt at the earliest item's position
      cantrip queue reorder TAB_ID (--order ID1,ID2,... | --move ID (--to POS | --before OTHER | --after OTHER) | --front ID) [--json]
          Reorder queued prompts/handoffs durably across restarts (positions are 1-based)
      cantrip queue remove TAB_ID ITEM_OR_HANDOFF_ID [--json]
          Remove a queued prompt or queued handoff
    """

    static let restartUsage = """
    Usage:
      cantrip restart [--when-idle | --now] [--reason "WHY"] [--unverified "WHY"] [--json]
          Safely restart Cantrip with active-turn checkpointing and quiet-window policy enforcement.
          --when-idle (default): wait for busy tabs, background jobs, and any active quiet window to clear.
          --now: finish Home's active reply, checkpoint running tabs + queues to RunJournal, and restart now
                 (still refuses if an active quiet-window AgentPolicy rule blocks restarts).
          --unverified "WHY": install a staged build the verification gate (Scripts/verify-gate) did not pass.
                 Without it such a restart is refused; the reason is logged.
      cantrip restart status [--json]
          Check whether a graceful restart is armed, what holds it, and the last checkpoint receipt.
      cantrip restart cancel [--json]
          Cancel an armed graceful restart before it fires.
    """

    static func queue(_ arguments: [String]) throws -> Int32 {
        let action = arguments.first?.lowercased() ?? "list"
        if action == "help" || action == "--help" || action == "-h" {
            print(queueUsage)
            return 0
        }
        let rest = arguments.isEmpty ? [] : Array(arguments.dropFirst())
        let from = ProcessInfo.processInfo.environment[TabInsight.tabIDVariable]
        switch action {
        case "list":
            var tab: String?
            var full = false
            var json = false
            for arg in rest {
                switch arg {
                case "--full": full = true
                case "--json": json = true
                case let value where !value.hasPrefix("-") && tab == nil: tab = value
                default: throw Failure(message: "Unknown option \(arg).\n\(queueUsage)", code: 2)
                }
            }
            var payload: [String: Any] = ["command": "queue", "action": "list", "full": full]
            payload["tab"] = tab
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        case "edit":
            var positional: [String] = []
            var text: String?
            var summary: String?
            var readStdin = false
            var json = false
            var index = 0
            while index < rest.count {
                let arg = rest[index]
                switch arg {
                case "--text", "--prompt":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "\(arg) needs text.\n\(queueUsage)", code: 2) }
                    text = rest[index]
                case "--summary":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--summary needs a label.\n\(queueUsage)", code: 2) }
                    summary = rest[index]
                case "--stdin":
                    readStdin = true
                case "--json":
                    json = true
                default:
                    if arg.hasPrefix("--") {
                        throw Failure(message: "Unknown option \(arg).\n\(queueUsage)", code: 2)
                    }
                    positional.append(arg)
                }
                index += 1
            }
            guard positional.count >= 2 else {
                throw Failure(message: "queue edit requires TAB_ID and ITEM_OR_HANDOFF_ID.\n\(queueUsage)", code: 2)
            }
            let tabID = positional[0]
            let itemID = positional[1]
            let trailing = positional.dropFirst(2).joined(separator: " ")
            let finalText: String
            if readStdin {
                finalText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            } else if let text {
                finalText = text
            } else if !trailing.isEmpty {
                finalText = trailing
            } else {
                throw Failure(message: "Provide updated prompt text with --text, --stdin, or a trailing argument.\n\(queueUsage)", code: 2)
            }
            var payload: [String: Any] = [
                "command": "queue",
                "action": "edit",
                "tab": tabID,
                "id": itemID,
                "text": finalText,
            ]
            payload["summary"] = summary
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        case "merge":
            var positional: [String] = []
            var text: String?
            var summary: String?
            var readStdin = false
            var clearDependsOn = false
            var json = false
            var index = 0
            while index < rest.count {
                let arg = rest[index]
                switch arg {
                case "--text", "--prompt":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "\(arg) needs text.\n\(queueUsage)", code: 2) }
                    text = rest[index]
                case "--summary":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--summary needs a label.\n\(queueUsage)", code: 2) }
                    summary = rest[index]
                case "--stdin":
                    readStdin = true
                case "--clear-depends-on":
                    clearDependsOn = true
                case "--json":
                    json = true
                default:
                    if arg.hasPrefix("--") {
                        throw Failure(message: "Unknown option \(arg).\n\(queueUsage)", code: 2)
                    }
                    positional.append(arg)
                }
                index += 1
            }
            guard positional.count >= 3 else {
                throw Failure(message: "queue merge requires TAB_ID and at least two item/handoff IDs.\n\(queueUsage)", code: 2)
            }
            let tabID = positional[0]
            let ids = positional.dropFirst().flatMap { $0.split(separator: ",").map(String.init) }.filter { !$0.isEmpty }
            guard ids.count >= 2 else {
                throw Failure(message: "queue merge requires at least two item/handoff IDs.\n\(queueUsage)", code: 2)
            }
            let finalText = readStdin
                ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                : text
            var payload: [String: Any] = [
                "command": "queue",
                "action": "merge",
                "tab": tabID,
                "ids": ids,
                "clearDependsOn": clearDependsOn,
            ]
            payload["text"] = finalText
            payload["summary"] = summary
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        case "reorder":
            var positional: [String] = []
            var order: [String]?
            var move: String?
            var toPos: Int?
            var before: String?
            var after: String?
            var front: String?
            var json = false
            var index = 0
            while index < rest.count {
                let arg = rest[index]
                switch arg {
                case "--order":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--order needs item/handoff IDs.\n\(queueUsage)", code: 2) }
                    var collected: [String] = []
                    while index < rest.count, !rest[index].hasPrefix("--") {
                        collected += rest[index].split(separator: ",").map(String.init).filter { !$0.isEmpty }
                        index += 1
                    }
                    order = collected
                    continue
                case "--move":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--move needs an item/handoff ID.\n\(queueUsage)", code: 2) }
                    move = rest[index]
                case "--to":
                    index += 1
                    guard index < rest.count, let value = Int(rest[index]), value >= 1 else {
                        throw Failure(message: "--to needs a 1-based position.\n\(queueUsage)", code: 2)
                    }
                    toPos = value
                case "--before":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--before needs an item/handoff ID.\n\(queueUsage)", code: 2) }
                    before = rest[index]
                case "--after":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--after needs an item/handoff ID.\n\(queueUsage)", code: 2) }
                    after = rest[index]
                case "--front":
                    index += 1
                    guard index < rest.count else { throw Failure(message: "--front needs an item/handoff ID.\n\(queueUsage)", code: 2) }
                    front = rest[index]
                case "--json":
                    json = true
                default:
                    if arg.hasPrefix("--") {
                        throw Failure(message: "Unknown option \(arg).\n\(queueUsage)", code: 2)
                    }
                    positional.append(arg)
                }
                index += 1
            }
            guard let tabID = positional.first else {
                throw Failure(message: "queue reorder requires TAB_ID.\n\(queueUsage)", code: 2)
            }
            if order == nil, move == nil, front == nil, positional.count > 1 {
                order = positional.dropFirst().flatMap { $0.split(separator: ",").map(String.init) }.filter { !$0.isEmpty }
            }
            var payload: [String: Any] = ["command": "queue", "action": "reorder", "tab": tabID]
            payload["order"] = order
            payload["move"] = move
            payload["to"] = toPos
            payload["before"] = before
            payload["after"] = after
            payload["front"] = front
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        case "remove":
            var positional: [String] = []
            var json = false
            for arg in rest {
                if arg == "--json" { json = true }
                else if arg.hasPrefix("--") { throw Failure(message: "Unknown option \(arg).\n\(queueUsage)", code: 2) }
                else { positional.append(arg) }
            }
            guard positional.count == 2 else {
                throw Failure(message: "queue remove requires TAB_ID and ITEM_OR_HANDOFF_ID.\n\(queueUsage)", code: 2)
            }
            var payload: [String: Any] = [
                "command": "queue",
                "action": "remove",
                "tab": positional[0],
                "id": positional[1],
            ]
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0

        default:
            if action.hasPrefix("--") {
                return try queue(["list"] + arguments)
            }
            throw Failure(message: "Unknown queue action \(action).\n\(queueUsage)", code: 2)
        }
    }

    static func restart(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased()
        if first == "help" || first == "--help" || first == "-h" {
            print(restartUsage)
            return 0
        }
        let from = ProcessInfo.processInfo.environment[TabInsight.tabIDVariable]
        if first == "status" {
            let rest = Array(arguments.dropFirst())
            let json = rest.contains("--json")
            if let bad = rest.first(where: { $0 != "--json" }) {
                throw Failure(message: "Unknown option \(bad).\n\(restartUsage)", code: 2)
            }
            let reply = try request(["command": "restart", "action": "status"])
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0
        }
        if first == "cancel" {
            let rest = Array(arguments.dropFirst())
            let json = rest.contains("--json")
            if let bad = rest.first(where: { $0 != "--json" }) {
                throw Failure(message: "Unknown option \(bad).\n\(restartUsage)", code: 2)
            }
            var payload: [String: Any] = ["command": "restart", "action": "cancel"]
            payload["from"] = from
            let reply = try request(payload)
            if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
            return 0
        }

        var mode = GracefulRestartCoordinator.Mode.whenIdle.rawValue
        var reason: String?
        var unverified: String?
        var json = false
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--when-idle":
                mode = GracefulRestartCoordinator.Mode.whenIdle.rawValue
            case "--now":
                mode = GracefulRestartCoordinator.Mode.now.rawValue
            case "--mode":
                index += 1
                guard index < arguments.count else {
                    throw Failure(message: "--mode needs when-idle or now.\n\(restartUsage)", code: 2)
                }
                mode = arguments[index]
            case "--reason":
                index += 1
                guard index < arguments.count else {
                    throw Failure(message: "--reason needs text.\n\(restartUsage)", code: 2)
                }
                reason = arguments[index]
            case "--unverified":
                index += 1
                guard index < arguments.count, !arguments[index].trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw Failure(message: "--unverified needs the reason.\n\(restartUsage)", code: 2)
                }
                unverified = arguments[index]
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(arg).\n\(restartUsage)", code: 2)
            }
            index += 1
        }
        var payload: [String: Any] = [
            "command": "restart",
            "action": "request",
            "mode": mode,
        ]
        payload["reason"] = reason
        payload["unverified"] = unverified
        payload["from"] = from
        let reply = try request(payload)
        if json { printJSON(reply) } else { print(reply["text"] as? String ?? "") }
        return 0
    }
}
