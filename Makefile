APP_NAME = Cantrip
BUILD_FLAGS = -c release --arch arm64 --arch x86_64
BUILD_DIR = $(shell swift build $(BUILD_FLAGS) --show-bin-path)
APP_BUNDLE = $(APP_NAME).app
APP_STAGING = .$(APP_NAME).app.staging
APP_BACKUP = .$(APP_NAME).app.previous
# A build made while Cantrip runs waits here; the next launch installs it.
APP_PENDING = .$(APP_NAME).app.pending
# Historical cert name is preferred so existing permission grants survive.
CERT_NAME = AgentSpotlight Dev
# Never pollute working trees or child worktrees with Python bytecode during make recipes.
export PYTHONDONTWRITEBYTECODE := 1

.PHONY: all build home-window cluster-store check test-backend-contract check-formal verify verify-gate verify-stamp test test-check test-verify test-verify-gate test-ci-rerun test-temp-home test-cli-routing test-mail-refresh test-mcp-relay test-prune test-host-fast prune-builds test-architectures test-tool-path test-process-runner test-iso-date test-cantrip-paths test-context test-features test-copilot-parser test-package-tracking test-recovery test-run-journal test-state-store test-acp test-message-deletion test-remote-images test-mac-context test-github-auth test-remote-routing test-message-routing test-session-tabs test-session-tabs-runner test-settings-manifest test-claude-model-names test-per-model-limits test-maintenance test-release-updater test-github-builds test-mcp-on-demand test-cli-routing test-consolidation test-voice-vocabulary test-backend-commands test-web-slash test-storage-upkeep test-build-caches test-simulator-pool test-sim-watch test-browser-preview test-browser-preview-live test-rich-cards test-agent-policy test-specialist-agents test-skills test-secrets test-environments test-upcoming test-gateway-mac-build test-ios-release-launch test-ios-ui-smoothness cert artwork icon app run clean test-memory-index

all: app

build:
	swift build $(BUILD_FLAGS)

check:
	@PYTHONDONTWRITEBYTECODE=1 python3 Scripts/check.py $(CHECK_ARGS)

# Every agent backend against the one contract (Specs/turn-events/backend-contract.v1.json), always
# replayed. `make check` runs it too, and keeps a pass until one of its files changes.
test-backend-contract:
	@PYTHONDONTWRITEBYTECODE=1 python3 Scripts/backend_contract.py

check-formal:
	@bash Scripts/check-formal.sh

verify:
	@PYTHONDONTWRITEBYTECODE=1 python3 Scripts/cantrip-verify $(VERIFY_ARGS)

# The cumulative verification gate (Verification/README.md): every obligation in
# Verification/ledger.json, stamped to a fingerprint of the sources. GATE_ARGS=--ledger prints the ledger.
verify-gate:
	@PYTHONDONTWRITEBYTECODE=1 python3 Scripts/verify-gate $(GATE_ARGS)

# `make app` builds only sources the gate passed. Fails closed, naming what changed since the last pass.
verify-stamp:
	@PYTHONDONTWRITEBYTECODE=1 python3 Scripts/verify-gate --check-stamp --action "make app"

test-verify-gate:
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/VerifyGateTests -p 'test_*.py'

test-check:
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/CheckLinterTests -p 'test_*.py' -v

test-verify:
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/VerifyCLITests -p 'test_*.py' -v

# Which CI jobs are re-run automatically (Scripts/ci-rerun-unassigned.py).
test-ci-rerun:
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/CIRerunTests -p 'test_*.py'

# Temporary homes are gone after success, failure, an interruption and a kill (Scripts/with-temp-home).
test-temp-home:
	@PYTHONDONTWRITEBYTECODE=1 python3 Tests/TempHomeTests/test_with_temp_home.py

test: test-check test-temp-home test-verify test-verify-gate test-ci-rerun test-prune test-mcp-relay test-architectures test-tool-path test-process-runner test-machine-jobs test-iso-date test-cantrip-paths test-context test-features test-copilot-parser test-package-tracking test-recovery test-background-engine test-release-updater test-run-journal test-state-store test-acp test-message-deletion test-remote-images test-mac-context test-github-auth test-remote-routing test-message-routing test-session-tabs test-github-builds test-mcp-on-demand test-consolidation test-voice-vocabulary test-backend-commands test-web-slash test-storage-upkeep test-build-caches test-simulator-pool test-sim-watch test-browser-preview test-rich-cards test-agent-policy test-specialist-agents test-skills test-secrets test-environments test-memory-index test-upcoming

