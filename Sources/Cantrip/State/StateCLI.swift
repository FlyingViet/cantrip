import Foundation

/// Offline & live CLI commands backed directly by `state.sqlite` (`StateStore`):
/// - `cantrip export <path> [--tasks-json] [--json]`
/// - `cantrip import <path> [--replace] [--json]`
/// - `cantrip search <query> [--scope messages|records|memory|all] [--session ID] [--task ID] [--limit N] [--no-refresh] [--json]`
/// - `cantrip records [TASK_UUID] [--task NAME] [--query TEXT] [--limit N] [--json]`
enum StateCLI {
    static let exportUsage = """
    Usage:
      cantrip export <path> [--tasks-json] [--json]
          Export durable non-private state (sessions, messages, events, tasks, workspace records,
          artifacts, handoffs, runs, jobs, idempotency keys) to a portable JSON archive.
          --tasks-json   Write only Home tasks/workspaces in legacy tasks.json compatibility format.
          --json         Print export summary as JSON.
    """

    static let importUsage = """
    Usage:
      cantrip import <path> [--replace] [--json]
          Import a portable JSON archive created by `cantrip export` into state.sqlite inside a
          single ACID transaction and rebuild FTS5 indexes.
          --replace   Replace existing SQLite tables instead of merging by ID.
          --json      Print import summary as JSON.
    """

    static let searchUsage = """
    Usage:
      cantrip search <query> [--scope messages|records|memory|all] [--session ID] [--task ID]
                     [--limit N] [--no-refresh] [--json]
          Full-text FTS5 search over chat transcripts, Home workspace records, and plain-file
          Cantrip Memory Markdown notes (Private Local and ephemeral private tabs are excluded).
    """

    static let recordsUsage = """
    Usage:
      cantrip records [TASK_UUID] [--task NAME] [--query TEXT] [--limit N] [--json]
          Query Home task workspace records directly from state.sqlite (read-only).
    """

    static let backupUsage = """
    Usage:
      cantrip backup [DIR] [--status] [--keep N] [--json]
          Run an online SQLite backup (`sqlite3_backup`) of durable state.sqlite into DIR
          (or the configured `stateBackupDirectory` setting).
          --status   Show current backup configuration and last backup status.
          --keep N   Number of timestamped snapshots to keep (default: 7).
          --json     Print result as JSON.
    """

