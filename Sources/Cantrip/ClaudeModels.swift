import Foundation

/// Claude Code's model list, read from the CLI's `initialize` reply (no model call, no tokens).
enum ClaudeModelFetcher {
    static func fetch(command: String, completion: @escaping (Result<[CopilotModelInfo], Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(Result { try models(command: command) })
        }
    }

    private static func models(command: String) throws -> [CopilotModelInfo] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ToolPath.value(inherited: environment["PATH"])
        process.environment = environment
        let input = Pipe(), output = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw ClaudeModelError.unavailable }
        defer {
            if process.isRunning { process.terminate() }
            output.fileHandleForReading.readabilityHandler = nil
        }

        let lock = NSLock()
        let done = DispatchSemaphore(value: 0)
        var buffer = Data(), reply: [String: Any]?
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            lock.withLock {
                guard reply == nil else { return }
                if data.isEmpty { done.signal(); return }
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          object["type"] as? String == "control_response",
                          let response = object["response"] as? [String: Any],
                          response["request_id"] as? String == "cantrip-models" else { continue }
                    reply = response["response"] as? [String: Any] ?? [:]
                    done.signal()
                    return
                }
            }
        }
        var request = try JSONSerialization.data(withJSONObject: [
            "type": "control_request", "request_id": "cantrip-models", "request": ["subtype": "initialize"],
        ])
        request.append(10)
        try? input.fileHandleForWriting.write(contentsOf: request)
        guard done.wait(timeout: .now() + 25) == .success else { throw ClaudeModelError.timeout }
        guard let models = lock.withLock({ reply })?["models"] as? [[String: Any]] else {
            throw ClaudeModelError.response
        }
        return catalog(models)
    }

    /// `[1m]` aliases are the 1M-token context variants; the others leave the window unknown.
    /// Each model keeps the CLI's own name for it ("Opus 5.5") and the model an alias runs now.
    static func catalog(_ models: [[String: Any]]) -> [CopilotModelInfo] {
        var seen = Set<String>()
        return models.compactMap { model in
            guard let id = model["value"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            let efforts = model["supportsEffort"] as? Bool == true
                ? model["supportedEffortLevels"] as? [String] ?? [] : []
            func text(_ key: String) -> String? {
                let value = (model[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return value.isEmpty ? nil : value
            }
            return CopilotModelInfo(id: id, displayName: text("displayName"),
                                    contextWindow: id.hasSuffix("[1m]") ? 1_000_000 : nil,
                                    reasoningEfforts: efforts, contextTiers: [], resolvedModel: text("resolvedModel"))
        }
    }
}

/// Claude Code's own names for its models, from the CLI's catalog, so pickers read
/// "opus — Opus 5.5" and a new model names itself. IDs stay what is saved and sent.
enum ClaudeModelNames {
    /// The ID of the CLI's "whatever the account defaults to" entry.
    static let defaultID = "default"
    /// Aliases that plan on one alias's model and edit on another's.
    static let planAliases = ["opusplan": (plans: "opus", edits: "sonnet")]

    /// The model's name ("Opus 5.5"), or nil when the catalog can't tell.
    static func name(_ id: String, in catalog: [CopilotModelInfo]) -> String? {
        let listed = catalog.first { $0.id == id }
        // "Default (recommended)" only repeats the ID: name the model it runs now instead.
        if id == defaultID {
            guard let resolved = listed?.resolvedModel else { return nil }
            return catalog.first { $0.id != id && $0.resolvedModel == resolved && $0.displayName != nil }?.displayName
        }
        if let name = listed?.displayName { return name }
        // `sonnet[1m]`: the model's name and its context window.
        if let suffix = id.range(of: #"\[[0-9]+[a-z]\]$"#, options: .regularExpression) {
            let window = id[suffix].dropFirst().dropLast().uppercased()
            return name(String(id[..<suffix.lowerBound]), in: catalog).map { "\($0) · \(window) context" }
        }
        if let plan = planAliases[id] {
            guard let plans = name(plan.plans, in: catalog), let edits = name(plan.edits, in: catalog) else { return nil }
            return "\(plans) plans, \(edits) edits"
        }
        return newest(family: id, in: catalog)
    }

    /// An alias the CLI doesn't list (`fable`) runs its family's newest model: the listed name
    /// that starts with the alias and has the highest version.
    private static func newest(family: String, in catalog: [CopilotModelInfo]) -> String? {
        func version(_ name: String) -> [Int] {
            name.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        }
        let names = catalog.compactMap(\.displayName).filter {
            $0.split(separator: " ").first.map { $0.lowercased() == family.lowercased() } == true
        }
        return names.max { version($0).lexicographicallyPrecedes(version($1)) }
    }

    /// True for a catalog cached before names were kept (or from a CLI that sends none).
    static func lacksNames(_ catalog: [CopilotModelInfo]) -> Bool {
        !catalog.isEmpty && catalog.allSatisfy { $0.displayName == nil }
    }

    /// A model as a picker lists it: "opus — Opus 5.5", or the ID alone when it has no known name.
    static func label(_ id: String, in catalog: [CopilotModelInfo]) -> String {
        if let name = name(id, in: catalog), name.caseInsensitiveCompare(id) != .orderedSame { return "\(id) — \(name)" }
        return id.hasSuffix("[1m]") ? "\(id) · 1M context" : id
    }
}

enum ClaudeModelError: String, Error, LocalizedError {
    case unavailable, response, timeout

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Could not start the Claude Code CLI. Check its path in Settings."
        case .response: return "Claude Code returned no model list. Update the CLI and retry."
        case .timeout: return "The Claude Code model lookup timed out. Retry when the Mac is online."
        }
    }
}