# Tests with a temporary home get it from Scripts/with-temp-home, which removes it after a failure, an
# interruption and a kill too; a `mktemp -d` with a trap here did not. `make check` refuses a new one.
WITH_TEST_HOME = test-agent-policy test-upcoming test-cantrip-paths test-maintenance test-browser-preview \
	test-browser-preview-live test-rich-cards test-remote-images test-release-updater test-recovery \
	test-background-engine test-storage-upkeep test-build-caches test-simulator-pool test-memory-index \
	test-message-deletion test-run-journal test-secrets test-environments
$(WITH_TEST_HOME): SHELL = $(CURDIR)/Scripts/with-temp-home

test-state-store:
	@Scripts/with-temp-home swift test -j 4 --filter 'StateStoreXCTests|Phase2StateAndServerXCTests|HomeFTS5RetrievalXCTests|StateReadConnectionXCTests'

test-acp:
	@Scripts/with-temp-home swift test -j 4 --filter 'ACPBackendXCTests'

test-specialist-agents:
	@Scripts/with-temp-home swift test -j 4 --filter 'SpecialistAgentsXCTests|FamiliarBotsXCTests|FamiliarAtmosphereXCTests|FamiliarRoundUpXCTests'

test-agent-policy:
	@BIN="$${TMPDIR:-/tmp}/cantrip-agent-policy-tests-$$$$"; HOME_DIR="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/CantripPaths.swift Sources/Cantrip/ShellCommandText.swift Sources/Cantrip/AgentActionRequest.swift Sources/Cantrip/AgentPolicy.swift Sources/Cantrip/AgentPolicyDeletes.swift Sources/Cantrip/ApprovedDeletion.swift Sources/Cantrip/OutboundMessageCommand.swift Sources/Cantrip/PrivacyGateSettings.swift Sources/Cantrip/AgentPolicySetup.swift Tests/AgentPolicyTests/ImportTests.swift Tests/AgentPolicyTests/main.swift -o "$$BIN" && HOME="$$HOME_DIR" CFFIXED_USER_HOME="$$HOME_DIR" "$$BIN"

test-architectures:
	@bash Tests/ArchitectureTests/run.sh

test-tool-path:
	@BIN="/tmp/cantrip-tool-path-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ToolPath.swift Sources/Cantrip/ToolLocator.swift Sources/Cantrip/ProcessRunner.swift Tests/ToolPathTests/main.swift -o "$$BIN" && "$$BIN"

test-machine-jobs:
	@BIN="/tmp/cantrip-machine-jobs-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/MachineJobs.swift Sources/Cantrip/ProcessRunner.swift Tests/MachineJobsTests/main.swift -o "$$BIN" && "$$BIN"

test-process-runner:
	@BIN="/tmp/cantrip-process-runner-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ProcessRunner.swift Tests/ProcessRunnerTests/main.swift -o "$$BIN" && "$$BIN"

test-upcoming:
	@BIN="/tmp/cantrip-upcoming-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/UpcomingSchedule.swift Sources/Cantrip/MacLaunchJobs.swift Sources/Cantrip/MachineJobs.swift Sources/Cantrip/ProcessRunner.swift Tests/UpcomingTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-iso-date:
	@BIN="/tmp/cantrip-iso-date-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ISODate.swift Tests/ISODateTests/main.swift -o "$$BIN" && "$$BIN"

# The small host suites of Cantrip CI (ci.yml). Each compiles a hand-written list of sources, so a new
# dependency breaks it without breaking the app's build; the verification gate runs them too.
test-host-fast: test-iso-date test-cantrip-paths test-process-runner test-context \
	test-copilot-parser test-agent-policy test-message-routing \
	test-rich-cards test-mcp-on-demand test-web-slash test-cli-routing test-session-tabs-runner test-temp-home

test-cantrip-paths:
	@BIN="/tmp/cantrip-paths-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/CantripPaths.swift Sources/Cantrip/CantripInstall.swift Sources/Cantrip/TabDefaults.swift Sources/Cantrip/Backends/ClaudeCostLedger.swift Tests/CantripPathsTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

CANTRIP_LIB_SOURCES = $(shell find Sources/Cantrip -name '*.swift' ! -name 'main.swift' | sort)

