import Foundation

// MARK: - Cantrip LSP MCP Metadata

enum LSPBridge {
    static let serverName = "cantrip-lsp"
    static let settingKey = "lspBridgeEnabled"

    static let definitionTool = "definition"
    static let referencesTool = "references"
    static let symbolsTool = "symbols"
    static let diagnosticsTool = "diagnostics"

    static let toolNames: [String] = [
        definitionTool,
        referencesTool,
        symbolsTool,
        diagnosticsTool,
    ]

    static let toolNameSet: Set<String> = Set(toolNames)

    /// Enabled by default for coding Project Tabs and worktree child tabs; kept OFF in Home via `HomeMCPScope`.
    static var isEnabled: Bool {
        guard let stored = CantripPaths.defaults.object(forKey: settingKey) as? Bool else {
            return true
        }
        return stored
    }

    /// Virtual relayed MCP server definition exported to coding backends (tool-limited to 4 read-only tools).
    static var virtualServer: MCPServer {
        MCPServer(
            name: serverName,
            tools: toolNames,
            source: "cantrip",
            enabled: isEnabled,
            roleOverrides: [
                MCPRole.homeChat.rawValue: false,
                MCPRole.specialistAgents.rawValue: false,
                MCPRole.projectTabs.rawValue: true,
            ]
        )
    }

    /// True when `request` is one of `cantrip-lsp`'s 4 read-only local workspace tools.
    static func isReadOnlyLSPTool(_ request: CantripHomeActionRequest) -> Bool {
        guard request.kind == .mcp,
              let server = request.server,
              HomeMCPScope.normalize(server) == serverName,
              let tool = request.tool,
              toolNameSet.contains(tool) else {
            return false
        }
        return true
    }

    /// Compact 4-tool MCP schema shared by `MCPRelay` (`LSPMCPUpstream`) and `OpenAICompatibleBackend`.
    static let toolDefinitions: [[String: Any]] = [
        [
            "name": definitionTool,
            "description": "Go to symbol definition at a 1-based line and column in a workspace source file.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Workspace-relative or absolute file path inside this workspace."],
                    "line": ["type": "integer", "minimum": 1, "description": "1-based line number."],
                    "column": ["type": "integer", "minimum": 1, "description": "1-based column number."],
                ],
                "required": ["path", "line", "column"],
            ] as [String: Any],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "openWorldHint": false,
            ] as [String: Any],
        ],
        [
            "name": referencesTool,
            "description": "Find all references inside this workspace to the symbol at a 1-based line and column.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Workspace-relative or absolute file path inside this workspace."],
                    "line": ["type": "integer", "minimum": 1, "description": "1-based line number."],
                    "column": ["type": "integer", "minimum": 1, "description": "1-based column number."],
                    "includeDeclaration": ["type": "boolean", "description": "Include the symbol declaration (default true)."],
                ],
                "required": ["path", "line", "column"],
            ] as [String: Any],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "openWorldHint": false,
            ] as [String: Any],
        ],
        [
            "name": symbolsTool,
            "description": "List symbols in a file (pass path) or search symbols across this workspace (pass query).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Optional file path inside this workspace for document outline."],
                    "query": ["type": "string", "description": "Optional symbol name filter (or workspace-wide search when path is omitted)."],
                ],
            ] as [String: Any],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "openWorldHint": false,
            ] as [String: Any],
        ],
        [
            "name": diagnosticsTool,
            "description": "Get compacted compiler/type diagnostics for one file (pass path) or open workspace files.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Optional file path inside this workspace."],
                    "severity": [
                        "type": "string",
                        "enum": ["error", "warning", "info", "all"],
                        "description": "Minimum severity to include (default warning).",
                    ],
                ],
            ] as [String: Any],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "openWorldHint": false,
            ] as [String: Any],
        ],
    ]

    /// OpenAI function-calling schema for `OpenAICompatibleBackend` (Local Model coding tabs).
    static var openAITools: [[String: Any]] {
        toolDefinitions.compactMap { def -> [String: Any]? in
            guard let name = def["name"] as? String else { return nil }
            return [
                "type": "function",
                "function": [
                    "name": "mcp__\(serverName)__\(name)",
                    "description": def["description"] as? String ?? "",
                    "parameters": def["inputSchema"] as? [String: Any] ?? ["type": "object", "properties": [String: Any]()],
                ] as [String: Any],
            ]
        }
    }
}