/// The model list per-tab settings use for the Mac's backend.
struct TabModelCatalog {
    let backend: BackendKind
    let models: [CopilotModelInfo]
    /// The CLI's own default when a tab picks none.
    let fileDefaultModel: String?
    let fileDefaultContextTier: String?
    let refreshError: String?
    let isRefreshing: Bool

    func info(_ id: String) -> CopilotModelInfo? {
        models.first { $0.id == (id.isEmpty ? fileDefaultModel ?? "" : id) }
    }
}

extension AppSettings {
    /// Backends whose tabs can pick their own model and effort (ACP picks its agent profile).
    static let tabModelBackends: Set<BackendKind> = [.copilot, .claudeCode, .antigravity, .codex, .acp]

    /// Backends a tab can run on instead of the Mac's, in the order pickers list them.
    static let tabBackends: [BackendKind] = [.copilot, .claudeCode, .codex, .antigravity, .acp]

    /// The backend whose model list a tab on `backend` uses (Copilot for the others).
    static func tabModelBackend(for backend: BackendKind) -> BackendKind {
        switch backend {
        case .claudeCode, .antigravity, .codex, .acp: return backend
        default: return .copilot
        }
    }

    /// The backend whose model list per-tab settings, Home and Home tasks use.
    var tabModelBackend: BackendKind { Self.tabModelBackend(for: backend) }

    /// Efforts `agy --effort` accepts for every model.
    static let antigravityEfforts = ["low", "medium", "high"]

    /// Antigravity's models from `agy models`, in the shape per-tab settings and Remote use.
    var antigravityModelCatalog: [CopilotModelInfo] {
        agyAvailableModels.map {
            CopilotModelInfo(id: $0, contextWindow: nil, reasoningEfforts: Self.antigravityEfforts, contextTiers: [])
        }
    }

    func tabModelCatalog(for backend: BackendKind) -> TabModelCatalog {
        switch backend {
        case .claudeCode:
            return TabModelCatalog(backend: backend, models: claudeModelCatalog, fileDefaultModel: "default",
                                   fileDefaultContextTier: nil, refreshError: claudeModelRefreshError,
                                   isRefreshing: claudeRefreshInFlight)
        case .antigravity:
            // "CLI default" is the Mac's Antigravity model, or the account's default when none is set.
            let macModel = agyModel.trimmingCharacters(in: .whitespaces)
            return TabModelCatalog(backend: backend, models: antigravityModelCatalog,
                                   fileDefaultModel: macModel.isEmpty ? nil : macModel,
                                   fileDefaultContextTier: nil, refreshError: agyModelRefreshError,
                                   isRefreshing: agyRefreshInFlight)
        case .codex:
            // "CLI default" is the Mac's Codex model, or the account's default model.
            let macModel = codexModel.trimmingCharacters(in: .whitespaces)
            return TabModelCatalog(backend: backend, models: codexModelCatalog,
                                   fileDefaultModel: macModel.isEmpty ? codexAvailableModels.first { $0.isDefault }?.id : macModel,
                                   fileDefaultContextTier: nil, refreshError: codexModelRefreshError,
                                   isRefreshing: codexRefreshInFlight)
        case .acp:
            let defaultProfile = ACPAgentProfileStore.shared.profile(id: nil, defaultID: acpDefaultProfileID)?.id
            return TabModelCatalog(backend: backend, models: acpModelCatalog,
                                   fileDefaultModel: defaultProfile,
                                   fileDefaultContextTier: nil, refreshError: nil,
                                   isRefreshing: false)
        default:
            return TabModelCatalog(backend: backend, models: copilotModelCatalog, fileDefaultModel: copilotFileDefaultModel,
                                   fileDefaultContextTier: copilotFileContextTier, refreshError: copilotModelRefreshError,
                                   isRefreshing: copilotRefreshInFlight)
        }
    }