test-github-builds:
	@BIN="/tmp/cantrip-github-build-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/GitHubBuildMonitor.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ToolLocator.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/ISODate.swift Tests/GitHubBuildTests/main.swift -o "$$BIN" && "$$BIN"

test-session-tabs:
	@BIN="/tmp/cantrip-session-tab-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && "$$BIN"

# The runner of test-session-tabs with stand-in tests: a failing one never hides the ones after it.
test-session-tabs-runner:
	@BIN="/tmp/cantrip-session-tab-runner-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Tests/SessionTabTests/SuiteRunner.swift Tests/SessionTabRunnerTests/main.swift -o "$$BIN" && "$$BIN"

# A view refreshing 4 tool sources at once through the real relay, 50 times, built optimized like
# the app: the Swift 6.4 task-body miscompile it guards against (docs/views.md) only shows with -O.
test-views-stress:
	@BIN="/tmp/cantrip-views-stress-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -O -wmo -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && CANTRIP_TAB_TEST_ONLY=views-stress "$$BIN"

# The settings manifest alone (it's also part of test-session-tabs).
test-settings-manifest:
	@BIN="/tmp/cantrip-settings-manifest-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && CANTRIP_TAB_TEST_ONLY=settings "$$BIN"

# Claude Code's model names in the Mac, web and wire pickers (also part of test-session-tabs).
# CANTRIP_SNAPSHOT_DIR=<dir> also saves PNGs of the Mac's Settings picker and the JSON clients get.
test-claude-model-names:
	@BIN="/tmp/cantrip-claude-model-name-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && CANTRIP_TAB_TEST_ONLY=claude-model-names "$$BIN"

# Usage limits per model: a Fable refusal leaves Opus running, same-backend backups first, and a
# read at 100% used never lifts a limit (also part of usage-read-lift and usage-reads).
test-per-model-limits:
	@BIN="/tmp/cantrip-per-model-limit-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && CANTRIP_TAB_TEST_ONLY=per-model-limits "$$BIN"

# Paired-device maintenance (check, update, rebuild, restart) for source and release installs.
test-maintenance:
	@BIN="/tmp/cantrip-maintenance-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"; defaults delete "$${BIN##*/}" >/dev/null 2>&1; rm -f "$$HOME/Library/Preferences/$${BIN##*/}.plist"' EXIT; \
	swiftc -parse-as-library $(CANTRIP_LIB_SOURCES) Tests/SessionTabTests/*.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" CANTRIP_TAB_TEST_HOME="$$H" CANTRIP_TAB_TEST_ONLY=maintenance "$$BIN"

test-message-routing:
	@BIN="/tmp/cantrip-message-routing-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/MessageRouting.swift Sources/Cantrip/MessageRouter.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/QueueGrouping.swift Sources/Cantrip/ConversationContext.swift Sources/Cantrip/MCPApps.swift Sources/Cantrip/Backends/Backend.swift Sources/Cantrip/Backends/TurnEnd.swift Sources/Cantrip/TurnEvents.swift Sources/Cantrip/ContextCheckpoint.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/CantripInstall.swift Sources/Cantrip/TabDefaults.swift Sources/Cantrip/Backends/ClaudeCostLedger.swift Sources/Cantrip/BuildQueueState.swift Sources/Cantrip/Backends/CopilotJSONStreamParser.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Tests/MessageRoutingTests/main.swift -o "$$BIN" && "$$BIN"

test-mac-context:
	@BIN="/tmp/cantrip-mac-context-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/RemoteMacContext.swift Tests/MacContextTests/main.swift -o "$$BIN" && "$$BIN"

test-github-auth:
	@BIN="/tmp/cantrip-github-auth-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/GitHubAuthStatus.swift Tests/GitHubAuthTests/main.swift -o "$$BIN" && "$$BIN"

test-remote-routing:
	@BIN="/tmp/cantrip-remote-routing-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/HTTPRequest.swift Sources/Cantrip/HTTPCompression.swift Sources/Cantrip/RemoteLANProtocol.swift Sources/Cantrip/RemoteRouteClient.swift Sources/Cantrip/RemoteLANClient.swift Tests/RemoteRoutingTests/main.swift -o "$$BIN" && "$$BIN"

test-browser-preview:
	@BIN="/tmp/cantrip-browser-preview-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/BrowserPreview.swift Sources/Cantrip/BrowserPreviewInspector.swift Tests/BrowserPreviewTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

