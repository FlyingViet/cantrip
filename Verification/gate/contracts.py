"""SOURCE CONTRACT obligations: text that must stay in the live sources.

The weakest tier. A contract pins a line that a stronger obligation relies on (the call order a
trace recorder mirrors, a client-side fix no host test can run), and the ledger never accepts
one as an entry's only coverage. Each has a negative control: the same check on a copy of the
source with the pinned text broken must fail.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import List, Tuple

from .model import Control, Result


@dataclass
class Contract:
    id: str
    summary: str
    # (file, snippets that must appear in this order)
    clauses: List[Tuple[str, List[str]]]
    # (file, text to replace, replacement): the deliberately broken source
    mutation: Tuple[str, str, str]


def _squash(text: str) -> str:
    return " ".join(text.split())


def missing_snippets(text: str, snippets: List[str]) -> List[str]:
    flat = _squash(text)
    at, missing = 0, []
    for snippet in snippets:
        found = flat.find(_squash(snippet), at)
        if found < 0:
            missing.append(snippet)
        else:
            at = found + 1
    return missing


RECOVERY = "Sources/Cantrip/Session/ChatSessionRecoveryAndActions.swift"
LIMITS = "Sources/Cantrip/BackendLimits.swift"
REMOTE_SSE_MODEL = "Clients/CantripIOS/Sources/Remote/CantripRemoteModel+SSE.swift"
HOME_PREFIX_TEST = "Tests/DuplexVoiceTests/HomeFTS5RetrievalXCTests.swift"
HEADLESS = "Sources/Cantrip/Headless.swift"
RESTART = "Sources/Cantrip/GracefulRestart.swift"
PENDING_UPDATE = "Sources/Cantrip/PendingUpdate.swift"
TRAIN = "Sources/Cantrip/ReleaseTrain.swift"
TRAIN_TABS = "Sources/Cantrip/ChildTabTrain.swift"
WAIT_QUEUE = "Sources/Cantrip/ChildTabWaitQueue.swift"
WAIT_BOUND = "Sources/Cantrip/Session/ChatSessionWaitBound.swift"
LANDING = "Sources/Cantrip/CantripHomeDoneWhenLanding.swift"
VOICE_FOOD = "Sources/Cantrip/VoiceDisplay/VoiceFood.swift"
VOICE_GATEWAY = "Sources/Cantrip/DuplexVoiceGateway.swift"
BUSY_MERGE_TEST = "Tests/SessionTabTests/ChildTabBusyMergeTests.swift"
ANTIGRAVITY = "Sources/Cantrip/Backends/AntigravityBackend.swift"
CLAUDE = "Sources/Cantrip/Backends/ClaudeCodeBackend.swift"
CHECKPOINT_SESSION = "Sources/Cantrip/Session/ChatSessionContextCheckpoint.swift"
SESSION_EVENTS = "Sources/Cantrip/Session/ChatSessionCouncil.swift"
HOME_REPEATED = "Sources/Cantrip/HomeRepeatedData.swift"

CONTRACTS = [
    Contract(
        "contract-failover-fail-closed-last-resort",
        "automaticFailover classifies fail-closed and asks for the next backup with the last-resort rule",
        [(RECOVERY, ["func recordFailureInTracker", "failClosed: true",
                     "func automaticFailover(after errorText: String, end stated: TurnEnd? = nil)",
                     "BackendFallback.next(after: failedKind", "excluding: attemptedTargetKeys", "lastResort: true"])],
        (RECOVERY, "lastResort: true", "lastResort: false"),
    ),
    Contract(
        "contract-empty-turn-fails-turn",
        "a finished turn with no text, tool call or output tokens is handled as a failure before it can succeed",
        [("Sources/Cantrip/Session/ChatSessionCouncil.swift",
          ["if let emptyTurn = emptyTurnFailure() {", "handle(.failure(emptyTurn))",
           "finalizeRunningActivities(as: .succeeded)"]),
         (RECOVERY, ["func emptyTurnFailure() -> String?", "guard silent, currentRunOutputTokens == 0"])],
        ("Sources/Cantrip/Session/ChatSessionCouncil.swift", "handle(.failure(emptyTurn))", "_ = emptyTurn"),
    ),
    Contract(
        "contract-individual-quota-rule",
        "isLimitError accepts plan-quota wording beyond the fixed phrase list",
        [(LIMITS, ["phrases.contains { lowered.contains($0) } || saysQuotaReached(lowered)",
                   'lowered.contains("individual quota")', 'duration(after: ["resets in ", "reset in "], in: lowered)'])],
        (LIMITS, " || saysQuotaReached(lowered)", ""),
    ),
    Contract(
        "contract-open-ended-prompt-no-timer",
        "an open-ended question or approval never starts an expiry timer",
        [("Sources/Cantrip/RemoteInput.swift",
          ["func receiveInput(_ request: BackendInputRequest)", "guard request.expires else { return }",
           "inputExpiryTasks[id] = Task"])],
        ("Sources/Cantrip/RemoteInput.swift", "guard request.expires else { return }", ""),
    ),
    Contract(
        "contract-open-tab-prompt-refresh",
        "a pending-input count that differs from what the open tab shows fetches the tab (iOS/Mac Home and web)",
        [(REMOTE_SSE_MODEL, ["reconcileOpenTabInputs(payload, incomingByID: incomingByID)",
                             "private func reconcileOpenTabInputs(",
                             "guard shown != entry.pendingInputCount else { return }", "requestRefresh()"]),
         ("Sources/Cantrip/RemoteControl/RemoteWebApp.swift",
          ["(Number(openTab.pendingInputCount)||0)!==(openCached.pendingInputs||[]).length)refresh()"])],
        (REMOTE_SSE_MODEL, "reconcileOpenTabInputs(payload, incomingByID: incomingByID)", ""),
    ),
    Contract(
        "contract-relay-authorized-backends",
        "the relay accepts a claimed backend from the set the host configured or launched, and a stamp only as itself",
        [("Sources/Cantrip/MCPRelay.swift",
          ["let authorized = state.authorizedBackends", "claimedBackend != stamped.rawValue",
           "authorized.contains(claimed)"]),
         ("Sources/Cantrip/WorkspaceSandbox.swift", ["var authorizedBackends: Set<BackendKind>",
                                                     "launchedBackends.union(backend.map { [$0] } ?? [])"])],
        ("Sources/Cantrip/MCPRelay.swift", "let authorized = state.authorizedBackends",
         "let authorized = Set([state.backend].compactMap { $0 })"),
    ),
    Contract(
        "contract-sse-no-gapped-replay",
        "the ring replays only when it holds everything after the cursor; otherwise the client resyncs",
        [("Sources/Cantrip/RemoteControl/RemoteSSEBroker.swift",
          ["private func catchUpLocked(", 'return .resync(reason: "gap", latestSeq: latest)',
           "let floor = replayFloorBySession[sessionID], floor <= afterSeq",
           'return .resync(reason: "truncated", latestSeq: latest)'])],
        ("Sources/Cantrip/RemoteControl/RemoteSSEBroker.swift",
         "let floor = replayFloorBySession[sessionID], floor <= afterSeq",
         "let floor = replayFloorBySession[sessionID], floor <= latest"),
    ),
    Contract(
        "contract-transcript-recycled-row-reset",
        "a recycled transcript cell drops the previous row's hosting configuration before it is measured",
        [("Clients/CantripIOS/Sources/CantripTranscriptCollectionView.swift",
          ["if !sameItem {", "if boundItemID != nil { contentConfiguration = nil }", "needsLayoutBeforeMeasure = true"])],
        ("Clients/CantripIOS/Sources/CantripTranscriptCollectionView.swift",
         "if boundItemID != nil { contentConfiguration = nil }", ""),
    ),
    Contract(
        "contract-restart-checks-stamp",
        "a restart that would install a staged build checks its verification stamp first, on every path",
        [("Sources/Cantrip/GracefulRestart.swift",
          ["func request(", 'throw GracefulRestartError(409, "A graceful restart is already in progress.")',
           "try VerificationStamp.require(problem: stagedBuildProblem(), override: unverified",
           "let decision = policyDecision(at: now)"]),
         ("Sources/Cantrip/CantripCLI.swift",
          ['case "restart":', "try VerificationStamp.require(", "problem: VerificationStamp.stagedBuildProblem(),",
           "guard Daemon.isInstalled else {"])],
        ("Sources/Cantrip/GracefulRestart.swift",
         "try VerificationStamp.require(problem: stagedBuildProblem(), override: unverified", "_ = (stagedBuildProblem(), unverified"),
    ),
    Contract(
        "contract-maintenance-gates-build",
        "a rebuild or update asked for from a paired device runs the verification gate before it builds",
        [("Sources/Cantrip/RemoteMaintenance.swift",
          ['try await command("/usr/bin/make", ["verify-gate"], showOutput: true)',
           'try await command("/usr/bin/make", ["app"], showOutput: true)'])],
        ("Sources/Cantrip/RemoteMaintenance.swift",
         'try await command("/usr/bin/make", ["verify-gate"], showOutput: true)', ""),
    ),
    Contract(
        "contract-team-message-total-counts-before-trim",
        "every Team room message bumps the running total before the history is trimmed to 120",
        [("Sources/Cantrip/FamiliarTeam.swift",
          ["private func appendMessage(_ msg: FamiliarTeamMessage, toIndex idx: Int)",
           "rooms[idx].messageTotal = (rooms[idx].messageTotal ?? rooms[idx].messages.count) + 1",
           "rooms[idx].messages.append(msg)",
           "rooms[idx].messages.removeFirst("])],
        ("Sources/Cantrip/FamiliarTeam.swift",
         "rooms[idx].messageTotal = (rooms[idx].messageTotal ?? rooms[idx].messages.count) + 1",
         "rooms[idx].messageTotal = rooms[idx].messages.count"),
    ),
    Contract(
        "contract-familiar-chat-returns-after-swipe",
        "a swipe back that finished puts its page back in place once the page is closed, since Familiar's chat stays mounted; "
        "the chat asks for its conversation when it opens without one, and an empty transcript always has a stand-in",
        [("Clients/CantripIOS/Sources/CantripSpaceSwipeBack.swift",
          [".onChange(of: isEnabled) { _, enabled in",
           "guard !enabled else { return }",
           "isFinishing = false",
           "dragOffset = 0"]),
         ("Clients/CantripFamiliar/Sources/FamiliarShell.swift",
          ["FamiliarChatView(store: store, remote: remote)",
           ".cantripSpaceSwipeBack(isEnabled: store.section == .companion && !store.showingVoiceMode) { store.section = nil }"]),
         ("Clients/CantripFamiliar/Sources/FamiliarChatView.swift",
          ["if let standIn {", "standInView(standIn)", "private func chatOpened() {", "store.selectAgent(store.activeAgentID)"])],
        ("Clients/CantripIOS/Sources/CantripSpaceSwipeBack.swift",
         "guard !enabled else { return }",
         "guard !enabled, !isFinishing else { return }"),
    ),
    Contract(
        "contract-call-mascot-follows-the-voice",
        "calls in both apps show the Cantrip mascot, moved by the microphone while listening and the playback while speaking, "
        "and Reduce Motion and Low Power Mode hold it still",
        [("Clients/CantripIOS/Sources/DuplexVoiceMascot.swift",
          ["case .listening: mic", "case .speaking: playback", "case .thinking, .muted, .interrupted: 0",
           "let move = reduceMotion || lowPowerMode ? 0 : level", "CantripMascotView(", "audioLevel: move"]),
         ("Clients/CantripIOS/Sources/DuplexVoiceSharedViews.swift",
          ["mascot(size: 48)", "mascot(size: 150)", "DuplexVoiceMascot(duplex,", "isLocalPrivate: isLocalPrivate"]),
         ("Clients/CantripFamiliar/Sources/FamiliarLiveVoice.swift",
          ["FamiliarVoiceMascot(duplex: duplex, size: reply.isEmpty ? 168 : 104)",
           "DuplexVoiceMascot(duplex,",
           "if showsMascot { FamiliarVoiceMascot(duplex: duplex, size: 48) }",
           "FamiliarVoiceMascot(duplex: duplex, size: 152)"])],
        ("Clients/CantripIOS/Sources/DuplexVoiceMascot.swift",
         "let move = reduceMotion || lowPowerMode ? 0 : level",
         "let move = level"),
    ),
    Contract(
        "contract-familiar-mascot-on-home-and-chat",
        "Familiar's home screen, top bar, chat header, empty chat and pairing screen show the mascot set in Cantrip, "
        "and it draws one still frame while its page is covered",
        [("Clients/CantripFamiliar/Sources/FamiliarMascot.swift",
          ["mood: mood, outfit: outfit", "frameTime: isLive ? nil : 1", "isLocalPrivate: isLocalPrivate"]),
         ("Clients/CantripFamiliar/Sources/FamiliarShell.swift",
          ["FamiliarMascot(remote: remote, size: 32, isLive: false)",
           "FamiliarMascot(remote: remote, size: 64, isLive: !store.showingVoiceMode)",
           "FamiliarMascot(remote: remote, size: 38, isLive: store.isCompanionVisible && !store.showingVoiceMode)"]),
         ("Clients/CantripFamiliar/Sources/FamiliarChatView.swift",
          ["FamiliarCompanionBand(store: store, remote: remote)",
           "FamiliarMascot(remote: remote, size: size, isLive: store.isCompanionVisible && !store.showingVoiceMode)"]),
         ("Clients/CantripFamiliar/Sources/FamiliarRootView.swift", ["FamiliarMascot(mood: .idle, size: 112)"])],
        ("Clients/CantripFamiliar/Sources/FamiliarMascot.swift",
         "frameTime: isLive ? nil : 1",
         "frameTime: nil"),
    ),
    Contract(
        "contract-places-map-fits-its-new-size",
        "a places map frames its pins after it has taken a new size, not while it still has the old one",
        [("Clients/CantripIOS/Sources/CantripCards.swift",
          [".onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }",
           ".task(id: mapSize) {", "Task.sleep(for: .milliseconds(50))) != nil else { return }"])],
        ("Clients/CantripIOS/Sources/CantripCards.swift",
         "action: { mapSize = $0 }",
         "action: { mapSize = $0; fit(pins) }"),
    ),
    Contract(
        "contract-familiar-root-observers-off-body",
        "FamiliarRootView.body hands its change observers to FamiliarRootObservers so its Release arm64 frame stays under the stack audit's 24-alloca limit",
        [("Clients/CantripFamiliar/Sources/FamiliarRootView.swift",
          [".modifier(FamiliarRootObservers(store: store, remote: remote, isTwoPane: isTwoPane))",
           "private struct FamiliarRootObservers: ViewModifier {",
           ".onChange(of: store.section) { _, _ in"])],
        ("Clients/CantripFamiliar/Sources/FamiliarRootView.swift",
         "private struct FamiliarRootObservers: ViewModifier {",
         "private struct FamiliarRootObserversUnused {"),
    ),
    Contract(
        "contract-familiar-delegate-to-cantrip",
        "a Familiar handoff to Cantrip's ID runs in Cantrip Home and reports back like an agent's; any other non-agent target from Familiar stays refused",
        [("Sources/Cantrip/CantripHomeDelegation.swift",
          ["if fromFamiliar, proposal.tabID == manager.homeSession.id {",
           "return dispatchToCantrip(prompt: prompt, summary: proposal.summary, manager: manager, now: now)",
           "Familiar can only delegate to Cantrip or Specialist Agents, not coding project tabs.",
           "isAgent: true, agentIcon: \"sparkles\", originSessionID: ChatSession.familiarID"]),
         ("Sources/Cantrip/Session/ChatSessionHomeDelegation.swift",
          ["|| (isFamiliar && targetID == Self.cantripHomeID)"])],
        ("Sources/Cantrip/CantripHomeDelegation.swift",
         "if fromFamiliar, proposal.tabID == manager.homeSession.id {",
         "if false, fromFamiliar, proposal.tabID == manager.homeSession.id {"),
    ),
    Contract(
        "contract-familiar-coming-up-one-off-home-tasks",
        "Familiar's Coming up lists only one-off Home tasks (not Mac jobs, steps or repeating tasks) and changes them through Home's own cancel and resume, which confirm first",
        [("Clients/CantripFamiliar/Sources/FamiliarStore.swift",
          ['let once = Set(tasks.filter { $0.schedule.kind == .once }.map { "task:\\($0.id.uuidString)" })',
           'return upcoming.filter { $0.kind == "task" && $0.group != .paused && once.contains($0.id) }',
           "await remote.cancelHomeUpcoming(id: item.id)",
           "await remote.resumeHomeUpcoming(id: item.id)"]),
         ("Clients/CantripFamiliar/Sources/FamiliarWeekAhead.swift",
          ["CantripHomeUpcomingRow(item: item"])],
        ("Clients/CantripFamiliar/Sources/FamiliarStore.swift",
         'return upcoming.filter { $0.kind == "task" && $0.group != .paused && once.contains($0.id) }',
         'return upcoming.filter { $0.kind == "task" && $0.group != .paused }'),
    ),
    Contract(
        "contract-familiar-approve-route-passes-edit",
        "the suggestions route hands Familiar's edited prompt to HomeSuggestions.accept and starts the work from the suggestion accept returns",
        [("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift",
          ['case "accept":',
           'let suggestion = try store.accept(id, editedPrompt: json?["prompt"] as? String)',
           "try performSuggestionAction(suggestion, manager: manager, on: connection)"])],
        ("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift",
         'let suggestion = try store.accept(id, editedPrompt: json?["prompt"] as? String)',
         "let suggestion = try store.accept(id)"),
    ),
    Contract(
        "contract-familiar-approve-route-takes-long-edits",
        "the suggestions route takes an approval as long as the longest edited request; the other card actions stay at 4 KB",
        [("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift",
          ['request.body.count <= (parts[5] == "accept" ? HomeSuggestions.maximumAcceptBodyBytes : 4_096)'])],
        ("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift",
         'request.body.count <= (parts[5] == "accept" ? HomeSuggestions.maximumAcceptBodyBytes : 4_096)',
         "request.body.count <= 4_096"),
    ),
    Contract(
        "contract-no-standalone-mac-client",
        "the Mac client project builds only a test host that is never released, and make check refuses text that "
        "offers the retired standalone app",
        [("Clients/CantripGatewayMac/project.yml",
          ['PRODUCT_NAME: "Cantrip Home Test Host"', "SKIP_INSTALL: YES",
           "PRODUCT_NAME: CantripHomeWindow"]),
         ("Scripts/check.py", ["def check_retired_mac_app(", "findings.extend(check_retired_mac_app(root))"])],
        ("Clients/CantripGatewayMac/project.yml", 'PRODUCT_NAME: "Cantrip Home Test Host"',
         'PRODUCT_NAME: "Cantrip Client"'),
    ),
    Contract(
        "contract-familiar-approved-card-keeps-whole-result",
        "an approved card stores the whole reply (up to 8,000 characters) and folds a long one behind Show all",
        [("Clients/CantripFamiliar/Sources/FamiliarApprovals.swift",
          ["static let outcomeCharacters = 8_000",
           "static func folded(_ outcome: String) -> String { firstWords(of: outcome, limit: foldedCharacters) }"]),
         ("Clients/CantripFamiliar/Sources/FamiliarSuggestionsView.swift",
          ["Text(FamiliarLinkedText.attributed(showsWholeOutcome ? outcome : folded))",
           'Button(showsWholeOutcome ? "Show less" : "Show all") { showsWholeOutcome.toggle() }'])],
        ("Clients/CantripFamiliar/Sources/FamiliarApprovals.swift",
         "static let outcomeCharacters = 8_000",
         "static let outcomeCharacters = 600"),
    ),
    Contract(
        "contract-familiar-edit-needs-host-support",
        "Familiar approves an edited prompt in place only when the Mac says it runs edits; otherwise Edit hands the text to the companion",
        [("Clients/CantripFamiliar/Sources/FamiliarSuggestionsView.swift",
          ["if editable && store.supportsEditedApproval {",
           "Task { await store.approveSuggestion(suggestion, editedPrompt: edited) }",
           'Button("Ask companion") {']),
         ("Clients/CantripFamiliar/Sources/FamiliarStore.swift",
          ["supportsEditedApproval = capabilities.supportsEditedApproval == true"])],
        ("Clients/CantripFamiliar/Sources/FamiliarSuggestionsView.swift",
         "if editable && store.supportsEditedApproval {",
         "if editable {"),
    ),
    Contract(
        "contract-log-append-throws",
        "the log is appended with the throwing FileHandle calls, and a failed write is dropped and reported",
        [("Sources/Cantrip/Log.swift",
          ["static func append(_ data: Data, to handle: FileHandle) throws -> UInt64",
           "let end = try handle.seekToEnd()", "try handle.write(contentsOf: data)",
           "let size = try append(data, url)", "} catch {", "dropped += 1", "report(",
           "queue.async {", "writer.write(data)"]),
         ("Sources/Cantrip/CrashRecovery.swift",
          ["static func appendLog(_ message: String)", "try FileAppend.append(data, to: logURL)",
           "Log.reportOutOfBand("])],
        ("Sources/Cantrip/Log.swift", "try handle.write(contentsOf: data)", "handle.write(data)"),
    ),
    Contract(
        "contract-watcher-confirms-engine",
        "the crash watcher and the window app check that the engine came back, and register its agent again when it didn't",
        [("Sources/Cantrip/CrashRecovery.swift",
          ["if marker.headless == true {", "recoverHeadless(exited, marker.bundlePath)"]),
         ("Sources/Cantrip/main.swift",
          ["CrashRecovery.runWatcher(markerPath:",
           "EngineRecovery.run(exited: exited, environment: BackgroundEngine.watcherEnvironment(exited: exited, bundlePath: bundlePath))",
           "if CommandLine.arguments.dropFirst().first == BackgroundEngine.repairArgument {",
           "print(BackgroundEngine.repairRegistration())"]),
         ("Sources/Cantrip/BackgroundEngine.swift",
          ['guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil else {',
           'launchctl(["bootout", target])', "try service.unregister()", "try service.register()"]),
         ("Sources/Cantrip/ClientApp.swift",
          ["engineDownSince = engineDownSince ?? Date()", "startEngineIfDue()", "repairEngineIfDue()",
           "EngineRecovery.appRepairDue(", "BackgroundEngine.repairRegistration()"])],
        ("Sources/Cantrip/CrashRecovery.swift", "recoverHeadless(exited, marker.bundlePath)",
         'appendLog("recovery: headless host exited; its supervisor restarts it")'),
    ),
    Contract(
        "contract-home-search-off-write-connection",
        "Home retrieval reads through the read connection, leaves blob cleanup to the background, and tab lists "
        "read the cached activity time",
        [("Sources/Cantrip/State/HomeFTS5Retrieval.swift",
          ["store.syncHandoffsFTSIfNeeded(requireMaskingReady: true, pruneBlobs: .inBackground)",
           "try? store.database.readQuery(", "FROM memory_fts",
           "try? store.database.readQuery(", "FROM workspace_records_fts f",
           "try? store.database.readQuery(", "FROM handoffs_fts",
           "try? store.database.readQuery(", "FROM messages_fts m",
           "store.database.cachedRowCount(of: table)"]),
         ("Sources/Cantrip/Session/ChatSessionPersistence.swift",
          ["var lastActivityDate: Date? {", "StateStore.shared.cachedSessionUpdatedAt(id)"])],
        ("Sources/Cantrip/State/HomeFTS5Retrieval.swift", "pruneBlobs: .inBackground", "pruneBlobs: .inline"),
    ),
    Contract(
        "contract-log-keeps-one-descriptor",
        "the log writer appends through a kept O_APPEND descriptor that is reopened when the path names another "
        "file, and never truncates",
        [("Sources/Cantrip/Log.swift",
          ["final class KeptLogFile {",
           "if descriptor < 0 || !found || onDisk.st_dev != device || onDisk.st_ino != inode { onDisk = try open(url) }",
           "Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)",
           "let kept = append == nil ? KeptLogFile() : nil"])],
        ("Sources/Cantrip/Log.swift", "O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC", "O_WRONLY | O_TRUNC | O_CREAT | O_CLOEXEC"),
    ),
    Contract(
        "contract-stream-append",
        "the Mac text view appends what a revealed reply adds instead of setting the whole text and measures "
        "with the kept stacks, the iPhone view still sets the whole text, a code fence's text is kept by its "
        "view, and the client and host copies append only after comparing characters and attributes",
        [("Clients/CantripIOS/Sources/CantripRichText.swift",
          ["@State private var memo = CantripCodeMemo()",
           "view.attributedText = text",
           "if !CantripRichText.appendTail(of: text, after: shown, to: view.textStorage) {",
           "view.textStorage?.setAttributedString(text)",
           "CantripTextMeasurer.shared.measure(text, width: width)"]),
         ("Sources/Cantrip/CantripRichText.swift",
          ["if !CantripRichText.appendTail(of: text, after: shown, to: view.textStorage) {",
           "CantripTextMeasurer.shared.measure(text, width: width)"]),
         ("Clients/CantripIOS/Sources/CantripRichTextAppend.swift",
          ["characters.rangeOfComposedCharacterSequence(at: length).location == length",
           "next.attributedSubstring(from: NSRange(location: 0, length: length)).isEqual(to: current)",
           "guard let storage, storage.length == current?.length,"]),
         ("Sources/Cantrip/CantripRichTextAppend.swift",
          ["characters.rangeOfComposedCharacterSequence(at: length).location == length",
           "next.attributedSubstring(from: NSRange(location: 0, length: length)).isEqual(to: current)",
           "guard let storage, storage.length == current?.length,"])],
        ("Clients/CantripIOS/Sources/CantripRichTextAppend.swift",
         "next.attributedSubstring(from: NSRange(location: 0, length: length)).isEqual(to: current)",
         "next.string.hasPrefix(current.string)"),
    ),
    Contract(
        "contract-small-redraw-and-launch-costs",
        "the progress sweep asks for 30 frames a second and none off screen, thumbnails are capped by decoded "
        "size, the Home window sets its background only when it changed, the browser pages are made once with "
        "a tag, and a cold launch decodes saved tabs off the main thread",
        [("Clients/CantripIOS/Sources/CantripCards.swift",
          [".animation(minimumInterval: 1.0 / sweepFramesPerSecond, paused: !onScreen)",
           "TimelineView(Self.sweepSchedule(onScreen: isOnScreen))",
           ".onDisappear { isOnScreen = false }"]),
         ("Clients/CantripIOS/Sources/CantripArtifactThumbnails.swift",
          ["memory.totalCostLimit = memoryBytes",
           "memory.setObject(Entry(thumbnail), forKey: key as NSString, cost: Self.memoryCost(of: thumbnail.image))"]),
         ("Clients/CantripGatewayMac/Sources/Home/MacHomeWindow.swift",
          ["Self.update(view, window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)",
           "settingBackground: view.applied != wanted",
           "if settingBackground { window.backgroundColor = canvasColor }"]),
         ("Sources/Cantrip/RemoteControl/RemoteRouter.swift",
          ["send(page: .webApp, on: connection)", "send(page: .familiar, on: connection)"]),
         ("Sources/Cantrip/RemoteControlServer.swift",
          ["RemoteStaticPage.prepare()", "prepared?.entityTag ?? HTTPEntityTag.tag(for: body)",
           "prepared.map(\\.gzipped) ?? HTTPCompression.gzip(body)"]),
         ("Clients/CantripIOS/Sources/CantripRemote.swift",
          ["takeSavedTab(id) selectedSession = detailCache[id]",
           "for (name, entry) in saved where name == Part.home || name == Part.familiar {",
           "deferSavedTabs(saved.filter { Part.isTab($0.key) }.mapValues(\\.body), pairing: key)"]),
         ("Clients/CantripIOS/Sources/Remote/CantripRemoteModel+Sync.swift",
          ["dropSavedTabs(keeping: publicIDs)", "if let chosenID { takeSavedTab(chosenID) }"])],
        ("Clients/CantripIOS/Sources/CantripRemote.swift",
         "for (name, entry) in saved where name == Part.home || name == Part.familiar {",
         "for (name, entry) in saved where name == Part.home || name == Part.familiar || Part.isTab(name) {"),
    ),
    Contract(
        "contract-tab-list-poll-revalidates",
        "the tab list poll sends its entity tag on the local network too, reuses the decoded list on a 304, "
        "compares only after a write, and keeps sequence-only status changes unpublished",
        [("Clients/CantripIOS/Sources/Remote/CantripRemoteAPI+Sessions.swift",
          ["func sessionListing(holding heldTag: String?) async throws -> CantripSessionListingFetch {",
           "if let heldTag, held.etag == heldTag { return .unchanged }",
           'if let tag = held?.etag { headers["If-None-Match"] = tag }',
           "allowsNotModified: held?.etag != nil",
           "if response.statusCode == 304, let held { return .notModified(held) }"]),
         ("Clients/CantripIOS/Sources/Remote/CantripRemoteModel+Sync.swift",
          ["try await api.sessionListing(holding: inHand?.etag)",
           "listIsCurrent = inHand.comparedAt == sessionsWrites", "if !listIsCurrent {"]),
         ("Clients/CantripIOS/Sources/Remote/CantripRemoteModel+SSE.swift",
          ["case .bookkeeping: keepListBookkeeping { sessions = updated }",
           "change = max(change, .bookkeeping)"]),
         ("Clients/CantripIOS/Sources/CantripRemote.swift",
          ["sessionsWrites &+= 1", "if !keepsListBookkeeping { objectWillChange.send() }"])],
        ("Clients/CantripIOS/Sources/Remote/CantripRemoteAPI+Sessions.swift",
         'if let tag = held?.etag { headers["If-None-Match"] = tag }', ""),
    ),
    Contract(
        "contract-upcoming-reads-off-main",
        "Home's Upcoming route, cantrip schedule and the 15 s timer read ps and launchd through "
        "HomeUpcoming.prepared, and both commands run with a timeout",
        [("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift",
          ["func handleHomeUpcoming(", "upcoming.prepared { list() }", "upcoming.prepared(changing: id) { [self] in",
           "upcoming.prepared { list(message: message) }"]),
         ("Sources/Cantrip/CLIServer.swift",
          ['if verifiedObj["command"] as? String == "schedule" {',
           "HomeUpcoming.shared.prepared(forCLI: verifiedObj) {"]),
         ("Sources/Cantrip/HomeUpcoming.swift",
          ["MainActor.assumeIsolated { self?.timerFired() }",
           "machine.prepared(reads: [], fresh: [.processes], now: now) { [weak self] in self?.tick() }"]),
         ("Sources/Cantrip/MacLaunchJobs.swift",
          ["ProcessRunner.run(executable, arguments, errorOutput: .merge, timeout: timeout, killAfter: 1)"]),
         ("Sources/Cantrip/UpcomingMachineReads.swift",
          ["ProcessRunner.run(executable, arguments, errorOutput: .discard, timeout: timeout, killAfter: 1)",
           "queue.async {"])],
        ("Sources/Cantrip/RemoteControl/RemoteHomeRoutes.swift", "upcoming.prepared { list() }", "list()"),
    ),
    Contract(
        "contract-context-checkpoint-wired-into-turn",
        "the turn's event handler feeds every tool step, text delta, usage and model call as normalized turn events "
        "to the checkpoint engine and, when the backend ends its turn, continues from a checkpoint before the run "
        "can be finished; the context is replaced only after a complete checkpoint and a lease check",
        [("Sources/Cantrip/Session/ChatSessionCouncil.swift",
          ["if contextCheckpoint != nil { noteContextCheckpoint(text: delta) }",
           "turnProfiler?.activity(activity)", "noteContextCheckpoint(activity)",
           "noteContextCheckpoint(usage)",
           "turnProfiler?.context(context)", "noteContextCheckpoint(context)",
           "if let emptyTurn = emptyTurnFailure() {", "if continueAfterContextCheckpoint() { return }",
           "turnProfiler?.backendDone()"]),
         ("Sources/Cantrip/Session/ChatSessionContextCheckpoint.swift",
          ["feedContextCheckpoint(.toolStarted(id: activity.id), capabilities: capabilities)",
           "guard facts.leases.isEmpty else {",
           "ToolResultNotes.shared.post(tab: self.id, note: note)",
           "backend.injectMidTurn(ContextCheckpoint.requestNote(reason))",
           "case .switchSession(let reason, _, let block):",
           "guard facts.leases.isEmpty else {",
           "self.switchContext(at: index, reason: reason, block: block, facts: facts, backend: backend)",
           "backend.reset()",
           "feedContextCheckpoint(.sessionReset, capabilities: backend.turnCapabilities)",
           "previousTurns: completedConversationTurns(upTo: runStart), compactReplay: true"])],
        ("Sources/Cantrip/Session/ChatSessionCouncil.swift", "if continueAfterContextCheckpoint() { return }", ""),
    ),
    Contract(
        "contract-engine-start-off-main",
        "the window app never starts the engine on its own thread: its timer goes through EngineStart, a repair "
        "waits for a start, and the saved error is cleared when an engine appears",
        [("Sources/Cantrip/ClientApp.swift",
          ["private let engineStart = EngineStart()",
           "engineStart.engineAppeared()",
           "guard !repairing, !engineStart.running, let downSince = engineDownSince",
           "private func startEngineIfDue() {", "if repairing || engineStart.running { return }",
           "engineStart.begin { [weak self] outcome in"]),
         ("Sources/Cantrip/EngineStart.swift",
          ["guard !running else { return false }", "queue.async {", "try start()", "outcome = .requested",
           "if case .failed(let message) = outcome { self.saveError(message) }"])],
        ("Sources/Cantrip/ClientApp.swift", "engineStart.begin { [weak self] outcome in",
         "({ (report: (EngineStart.Outcome) -> Void) in try? BackgroundEngine.start(); report(.requested) }) "
         "{ [weak self] outcome in"),
    ),
    Contract(
        "contract-streamed-delta-coalesced",
        "a streamed delta appends through the kept offset, reaches the snapshot hub once per main-queue turn and "
        "sets the status only when it changes",
        [("Sources/Cantrip/ChatSession.swift",
          ["didSet { remoteMessageRevision = UUID() noteRemoteMutation() }",
           "didSet { if statusText != oldValue { noteRemoteMutation() } }"]),
         ("Sources/Cantrip/Session/ChatSessionCouncil.swift",
          ["case .textDelta(var delta):", "deltaStream.coalescing = true", "defer { deltaStream.coalescing = false }",
           "let priorOffset = appendStreamedText(delta, toMessageAt: idx)",
           "if statusText != currentActivity?.title { statusText = currentActivity?.title }",
           "case .thinkingDelta(let delta):", "deltaStream.coalescing = true"]),
         ("Sources/Cantrip/Session/ChatSessionStreamedDeltas.swift",
          ["count += (String(last) + delta).count - 1",
           "if deltaStream.coalescing { RemoteControlServer.noteSessionStreamed(self) } else { "
           "RemoteControlServer.notifySessionMutated(self) }"]),
         ("Sources/Cantrip/RemoteControl/RemoteMVCCSnapshots.swift",
          ["static func noteSessionStreamed(_ session: ChatSession) {",
           "guard !session.isPrivate else { notifySessionMutated(session) return }",
           "server.scheduleMVCCPublish() }"])],
        ("Sources/Cantrip/Session/ChatSessionStreamedDeltas.swift",
         "if deltaStream.coalescing {", "if deltaStream.coalescing, false {"),
    ),
    Contract(
        "contract-transcript-rows-hold-model",
        "views inside transcript rows hold the model without observing it; thread reply counts and the image "
        "gallery's Mac identity reach them as values",
        [("Clients/CantripIOS/Sources/CantripCards.swift",
          ["struct CantripCardStack: View { let cards: [CantripCard] let remote: CantripRemoteModel",
           "struct CantripCardPanel: View { let card: CantripCard let remote: CantripRemoteModel",
           "struct CantripCardBlockView: View { let block: CantripCard.Block let isFirst: Bool "
           "let remote: CantripRemoteModel"]),
         ("Clients/CantripIOS/Sources/ChatImages.swift",
          ["struct ChatImageGallery: View { let images: [ChatMessageImage] let remote: CantripRemoteModel",
           "CantripPublishedValue(remote.$usageIdentity, initial: remote.usageIdentity)"]),
         ("Clients/CantripIOS/Sources/Chat/ChatTurnViews.swift",
          ["TurnThreadReplies(remote: remote, message: message, sessionID: sessionID, count: threadReplyCount)",
           "ChatImageGallery(images: images, remote: remote)",
           "struct TurnThreadReplies: View { let remote: CantripRemoteModel"]),
         ("Clients/CantripIOS/Sources/CantripPublishedValue.swift",
          ["guard let self, self.value != next else { return }"])],
        ("Clients/CantripIOS/Sources/CantripCards.swift",
         "struct CantripCardStack: View {\n    let cards: [CantripCard]\n    let remote: CantripRemoteModel",
         "struct CantripCardStack: View {\n    let cards: [CantripCard]\n    @ObservedObject var remote: CantripRemoteModel"),
    ),
    Contract(
        "contract-transcript-index-checked-per-read",
        "the per-turn message lookup reads an index that is checked against the live transcript on every read, "
        "prefers the detail cache and is rebuilt when the handoff filter changes",
        [("Clients/CantripIOS/Sources/Chat/ChatTranscriptCaches.swift",
          ["mine.baseAddress == theirs.baseAddress",
           "if let index, index.inputs == inputs, index.snapshot.holds(transcript) {",
           "byTurn[id] = CantripHandoffCards.visible(message, reported: reported)",
           "if let derivations, derivations.snapshot.holds(transcript) { return derivations.value }"]),
         ("Clients/CantripIOS/Sources/Chat/ChatViewModel.swift",
          ["var remoteMessageIDs: [String: UUID] = [:] { didSet { transcriptLookupInputs &+= 1 } }",
           "var reportedHandoffIDs: Set<String> = [] { didSet { transcriptLookupInputs &+= 1 } }",
           "func remoteMessage(for turnID: UUID) -> CantripRemoteMessage? {",
           "remote.selectedSessionID.flatMap { remote.detailCache[$0] } ?? remote.selectedSession",
           "return transcriptCaches.message(for: turnID, in: transcript, messageIDs: remoteMessageIDs,"])],
        ("Clients/CantripIOS/Sources/Chat/ChatTranscriptCaches.swift",
         "index.inputs == inputs, index.snapshot.holds(transcript)", "index.inputs == inputs"),
    ),
    Contract(
        "contract-transcript-island-around-builders",
        "both chat views build their transcript inside an equatable island keyed on the values it shows, so "
        "composer state does not rebuild it",
        [("Clients/CantripIOS/Sources/Chat/ChatTranscriptIsland.swift",
          ["lhs.inputs == rhs.inputs && lhs.remote === rhs.remote && lhs.vm === rhs.vm"]),
         ("Clients/CantripIOS/Sources/ChatView.swift",
          ["ChatTranscriptIsland(remote: remote, vm: vm, inputs: transcriptInputs) { transcriptList } .equatable()",
           "var transcriptInputs: TranscriptInputs {"]),
         ("Clients/CantripGatewayMac/Sources/Home/MacHomeChatView.swift",
          ["ChatTranscriptIsland(remote: remote, vm: vm, inputs: transcriptInputs) { transcript } .equatable()",
           "private var transcriptInputs: TranscriptInputs {"])],
        ("Clients/CantripGatewayMac/Sources/Home/MacHomeChatView.swift",
         "{ transcript }\n                .equatable()", "{ transcript }"),
    ),
    Contract(
        "contract-back-swipe-held-not-observed",
        "ChatView holds the back-swipe transition without observing it; the swipe modifier is the one observer",
        [("Clients/CantripIOS/Sources/ChatView.swift",
          ["@State var backTransition = CantripTabBackTransition()", ".cantripTabBackSwipe( backTransition,"]),
         ("Clients/CantripIOS/Sources/CantripTabBackTransition.swift",
          ["private struct CantripTabBackSwipe: ViewModifier {",
           "@ObservedObject var transition: CantripTabBackTransition"])],
        ("Clients/CantripIOS/Sources/ChatView.swift",
         "@State var backTransition = CantripTabBackTransition()",
         "@StateObject var backTransition = CantripTabBackTransition()"),
    ),
    Contract(
        "contract-sidebar-rows-cheap-per-pass",
        "tab lists reuse their date formatters, work out the shown order once per pass and redraw a row only "
        "when what it shows changes",
        [("Clients/CantripIOS/Sources/Remote/CantripRemoteModels.swift",
          ["static func formatWaitDeadline(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {",
           "CantripSharedFormatters.shared.waitDeadline("]),
         ("Clients/CantripIOS/Sources/CantripHomeDrawer.swift",
          ["return CantripSharedFormatters.shared.spokenRelative(date, to: now)"]),
         ("Clients/CantripIOS/Sources/CantripDuoSidebar.swift",
          ["let moves = CantripTabMoveTargets(tabOrder)",
           "CantripDuoSidebarTabLabel(content: content, selected: selected) .equatable()",
           "if canMove(session), let neighbours = moves[session.id] {"]),
         ("Clients/CantripIOS/Sources/CantripTabDrawer.swift",
          ["let moves = onMove == nil ? CantripTabMoveTargets.none : CantripTabMoveTargets(displayOrder)",
           "if canMove(session), let neighbours = moves[session.id] {"]),
         ("Clients/CantripGatewayMac/Sources/Home/MacHomeSidebar.swift",
          ["MacHomeTabRow(session: session, isSelected: session.id == selectedTabID) .equatable()",
           "struct MacHomeTabRow: View, Equatable {", "let content: CantripTabRowContent"])],
        ("Clients/CantripGatewayMac/Sources/Home/MacHomeSidebar.swift",
         "isSelected: session.id == selectedTabID)\n                .equatable()",
         "isSelected: session.id == selectedTabID)"),
    ),
    Contract(
        "contract-tab-model-revision-checked-and-guarded",
        "cantrip tab model saves through the revision-checked updateModelSettings, refuses unverified callers, "
        "and a same-selection re-save keeps an inherited pin inherited",
        [("Sources/Cantrip/TabModelControl.swift",
          ["let target = try resolveTab(reference: tabReference, from: callerID, manager: manager)",
           "let current = revision ?? target.modelSettingsRevision",
           "try target.updateModelSettings(selection, revision: current, backend: backendChange)"]),
         ("Sources/Cantrip/TabInsight.swift",
          ['guard request["_verifiedCaller"] as? String != "unverified" else {']),
         ("Sources/Cantrip/SessionModelSettings.swift",
          ["private enum CodingKeys: String, CodingKey { case model, effort, contextTier }",
           "guard revision == modelSettingsRevision else {",
           "saved?.inherited = current?.inherited == true && unchanged ? true : nil"])],
        ("Sources/Cantrip/SessionModelSettings.swift",
         "saved?.inherited = current?.inherited == true && unchanged ? true : nil",
         "saved?.inherited = nil"),
    ),
    Contract(
        "contract-smart-tier-inherited-pin-not-owner-pin",
        "an inherited model pin is not an owner's pin, child tabs copy pins as inherited, and smart routing "
        "runs before the backup chain without skipping automated turns",
        [("Sources/Cantrip/SessionModelSettings.swift",
          ["var inherited: Bool? = nil",
           "!model.isEmpty && ModelTier(model: model) == nil && inherited != true"]),
         ("Sources/Cantrip/ChildTabCoordinator.swift",
          ["try? child.saveModelSelection(Self.inheritedModelSelection(parent.tabMetadata.modelSettings(for: kind)), for: kind)",
           "guard selection.inherited != true else { return nil }", "selection.inherited = true"]),
         ("Sources/Cantrip/Session/ChatSessionPersistence.swift",
          ["guard !hasBackup, !isResume, !councilMode,",
           "let ownerPinned = explicitTabSelection?.isOwnerPinnedModel ?? false",
           "hasExplicitConcreteTabModel: ownerPinned,"]),
         ("Sources/Cantrip/ChatSession.swift",
          ["var smartDecision = prepareSmartTierRouting(",
           "let resolvedOwnModel"])],
        ("Sources/Cantrip/SessionModelSettings.swift",
         "!model.isEmpty && ModelTier(model: model) == nil && inherited != true",
         "!model.isEmpty && ModelTier(model: model) == nil"),
    ),
    Contract(
        "contract-home-run-blob-prune-deferred",
        "deleting a session (as retiring a Home run does) queues the unreferenced-blob cleanup instead of "
        "running it on the caller's thread, and a session event's blob is stored inside the transaction "
        "that references it",
        [("Sources/Cantrip/State/StateStore.swift",
          ["noteSessionRowDeleted(sessionID)", "pruneBlobsInBackground()",
           "try database.inTransaction {",
           "let encoded = try database.encodePayload(redactedPayload, mimeType: \"application/json\")",
           "INSERT OR REPLACE INTO session_events("])],
        ("Sources/Cantrip/State/StateStore.swift",
         "        pruneBlobsInBackground()\n    }\n",
         "        _ = try? database.pruneUnreferencedBlobs()\n    }\n"),
    ),
    Contract(
        "contract-transcript-saves-off-main",
        "persistTranscript hands its database work to the ordered background queue, message reads and the exit drain wait for it, and no thread queries the database while holding seqLock",
        [("Sources/Cantrip/Session/ChatSessionPersistence.swift", ["StateStore.shared.saveTranscriptInBackground(id) { [weak self] store in"]),
         ("Sources/Cantrip/State/StateStore+TranscriptSaves.swift", ["guard !isCurrent else { return }", "guard !database.ownsOpenTransaction() else { return }"]),
         ("Sources/Cantrip/State/StateStore.swift", ["loadSeqCounter(for: sessionID) return seqLock.withLock { seqCounters[sessionID] ?? 0 }", "func flushAllStreamedText() { waitForTranscriptSaves()"]),
         ("Sources/Cantrip/HostServices.swift", ["StateStore.shared.waitForTranscriptSaves() CrashRecovery.markCleanExit()"])],
        ("Sources/Cantrip/HostServices.swift", "        StateStore.shared.waitForTranscriptSaves()\n",
         ""),
    ),
    Contract(
        "contract-cli-saved-tabs-off-main",
        "the CLI server prepares a request before answering it, and the preparation reads saved tabs on its own queue",
        [("Sources/Cantrip/HostServices.swift", ["CLIServer.shared.controlPreparer = { control.prepare($0, then: $1) }"]),
         ("Sources/Cantrip/CLIServer.swift", ["if let prepare = self.controlPreparer { prepare(verifiedObj, answer) } else { answer() }"]),
         ("Sources/Cantrip/HostControl.swift", ["Self.savedTabsQueue.async { let saved = TabInsight.SavedTabs.read(need, open: open)"])],
        ("Sources/Cantrip/HostServices.swift", "        CLIServer.shared.controlPreparer = { control.prepare($0, then: $1) }\n",
         ""),
    ),
    Contract(
        "contract-main-stall-says-why-unsampled",
        "a stall that gets no sample logs why: the hourly limit, earlier samples still being written, or a sample that failed",
        [("Sources/Cantrip/MainThreadWatch.swift", ["guard sampleTimes.count < limits.samplesPerHour else { return .stallStarted(.hourlyLimit) }", "main-stall: start sample=skipped reason=", "main-stall: sample=failed reason=", "sample=missed reason="])],
        ("Sources/Cantrip/MainThreadWatch.swift", "sample=skipped reason=",
         "sample=none "),
    ),
    Contract(
        "contract-gates-approval-is-the-owners",
        "a merge asks for approval only of the version committed on its target branch, only the host raises the card, and the CLI refuses tabs, agents and hooks before it approves",
        [("Sources/Cantrip/GatesApproval.swift", ["!trustStore.isTrusted(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)", "committed(loaded.repoRoot, commit)?.sha256 == loaded.sha256 else { return nil }"]),
         ("Sources/Cantrip/ActionBroker.swift", ["guard proposal.kind != .gatesTrust || fromHost else {"]),
         ("Sources/Cantrip/TieredGatesCLI.swift", ["if let refusal = GatesApproval.consoleRefusal() { throw Failure(message: refusal, code: 2) }", "try engine.trustStore.trust("])],
        ("Sources/Cantrip/GatesApproval.swift", "committed(loaded.repoRoot, commit)?.sha256 == loaded.sha256 else",
         "true else"),
    ),
    Contract(
        "contract-gate-busy-limit",
        "a light gate's limit is stretched by the Mac's load before it starts, and only a timeout, only in the light lane and only on a busy Mac puts it off",
        [("Sources/Cantrip/TieredGates+Scheduling.swift", ["let limited = GateBusyLimit.stretched(gate, loadPerCore: load)", "let raw = executeCommandGate(limited,", "} else if raw.timedOut, outcome.status == .failed, lane == .light, GateBusyLimit.isBusy(max(load, loadPerCore())),"])],
        ("Sources/Cantrip/TieredGates+Scheduling.swift", "let raw = executeCommandGate(limited,", "let raw = executeCommandGate(gate,"),
    ),
    Contract(
        "contract-action-card-dialog-off-main",
        "the Mac's approval dialog has one caller, which runs it on a background queue, and the route opens it only for confirm: mac",
        [("Sources/Cantrip/ActionBroker.swift", ["DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: prompt(card)) }", "var presencePrompt: @Sendable (ActionBrokerCard) -> Bool = ActionBroker.defaultMacPresencePrompt"]),
         ("Sources/Cantrip/RemoteControl/RemoteActionBrokerRoutes.swift", ['} else if body["confirm"] as? String == "mac" {', '"code": "needs-proof"'])],
        ("Sources/Cantrip/ActionBroker.swift", "DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: prompt(card)) }",
         "done.resume(returning: prompt(card))"),
    ),
    Contract(
        "contract-windows-test-hosts-skip-tailscale",
        "the Windows test hosts are given a Tailscale answer instead of asking this computer's, and the settings test checks that it was used",
        [("Clients/CantripGatewayMac/windows/src/main/host/server.ts", ["void (this.options.detectTailscale ?? detectTailscaleDNSName)().then("]),
         ("Clients/CantripGatewayMac/windows/tests/clusterHosts.ts", ["detectTailscale: async () => {"]),
         ("Clients/CantripGatewayMac/windows/tests/single-device-settings-parity.test.ts", ["expect(host.tailscaleAsked).toBe(1);"])],
        ("Clients/CantripGatewayMac/windows/src/main/host/server.ts", "(this.options.detectTailscale ?? detectTailscaleDNSName)()", "detectTailscaleDNSName()"),
    ),
    Contract(
        "contract-windows-hook-test-no-clock",
        "the Windows client's agy hook test gets its six answers from the installed helper inside the test process, and its one real process start has no time limit; the hook engine test and the checkpointed turns, which start several real processes in a row, end by each step's own limit",
        [("Clients/CantripGatewayMac/windows/tests/host-policy-hooks.test.ts", ["compileFunction(readFileSync(helperPath, \"utf8\")", "and hard policy precedence\", { timeout: 0 }, async () => {", "const runHelper = (env: Record<string, string>, payload: unknown) => runHelperHere(installed.helperPath, env, payload);", "{ timeout: 0 }, async () => {"]),
         ("Clients/CantripGatewayMac/windows/tests/checkpoint-host.test.ts", ["const ENDS_WITH_ITS_STEPS = { timeout: 0 };", "each new segment is a new session\", ENDS_WITH_ITS_STEPS, async", "each new segment is a new thread\", ENDS_WITH_ITS_STEPS, async", "when checkpoints are off\", ENDS_WITH_ITS_STEPS, async"])],
        ("Clients/CantripGatewayMac/windows/tests/host-policy-hooks.test.ts", "=> runHelperHere(installed.helperPath, env, payload);",
         "=> startHelper(installed.helperPath, env, payload);"),
    ),
    Contract(
        "contract-cleanup-asks-who-uses-package-clones",
        "before the cleanup removes a checkout's SwiftPM folder it asks whether a gate snapshot or another checkout uses it, and a cloned folder is made to use its own files",
        [("Sources/Cantrip/BuildCaches.swift",
          ["if candidate.isPackageClones { repairPackageClones(at: target) }",
           "let user = packageClonesUser(found.url, in: repository, snapshots: snapshots,",
           "category: .checkoutBuildOutput)"]),
         ("Sources/Cantrip/TieredGates+Scheduling.swift",
          ["return restorePackages(slot: slotURL, checkouts: [sourceRoot] + others, log: log)",
           "let package = GateSnapshotPool.missingPackage("])],
        ("Sources/Cantrip/BuildCaches.swift",
         "let user = packageClonesUser(found.url, in: repository, snapshots: snapshots,",
         "let user = nil as URL?,"),
    ),
    Contract(
        "contract-storage-upkeep-xcrun-off-main",
        "making a storage-upkeep configuration runs no command: the cleanup asks for simctl itself, each time",
        [("Sources/Cantrip/StorageUpkeep.swift",
          ["static var findSimctl: () -> Bool = {",
           "simulators: simulators, hasSimulatorTools: { StorageUpkeep.findSimctl() },",
           "if let options = c.simulators, c.hasSimulatorTools() {"])],
        ("Sources/Cantrip/StorageUpkeep.swift",
         "                simulators: simulators,\n",
         "                simulators: StorageUpkeep.findSimctl() ? simulators : nil,\n"),
    ),
    Contract(
        "contract-remote-snapshot-home-list-off-main",
        "a snapshot publish encodes no Home task list itself: RemoteHomeTasksPublisher reuses the encoded lists or "
        "encodes them on its queue, and sends homeRevisions only with a snapshot that has the list",
        [("Sources/Cantrip/RemoteControl/RemoteHomeTasksPublisher.swift",
          ["hub.publish { snapshot($0, ready.encoded, homeRevisionsJSON) } tick(homeRevisionsJSON)",
           "hub.publish { snapshot($0, nil, previous) } held = (key, homeRevisionsJSON) if running == key {",
           "queue.async { [self] in",
           "hub.installHomeTasks(encoded, for: key, homeRevisionsJSON: held.homeRevisionsJSON) { self.held = nil "
           "tick(held.homeRevisionsJSON) }"]),
         ("Sources/Cantrip/RemoteControl/RemoteMVCCSnapshots.swift",
          ["guard !s.homeTasksInvalidated, var next = s.snapshot,", "homeTasksPublisher.publish("])],
        ("Sources/Cantrip/RemoteControl/RemoteHomeTasksPublisher.swift",
         "            held = (key, homeRevisionsJSON)\n",
         "            held = (key, homeRevisionsJSON)\n            tick(homeRevisionsJSON)\n"),
    ),
    Contract(
        "contract-home-prefix-test-starts-empty",
        "the Home prefix test saves a leftover Home transcript, sees the new session restore it, and empties "
        "it before its first turn",
        [(HOME_PREFIX_TEST,
          ["func testHomeStaticPrefixStabilityCompactionAndPromptUsageTelemetry()",
           "try StateStore.shared.saveMessages(sessionID: ChatSession.cantripHomeID, messages: [",
           "let home = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: backend)",
           "home.messages = [] home.stateStoreOverride = store",
           'home.submit("Check the Metal shader cache tuning for Studio builds")',
           "XCTAssertEqual(userMessages.count, 2,"])],
        (HOME_PREFIX_TEST, "        home.messages = []\n        home.stateStoreOverride = store",
         "        home.stateStoreOverride = store"),
    ),
    Contract(
        "contract-deploy-holds-keep-installs-away",
        "a deploy hold starts the update watcher's idle count again, refuses restart --now, and keeps a staged "
        "build staged at launch",
        [(HEADLESS, ["busyWork > 0 || deploy != .clear ? 0 : checks + 1"]),
         (RESTART, ["if mode == .now, !deployHolders.isEmpty {", "if !deployHoldDescriptions().isEmpty { return false }"]),
         (PENDING_UPDATE, ["if let hold = heldAtLaunch(app: app, hold: launchHold) {"])],
        (HEADLESS, "busyWork > 0 || deploy != .clear ? 0 : checks + 1", "busyWork > 0 ? 0 : checks + 1"),
    ),
    Contract(
        "contract-done-when-reads-outcome-block",
        "the Done when input looks for the closing Outcome block in the whole reply, not only in its last characters",
        [("Sources/Cantrip/CantripHomeDoneWhen.swift", ["let block = outcomeBlock(in: reply)"])],
        ("Sources/Cantrip/CantripHomeDoneWhen.swift",
         "let block = outcomeBlock(in: reply)",
         "let block = outcomeBlock(in: String(reply[cut...]))"),
    ),
    Contract(
        "contract-done-when-cards-survive-restart",
        "a restart restores Home's messages back to its cards still to be re-checked, not only the last few",
        [("Sources/Cantrip/Session/ChatSessionPersistence.swift", ["limit: isCantripHome ? CantripHomeDoneWhen.restoredMessageLimit : Self.restoredMessageCount"])],
        ("Sources/Cantrip/Session/ChatSessionPersistence.swift",
         "limit: isCantripHome ? CantripHomeDoneWhen.restoredMessageLimit : Self.restoredMessageCount",
         "limit: Self.restoredMessageCount"),
    ),
    Contract(
        "contract-done-when-input-keeps-slashes",
        "the Done when input is written without escaped slashes, so a copied quote matches the reply",
        [("Sources/Cantrip/CantripHomeDoneWhen.swift", ["encoder.outputFormatting = .withoutEscapingSlashes"])],
        ("Sources/Cantrip/CantripHomeDoneWhen.swift",
         "encoder.outputFormatting = .withoutEscapingSlashes",
         "encoder.outputFormatting = []"),
    ),
    Contract(
        "contract-done-when-asks-again-once",
        "a refused Done when verdict is asked for again at most once per check, and only a refused one",
        [("Sources/Cantrip/CantripHomeDoneWhen.swift",
          ["guard !asked, let again = retry(input, after: error, answer: answer) else { return nil }", "asked = true"]),
         ("Sources/Cantrip/CantripHomeDoneWhenEvidence.swift",
          ["guard case MessageRoutingError.rejected = error, let verdict = try? Verdict.parse(answer) else { return nil }"])],
        ("Sources/Cantrip/CantripHomeDoneWhen.swift", "guard !asked, let again", "guard let again"),
    ),
    Contract(
        "contract-done-when-check-failure-is-not-unproven-work",
        "a Done when check that failed is saved as checkFailed and gives the work no acceptance of its own",
        [("Sources/Cantrip/CantripHomeDelegation.swift", ["checkFailed ? CantripHomeDoneWhen.checkFailedState"]),
         ("Sources/Cantrip/HarnessHandoff.swift",
          ["if checkFailed { return evidence.isEmpty ? nil : .partiallyVerified }"])],
        ("Sources/Cantrip/HarnessHandoff.swift", "evidence.isEmpty ? nil : .partiallyVerified }",
         "evidence.isEmpty ? .unverified : .partiallyVerified }"),
    ),
    Contract(
        "contract-release-train-blames-and-holds",
        "the train installs only on a clear readiness, finds a failing child by halving and tests the target "
        "itself before blaming the first child, needs trust, and doesn't re-run a returned child's unchanged branch",
        [(TRAIN, ["while bad - good > 1 {", "if bad == 1, fails(0) {",
                  "case .held(let holds): return .waitingForHold(holds)"]),
         (TRAIN_TABS, ["guard departure.trust.isTrusted(repoRoot: repo, configSHA256: loaded.sha256) else {",
                       "if car.quiet, record.heldSignature == returnSignature(tip: tip) {"])],
        (TRAIN, "            while bad - good > 1 {", "            while false {"),
    ),
    Contract(
        "contract-wait-holds-only-dependent-work",
        "on a wait-parked tab a dependsOn handoff gets a queue plan naming the wait and an independent one a "
        "child-tab plan, and auto-fork plans the waiting tab's queue first",
        [(WAIT_QUEUE, ["if text.contains(\"\\n\\n\" + CantripHomeHandoffBrief.dependsOnLabel) {",
                       "plan?.explained(reason, kind: .queue)",
                       "guard CantripHomeHandoffBrief.isIndependentHandoff(text), !waitPlanned.contains(item.id) else { continue }",
                       "plan.explained(Self.independentOfWaitReason, kind: .fork)"]),
         ("Sources/Cantrip/ChildTabCoordinator.swift", ["planQueueOfWaitingParent(parent)"])],
        (WAIT_QUEUE, "plan.explained(Self.independentOfWaitReason, kind: .fork)",
         "plan.explained(Self.independentOfWaitReason, kind: .queue)"),
    ),
    Contract(
        "contract-wait-hold-has-a-limit",
        "Upcoming's check offers every tab the work its waits held past the limit; work that depends on a running "
        "wait, or on something that can't be checked, has no limit",
        [("Sources/Cantrip/HomeUpcoming.swift",
          ["for session in manager?.sessions ?? [] { session.takeWorkPastWaitHold() }"]),
         (WAIT_BOUND, ["if running.contains(where: { names(need, $0.id, $0.title) }) { return .open }",
                       "case .open: return nil"]),
         (RECOVERY, ["if !waits.isEmpty, let item = nextPastWaitHold() {"])],
        (WAIT_BOUND, "        case .open: return nil\n",
         "        case .open: return queuedAt.addingTimeInterval(Self.waitHoldLimit)\n"),
    ),
    Contract(
        "contract-closed-tab-rehomes-upcoming",
        "closing a tab hands its scheduled steps and waits on before the tab leaves the list, and a wait that moved "
        "doesn't hold its new owner's queue",
        [("Sources/Cantrip/SessionManager.swift",
          ["session.upcomingSource.rehome(tab: session.id,", "sessions.remove(at: index)"]),
         ("Sources/Cantrip/HomeUpcoming.swift", ["$0.tabID == tabID && $0.movedFrom == nil"])],
        ("Sources/Cantrip/HomeUpcoming.swift", "$0.tabID == tabID && $0.movedFrom == nil", "$0.tabID == tabID"),
    ),
    Contract(
        "contract-two-device-sleep-between-steps",
        "the test of a device that falls asleep stops it only when all the steps it may do are done and copied, never "
        "while it asks for the next one",
        [("Tests/ClusterHostTests/ClusterTwoDevicesXCTests.swift",
          ["self.lines(workdir).count == 4 && self.ship(id)?.running == true }\n        Self.shared!.sleep()"])],
        ("Tests/ClusterHostTests/ClusterTwoDevicesXCTests.swift", "self.lines(workdir).count == 4 &&",
         "self.lines(workdir).count >= 2 &&"),
    ),
    Contract(
        "contract-tests-ignore-earlier-tests-tabs",
        "tests that count what Home was told, or what holds a restart, start without the conversations and tabs that "
        "earlier tests of the same process saved",
        [("Tests/ClusterHostTests/ClusterTabRulesXCTests.swift", ["made.workdir = folder.path\n            made.messages = []"]),
         ("Tests/DuplexVoiceTests/DeployHoldXCTests.swift", ["let manager = SessionManager()\n        manager.sessions = []"])],
        ("Tests/ClusterHostTests/ClusterTabRulesXCTests.swift", "made.messages = []", ""),
    ),
    Contract(
        "contract-ci-two-device-job",
        "the tests with a second device in a process of its own have a CI job of their own: what the host job skips "
        "is exactly what that job runs, from one list",
        [(".github/workflows/ci.yml",
          ["ClusterTwoDevices|ClusterServicesTwoDevices|ClusterUpgradeRollout",
           'swift test --skip "$TWO_DEVICE_SUITES"', 'swift test --filter "$TWO_DEVICE_SUITES"'])],
        (".github/workflows/ci.yml", 'swift test --filter "$TWO_DEVICE_SUITES"', "swift --version"),
    ),
    Contract(
        "contract-child-tab-keeps-open-for-waits",
        "a child tab whose turn ended is checked for open waits before it counts as finished, a wait counts until its "
        "end was delivered, and Upcoming's 15 s check looks at parked children again",
        [("Sources/Cantrip/ChildTabCoordinator.swift",
          ["let waiting = openWaitNote(child)", "record.state = status == \"succeeded\" ? .finished"]),
         ("Sources/Cantrip/HomeUpcoming.swift",
          ["manager?.childTabs?.recheckParkedChildren()", "records.waits.contains { $0.tabID == tab }"])],
        ("Sources/Cantrip/HomeUpcoming.swift", "records.waits.contains { $0.tabID == tab }",
         "records.waits.contains { $0.tabID == tab && Self.isRunning($0) }"),
    ),
    Contract(
        "contract-child-tab-keeps-open-for-handoff",
        "a child tab with nothing to merge closes only without a reason to stay open, a handoff that isn't confirmed "
        "is one, and Home's handoff changes are looked at so that a met one lets it close",
        [("Sources/Cantrip/ChildTabKeepOpen.swift",
          ["if isActive { return true }", "doneWhenState == .notMet || doneWhenState == .unchecked",
           "record.state = record.keepOpen == nil ? .noChanges : .finished"]),
         ("Sources/Cantrip/CantripHomeDelegation.swift", ["manager.childTabs?.handoffsChanged()"])],
        ("Sources/Cantrip/ChildTabKeepOpen.swift", "record.state = record.keepOpen == nil ? .noChanges : .finished",
         "record.state = .noChanges"),
    ),
    Contract(
        "contract-done-when-approval-is-typed",
        "a Done when verdict that relies on an approval is refused unless the user typed it, and only messages marked "
        "as typed count",
        [("Sources/Cantrip/CantripHomeDoneWhen.swift",
          ["if let refused = CantripHomeDoneWhen.refusedApproval(verdict, input: input) { return refused }"]),
         ("Sources/Cantrip/CantripHomeDoneWhenOwner.swift",
          ["message.typedByUser == true, ", "guard relies, !typed else { return nil }"])],
        ("Sources/Cantrip/CantripHomeDoneWhenOwner.swift", "message.typedByUser == true, ", ""),
    ),
    Contract(
        "contract-done-when-local-grader-is-local",
        "the local Done when grader refuses a server that isn't the user's own, and cloud models, before any request",
        [("Sources/Cantrip/CantripHomeDoneWhenLocal.swift",
          ["guard PrivacyHostCheck.problem(with: baseURL) == nil else {",
           "guard !PrivateLocalConfiguration.isCloudModel(model) else {",
           "return (baseURL, model)", "let local = try localGrader()"])],
        ("Sources/Cantrip/CantripHomeDoneWhenLocal.swift",
         "guard PrivacyHostCheck.problem(with: baseURL) == nil else {", "guard !baseURL.isEmpty else {"),
    ),
    Contract(
        "contract-landing-recheck-verified-by-git",
        "a child tab's landing is taken from git (its merge commit on the remote branch), not from its record, and "
        "Home's refresh looks for it",
        [(LANDING, ["guard ChildTabGit.isAncestor(repo, tip, of: target.trackingRef) else { return nil }",
                    "self.applyRecheck(id, through: UUID(), verdict: verdict)"]),
         ("Sources/Cantrip/CantripHomeDelegation.swift", ["refreshLandingRechecks(handoffs, now: now)"])],
        (LANDING, "            guard ChildTabGit.isAncestor(repo, tip, of: target.trackingRef) else { return nil }\n", ""),
    ),
    Contract(
        "contract-voice-food-cannot-order",
        "a voice call itself runs only the Uber Eats search, menu, add-to-cart and cart tools; ordering goes to Cantrip",
        [(VOICE_FOOD, ['var tool: String { switch self { case .search: "uber_eats_search" case .menu: "uber_eats_menu" '
                       'case .add: "uber_eats_add_to_cart" case .cart: "uber_eats_cart" } }'])],
        (VOICE_FOOD, 'case .cart: "uber_eats_cart"', 'case .cart: "uber_eats_place_order"'),
    ),
    Contract(
        "contract-said-place-reaches-delegated-work",
        "the place said in a voice call goes with the brain's turn and with work handed over, to Cantrip or to Familiar's chat",
        [(VOICE_GATEWAY, ["whereabouts.hear(utterance)", "if let note = whereabouts.note { contextualized +=",
                          "let place = whereabouts.note.map",
                          "familiarBackground(recentVoiceTurns: recentVoiceOnlyTurnsLocked()) + place",
                          "+ place, kind: kind)"])],
        (VOICE_GATEWAY, "+ place, kind: kind)", ", kind: kind)"),
    ),
    Contract(
        "contract-familiar-call-work-stays-in-familiar",
        "work from a Familiar call goes to Familiar's own chat unless the user names Cantrip Home",
        [(VOICE_GATEWAY, ['switch delegationKind { case "watch": .watch case "familiar": .familiar default: .cantrip }'])],
        (VOICE_GATEWAY, '        case "familiar": .familiar\n', ""),
    ),
    Contract(
        "contract-call-answers-stay-out-of-private-chats",
        "an answer handed back during a call goes on screen before it's announced and into Familiar's chat, never to or from a private one",
        [(VOICE_GATEWAY, ["announcementHasDisplay = showAnswerLocked(announcement.callID)"]),
         ("Sources/Cantrip/VoiceDisplay/FamiliarCallAnswers.swift",
          ["![source, familiar].contains(where: { $0.isPrivate || $0.isLocalPrivate }) else { return false }"])],
        ("Sources/Cantrip/VoiceDisplay/FamiliarCallAnswers.swift",
         ", ![source, familiar].contains(where: { $0.isPrivate || $0.isLocalPrivate })", ""),
    ),
    Contract(
        "contract-voice-displays-asked-for",
        "displays go only to a client that says it draws them, and never to the Watch",
        [(VOICE_GATEWAY, ['if delegationKind != "watch", (obj["displays"] as? Int ?? 0) > 0 {',
                          "displays = VoiceDisplaySession()"])],
        (VOICE_GATEWAY, 'if delegationKind != "watch", (obj["displays"] as? Int ?? 0) > 0 {', "if true {"),
    ),
    Contract(
        "contract-premerge-test-pauses-retries",
        "the pre-merge check test stops the retry ticks, and waits for a running one, before it commits in a held "
        "child's checkout",
        [(BUSY_MERGE_TEST, ["await coordinator.waitingRetry?.value",
                            "while coordinator.mergingChild != nil { await coordinator.mergeTask?.value }",
                            'await pauseRetries() try write("fixed\\n"', 'await pauseRetries() try write("recovered\\n"'])],
        (BUSY_MERGE_TEST, "        await pauseRetries()\n", ""),
    ),
    Contract(
        "contract-antigravity-input-has-cached",
        "Antigravity's usage event adds the cached part to the input it reports",
        [(ANTIGRAVITY, ["inputTokens: deltaInput + deltaCached,", "cachedInputTokens: deltaCached,"])],
        (ANTIGRAVITY, "inputTokens: deltaInput + deltaCached,", "inputTokens: deltaInput,"),
    ),
    Contract(
        "contract-claude-cost-is-the-turns",
        "Claude's result cost goes through the ledger that takes the running total apart",
        [(CLAUDE, ['if obj["total_cost_usd"] is NSNumber { let cost = turnCost(of: obj)', "reportsCost: cost != nil"])],
        (CLAUDE, "                let cost = turnCost(of: obj)\n", '                let cost = obj["total_cost_usd"] as? Double\n'),
    ),
    Contract(
        "contract-claude-home-context-signals",
        "Claude reports the session of each turn and every compaction, stopped turns' too, and a message for "
        "another session goes in full",
        [(CLAUDE, ["let outgoing = request.forLiveSession(self.sessionID)",
                   'if subtype == "init", let sessionID { onHomeSession?(sessionID) }',
                   'if subtype.contains("compact") { onHomeContextLoss?() }',
                   "if suppressUntilResult {"]),
         (HOME_REPEATED, ["static let backends: Set<BackendKind> = [.copilot, .claudeCode]"])],
        (CLAUDE, 'if subtype.contains("compact") { onHomeContextLoss?() }', ""),
    ),
    Contract(
        "contract-steering-notes-carried",
        "the switch to a fresh context takes the turn's notes along before the old session goes, and the end of a "
        "turn queues what it wasn't seen to read",
        [(CHECKPOINT_SESSION, ["steeringReceipts.checkpointAskedAt = Date()", "carryNotes(into: &facts)", "backend.reset()"]),
         (SESSION_EVENTS, ["noteSteeringReceipts(event)", "if continueAfterContextCheckpoint() { return }",
                           "requeueUnreadSteeringNotes()"])],
        (CHECKPOINT_SESSION, "        carryNotes(into: &facts)\n", ""),
    ),
]


def run_all(root: Path) -> List[Result]:
    results = []
    for contract in CONTRACTS:
        texts, problems = {}, []
        for rel, snippets in contract.clauses:
            try:
                texts[rel] = (root / rel).read_text()
            except OSError:
                problems.append(f"{rel}: file missing")
                continue
            for snippet in missing_snippets(texts[rel], snippets):
                problems.append(f"{rel}: missing or out of order: {snippet}")
        rel, old, new = contract.mutation
        control = Control(f"{rel} with `{old.strip()}` broken", False, "the source has no such text to break")
        if rel in texts and old in texts[rel]:
            broken = texts[rel].replace(old, new)
            snippets = next(s for r, s in contract.clauses if r == rel)
            lost = missing_snippets(broken, snippets)
            control = Control(control.description, bool(lost),
                              f"contract fails on the broken source ({len(lost)} clause lost)" if lost
                              else "contract still passes on the broken source")
        results.append(Result(
            contract.id, "SOURCE CONTRACT", not problems,
            contract.summary if not problems else "; ".join(problems), control,
        ))
    return results