    /// The Mac-wide model settings a tab without its own uses.
    func tabModelDefaults(for backend: BackendKind) -> SessionModelSelection {
        switch backend {
        case .claudeCode:
            return SessionModelSelection(model: claudeModel, effort: claudeEffort, contextTier: "")
        case .antigravity:
            return SessionModelSelection(model: agyModel, effort: agyEffort, contextTier: "")
        case .codex:
            return SessionModelSelection(model: codexModel, effort: codexEffort, contextTier: "")
        case .acp:
            return SessionModelSelection(model: acpDefaultProfileID, effort: "", contextTier: "")
        default:
            return SessionModelSelection(model: copilotModel, effort: copilotEffort, contextTier: copilotContextTier)
        }
    }

    func refreshTabModels(for backend: BackendKind) {
        switch backend {
        case .claudeCode: refreshClaudeModels()
        case .antigravity: refreshAntigravityModels()
        case .codex: refreshCodexModels()
        case .acp: reloadACPProfiles()
        default: refreshCopilotModels()
        }
    }

    func refreshTabModelsIfNeeded(for backend: BackendKind) {
        switch backend {
        case .claudeCode: refreshClaudeModelsIfNeeded()
        case .antigravity: refreshAntigravityModelsIfNeeded()
        case .codex: refreshCodexModelsIfNeeded()
        case .acp: reloadACPProfiles()
        default: refreshCopilotModelsIfNeeded()
        }
    }

    func refreshClaudeModels(
        using loader: (String, @escaping (Result<[CopilotModelInfo], Error>) -> Void) -> Void = ClaudeModelFetcher.fetch
    ) {
        guard !claudeRefreshInFlight else { return }
        guard let command = ToolLocator.shared.claude(configured: claudePath) else {
            claudeModelRefreshError = ClaudeModelError.unavailable.localizedDescription
            return
        }
        claudeRefreshInFlight = true
        claudeModelRefreshError = nil
        loader(command) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.claudeRefreshInFlight = false
                switch result {
                case .success(let catalog) where !catalog.isEmpty:
                    self.claudeModelCatalog = catalog
                    self.claudeCatalogUpdatedAt = Date()
                    Log.write("model discovery: found \(catalog.count) Claude Code models")
                case .success, .failure:
                    let error: ClaudeModelError
                    if case .failure(let failure) = result { error = failure as? ClaudeModelError ?? .response }
                    else { error = .response }
                    self.claudeModelRefreshError = error.localizedDescription
                    Log.write("claude model discovery failed: \(error.rawValue); keeping cached catalog")
                }
            }
        }
    }

    func refreshClaudeModelsIfNeeded() {
        if claudeCatalogUpdatedAt.map({ Date().timeIntervalSince($0) < 6 * 60 * 60 }) != true {
            refreshClaudeModels()
        }
    }

    /// Mac-wide Claude model choices: the known aliases, then the CLI's refreshed list, then the
    /// current pick. `default` is left out because "Default (account setting)" already covers it.
    var claudeModelOptions: [String] {
        var seen: Set<String> = ["", "default"]
        let current = claudeModel.trimmingCharacters(in: .whitespaces)
        return (Self.claudeModelAliases + claudeModelCatalog.map(\.id) + [current]).filter { seen.insert($0).inserted }
    }

    /// Efforts the Mac's Claude model accepts, from the refreshed catalog (all levels before a refresh).
    var claudeSelectedEfforts: [String]? {
        tabModelCatalog(for: .claudeCode).info(claudeModel.trimmingCharacters(in: .whitespaces))?.reasoningEfforts
    }

    /// (value, label, supported) for the Mac's Claude effort picker; the current pick stays listed.
    var claudeEffortChoices: [(value: String, label: String, supported: Bool)] {
        let supported = claudeSelectedEfforts
        let all = Self.claudeEffortLevels.map(\.value).filter { !$0.isEmpty }
        return CopilotModelInfo.choices(supported: supported, fallback: all, selected: claudeEffort).map { value in
            let label = Self.claudeEffortLevels.first { $0.value == value }?.label ?? value.capitalized
            return (value, label, supported?.contains(value) ?? true)
        }
    }

    /// "opus — Opus 5.5": the ID with the CLI's name for it, as every Claude model picker lists it.
    func claudeModelLabel(_ id: String) -> String {
        ClaudeModelNames.label(id, in: claudeModelCatalog)
    }
}