# Not part of `make test`: drives a throwaway headed Chrome and screenshots its window (needs a
# logged-in display and Screen Recording).
test-browser-preview-live:
	@BIN="/tmp/cantrip-browser-preview-live-$$$$"; HOME_DIR="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/BrowserPreview.swift Sources/Cantrip/BrowserPreviewInspector.swift Tests/BrowserPreviewLiveTests/main.swift -o "$$BIN" && HOME="$$HOME_DIR" CFFIXED_USER_HOME="$$HOME_DIR" "$$BIN"

test-rich-cards:
	@BIN="/tmp/cantrip-rich-card-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/CantripPaths.swift Sources/Cantrip/RichCards.swift Sources/Cantrip/WeatherCards.swift Tests/RichCardTests/*.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-remote-images:
	@BIN="/tmp/cantrip-remote-image-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/RemoteImageAttachments.swift Sources/Cantrip/RemoteGeneratedImages.swift Sources/Cantrip/PrivateMascot.swift Sources/Cantrip/SessionOutputFolders.swift Sources/Cantrip/CantripPaths.swift Tests/RemoteImageTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-context:
	@BIN="$${TMPDIR:-/tmp}/cantrip-context-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ConversationContext.swift Tests/ContextTests/main.swift -o "$$BIN"; \
	"$$BIN"

test-features:
	@BIN="/tmp/cantrip-feature-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/AppSearch.swift Tests/FeatureTests/main.swift -o "$$BIN"; \
	"$$BIN"

test-copilot-parser:
	@BIN="/tmp/cantrip-copilot-parser-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ConversationContext.swift Sources/Cantrip/MCPApps.swift Sources/Cantrip/PromptUsage.swift Sources/Cantrip/Backends/Backend.swift Sources/Cantrip/Backends/TurnEnd.swift Sources/Cantrip/TurnEvents.swift Sources/Cantrip/ContextCheckpoint.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/CantripInstall.swift Sources/Cantrip/TabDefaults.swift Sources/Cantrip/Backends/ClaudeCostLedger.swift Sources/Cantrip/BuildQueueState.swift Sources/Cantrip/Backends/CopilotJSONStreamParser.swift Sources/Cantrip/ISODate.swift Tests/CopilotJSONStreamParserTests/*.swift -o "$$BIN"; \
	"$$BIN"

test-package-tracking:
	@BIN="/tmp/cantrip-package-tracking-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/PackageTracking.swift Sources/Cantrip/ISODate.swift Tests/PackageTrackingTests/main.swift -o "$$BIN"; \
	"$$BIN"

# Release installs' updater: GitHub's release, checksums, and only Cantrip's notarized build is staged.
# CANTRIP_RELEASE_DMG=path/Cantrip-X.Y.Z.dmg also checks a real release image.
test-release-updater:
	@BIN="/tmp/cantrip-release-updater-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ReleaseUpdater.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/CrashRecovery.swift Sources/Cantrip/EngineRecovery.swift Sources/Cantrip/PendingUpdate.swift Sources/Cantrip/UpgradeTrial.swift Sources/Cantrip/CantripInstall.swift Sources/Cantrip/CantripVersion.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/HostLock.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Tests/ReleaseUpdaterTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-recovery:
	@BIN="/tmp/cantrip-recovery-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/CrashRecovery.swift Sources/Cantrip/EngineRecovery.swift Sources/Cantrip/PendingUpdate.swift Sources/Cantrip/UpgradeTrial.swift Sources/Cantrip/CantripInstall.swift Sources/Cantrip/CantripVersion.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/HostLock.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Tests/CrashRecoveryTests/*.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

# The background engine's notification outbox and its login agent's plist.
test-background-engine:
	@BIN="/tmp/cantrip-background-engine-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/MacNotices.swift Sources/Cantrip/HostLock.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Tests/BackgroundEngineTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN" && \
	bash Tests/BackgroundEngineTests/agent-plist.sh

test-consolidation:
	@BIN="/tmp/cantrip-consolidation-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/ConsolidationPolicy.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Tests/ConsolidationTests/main.swift -o "$$BIN" && "$$BIN"