    static func runBackup(
        _ arguments: [String],
        store: StateStore = .shared,
        defaults: UserDefaults = CantripPaths.defaults
    ) throws -> Int32 {
        if arguments.first == "help" || arguments.contains("--help") || arguments.contains("-h") {
            print(backupUsage)
            return 0
        }
        var dirArg: String?
        var statusOnly = false
        var keep = StateBackup.defaultRetentionCount
        var jsonOut = false
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--status":
                statusOnly = true
            case "--keep":
                idx += 1
                guard idx < arguments.count, let n = Int(arguments[idx]), n >= 1 else {
                    throw CantripCLI.Failure(message: "--keep requires a positive integer.", code: 2)
                }
                keep = min(n, 365)
            case "--json":
                jsonOut = true
            default:
                if arg.hasPrefix("--") {
                    throw CantripCLI.Failure(message: "Unknown option \(arg).\n\(backupUsage)", code: 2)
                }
                guard dirArg == nil else {
                    throw CantripCLI.Failure(message: "Expected at most one backup directory.\n\(backupUsage)", code: 2)
                }
                dirArg = arg
            }
            idx += 1
        }
        let configuredDir = dirArg ?? (defaults.string(forKey: "stateBackupDirectory") ?? "")
        if statusOnly {
            let text = StateBackup.statusText(rawDirectory: configuredDir, defaults: defaults)
            if jsonOut {
                let obj: [String: Any] = ["directory": configuredDir, "status": text]
                let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
            } else {
                print(text)
            }
            return 0
        }
        let targetDir = try StateBackup.resolveDirectory(configuredDir)
        let result = try StateBackup.runBackup(store: store, into: targetDir, retentionCount: keep, defaults: defaults)
        if jsonOut {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(result)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Backed up state.sqlite (\(StorageUpkeep.format(result.bytes))) to \(result.destinationPath)")
        }
        return 0
    }

    static func runExport(_ arguments: [String], store: StateStore = .shared) throws -> Int32 {
        if arguments.isEmpty || arguments.first == "help" || arguments.contains("--help") || arguments.contains("-h") {
            print(exportUsage)
            return 0
        }
        var path: String?
        var tasksJSON = false
        var jsonOut = false
        for arg in arguments {
            switch arg {
            case "--tasks-json": tasksJSON = true
            case "--json": jsonOut = true
            default:
                if arg.hasPrefix("--") {
                    throw CantripCLI.Failure(message: "Unknown option \(arg).\n\(exportUsage)", code: 2)
                }
                guard path == nil else {
                    throw CantripCLI.Failure(message: "Expected a single destination path.\n\(exportUsage)", code: 2)
                }
                path = arg
            }
        }
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CantripCLI.Failure(message: "Provide an output file path.\n\(exportUsage)", code: 2)
        }
        _ = try? StateMigration.migrateIfNeeded(store: store)
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let summary = try StatePortability.export(from: store, to: url, tasksJSONOnly: tasksJSON)
        if jsonOut {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(summary)
            print(String(decoding: data, as: UTF8.self))
        } else if tasksJSON {
            print("Exported \(summary.tasks) task(s) (\(summary.workspaceRecords) workspace records) to \(url.path)")
        } else {
            print(
                "Exported \(summary.sessions) session(s), \(summary.messages) message(s), "
                + "\(summary.events) event(s), \(summary.tasks) task(s) (\(summary.workspaceRecords) records), "
                + "\(summary.handoffs) handoff(s), \(summary.backgroundRuns) run(s) to \(url.path)"
            )
        }
        return 0
    }

    static func runImport(_ arguments: [String], store: StateStore = .shared) throws -> Int32 {
        if arguments.isEmpty || arguments.first == "help" || arguments.contains("--help") || arguments.contains("-h") {
            print(importUsage)
            return 0
        }
        var path: String?
        var replace = false
        var jsonOut = false
        for arg in arguments {
            switch arg {
            case "--replace": replace = true
            case "--json": jsonOut = true
            default:
                if arg.hasPrefix("--") {
                    throw CantripCLI.Failure(message: "Unknown option \(arg).\n\(importUsage)", code: 2)
                }
                guard path == nil else {
                    throw CantripCLI.Failure(message: "Expected a single source archive path.\n\(importUsage)", code: 2)
                }
                path = arg
            }
        }
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CantripCLI.Failure(message: "Provide an archive path to import.\n\(importUsage)", code: 2)
        }
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CantripCLI.Failure(message: "Archive not found: \(url.path)", code: 1)
        }
        let summary = try StatePortability.importArchive(from: url, into: store, replace: replace)
        if jsonOut {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(summary)
            print(String(decoding: data, as: UTF8.self))
        } else {
            let mode = replace ? "Replaced state with" : "Imported"
            print(
                "\(mode) \(summary.sessions) session(s), \(summary.messages) message(s), "
                + "\(summary.events) event(s), \(summary.tasks) task(s) (\(summary.workspaceRecords) records), "
                + "\(summary.handoffs) handoff(s), \(summary.backgroundRuns) run(s) from \(url.path)"
            )
        }
        return 0
    }

    static func runSearch(
        _ arguments: [String],
        store: StateStore = .shared,
        memoryVaultPath: String? = nil
    ) throws -> Int32 {
        if arguments.isEmpty || arguments.first == "help" || arguments.contains("--help") || arguments.contains("-h") {
            print(searchUsage)
            return 0
        }
        var terms: [String] = []
        var scopes = Set(StateSearchScope.allCases)
        var sessionID: UUID?
        var taskID: UUID?
        var limit = 20
        var refreshMemory = true
        var jsonOut = false
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--scope":
                idx += 1
                guard idx < arguments.count else {
                    throw CantripCLI.Failure(message: "--scope requires messages, records, memory, or all.", code: 2)
                }
                let raw = arguments[idx].lowercased()
                if raw == "all" {
                    scopes = Set(StateSearchScope.allCases)
                } else {
                    var parsed = Set<StateSearchScope>()
                    for part in raw.split(separator: ",") {
                        guard let scope = StateSearchScope(rawValue: String(part)) else {
                            throw CantripCLI.Failure(message: "Unknown search scope: \(part)", code: 2)
                        }
                        parsed.insert(scope)
                    }
                    scopes = parsed
                }
            case "--session":
                idx += 1
                guard idx < arguments.count, let id = UUID(uuidString: arguments[idx]) else {
                    throw CantripCLI.Failure(message: "--session requires a valid UUID.", code: 2)
                }
                sessionID = id
            case "--task":
                idx += 1
                guard idx < arguments.count, let id = UUID(uuidString: arguments[idx]) else {
                    throw CantripCLI.Failure(message: "--task requires a valid UUID.", code: 2)
                }
                taskID = id
            case "--limit":
                idx += 1
                guard idx < arguments.count, let n = Int(arguments[idx]), n > 0 else {
                    throw CantripCLI.Failure(message: "--limit requires a positive integer.", code: 2)
                }
                limit = min(n, 200)
            case "--no-refresh":
                refreshMemory = false
            case "--json":
                jsonOut = true
            case "--":
                terms.append(contentsOf: arguments[(idx + 1)...])
                idx = arguments.count
                continue
            default:
                if arg.hasPrefix("--") {
                    throw CantripCLI.Failure(message: "Unknown option \(arg).\n\(searchUsage)", code: 2)
                }
                terms.append(arg)
            }
            idx += 1
        }
        let query = terms.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw CantripCLI.Failure(message: "Provide a search query.\n\(searchUsage)", code: 2)
        }
        _ = try? StateMigration.migrateIfNeeded(store: store)
        if refreshMemory && scopes.contains(.memory) {
            let rawPath = memoryVaultPath
                ?? CantripPaths.defaults.string(forKey: "memoryPath")
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Cantrip Memory").path
            let expanded = (rawPath as NSString).expandingTildeInPath
            if !expanded.isEmpty, FileManager.default.fileExists(atPath: expanded) {
                _ = try? store.refreshMemoryIndex(vault: URL(fileURLWithPath: expanded, isDirectory: true))
            }
        }
        let hits = try store.search(
            query: query,
            scopes: scopes,
            limit: limit,
            sessionID: sessionID,
            taskID: taskID
        )
        if jsonOut {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(hits)
            print(String(decoding: data, as: UTF8.self))
        } else if hits.isEmpty {
            print("No matches for \"\(query)\".")
        } else {
            for hit in hits {
                let shortContainer = hit.containerID.count > 12 && UUID(uuidString: hit.containerID) != nil
                    ? String(hit.containerID.prefix(8))
                    : hit.containerID
                let cleanSnippet = hit.snippet.replacingOccurrences(of: "\n", with: " ")
                print("[\(hit.scope.rawValue)] \(shortContainer) · \(hit.title): \(cleanSnippet)")
            }
        }
        return 0
    }

    static func runRecords(_ arguments: [String], store: StateStore = .shared) throws -> Int32 {
        if arguments.first == "help" || arguments.contains("--help") || arguments.contains("-h") {
            print(recordsUsage)
            return 0
        }
        var taskID: UUID?
        var taskName: String?
        var query: String?
        var limit = 500
        var jsonOut = false
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--task":
                idx += 1
                guard idx < arguments.count else {
                    throw CantripCLI.Failure(message: "--task requires a task ID or title filter.", code: 2)
                }
                if let uuid = UUID(uuidString: arguments[idx]) {
                    taskID = uuid
                } else {
                    taskName = arguments[idx]
                }
            case "--query", "-q":
                idx += 1
                guard idx < arguments.count else {
                    throw CantripCLI.Failure(message: "--query requires search text.", code: 2)
                }
                query = arguments[idx]
            case "--limit":
                idx += 1
                guard idx < arguments.count, let n = Int(arguments[idx]), n > 0 else {
                    throw CantripCLI.Failure(message: "--limit requires a positive integer.", code: 2)
                }
                limit = min(n, 2000)
            case "--json":
                jsonOut = true
            default:
                if arg.hasPrefix("--") {
                    throw CantripCLI.Failure(message: "Unknown option \(arg).\n\(recordsUsage)", code: 2)
                }
                if taskID == nil, let uuid = UUID(uuidString: arg) {
                    taskID = uuid
                } else if taskName == nil {
                    taskName = arg
                } else {
                    throw CantripCLI.Failure(message: "Unexpected argument: \(arg).\n\(recordsUsage)", code: 2)
                }
            }
            idx += 1
        }
        _ = try? StateMigration.migrateIfNeeded(store: store)
        let matches = try store.queryWorkspaceRecords(
            taskID: taskID,
            taskNameFilter: taskName,
            textQuery: query,
            limit: limit
        )
        if jsonOut {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(matches)
            print(String(decoding: data, as: UTF8.self))
        } else if matches.isEmpty {
            print("No workspace records found.")
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            for item in matches {
                let valuesText = (try? String(decoding: encoder.encode(item.values), as: UTF8.self)) ?? "{}"
                if taskID != nil {
                    print("\(item.recordID.uuidString) \(valuesText)")
                } else {
                    print("\(item.taskTitle) (\(item.taskID.uuidString.prefix(8))) \(item.recordID.uuidString) \(valuesText)")
                }
            }
        }
        return 0
    }
}