// MARK: - Host MCP Handler (`cantrip-lsp`)

/// Serves the 4-tool `cantrip-lsp` MCP inside Cantrip's host relay, strictly scoped to coding
/// Project Tabs and worktree child tabs.
final class LSPMCPHost: @unchecked Sendable {
    static let shared = LSPMCPHost()

    struct Caller: Equatable, Sendable {
        var workspaceRoot: String?
        var tabID: UUID?
        var sandboxMode: WorkspaceSandboxMode = .off
        var approval: CantripHomeApproval = .automatic
        var refusal: String?
    }

    /// The app's sessions, used to verify a caller is a coding Project Tab and resolve its workspace.
    @MainActor static weak var sessionManager: SessionManager?

    var lspManager: LSPManager
    var resolveCaller: @Sendable (MCPRelay.Hello) -> Caller
    var policyOverride: AgentPolicyDocument?

    init(
        lspManager: LSPManager = .shared,
        resolveCaller: (@Sendable (MCPRelay.Hello) -> Caller)? = nil
    ) {
        self.lspManager = lspManager
        self.resolveCaller = resolveCaller ?? { Self.defaultCaller($0) }
    }

    static func onMain<T>(_ body: @MainActor () -> T) -> T {
        Thread.isMainThread ? MainActor.assumeIsolated(body) : DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }

    static func defaultCaller(_ hello: MCPRelay.Hello) -> Caller {
        guard LSPBridge.isEnabled else {
            return Caller(refusal: "cantrip-lsp is disabled in Cantrip settings.")
        }
        guard hello.backend != "Cantrip views" else {
            return Caller(refusal: "cantrip-lsp is only available to coding Project Tabs, not Home views.")
        }
        guard let tabString = hello.tab, let tabID = UUID(uuidString: tabString) else {
            return Caller(refusal: "cantrip-lsp requires a verified coding Project Tab identity.")
        }
        if HomeMCPScope.role(forTabID: tabID) != .projectTabs {
            return Caller(refusal: "cantrip-lsp is kept off in Cantrip Home, Familiar, and Specialist Agents.")
        }

        let sessionResolution: Caller? = onMain {
            guard let session = sessionManager?.managedSession(id: tabID) else { return nil }
            guard session.isCodingProjectTab else {
                return Caller(tabID: tabID, refusal: "cantrip-lsp is only enabled on coding Project Tabs and worktree child tabs.")
            }
            let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: session.workdir).effectiveMode
            let approval: CantripHomeApproval = AppSettings.shared.allowActions ? .automatic : .ask
            return Caller(workspaceRoot: session.workdir, tabID: tabID, sandboxMode: sandboxMode, approval: approval, refusal: nil)
        }
        if let sessionResolution {
            return sessionResolution
        }