# Fixtures (SQLite databases, a memory folder) are written under .build and removed afterwards.
test-voice-vocabulary:
	@mkdir -p .build; BIN=".build/cantrip-voice-vocabulary-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/VoiceVocabulary.swift Sources/Cantrip/VoiceVocabularySources.swift Tests/VoiceVocabularyTests/main.swift -o "$$BIN" && VOICE_VOCABULARY_TEST_DIR="$(CURDIR)/.build" "$$BIN"

# Fake CLIs and a temp project under $$TMPDIR; CANTRIP_COMMANDS_LIVE_TEST=1 also asks the real CLIs.
test-backend-commands:
	@BIN="/tmp/cantrip-backend-command-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/BackendCommands.swift Sources/Cantrip/BackendCommandDiscovery.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/CopilotRuntime.swift Tests/BackendCommandTests/main.swift -o "$$BIN" && "$$BIN"

# Temp git repositories and session folders under $$TMPDIR, removed afterwards.
test-storage-upkeep:
	@BIN="/tmp/cantrip-storage-upkeep-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/StorageUpkeep.swift Sources/Cantrip/BuildCaches.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/SimulatorPool.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/StorageUpkeep+TemporaryFolders.swift Tests/StorageUpkeepTests/StandIns.swift Tests/StorageUpkeepTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

# A fake simctl and a temporary state folder; no real simulator is touched.
test-build-caches:
	@BIN="/tmp/cantrip-build-cache-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/BuildCaches.swift Sources/Cantrip/StorageUpkeep.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/SimulatorPool.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/StorageUpkeep+TemporaryFolders.swift Tests/StorageUpkeepTests/StandIns.swift Tests/BuildCacheTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-simulator-pool:
	@BIN="/tmp/cantrip-simulator-pool-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/SimulatorPool.swift Sources/Cantrip/StorageUpkeep.swift Sources/Cantrip/BuildCaches.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/StorageUpkeep+TemporaryFolders.swift Tests/StorageUpkeepTests/StandIns.swift Tests/SimulatorPoolTests/main.swift -o "$$BIN" && HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

# Fake skills and repositories in a temporary home (the binary re-runs itself there); no network.
test-skills:
	@BIN="/tmp/cantrip-skills-tests-$$$$"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/SecretScan.swift Sources/Cantrip/SkillsLibrary.swift Sources/Cantrip/SkillsAutoLink.swift Sources/Cantrip/FolderInstructions.swift Sources/Cantrip/PrivateFile.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/CantripPaths.swift Tests/SkillsTests/main.swift -o "$$BIN" && "$$BIN"

# Delete message: memory log, backend transcript and Cantrip log scrubbing (temporary home).
test-memory-index:
	@BIN="/tmp/cantrip-memory-index-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/CantripPaths.swift Sources/Cantrip/MemorySearchIndex.swift Sources/Cantrip/MemoryQuery.swift Sources/Cantrip/ConversationContext.swift \
		Tests/MemorySearchIndexTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-message-deletion:
	@BIN="/tmp/cantrip-message-deletion-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc Sources/Cantrip/MessageDeletion.swift Sources/Cantrip/Log.swift Sources/Cantrip/SecretMasking.swift Tests/MessageDeletionTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

test-run-journal:
	@BIN="/tmp/cantrip-run-journal-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc $(CANTRIP_LIB_SOURCES) Tests/RunJournalTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" "$$BIN"

# Auto-create the signing certificate if it's missing (first install).
cert:
	@security find-identity -v -p codesigning 2>/dev/null | grep -Eq '^[[:space:]]*[0-9]+\)' \
		|| sh Scripts/make-cert.sh "$(CERT_NAME)"

artwork:
	swift Scripts/generate-artwork.swift
	@sh Scripts/make-icns.sh

icon:
	@sh Scripts/make-icns.sh

# The Window interface's plug-in (optional; see Scripts/build-home-window.sh).
home-window:
	@bash Scripts/build-home-window.sh

# The store of a cluster with voters, and its witness (docs/distributed-control-plane.md 5.1).
cluster-store:
	@Scripts/cluster-store --app

