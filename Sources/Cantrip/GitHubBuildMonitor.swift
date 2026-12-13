import Foundation

struct GitHubBuildTarget: Codable, Equatable {
    let repository: String
    let app: String
    let runner: String

    static func load(from url: URL) throws -> [Self] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw GitHubBuildError.message("Configure github-builds.json on the Cantrip Mac. See Cantrip's GitHub Builds setup.")
        }
        let targets = try JSONDecoder().decode([Self].self, from: Data(contentsOf: url))
        guard !targets.isEmpty, targets.count <= 20,
              Set(targets.map { $0.repository.lowercased() }).count == targets.count,
              targets.allSatisfy({
                  $0.repository.range(of: #"^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
                      && ![".", ".."].contains(String($0.repository.split(separator: "/").last ?? ""))
                      && !$0.app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && !$0.runner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else {
            throw GitHubBuildError.message("github-builds.json needs 1-20 unique owner/repository entries, each with an app and runner name.")
        }
        return targets
    }
}

struct GitHubBuildJob: Codable {
    let id: String
    let workflow: String
    let title: String
    let number: Int
    let attempt: Int
    let branch: String
    let commit: String
    let status: String
    let job: String
    let step: String?
    let createdAt: String
    let startedAt: String?
    let url: String
    // Only "assigned" means GitHub has selected this runner.
    let assignment: String
}

struct GitHubBuildRepository: Codable {
    let repository: String
    let app: String
    let runner: String
    var runnerStatus: String = "unknown"
    var busy: Bool = false
    var checkedAt: String?
    var jobs: [GitHubBuildJob] = []
    var warning: String?
}

struct GitHubFailedCheck: Codable, Equatable, Sendable {
    let id: String
    let repository: String
    let app: String
    let runID: Int64
    let jobID: Int64
    let workflow: String
    let title: String
    let jobName: String
    let failedStep: String?
    let branch: String
    let commit: String
    let prNumber: Int?
    let conclusion: String
    let completedAt: String
    let url: String
    var rawLogTail: String?
    /// True ONLY when GitHub reported `head_repository.full_name` matching `repository` (never fork PRs).
    var isSameRepository: Bool = false
    var actor: String? = nil
}

struct GitHubPRReviewComment: Codable, Equatable, Sendable {
    let id: String
    let commentID: Int64
    let repository: String
    let app: String
    let prNumber: Int
    let prTitle: String
    let branch: String
    let commit: String
    let author: String
    let authorAssociation: String
    let path: String?
    let line: Int?
    let body: String
    let createdAt: String
    let url: String
    /// True ONLY when the PR head branch belongs to `repository` (never an external fork).
    var isSameRepository: Bool = false
}

struct GitHubBuildSnapshot: Codable {
    var repositories: [GitHubBuildRepository] = []
    var isRefreshing = false
    var error: String?
}

enum GitHubBuildError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

struct GitHubActionsAPI {
    let get: (String) async throws -> Data
    let getLog: ((String) async throws -> String?)?

    init(
        get: @escaping (String) async throws -> Data,
        getLog: ((String) async throws -> String?)? = nil
    ) {
        self.get = get
        self.getLog = getLog
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    private final class LogNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static let shared = LogNoRedirectDelegate()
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

    private static let logSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration, delegate: LogNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// Maximum raw bytes streamed from a GitHub job log download (strictly capped before buffering).
    static let maxLogDownloadBytes = 256_000

    static func isAllowedLogRedirectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return host == "github.com"
            || host == "api.github.com"
            || host.hasSuffix(".githubusercontent.com")
            || host.hasSuffix(".blob.core.windows.net")
    }

    /// Streams at most `maxBytes` from `request` on `logSession`, cancelling immediately at the cap.
    private static func streamBoundedText(for request: URLRequest, maxBytes: Int) async throws -> String? {
        let (bytes, response) = try await logSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        var buffer = Data()
        buffer.reserveCapacity(min(maxBytes, 32_768))
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= maxBytes { break }
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    static func authenticated() async throws -> Self {
        let token = try await tokenFromCLI()
        let getClosure: (String) async throws -> Data = { path in
            guard let url = URL(string: "https://api.github.com/\(path)") else {
                throw GitHubBuildError.message("Invalid GitHub API path.")
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("Cantrip-Build-Monitor", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw GitHubBuildError.message("GitHub returned an invalid response.")
            }
            guard response.statusCode == 200 else {
                let message: String
                switch response.statusCode {
                case 401: message = "Sign in again with gh auth login on the Cantrip Mac."
                case 403, 429: message = "GitHub denied access or rate-limited this request. Check Actions read and runner administration read permissions, then retry."
                case 404: message = "Repository or runner access is unavailable. Check the configured repository and GitHub permissions."
                default: message = "GitHub returned HTTP \(response.statusCode)."
                }
                throw GitHubBuildError.message(message)
            }
            return data
        }
        let getLogClosure: (String) async throws -> String? = { path in
            guard let url = URL(string: "https://api.github.com/\(path)") else { return nil }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("Cantrip-Build-Monitor", forHTTPHeaderField: "User-Agent")
            // Do not auto-follow redirects with Authorization attached; validate Location explicitly.
            let (initialBytes, initialResponse) = try await logSession.bytes(for: request)
            guard let http = initialResponse as? HTTPURLResponse else { return nil }
            if (300...399).contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let redirectURL = URL(string: location),
               isAllowedLogRedirectURL(redirectURL) {
                var signedReq = URLRequest(url: redirectURL)
                signedReq.setValue("Cantrip-Build-Monitor", forHTTPHeaderField: "User-Agent")
                signedReq.setValue("bytes=0-\(maxLogDownloadBytes - 1)", forHTTPHeaderField: "Range")
                return try await streamBoundedText(for: signedReq, maxBytes: maxLogDownloadBytes)
            }
            guard (200...299).contains(http.statusCode) else { return nil }
            var buf = Data()
            buf.reserveCapacity(min(maxLogDownloadBytes, 32_768))
            for try await byte in initialBytes {
                buf.append(byte)
                if buf.count >= maxLogDownloadBytes { break }
            }
            return String(decoding: buf, as: UTF8.self)
        }
        return Self(get: getClosure, getLog: getLogClosure)
    }

    private static func tokenFromCLI() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let path = ToolLocator.shared.gh else {
                    continuation.resume(throwing: GitHubBuildError.message("Install GitHub CLI and run gh auth login on the Cantrip Mac."))
                    return
                }
                do {
                    let result = try ProcessRunner.run(path, ["auth", "token", "--hostname", "github.com"],
                                                       errorOutput: .discard, timeout: 5)
                    guard !result.timedOut else {
                        throw GitHubBuildError.message("GitHub login lookup timed out on the Mac.")
                    }
                    let token = result.text
                    guard result.status == 0, !token.isEmpty else {
                        throw GitHubBuildError.message("Run gh auth login on the Cantrip Mac to read GitHub builds.")
                    }
                    continuation.resume(returning: token)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func collect(_ target: GitHubBuildTarget) async throws -> GitHubBuildRepository {
        let root = "repos/\(target.repository)/actions"
        let runners: [Runner] = try await pages("\(root)/runners", key: "runners")
        guard let runner = runners.first(where: { $0.name == target.runner }) else {
            throw GitHubBuildError.message("Runner \(target.runner) was not found for this repository.")
        }
        var runsByID: [Int64: Run] = [:]
        for status in ["in_progress", "queued", "waiting", "pending", "requested"] {
            let runs: [Run] = try await pages("\(root)/runs?status=\(status)", key: "workflow_runs")
            for run in runs { runsByID[run.id] = run }
        }
        guard runsByID.count <= 100 else {
            throw GitHubBuildError.message("More than 100 active workflows; this repository's queue is too large to monitor completely.")
        }
        var jobs: [GitHubBuildJob] = []
        for run in runsByID.values.sorted(by: { $0.id < $1.id }) {
            let runJobs: [Job] = try await pages("\(root)/runs/\(run.id)/attempts/\(run.run_attempt)/jobs", key: "jobs")
            let unfinished = runJobs.filter { $0.status != "completed" }
            for job in unfinished where job.matches(runner) {
                jobs.append(run.snapshot(
                    id: "\(target.repository)/job/\(job.id)", status: job.status,
                    job: job.name, step: job.steps?.first(where: { $0.status == "in_progress" })?.name,
                    startedAt: job.started_at, url: job.html_url,
                    assignment: (job.runner_id ?? 0) > 0 ? "assigned" : "eligible"
                ))
            }
            // GitHub may withhold jobs during approval or concurrency waits.
            // Keep these separate from jobs known to be eligible for our runner.
            let unknownEligibility = unfinished.contains { ($0.runner_id ?? 0) == 0 && $0.labels.isEmpty }
            if (unfinished.isEmpty || unknownEligibility) && run.status != "completed" {
                jobs.append(run.snapshot(
                    id: "\(target.repository)/run/\(run.id)", status: run.status,
                    job: "Waiting for workflow jobs", assignment: "workflow"
                ))
            }
            guard jobs.count <= 500 else {
                throw GitHubBuildError.message("More than 500 active jobs; this repository's queue is too large to display completely.")
            }
        }
        var result = GitHubBuildRepository(repository: target.repository, app: target.app, runner: target.runner)
        result.runnerStatus = runner.status
        result.busy = runner.busy
        result.jobs = jobs.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        result.checkedAt = ISODate.string(from: Date())
        return result
    }

    private func pages<T: Decodable>(_ path: String, key: String) async throws -> [T] {
        var result: [T] = []
        for page in 1...10 {
            let data = try await get("\(path)\(path.contains("?") ? "&" : "?")per_page=100&page=\(page)")
            let envelope = try JSONDecoder().decode(Page<T>.self, from: data)
            let items: [T]
            switch key {
            case "runners": items = envelope.runners ?? []
            case "workflow_runs": items = envelope.workflow_runs ?? []
            default: items = envelope.jobs ?? []
            }
            guard envelope.total_count >= 0,
                  (key != "runners" || envelope.runners != nil),
                  (key != "workflow_runs" || envelope.workflow_runs != nil),
                  (key != "jobs" || envelope.jobs != nil) else {
                throw GitHubBuildError.message("GitHub returned an incomplete build response.")
            }
            result += items
            if result.count >= envelope.total_count { return result }
            if items.count < 100 {
                throw GitHubBuildError.message("GitHub's build list changed during pagination. The last snapshot is retained; retry on the next refresh.")
            }
        }
        throw GitHubBuildError.message("More than 1,000 GitHub results; this repository's queue cannot be shown completely.")
    }

    private struct Page<T: Decodable>: Decodable {
        let total_count: Int
        let runners: [T]?
        let workflow_runs: [T]?
        let jobs: [T]?
    }

    struct Runner: Decodable {
        let id: Int64
        let name: String
        let status: String
        let busy: Bool
        let labels: [Label]
        struct Label: Decodable { let name: String }
    }

    private struct Run: Decodable {
        let id: Int64
        let name: String?
        let display_title: String
        let run_number: Int
        let run_attempt: Int
        let head_branch: String?
        let head_sha: String
        let status: String
        let created_at: String
        let html_url: String

        func snapshot(id: String, status: String, job: String, step: String? = nil,
                      startedAt: String? = nil, url: String? = nil, assignment: String) -> GitHubBuildJob {
            GitHubBuildJob(id: id, workflow: name ?? "Workflow", title: display_title,
                number: run_number, attempt: run_attempt, branch: head_branch ?? "Detached HEAD",
                commit: head_sha, status: status, job: job, step: step,
                createdAt: created_at, startedAt: startedAt, url: url ?? html_url,
                assignment: assignment)
        }
    }

    struct Job: Decodable {
        let id: Int64
        let name: String
        let status: String
        let runner_id: Int64?
        let labels: [String]
        let started_at: String?
        let html_url: String
        let steps: [Step]?
        struct Step: Decodable { let name: String; let status: String }

        func matches(_ runner: Runner) -> Bool {
            if let runner_id, runner_id > 0 { return runner_id == runner.id }
            let required = Set(labels.map { $0.lowercased() })
            return !required.isEmpty && required.isSubset(of: Set(runner.labels.map { $0.name.lowercased() }))
        }
    }

    // MARK: - CI Failure & PR Review Comment Collection (Auto-Heal)

    private struct CompletedRunEnvelope: Decodable {
        let workflow_runs: [CompletedRun]?
    }

    private struct CompletedRun: Decodable {
        struct PRRef: Decodable { let number: Int }
        struct RepoRef: Decodable { let full_name: String? }
        struct ActorRef: Decodable { let login: String? }
        let id: Int64
        let name: String?
        let display_title: String
        let run_attempt: Int
        let head_branch: String?
        let head_sha: String
        let head_repository: RepoRef?
        let actor: ActorRef?
        let status: String
        let conclusion: String?
        let updated_at: String?
        let created_at: String
        let html_url: String
        let pull_requests: [PRRef]?
    }

    private struct CompletedJobsEnvelope: Decodable {
        let jobs: [CompletedJob]?
    }

    private struct CompletedJob: Decodable {
        struct Step: Decodable { let name: String; let conclusion: String? }
        let id: Int64
        let name: String
        let conclusion: String?
        let completed_at: String?
        let html_url: String
        let steps: [Step]?
    }

    private struct PullRequestItem: Decodable {
        struct RepoRef: Decodable { let full_name: String? }
        struct RefInfo: Decodable { let ref: String; let sha: String; let repo: RepoRef? }
        let number: Int
        let title: String
        let head: RefInfo
    }

    private struct ReviewCommentItem: Decodable {
        struct User: Decodable { let login: String }
        let id: Int64
        let path: String?
        let line: Int?
        let original_line: Int?
        let body: String
        let user: User?
        let author_association: String?
        let created_at: String
        let html_url: String
    }

    /// Collects the latest failed CI job(s) per branch for `target` (ignoring branches whose newest
    /// completed run already recovered to success).
    func collectFailedChecks(_ target: GitHubBuildTarget, maxFailures: Int = 5) async throws -> [GitHubFailedCheck] {
        let data = try await get("repos/\(target.repository)/actions/runs?status=completed&per_page=20")
        let envelope = try JSONDecoder().decode(CompletedRunEnvelope.self, from: data)
        let runs = envelope.workflow_runs ?? []

        // Keep only branches whose newest completed run for a workflow failed (skip already-healed branches).
        var seenWorkflowBranch = Set<String>()
        var failingRuns: [CompletedRun] = []
        for run in runs {
            let branch = run.head_branch ?? "Detached HEAD"
            let key = "\(run.name ?? "Workflow")::\(branch)"
            guard seenWorkflowBranch.insert(key).inserted else { continue }
            if run.conclusion == "failure" || run.conclusion == "timed_out" {
                failingRuns.append(run)
                if failingRuns.count >= maxFailures { break }
            }
        }

        var failures: [GitHubFailedCheck] = []
        for run in failingRuns {
            let jobsData = try await get("repos/\(target.repository)/actions/runs/\(run.id)/attempts/\(run.run_attempt)/jobs?per_page=50")
            let jobsEnvelope = try JSONDecoder().decode(CompletedJobsEnvelope.self, from: jobsData)
            let failedJobs = (jobsEnvelope.jobs ?? []).filter { $0.conclusion == "failure" || $0.conclusion == "timed_out" }
            for job in failedJobs.prefix(2) {
                let failedStep = job.steps?.first(where: { $0.conclusion == "failure" || $0.conclusion == "timed_out" })?.name
                let rawLog = try? await getLog?("repos/\(target.repository)/actions/jobs/\(job.id)/logs")
                let sameRepo = run.head_repository?.full_name?.lowercased() == target.repository.lowercased()
                failures.append(GitHubFailedCheck(
                    id: "ci:\(target.repository)/run/\(run.id)/job/\(job.id)",
                    repository: target.repository,
                    app: target.app,
                    runID: run.id,
                    jobID: job.id,
                    workflow: run.name ?? "Workflow",
                    title: run.display_title,
                    jobName: job.name,
                    failedStep: failedStep,
                    branch: run.head_branch ?? "Detached HEAD",
                    commit: run.head_sha,
                    prNumber: run.pull_requests?.first?.number,
                    conclusion: job.conclusion ?? run.conclusion ?? "failure",
                    completedAt: job.completed_at ?? run.updated_at ?? run.created_at,
                    url: job.html_url,
                    rawLogTail: rawLog,
                    isSameRepository: sameRepo,
                    actor: run.actor?.login
                ))
                if failures.count >= maxFailures { return failures }
            }
        }
        return failures
    }

    /// Collects recent actionable PR inline review comments across open PRs for `target`.
    func collectPRReviewComments(_ target: GitHubBuildTarget, maxPRs: Int = 6, maxComments: Int = 10) async throws -> [GitHubPRReviewComment] {
        let pullsData = try await get("repos/\(target.repository)/pulls?state=open&sort=updated&direction=desc&per_page=\(maxPRs)")
        let pulls = try JSONDecoder().decode([PullRequestItem].self, from: pullsData)
        var results: [GitHubPRReviewComment] = []
        for pr in pulls.prefix(maxPRs) {
            let sameRepo = pr.head.repo?.full_name?.lowercased() == target.repository.lowercased()
            let commentsData = try await get("repos/\(target.repository)/pulls/\(pr.number)/comments?sort=created&direction=desc&per_page=15")
            let comments = try JSONDecoder().decode([ReviewCommentItem].self, from: commentsData)
            for comment in comments {
                let trimmedBody = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedBody.isEmpty else { continue }
                results.append(GitHubPRReviewComment(
                    id: "pr:\(target.repository)/pr/\(pr.number)/comment/\(comment.id)",
                    commentID: comment.id,
                    repository: target.repository,
                    app: target.app,
                    prNumber: pr.number,
                    prTitle: pr.title,
                    branch: pr.head.ref,
                    commit: pr.head.sha,
                    author: comment.user?.login ?? "reviewer",
                    authorAssociation: comment.author_association ?? "NONE",
                    path: comment.path,
                    line: comment.line ?? comment.original_line,
                    body: trimmedBody,
                    createdAt: comment.created_at,
                    url: comment.html_url,
                    isSameRepository: sameRepo
                ))
                if results.count >= maxComments { return results }
            }
        }
        return results
    }
}

actor GitHubBuildMonitor {
    static let configurationURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/Cantrip/github-builds.json")
    private let configurationURL: URL
    private let makeAPI: () async throws -> GitHubActionsAPI
    private let refreshInterval: TimeInterval
    private var value = GitHubBuildSnapshot()
    private var lastStarted: Date?

    init(configurationURL: URL = GitHubBuildMonitor.configurationURL,
         refreshInterval: TimeInterval = 60,
         makeAPI: @escaping () async throws -> GitHubActionsAPI = { try await .authenticated() }) {
        self.configurationURL = configurationURL
        self.refreshInterval = refreshInterval
        self.makeAPI = makeAPI
    }

    func snapshot() -> GitHubBuildSnapshot {
        if !value.isRefreshing && (lastStarted.map { Date().timeIntervalSince($0) >= refreshInterval } ?? true) {
            value.isRefreshing = true
            lastStarted = Date()
            Task { await refresh() }
        }
        return value
    }

    private func refresh() async {
        defer { value.isRefreshing = false }
        do {
            let targets = try GitHubBuildTarget.load(from: configurationURL)
            value.repositories = targets.map { target in
                value.repositories.first(where: {
                    $0.repository == target.repository && $0.runner == target.runner && $0.app == target.app
                }) ?? GitHubBuildRepository(repository: target.repository, app: target.app, runner: target.runner)
            }
            let api = try await makeAPI()
            value.error = nil
            // Bound cross-repository requests; readers always get an immediate
            // cached snapshot, never a GitHub call on Remote's request path.
            await withTaskGroup(of: GitHubBuildRepository.self) { group in
                var next = 0
                func enqueue(_ target: GitHubBuildTarget) {
                    let previous = value.repositories.first { $0.repository == target.repository }!
                    group.addTask {
                        do { return try await api.collect(target) }
                        catch {
                            var failed = previous
                            failed.warning = error.localizedDescription
                            return failed
                        }
                    }
                }
                while next < min(3, targets.count) { enqueue(targets[next]); next += 1 }
                for await result in group {
                    if let index = value.repositories.firstIndex(where: { $0.repository == result.repository }) {
                        value.repositories[index] = result
                    }
                    if next < targets.count { enqueue(targets[next]); next += 1 }
                }
            }
        } catch {
            value.error = error.localizedDescription
        }
    }
}