        // Fallback to verified sandbox runtime registry if SessionManager hasn't attached (e.g. headless tests).
        let state = WorkspaceSandboxRuntimeRegistry.shared.state(for: tabID)
        if !state.workdir.isEmpty {
            let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: state.workdir).effectiveMode
            let approval: CantripHomeApproval = onMain { AppSettings.shared.allowActions ? .automatic : .ask }
            return Caller(workspaceRoot: state.workdir, tabID: tabID, sandboxMode: sandboxMode, approval: approval, refusal: nil)
        }
        return Caller(tabID: tabID, refusal: "cantrip-lsp could not resolve an active coding workspace for tab \(tabID.uuidString).")
    }

    func listTools(_ hello: MCPRelay.Hello) -> [[String: Any]] {
        let caller = resolveCaller(hello)
        guard caller.refusal == nil else { return [] }
        return LSPBridge.toolDefinitions
    }

    /// Shared fail-closed AgentPolicyGate check used by both `LSPMCPHost.callTool` and automatic
    /// `LSPPostEditDiagnostics.collect`: separately authorizes `.mcp` capability AND `.read` path
    /// rules (since `AgentPolicy` evaluates path rules only on `.read`/`.write` requests), returning
    /// `nil` ONLY when all applicable checks evaluate to `.allow`.
    static func policyRefusal(
        tool: String,
        paths: [String],
        workspace: String,
        tabID: UUID?,
        approval: CantripHomeApproval,
        policy: AgentPolicyDocument? = nil
    ) -> String? {
        let policyContext = WorkspaceSandboxRuntimeRegistry.shared.policyContext(
            for: tabID,
            workdir: workspace,
            policy: policy
        )
        let mcpRequest = CantripHomeActionRequest(
            kind: .mcp,
            paths: paths,
            server: LSPBridge.serverName,
            tool: tool,
            readOnly: true
        )
        if let refusal = evaluateSinglePolicyRequest(
            mcpRequest,
            label: "cantrip-lsp/\(tool)",
            workspace: workspace,
            approval: approval,
            policy: policy,
            context: policyContext
        ) {
            return refusal
        }
        if !paths.isEmpty {
            let readRequest = CantripHomeActionRequest(
                kind: .read,
                paths: paths,
                readOnly: true
            )
            if let refusal = evaluateSinglePolicyRequest(
                readRequest,
                label: "cantrip-lsp/\(tool) read",
                workspace: workspace,
                approval: approval,
                policy: policy,
                context: policyContext
            ) {
                return refusal
            }
        }
        if let workspaceRefusal = overlappingReadProtectedRule(
            inWorkspace: workspace,
            policy: policy,
            context: policyContext
        ) {
            return workspaceRefusal
        }
        return nil
    }

    /// Because a language server receives recursive read access to the owning workspace/project root,
    /// fail closed if any enabled Agent Policy deny/ask rule restricts reading paths overlapping
    /// `workspace` (preventing an allowed sibling request or pathless workspace query from exposing
    /// a read-denied sibling file to the LSP process).
    static func overlappingReadProtectedRule(
        inWorkspace workspace: String,
        policy: AgentPolicyDocument?,
        context: AgentPolicyContext
    ) -> String? {
        let document = policy ?? AgentPolicyGate.store.current()
        guard document.enabled || context.sandboxMode.isActive else { return nil }
        let canonicalWS = (try? WorkspaceSandbox.canonicalRealPath(workspace, requireExisting: false))
            ?? AgentPolicyMatcher.canonical(workspace)
        let wsPrefix = canonicalWS.hasSuffix("/") ? canonicalWS : canonicalWS + "/"

        var disabledIDs = Set<String>()
        var projectRules: [AgentPolicyRule] = []
        for project in document.projects {
            let expanded = AgentPolicyMatcher.expandHome(project.path, home: context.home)
            let canonicalProject = (try? WorkspaceSandbox.canonicalRealPath(expanded, requireExisting: false))
                ?? AgentPolicyMatcher.canonical(expanded)
            let projPrefix = canonicalProject.hasSuffix("/") ? canonicalProject : canonicalProject + "/"
            if canonicalWS == canonicalProject || canonicalWS.hasPrefix(projPrefix) {
                disabledIDs.formUnion(project.disabled)
                projectRules.append(contentsOf: project.rules)
            }
        }
        let activeRules = document.rules.filter { !disabledIDs.contains($0.id) } + projectRules

        for rule in activeRules where rule.enabled && (rule.effect == .deny || rule.effect == .ask) {
            guard let access = rule.access, access == .read || access == .any,
                  let rulePaths = rule.paths, !rulePaths.isEmpty else { continue }
            for pattern in rulePaths {
                for expanded in AgentPolicyMatcher.expand(pattern, context: context) {
                    guard !expanded.isEmpty else { continue }
                    if pathPatternOverlapsWorkspace(expanded, canonicalWorkspace: canonicalWS, workspacePrefix: wsPrefix) {
                        return "Cantrip policy (\(rule.id)) restricts reading paths inside this workspace (\(rule.reason)); cantrip-lsp refuses to index this workspace."
                    }
                }
            }
        }
        return nil
    }

    private static func pathPatternOverlapsWorkspace(
        _ expanded: String,
        canonicalWorkspace: String,
        workspacePrefix: String
    ) -> Bool {
        if expanded.contains("*") || expanded.contains("?") {
            if AgentPolicyMatcher.path(canonicalWorkspace, matches: expanded) { return true }
            guard let wildcardIdx = expanded.firstIndex(where: { $0 == "*" || $0 == "?" }) else { return true }
            let rawPrefix = String(expanded[..<wildcardIdx])
            if rawPrefix.isEmpty || !rawPrefix.hasPrefix("/") {
                return true
            }
            let dirPrefix: String
            if rawPrefix.hasSuffix("/") {
                dirPrefix = String(rawPrefix.dropLast())
            } else {
                dirPrefix = (rawPrefix as NSString).deletingLastPathComponent
            }
            let canonicalPrefix = (try? WorkspaceSandbox.canonicalRealPath(dirPrefix, requireExisting: false))
                ?? AgentPolicyMatcher.canonical(dirPrefix)
            let normPrefix = canonicalPrefix == "/" ? "/" : canonicalPrefix + "/"
            return canonicalPrefix == canonicalWorkspace
                || canonicalPrefix.hasPrefix(workspacePrefix)
                || canonicalWorkspace.hasPrefix(normPrefix)
        }
        let canonicalRule = (try? WorkspaceSandbox.canonicalRealPath(expanded, requireExisting: false))
            ?? AgentPolicyMatcher.canonical(expanded)
        let rulePrefix = canonicalRule == "/" ? "/" : canonicalRule + "/"
        return canonicalRule == canonicalWorkspace
            || canonicalRule.hasPrefix(workspacePrefix)
            || canonicalWorkspace.hasPrefix(rulePrefix)
    }

    private static func evaluateSinglePolicyRequest(
        _ request: CantripHomeActionRequest,
        label: String,
        workspace: String,
        approval: CantripHomeApproval,
        policy: AgentPolicyDocument?,
        context: AgentPolicyContext
    ) -> String? {
        let decision = AgentPolicyGate.decide(
            request,
            guardrail: nil,
            approval: approval,
            label: label,
            workdir: workspace,
            policy: policy,
            context: context,
            evaluateHooks: false
        )
        switch decision {
        case .allow:
            return nil
        case .deny(let reason, let by):
            return "\(by) denied \(label): \(reason)"
        case .ask(let title, _, _, _, _):
            return "Cantrip policy requires interactive approval before \(label) (\(title))."
        case .prompt:
            return "\(label) is not allowed without 'Act on my behalf' or an explicit Agent Policy allow rule."
        }
    }

    func callTool(
        _ name: String,
        arguments: [String: Any],
        hello: MCPRelay.Hello
    ) async -> (text: String, isError: Bool) {
        let caller = resolveCaller(hello)
        if let refusal = caller.refusal {
            return (refusal, true)
        }
        guard let workspace = caller.workspaceRoot, !workspace.isEmpty else {
            return ("cantrip-lsp has no owning workspace root for this tab.", true)
        }
        guard LSPBridge.toolNameSet.contains(name) else {
            return ("cantrip-lsp has no tool '\(name)'. Available: \(LSPBridge.toolNames.joined(separator: ", ")).", true)
        }

        let rawPath = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var policyPaths: [String] = []
        if let rawPath, !rawPath.isEmpty {
            do {
                let canonicalWS = try lspManager.validateWorkspace(workspace)
                let canonicalFile = try lspManager.validateFile(rawPath, withinWorkspace: canonicalWS)
                policyPaths = [canonicalFile]
            } catch let err as LSPError {
                return (err.localizedDescription, true)
            } catch {
                return (error.localizedDescription, true)
            }
        }
        if let policyDenied = Self.policyRefusal(
            tool: name,
            paths: policyPaths,
            workspace: workspace,
            tabID: caller.tabID,
            approval: caller.approval,
            policy: policyOverride
        ) {
            return (policyDenied, true)
        }

        let sandboxMode = caller.sandboxMode
        let callerTabID = caller.tabID
        do {
            switch name {
            case LSPBridge.definitionTool:
                guard let path = rawPath, !path.isEmpty,
                      let line = Self.parseInt(arguments["line"]),
                      let col = Self.parseInt(arguments["column"]) else {
                    return ("definition requires `path` (string), `line` (1-based int), and `column` (1-based int).", true)
                }
                let locations = try await lspManager.definition(
                    workspace: workspace, path: path, line: line, column: col,
                    sandboxMode: sandboxMode, tabID: callerTabID
                )
                guard !locations.isEmpty else {
                    return ("No definition found inside workspace for \(path):\(line):\(col).", false)
                }
                return (locations.map(\.formattedLine).joined(separator: "\n"), false)

            case LSPBridge.referencesTool:
                guard let path = rawPath, !path.isEmpty,
                      let line = Self.parseInt(arguments["line"]),
                      let col = Self.parseInt(arguments["column"]) else {
                    return ("references requires `path` (string), `line` (1-based int), and `column` (1-based int).", true)
                }
                let includeDecl = arguments["includeDeclaration"] as? Bool ?? true
                let locations = try await lspManager.references(
                    workspace: workspace,
                    path: path,
                    line: line,
                    column: col,
                    includeDeclaration: includeDecl,
                    sandboxMode: sandboxMode,
                    tabID: callerTabID
                )
                guard !locations.isEmpty else {
                    return ("No workspace references found for \(path):\(line):\(col).", false)
                }
                let header = "\(locations.count) reference\(locations.count == 1 ? "" : "s"):"
                return (([header] + locations.map(\.formattedLine)).joined(separator: "\n"), false)

            case LSPBridge.symbolsTool:
                let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let symbols = try await lspManager.symbols(
                    workspace: workspace, path: rawPath, query: query,
                    sandboxMode: sandboxMode, tabID: callerTabID
                )
                guard !symbols.isEmpty else {
                    if let rawPath, !rawPath.isEmpty {
                        return ("No symbols found in \(rawPath).", false)
                    }
                    return ("No workspace symbols matched '\(query ?? "")'.", false)
                }
                let header = "\(symbols.count) symbol\(symbols.count == 1 ? "" : "s"):"
                return (([header] + symbols.map(\.formattedLine)).joined(separator: "\n"), false)

            case LSPBridge.diagnosticsTool:
                let severity = LSPDiagnosticSeverity.parse(arguments["severity"] as? String) ?? .warning
                let diags = try await lspManager.diagnostics(
                    workspace: workspace, path: rawPath, waitSeconds: 2.5,
                    sandboxMode: sandboxMode, tabID: callerTabID
                )
                var options = LSPDiagnosticCompactor.toolOptions
                options.minSeverity = severity
                let text = LSPDiagnosticCompactor.compact(diags, options: options) ?? "No diagnostics."
                return (text, false)

            default:
                return ("cantrip-lsp has no tool '\(name)'.", true)
            }
        } catch let lspErr as LSPError {
            switch lspErr {
            case .binaryNotInstalled, .missingProjectMetadata, .unsupportedFileType:
                // Graceful non-fatal availability report so agents fall back smoothly to grep/view.
                return (lspErr.localizedDescription, false)
            case .workspaceBoundaryViolation, .serverUnavailable, .timeout, .protocolError:
                return (lspErr.localizedDescription, true)
            }
        } catch {
            return ("cantrip-lsp/\(name) failed: \(error.localizedDescription)", true)
        }
    }

    private static func parseInt(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let num = raw as? NSNumber { return num.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }
}