# verify-stamp comes first: nothing is compiled for sources the verification gate has not passed.
# The stamp is written into the bundle before signing (so the signature seals it) and the signed
# binary is recorded against it afterwards; `cantrip restart` checks both before installing.
app: verify-stamp build cert icon home-window cluster-store
	@set -eu; \
	APP="$(APP_BUNDLE)"; STAGING="$(APP_STAGING)"; BACKUP="$(APP_BACKUP)"; PENDING="$(APP_PENDING)"; \
	cleanup() { \
		status=$$?; trap - EXIT HUP INT TERM; rm -rf "$$STAGING"; \
		if [ ! -e "$$APP" ] && [ -e "$$BACKUP" ]; then mv "$$BACKUP" "$$APP"; fi; \
		exit $$status; \
	}; \
	trap cleanup EXIT HUP INT TERM; \
	if [ ! -e "$$APP" ] && [ -e "$$BACKUP" ]; then mv "$$BACKUP" "$$APP"; fi; \
	rm -rf "$$STAGING" "$$BACKUP"; \
	BUILD_DIR="$(BUILD_DIR)" APP_NAME="$(APP_NAME)" bash Scripts/assemble-app.sh "$$STAGING"; \
	python3 Scripts/verify-gate --embed-stamp "$$STAGING" --action "make app"; \
	BUILD_ID=$$(plutil -extract CantripBuildIdentity raw "$$STAGING/Contents/Info.plist"); \
	BUILD_DATE=$$(plutil -extract CantripBuildDate raw "$$STAGING/Contents/Info.plist"); \
	IDENT=$$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' \
		'/"$(CERT_NAME)"/ { print $$2; found=1; exit } /^[[:space:]]*[0-9]+\)/ && first == "" { first=$$2 } END { if (!found && first != "") print first }'); \
	[ -n "$$IDENT" ] || IDENT="-"; \
	codesign --force --deep --sign "$$IDENT" "$$STAGING"; \
	codesign --verify --deep --strict "$$STAGING"; \
	python3 Scripts/verify-gate --record-build "$$STAGING"; \
	if [ "$$IDENT" = "-" ]; then \
		echo "WARNING: ad-hoc signed — cert creation failed, permissions will reset each build (see Scripts/make-cert.sh)."; \
	fi; \
	if [ "$${CANTRIP_INSTALL_NOW:-0}" != 1 ] && [ -e "$$APP/Contents/MacOS/$(APP_NAME)" ] \
		&& /usr/sbin/lsof -t -- "$$APP/Contents/MacOS/$(APP_NAME)" >/dev/null 2>&1; then \
		rm -rf "$$PENDING"; \
		mv "$$STAGING" "$$PENDING"; \
		trap - EXIT HUP INT TERM; \
		echo "Built $$PENDING ($$BUILD_ID at $$BUILD_DATE)."; \
		echo "Cantrip is running, so $$APP was left untouched to keep its macOS permissions valid."; \
		echo "Quit and reopen Cantrip to install this build."; \
		exit 0; \
	fi; \
	if [ -e "$$APP" ]; then mv "$$APP" "$$BACKUP"; fi; \
	mv "$$STAGING" "$$APP"; \
	rm -rf "$$BACKUP" "$$PENDING"; \
	trap - EXIT HUP INT TERM; \
	echo "Built $$APP ($$BUILD_ID at $$BUILD_DATE). Run with: open $$APP"
	@# Every update (Update and Restart, agent deploys) also clears old build folders.
	@bash Scripts/prune-build-folders.sh || true

# Lists what an update would clear: make prune-builds ARGS=--dry-run
prune-builds:
	@bash Scripts/prune-build-folders.sh $(ARGS)

test-prune:
	@bash Tests/PruneBuildTests/run.sh

# The secrets broker's import, sync, run, masking and Bitwarden auto-unlock helper, in a temporary home with a fake `bw` and keychain.
test-secrets:
	@BIN="/tmp/cantrip-secret-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/Secrets.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/SecretKeychain.swift Sources/Cantrip/SecretVault.swift Sources/Cantrip/BitwardenAutoUnlock.swift Sources/Cantrip/SecretCLI.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ToolLocator.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/PrivateFile.swift Tests/SecretBrokerTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" CANTRIP_TAB_TEST_HOME="$$H" "$$BIN"

# Environment profiles: matching, Xcode/Node resolution and real zsh/bash startup files, in a temporary home.
test-environments:
	@BIN="/tmp/cantrip-environment-tests-$$$$"; H="$$TEST_HOME"; \
	trap 'rm -f "$$BIN"' EXIT; \
	swiftc -parse-as-library Sources/Cantrip/EnvironmentProfiles.swift Sources/Cantrip/EnvironmentCLI.swift Sources/Cantrip/Secrets.swift Sources/Cantrip/SecretMasking.swift Sources/Cantrip/SecretKeychain.swift Sources/Cantrip/SecretVault.swift Sources/Cantrip/SecretCLI.swift Sources/Cantrip/ProcessRunner.swift Sources/Cantrip/ToolLocator.swift Sources/Cantrip/ToolPath.swift Sources/Cantrip/ISODate.swift Sources/Cantrip/CantripPaths.swift Sources/Cantrip/PrivateFile.swift Tests/EnvironmentProfileTests/main.swift -o "$$BIN" && \
	HOME="$$H" CFFIXED_USER_HOME="$$H" CANTRIP_TAB_TEST_HOME="$$H" "$$BIN"

test-mcp-on-demand:
	@PYTHONDONTWRITEBYTECODE=1 python3 Tests/MCPOnDemandTests/test_mcp_on_demand.py

# The cantrip script sends the app's commands to the app and anything else to an agent.
test-cli-routing:
	@PYTHONDONTWRITEBYTECODE=1 python3 Tests/CLIRoutingTests/test_cli_routing.py

# mail-refresh relaunches a frozen Mail and only that, on a stand-in Mail the test builds and pauses.
test-mail-refresh:
	@PYTHONDONTWRITEBYTECODE=1 python3 Tests/MailRefreshTests/test_mail_refresh.py

# The native MCP relay against the cantrip-mcp script, on a fake Cantrip socket.
test-mcp-relay:
	@PYTHONDONTWRITEBYTECODE=1 python3 Tests/MCPRelayTests/test_relay.py

# Runs the browser Remote's slash-command matching and caching code straight from webAppTemplate.
test-web-slash:
	@node Tests/WebSlashCommandTests/run.mjs

test-windows-typecheck:
	@cd Clients/CantripGatewayMac/windows && node ./node_modules/typescript/bin/tsc -p tsconfig.json --noEmit && node ./node_modules/typescript/bin/tsc -p tsconfig.gateway.json

test-windows:
	@cd Clients/CantripGatewayMac/windows && node ./node_modules/typescript/bin/tsc -p tsconfig.json --noEmit && node ./node_modules/typescript/bin/tsc -p tsconfig.gateway.json && node ./node_modules/vitest/vitest.mjs run

# Regenerates CantripGatewayMac.xcodeproj from project.yml + current shared sources before build-for-testing
# so child-tab rebases never fail against a stale worktree .xcodeproj.
test-gateway-mac-build:
	@$(MAKE) -C Clients/CantripGatewayMac build-for-testing

# Pre-push iOS/Duo Release (-O) simulator launch check reading bundle ID dynamically from project.yml.
test-ios-release-launch:
	@XCODEGEN="$$(command -v xcodegen 2>/dev/null || echo /opt/homebrew/bin/xcodegen)"; \
	(cd Clients/CantripIOS && "$$XCODEGEN" generate >/dev/null); \
	BUNDLE_ID="$$(awk '/PRODUCT_BUNDLE_IDENTIFIER:/ { print $$2; exit }' Clients/CantripIOS/project.yml)"; \
	PYTHONDONTWRITEBYTECODE=1 python3 Scripts/ios-release-launch-check.py \
		--project Clients/CantripIOS/Hermes.xcodeproj \
		--scheme Hermes \
		--bundle-id "$$BUNDLE_ID" \
		--device "iPhone Duo" \
		--stay-alive 10

# Unit tests for `cantrip sim watch` video analyzer/contact-sheet generator & iOS streaming UI gate.
test-sim-watch:
	@PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -m unittest discover -s Tests/SimWatchTests -p 'test_*.py' -v

# Path-scoped iOS/Duo live SSE streaming UI gate (SHA-cached on clean commits). Fails on UI test failures,
# crashes, anchor drift, scroll jumps or reversals, flicker and blank spans. Hitch, stall and frozen-frame
# numbers are logged as information only: they depend on machine load (owner's decision, 2026-12-21).
test-ios-ui-smoothness:
	@PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 Scripts/ios-ui-smoothness-gate.py --device "iPhone Duo"

run: app
	-/usr/bin/osascript -e 'tell application id "com.brian.agentspotlight" to quit' 2>/dev/null
	@sleep 0.5
	@open -n $(APP_BUNDLE)

clean:
	rm -rf .build $(APP_BUNDLE) $(APP_STAGING) $(APP_BACKUP) $(APP_PENDING)