// MARK: - MCPRelay Built-In Upstream

/// `cantrip-lsp` served directly inside `MCPRelay` without spawning a separate MCP adapter process.
final class LSPMCPUpstream: Upstream, @unchecked Sendable {
    private let hello: MCPRelay.Hello
    private let host: LSPMCPHost
    private let deliver: (Data) -> Void
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(hello: MCPRelay.Hello, host: LSPMCPHost = .shared, deliver: @escaping (Data) -> Void) {
        self.hello = hello
        self.host = host
        self.deliver = deliver
    }

    func send(_ message: Data, id: Any?) {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let method = object["method"] as? String,
              let id = object["id"] else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            reply(id, [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-03-26",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": LSPBridge.serverName, "version": "1.0"],
            ])
        case "ping":
            reply(id, [:])
        case "tools/list":
            let tools = host.listTools(hello)
            reply(id, ["tools": tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let argsBox = SendableBox(arguments)
            start(id: id) { [host, hello] in
                let (text, isError) = await host.callTool(name, arguments: argsBox.value, hello: hello)
                return [
                    "content": [["type": "text", "text": text]],
                    "isError": isError,
                ]
            }
        default:
            deliver(MCPRelay.errorReply(id: id, message: "cantrip-lsp doesn't support \(method).", code: -32601))
        }
    }

    private func start(id: Any, _ work: @escaping @Sendable () async -> [String: Any]) {
        let idBox = SendableBox(id)
        let taskID = UUID()
        let task = Task { [weak self] in
            defer { self?.lock.withLock { _ = self?.tasks.removeValue(forKey: taskID) } }
            let result = await work()
            self?.reply(idBox.value, result)
        }
        lock.withLock { tasks[taskID] = task }
    }

    private func reply(_ id: Any, _ result: [String: Any]) {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        if let data = try? JSONSerialization.data(withJSONObject: object) {
            deliver(data)
        }
    }

    func finishInput() { stop() }

    func stop() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            let values = Array(tasks.values)
            tasks.removeAll()
            return values
        }
        running.forEach { $0.cancel() }
    }

    private final class SendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }
}
