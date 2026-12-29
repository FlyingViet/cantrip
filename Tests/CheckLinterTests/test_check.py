#!/usr/bin/env python3
"""Unit tests for Scripts/check.py (`make check`) and ios-testflight.yml toolchain selection."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
CHECK_SCRIPT = REPO_ROOT / "Scripts/check.py"

spec = importlib.util.spec_from_file_location("cantrip_check", CHECK_SCRIPT)
assert spec and spec.loader
chk = importlib.util.module_from_spec(spec)
sys.modules["cantrip_check"] = chk
spec.loader.exec_module(chk)


def _write(root: Path, rel: str, content: str) -> Path:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


def _scaffold_valid_mascot_repo(root: Path) -> None:
    _write(
        root,
        "Clients/CantripIOS/Sources/CantripMascot.swift",
        """
        enum CantripMascotMood: Equatable, CaseIterable {
            case idle
            case thinking
            case searching
            case working
            case writing
            case sleeping

            var isBusy: Bool {
                switch self {
                case .thinking, .searching, .working, .writing: true
                default: false
                }
            }
        }
        enum CantripMascotActivity: Equatable {
            case thinking
            case searching
            case working
            case writing
        }
        enum CantripMascotOutfit: String, CaseIterable {
            case luma
            case starryPlush
            case dinoHoodie
        }
        """,
    )
    _write(
        root,
        "Clients/CantripIOS/Watch/WatchMascotView.swift",
        """
        enum WatchMascotOutfit: String, CaseIterable {
            case luma
            case starryPlush
            case dinoHoodie
        }
        """,
    )
    _write(
        root,
        "Sources/Cantrip/MascotLibrary.swift",
        """
        final class MascotLibrary {
            static let builtInIDs: [String] = ["luma", "starryPlush", "dinoHoodie"]
            static let validFrameStates: [String] = ["idle", "blink", "listening", "thinking", "speaking", "sleeping"]
        }
        """,
    )
    _write(
        root,
        "Sources/Cantrip/MascotGenerator.swift",
        """
        enum MascotStyle: String, CaseIterable {
            case auto
            case pixel
            case retro
        }
        enum MascotSVGSanitizer {
            static let stateOrder: [String] = ["idle", "blink", "listening", "thinking", "speaking", "sleeping"]
        }
        """,
    )
    _write(
        root,
        "Clients/CantripIOS/Shared/CantripMascotCore.swift",
        """
        struct CantripHostMascotProfile: Codable {
            var name: String
            var activeMascotID: String
            var updatedAt: TimeInterval
            var revision: String
        }
        struct CantripHostMascotPalette: Codable {
            let bgTop: String
            let bgBottom: String
        }
        struct CantripHostMascotVectorSpec: Codable {
            let archetype: String
        }
        struct CantripHostMascotSummary: Codable {
            let id: String
            let title: String
        }
        struct CantripHostMascotCatalog: Codable {
            let profile: CantripHostMascotProfile
            let packs: [CantripHostMascotSummary]
        }
        enum CantripHostMascotStyle: String, CaseIterable {
            case auto
            case pixel
            case retro
        }
        """,
    )
    _write(
        root,
        "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/mascot.ts",
        """
        export type MascotMood = "idle" | "thinking" | "searching" | "working" | "writing" | "sleeping";
        export const MOODS: readonly MascotMood[] = ["idle", "thinking", "searching", "working", "writing", "sleeping"];
        export type MascotActivity = "thinking" | "searching" | "working" | "writing";
        export function isBusy(mood: MascotMood): boolean {
          return mood === "thinking" || mood === "searching" || mood === "working" || mood === "writing";
        }
        const MOOD_TITLES: Record<MascotMood, string> = {
          idle: "Resting",
          thinking: "Thinking",
          searching: "Searching",
          working: "Working",
          writing: "Writing",
          sleeping: "Asleep",
        };
        export type OutfitID = "starryPlush" | "dinoHoodie";
        """,
    )
    _write(
        root,
        "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/Pip.tsx",
        """
        export function renderMood(mood: MascotMood) {
          if (mood === "sleeping") return "z";
          return isBusy(mood) ? "b" : "i";
        }
        """,
    )
    _write(
        root,
        "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/MascotCustomization.tsx",
        """
        const MOOD_ICONS = {
          idle: A,
          thinking: B,
          searching: C,
          working: D,
          writing: E,
          sleeping: F,
        };
        export function View() {
          return (
            <select aria-label="Mascot art style">
              <option value="auto">Any</option>
              <option value="pixel">Pixel</option>
              <option value="retro">Retro</option>
            </select>
          );
        }
        """,
    )
    _write(
        root,
        "Clients/CantripGatewayMac/windows/src/gateway/api/types.ts",
        """
        export interface HostMascotProfile {
          name: string;
          activeMascotID: string;
          updatedAt: number;
          revision: string;
        }
        export interface HostMascotPalette {
          bgTop: string;
          bgBottom: string;
        }
        export interface HostMascotVectorSpec {
          archetype: string;
        }
        export interface HostMascotSummary {
          id: string;
          title: string;
        }
        export interface HostMascotCatalog {
          profile: HostMascotProfile;
          packs: HostMascotSummary[];
        }
        """,
    )


class MascotParityRuleTests(unittest.TestCase):
    def test_passes_when_swift_and_windows_match(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _scaffold_valid_mascot_repo(root)
            self.assertEqual(chk.check_mascot_parity(root), [])

    def test_catches_invalid_pip_mood_comparison_like_812f724d(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _scaffold_valid_mascot_repo(root)
            _write(
                root,
                "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/Pip.tsx",
                """
                export function spriteFrameForMood(mood: MascotMood) {
                  if (mood === "thinking" || mood === "running" || mood === "editing") return "busy";
                  return "idle";
                }
                """,
            )
            findings = chk.check_mascot_parity(root)
            self.assertEqual(len(findings), 2)
            self.assertTrue(all(f.rule == "mascot-parity" for f in findings))
            self.assertTrue(any("running" in f.message for f in findings))
            self.assertTrue(any("editing" in f.message for f in findings))

    def test_catches_mood_style_outfit_and_wire_contract_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _scaffold_valid_mascot_repo(root)
            # Drift 1: remove a style option from Windows customization dropdown
            custom = root / "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/MascotCustomization.tsx"
            custom.write_text(custom.read_text().replace('<option value="retro">Retro</option>', ""), encoding="utf-8")
            # Drift 2: add a wire field in Swift without updating Windows types.ts
            core = root / "Clients/CantripIOS/Shared/CantripMascotCore.swift"
            core.write_text(
                core.read_text().replace("var revision: String", "var revision: String\n    var badge: String"),
                encoding="utf-8",
            )
            findings = chk.check_mascot_parity(root)
            messages = [f.message for f in findings]
            self.assertTrue(any("style picker" in m for m in messages), messages)
            self.assertTrue(any("HostMascotProfile" in m for m in messages), messages)


class WatchNetworkRuleTests(unittest.TestCase):
    def test_ignores_comments_and_catches_real_nwconnection_and_import_network(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Clients/CantripIOS/Watch/GoodWatchClient.swift",
                """
                import Foundation
                // Per TN3135, never use NWConnection or import Network on watchOS.
                let note = "No NWConnection here"
                """,
            )
            self.assertEqual(chk.check_watch_network(root), [])

            _write(
                root,
                "Clients/CantripIOS/Watch/BadWatchClient.swift",
                """
                import Foundation
                import Network
                final class BadSocket {
                    var conn: NWConnection?
                }
                """,
            )
            findings = chk.check_watch_network(root)
            self.assertEqual(len(findings), 2)
            self.assertEqual(findings[0].rule, "watch-network")
            self.assertIn("TN3135", findings[0].fix)


class SiriIntentNamesRuleTests(unittest.TestCase):
    def test_catches_apple_product_names_and_allows_neutral_copy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Clients/CantripIOS/Watch/GoodIntent.swift",
                """
                import AppIntents
                // Apple Watch / Mac / Siri mentioned only in comments are fine.
                struct GoodIntent: AppIntent {
                    static let title: LocalizedStringResource = "Ask Cantrip"
                    static let description = IntentDescription("Send a request to Cantrip Home.")
                }
                struct GoodShortcuts: AppShortcutsProvider {
                    static var appShortcuts: [AppShortcut] {
                        AppShortcut(
                            intent: GoodIntent(),
                            phrases: ["Ask \\(.applicationName)"],
                            shortTitle: "Ask Cantrip",
                            systemImageName: "waveform"
                        )
                    }
                }
                """,
            )
            self.assertEqual(chk.check_siri_intent_names(root), [])

            _write(
                root,
                "Clients/CantripIOS/Watch/BadIntent.swift",
                """
                import AppIntents
                struct BadIntent: AppIntent {
                    static let title: LocalizedStringResource = "Ask Mac"
                    static let description = IntentDescription("Talk to your Apple Watch and iPhone.")
                }
                struct BadShortcuts: AppShortcutsProvider {
                    static var appShortcuts: [AppShortcut] {
                        AppShortcut(
                            intent: BadIntent(),
                            phrases: ["Ask Siri with \\(.applicationName)"],
                            shortTitle: "Watch Helper",
                            systemImageName: "mic"
                        )
                    }
                }
                """,
            )
            findings = chk.check_siri_intent_names(root)
            self.assertGreaterEqual(len(findings), 4)
            self.assertTrue(all(f.rule == "siri-names" for f in findings))
            self.assertTrue(all("ITMS-90626" in f.fix for f in findings))


class WatchAudioActivationRuleTests(unittest.TestCase):
    def test_passes_async_first_and_catches_sync_before_async_or_ws_before_audio(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Clients/CantripIOS/Watch/WatchDuplexAudioEngine.swift",
                """
                final class LiveBackend {
                    func activateSessionAsync() async throws {
                        AVAudioSession.sharedInstance().activate(options: []) { _, _ in }
                    }
                    func setSessionActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
                        try AVAudioSession.sharedInstance().setActive(active, options: options)
                    }
                }
                final class Engine {
                    func configureAudioSessionAsync() async throws {
                        try await backend.activateSessionAsync()
                        if !route.hasInputs {
                            try backend.setSessionActive(true, options: [])
                        }
                    }
                }
                """,
            )
            _write(
                root,
                "Clients/CantripIOS/Watch/WatchDuplexClient.swift",
                """
                final class Controller {
                    func start(client: Client) async -> Bool {
                        try await audioEngine.start()
                        let res = await openWebSocket(candidateRequests: reqs, startJSON: "{}")
                        return res != nil
                    }
                }
                """,
            )
            self.assertEqual(chk.check_watch_audio_activation(root), [])

            # Break 1: sync setSessionActive(true) BEFORE activateSessionAsync()
            _write(
                root,
                "Clients/CantripIOS/Watch/WatchDuplexAudioEngine.swift",
                """
                final class LiveBackend {
                    func activateSessionAsync() async throws {
                        try AVAudioSession.sharedInstance().setActive(true, options: [])
                    }
                }
                final class Engine {
                    func configureAudioSessionAsync() async throws {
                        try backend.setSessionActive(true, options: [])
                        try await backend.activateSessionAsync()
                    }
                }
                """,
            )
            # Break 2: openWebSocket BEFORE audioEngine.start()
            _write(
                root,
                "Clients/CantripIOS/Watch/WatchDuplexClient.swift",
                """
                final class Controller {
                    func start(client: Client) async -> Bool {
                        let res = await openWebSocket(candidateRequests: reqs, startJSON: "{}")
                        try await audioEngine.start()
                        return res != nil
                    }
                }
                """,
            )
            findings = chk.check_watch_audio_activation(root)
            self.assertGreaterEqual(len(findings), 3)
            self.assertTrue(all(f.rule == "watch-audio-init" for f in findings))


class TimerGuardRuleTests(unittest.TestCase):
    def test_baseline_passes_blocks_new_unannotated_and_allows_annotated(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = _write(
                root,
                "Sources/Cantrip/SampleState.swift",
                """
                func existing() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {}
                }
                """,
            )
            chk.write_timer_baseline(root)
            self.assertEqual(chk.check_timers(root), [])

            # Adding an unannotated Task.sleep fails
            target.write_text(
                target.read_text() + "\nfunc bad() async { try? await Task.sleep(for: .seconds(1)) }\n",
                encoding="utf-8",
            )
            findings = chk.check_timers(root)
            self.assertEqual(len(findings), 1)
            self.assertEqual(findings[0].rule, "timer-guard")
            self.assertIn("Task.sleep", findings[0].message)

            # Annotating with explicit reason passes cleanly
            target.write_text(
                target.read_text().replace(
                    "try? await Task.sleep(for: .seconds(1))",
                    "try? await Task.sleep(for: .seconds(1)) // check:allow-timer: bounded retry backoff",
                ),
                encoding="utf-8",
            )
            self.assertEqual(chk.check_timers(root), [])

            # New file with unannotated asyncAfter fails (implicit baseline 0)
            _write(
                root,
                "Clients/CantripIOS/Watch/NewAudioFile.swift",
                "func delay() { queue.asyncAfter(deadline: .now() + 0.5) {} }\n",
            )
            findings2 = chk.check_timers(root)
            self.assertEqual(len(findings2), 1)
            self.assertEqual(findings2[0].path, "Clients/CantripIOS/Watch/NewAudioFile.swift")


class PrivacyAndTypecheckHookTests(unittest.TestCase):
    def test_privacy_hook_flags_uncommitted_token_and_external_scanner_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q", "-b", "main"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.com"], check=True)
            _write(root, "Sources/Cantrip/File.swift", "let ok = 1\n")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)
            subprocess.run(["git", "-C", str(root), "branch", "base"], check=True)

            # Uncommitted tailnet hostname leak caught by built-in diff hygiene
            leaked_host = "my-box." + "tail" + "a1b2c3" + ".ts" + ".net"
            _write(root, "Sources/Cantrip/File.swift", f'let host = "{leaked_host}"\n')
            findings, _ = chk.check_privacy_hook(root, base_ref="base", privacy_script=Path("/nonexistent"))
            self.assertEqual(len(findings), 1)
            self.assertEqual(findings[0].rule, "privacy-scan")

            # Clean file + failing external scanner on unpushed commit
            _write(root, "Sources/Cantrip/File.swift", "let ok = 2\n")
            subprocess.run(["git", "-C", str(root), "commit", "-qam", "second"], check=True)
            fake_scanner = _write(root, "fake_scan.py", "import sys\nprint('leaked term')\nsys.exit(1)\n")
            findings2, _ = chk.check_privacy_hook(root, base_ref="base", privacy_script=fake_scanner)
            self.assertEqual(len(findings2), 1)
            self.assertIn("leaked term", findings2[0].message)

    def test_windows_typecheck_triggered_only_when_windows_or_mascot_changes(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Clients/CantripGatewayMac/windows/package.json", "{}")
            # Unrelated change -> skipped silently
            findings, notes = chk.check_windows_typecheck(root, changed={"Sources/Cantrip/Log.swift"})
            self.assertEqual(findings, [])
            self.assertEqual(notes, [])
            # Windows change with missing node_modules & require_deps=True -> actionable error
            findings2, _ = chk.check_windows_typecheck(
                root,
                changed={"Clients/CantripGatewayMac/windows/src/app.ts"},
                require_deps=True,
            )
            self.assertEqual(len(findings2), 1)
            self.assertEqual(findings2[0].rule, "windows-typecheck")
            # Mascot Swift change also triggers Windows typecheck
            findings3, _ = chk.check_windows_typecheck(
                root,
                changed={"Sources/Cantrip/MascotLibrary.swift"},
                require_deps=True,
            )
            self.assertEqual(len(findings3), 1)
            self.assertEqual(findings3[0].rule, "windows-typecheck")
            # Missing npm when node_modules exists must fail cleanly instead of raising FileNotFoundError
            (root / "Clients/CantripGatewayMac/windows/node_modules").mkdir(parents=True)
            with mock.patch("shutil.which", return_value=None):
                findings4, notes4 = chk.check_windows_typecheck(
                    root,
                    changed={"Clients/CantripGatewayMac/windows/src/app.ts"},
                    require_deps=False,
                )
                self.assertEqual(findings4, [])
                self.assertTrue(any("npm" in n for n in notes4))
                findings5, _ = chk.check_windows_typecheck(
                    root,
                    changed={"Clients/CantripGatewayMac/windows/src/app.ts"},
                    require_deps=True,
                )
                self.assertEqual(len(findings5), 1)
                self.assertIn("npm", findings5[0].message)


class ModuleBoundaryAndSizeRuleTests(unittest.TestCase):
    def test_module_boundaries_catch_forbidden_ui_imports(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Sources/Cantrip/RemoteControl/GoodRoute.swift", "import Foundation\n")
            _write(root, "Clients/CantripIOS/Sources/Remote/CantripRemoteModels.swift", "import Foundation\n")
            _write(root, "Clients/CantripIOS/Sources/Chat/ChatViewModel.swift", "import SwiftUI\n")
            self.assertEqual(chk.check_module_boundaries(root), [])

            _write(root, "Sources/Cantrip/RemoteControl/BadRoute.swift", "import Foundation\nimport SwiftUI\n")
            _write(root, "Clients/CantripIOS/Sources/Remote/CantripRemoteModels.swift", "import Foundation\nimport UIKit\n")
            _write(root, "Clients/CantripIOS/Sources/Chat/ChatViewModel.swift", "import SwiftUI\nimport MarkdownUI\n")
            findings = chk.check_module_boundaries(root)
            self.assertEqual(len(findings), 3)
            self.assertTrue(all(f.rule == "module-boundaries" for f in findings))

    def test_file_size_guard_enforces_limit_and_exempt_ceilings(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Sources/Cantrip/Small.swift", "\n".join(["let x = 1"] * 50) + "\n")
            _write(root, "Sources/Cantrip/Exempt.swift", "\n".join(["let x = 1"] * 120) + "\n")
            _write(
                root,
                "Scripts/check-size-baseline.json",
                json.dumps({"maxLines": 100, "files": {"Sources/Cantrip/Exempt.swift": 120}}),
            )
            self.assertEqual(chk.check_file_sizes(root), [])

            _write(root, "Sources/Cantrip/NewGodFile.swift", "\n".join(["let x = 1"] * 101) + "\n")
            _write(root, "Sources/Cantrip/Exempt.swift", "\n".join(["let x = 1"] * 121) + "\n")
            findings = chk.check_file_sizes(root)
            self.assertEqual(len(findings), 2)
            self.assertTrue(all(f.rule == "file-size-guard" for f in findings))


class SwiftUIStackAndMacWindowRuleTests(unittest.TestCase):
    def test_swiftui_stack_safety_catches_deep_modal_and_modifier_chains(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            good_modals = "\n".join(f'            .sheet(isPresented: $s{i}) {{ Text("{i}") }}' for i in range(6))
            _write(
                root,
                "Clients/CantripIOS/Sources/GoodView.swift",
                f"import SwiftUI\nstruct GoodView: View {{\n    var body: some View {{\n        Text(\"ok\")\n{good_modals}\n    }}\n}}\n",
            )
            self.assertEqual(chk.check_swiftui_stack_safety(root), [])

            bad_modals = "\n".join(f'            .sheet(isPresented: $s{i}) {{ Text("{i}") }}' for i in range(16))
            _write(
                root,
                "Clients/CantripIOS/Sources/BloatedModals.swift",
                f"import SwiftUI\nstruct BloatedModals: View {{\n    var body: some View {{\n        Text(\"boom\")\n{bad_modals}\n    }}\n}}\n",
            )
            bad_changes = "\n".join(f"            .onChange(of: v{i}) {{ _, _ in }}" for i in range(26))
            _write(
                root,
                "Clients/CantripIOS/Sources/BloatedChanges.swift",
                f"import SwiftUI\nstruct BloatedChanges: View {{\n    var body: some View {{\n        Text(\"boom\")\n{bad_changes}\n    }}\n}}\n",
            )
            findings = chk.check_swiftui_stack_safety(root)
            self.assertEqual(len(findings), 2)
            self.assertTrue(all(f.rule == "swiftui-stack-safety" for f in findings))

    def test_macos_fullsize_window_init_catches_late_stylemask_mutation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Clients/CantripGatewayMac/Embedded/GoodWindow.swift",
                """
                import AppKit
                func makeWin(_ vc: NSViewController) -> NSWindow {
                    let w = NSWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
                    w.contentViewController = vc
                    return w
                }
                """,
            )
            self.assertEqual(chk.check_macos_fullsize_window_init(root), [])

            _write(
                root,
                "Clients/CantripGatewayMac/Embedded/BadWindow.swift",
                """
                import AppKit
                func makeWin(_ vc: NSViewController) -> NSWindow {
                    let window = NSWindow(contentViewController: vc)
                    window.styleMask = [.titled, .closable, .fullSizeContentView]
                    return window
                }
                """,
            )
            findings = chk.check_macos_fullsize_window_init(root)
            self.assertEqual(len(findings), 1)
            self.assertEqual(findings[0].rule, "macos-fullsize-window-init")

    def test_swift_self_shadow_catches_a_closure_reading_the_name_it_declares(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Sources/Cantrip/Good.swift",
                """
                let (tabs, said) = lock.withLock { (away, notes) }
                let (tabs, notes) = lock.withLock { (Self.away, Self.notes) }
                let (first, id) = rows.map { row(id: $0.id) }
                guard let (first, id) = parse(text) else { return fail(first: first, id) }
                if let (code, text) = failure { close(code, text) }
                let (a, b) = lock.withLock {
                    let b = b + 1
                    return (a, b)
                }
                // let (tabs, notes) = lock.withLock { (away, notes) }
                guard let (index, found) = working.find({ $0.id == step.id }), found.state == .running else { return }
                """,
            )
            self.assertEqual(chk.check_swift_self_shadow(root), [])

            # The line GitHub's Swift 6.3.3 refused on 2026-12-22, and the same over several lines.
            _write(
                root,
                "Sources/Cantrip/Bad.swift",
                "let (tabs, notes) = lock.withLock { (away, notes) }\nlet (a, b) = lock.withLock {\n    (x,\n     b)\n}\n",
            )
            findings = chk.check_swift_self_shadow(root)
            self.assertEqual([(f.rule, f.line) for f in findings], [("swift-self-shadow", 1), ("swift-self-shadow", 2)])

    def test_the_retired_mac_app_may_only_be_named_as_retired(self) -> None:
        name = "Cantrip Gateway" + " Mac"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            _write(root, "docs/good.md", f"The standalone {name} app is retired.\nClients/CantripGatewayMac\n")
            self.assertEqual(chk.check_retired_mac_app(root), [])
            _write(root, "docs/bad.md", f"First line\nOpen {name} on your Mac.\n")
            self.assertEqual([(f.rule, f.line) for f in chk.check_retired_mac_app(root)], [("retired-mac-app", 2)])
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(len(chk.check_retired_mac_app(Path(tmp))), 1)  # not a checkout: never a silent pass

    def test_temporary_homes_go_through_the_wrapper(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            _write(root, "Makefile", "# not mktemp -d\nt:\n\t@Scripts/with-temp-home swift test\n")
            _write(root, "Scripts/good.sh", "D=$(mktemp -d)\ntrap 'rm -rf \"$D\"' EXIT\nF=$(mktemp)\n")
            self.assertEqual(chk.check_temp_home(root), [])
            _write(root, "Makefile", "t:\n\t@H=\"$$(mktemp -d)\"; trap 'rm -rf \"$$H\"' EXIT; true\n")
            _write(root, "Scripts/bad", "#!/usr/bin/env bash\nD=$(mktemp -d)\n")
            _write(root, "Scripts/home.sh", "trap 'true' EXIT\nHOME=$(mktemp -d) swift test\n")
            _write(root, "gate.py", "home = tempfile.mkdtemp(prefix=\"cantrip-verify-home-\")\n")
            self.assertEqual([(f.path, f.line) for f in chk.check_temp_home(root)],
                             [("Makefile", 2), ("Scripts/bad", 2), ("Scripts/home.sh", 2), ("gate.py", 1)])
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(len(chk.check_temp_home(Path(tmp))), 1)  # not a checkout: never a silent pass

    def test_release_arm64_disassembly_stack_analyzer_flags_bloat(self) -> None:
        import importlib.machinery
        import importlib.util

        script = REPO_ROOT / "Scripts/ios-release-launch-check.py"
        loader = importlib.machinery.SourceFileLoader("ios_release_launch_check_test", str(script))
        spec = importlib.util.spec_from_loader("ios_release_launch_check_test", loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        clean_dis = "sub sp, sp, #0x400\nldr x9, [x8, #0x40]\nldr x9, [x8, #0x40]\n"
        self.assertEqual(mod.analyze_arm64_disassembly_stack(clean_dis), (2, 1024, 0))

        bloated_dis = "sub sp, sp, #0x5000\nbl ___chkstk_darwin\n" + ("ldr x9, [x8, #0x40]\n" * 30)
        allocas, max_sub, chkstks = mod.analyze_arm64_disassembly_stack(bloated_dis)
        self.assertEqual(allocas, 30)
        self.assertEqual(max_sub, 20480)
        self.assertEqual(chkstks, 1)


class RepoAndWorkflowIntegrationTests(unittest.TestCase):
    def test_live_repo_passes_make_check(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(CHECK_SCRIPT), "--root", str(REPO_ROOT), "--no-typecheck", "--no-privacy"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_ios_testflight_workflow_resolves_xcode_27_3_dynamically(self) -> None:
        wf = (REPO_ROOT / ".github/workflows/ios-testflight.yml").read_text(encoding="utf-8")
        self.assertNotIn("Xcode-27.1-beta.app", wf, "Must not hardcode removed Xcode-27.1-beta.app path")
        self.assertNotIn("Xcode-27.2", wf, "Must not hardcode the removed ~/Applications/Xcode-27.2 copy")
        self.assertIn("runs-on: [self-hosted, macOS, xcode-27.3]", wf,
                      "Must pin TestFlight job to runners with the xcode-27.3 label")
        self.assertNotIn("xcode-27.2", wf, "The xcode-27.2 runner label no longer exists")
        self.assertIn("xcrun --sdk iphoneos --show-sdk-version", wf)
        self.assertIn('REQUIRED_SDK="27.3"', wf)
        self.assertIn('test "$(xcrun --sdk iphoneos --show-sdk-version)" = "27.3"', wf)
        self.assertIn('test "$SDK" = "iphoneos27.3"', wf)
        self.assertIn('test "$MINIMUM" = "26.0"', wf)
        self.assertIn('--device "iPhone Duo"', wf, "Release smoke check must exercise Duo shell when available")
        self.assertIn("--audit-archive", wf, "TestFlight CI must audit Release arm64 SwiftUI stack frames before upload")

    def _testflight_step(self, name: str) -> tuple[int, str]:
        """Where a step of the TestFlight workflow starts, and its shell script."""
        wf = (REPO_ROOT / ".github/workflows/ios-testflight.yml").read_text(encoding="utf-8")
        start = wf.find(f"      - name: {name}\n")
        self.assertGreaterEqual(start, 0, f"ios-testflight.yml has no step named {name}")
        body = wf[start:].split("        run: |\n", 1)[1]
        lines = []
        for line in body.splitlines():
            if line.strip() and not line.startswith(" " * 10):
                break
            lines.append(line[10:])
        return start, "\n".join(lines)

    def test_ios_testflight_checks_lease_their_simulator(self) -> None:
        # Two uploads were refused on 2026-12-23 over a black launch on a simulator that was already
        # open and turned sideways: the job never leased one. Runs the step's own script.
        lease_at, script = self._testflight_step("Lease simulators from this Mac's pool")
        for check in ("Release launch smoke & arm64 stack safety check", "Live SSE streaming UI gate"):
            self.assertLess(lease_at, self._testflight_step(check)[0], f"{check} runs before the lease is set up")
        with tempfile.TemporaryDirectory() as tmp:
            binary = _write(Path(tmp), "Coding/Cantrip/Cantrip.app/Contents/MacOS/Cantrip", "#!/bin/sh\n")
            binary.chmod(0o755)
            env_file = Path(tmp) / "github_env"
            env = {"HOME": tmp, "PATH": "/usr/bin:/bin", "GITHUB_ENV": str(env_file)}
            proc = subprocess.run(["/bin/bash", "-e", "-c", script], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), f"CANTRIP_BIN={binary}\n")
        without = script.replace("/Applications/Cantrip.app", "/nonexistent/Cantrip.app")
        with tempfile.TemporaryDirectory() as tmp:
            env = {"HOME": tmp, "PATH": "/usr/bin:/bin", "GITHUB_ENV": str(Path(tmp) / "github_env")}
            proc = subprocess.run(["/bin/bash", "-e", "-c", without], env=env, capture_output=True, text=True)
            self.assertNotEqual(proc.returncode, 0, "Without an installed Cantrip the job must stop, not borrow a simulator")

    def test_duo_sdk_flag_is_not_pinned_to_sdk_versions(self) -> None:
        # Pinned to the 27.1 and 27.2 SDKs by name, the flag vanished from the first Xcode 27.3
        # build. Verification/reference/duo_sdk_settings.py checks the resolved value per SDK.
        for project in ("Clients/CantripIOS/project.yml", "Clients/CantripFamiliar/project.yml"):
            project_yml = (REPO_ROOT / project).read_text(encoding="utf-8")
            self.assertIn("    DUO_SDK_FLAG: AGENTGATEWAY_DUO_SDK\n", project_yml, project)
            self.assertIn(
                '"SWIFT_ACTIVE_COMPILATION_CONDITIONS[sdk=iphone*]": "$(inherited) $(DUO_SDK_FLAG)"',
                project_yml,
                f"{project} must enable AGENTGATEWAY_DUO_SDK for every iPhone SDK that has the Duo APIs",
            )
            self.assertNotRegex(
                project_yml,
                r"SWIFT_ACTIVE_COMPILATION_CONDITIONS\[sdk=iphone\*\d",
                f"{project} must not switch the Duo flag on per SDK version",
            )

    def test_ci_workflow_covers_make_check_and_swift_host_verification(self) -> None:
        ci = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn("make check", ci)
        self.assertIn("make test-check", ci)
        self.assertIn("swift test", ci)
        self.assertIn("child-busy-merge", ci)

    def test_check_cli_honors_cantrip_check_base_env(self) -> None:
        env = dict(os.environ, CANTRIP_CHECK_BASE="HEAD", PYTHONDONTWRITEBYTECODE="1")
        proc = subprocess.run(
            [sys.executable, str(CHECK_SCRIPT), "--root", str(REPO_ROOT), "--no-typecheck", "--no-privacy"],
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


class TurnContractCheckTests(unittest.TestCase):
    def _copy_turn_contract_tree(self, root: Path) -> None:
        import shutil
        for rel in (
            "Specs/turn-events",
            "Verification/reference/turn_contract.py",
            "Sources/Cantrip/TurnEvents.swift",
            "Sources/Cantrip/ContextCheckpoint.swift",
            "Clients/CantripGatewayMac/windows/src/main/host/turnEvents.ts",
            "Clients/CantripGatewayMac/windows/src/main/host/checkpointEngine.ts",
            "Tests/DuplexVoiceTests/BackendCheckpointConformanceXCTests.swift",
            "Clients/CantripGatewayMac/windows/tests/checkpoint-host.test.ts",
        ):
            src = REPO_ROOT / rel
            dst = root / rel
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)

    def test_valid_turn_contract_passes_and_broken_schema_or_drift_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._copy_turn_contract_tree(root)
            self.assertEqual(chk.check_turn_contract(root), [])

            # Deliberately break a schema field type in turn-events.v1.json.
            contract_file = root / "Specs/turn-events/turn-events.v1.json"
            original = contract_file.read_text(encoding="utf-8")
            broken = json.loads(original)
            broken["events"]["modelCall"]["fields"]["inputTokens"]["type"] = "bogusType"
            contract_file.write_text(json.dumps(broken, indent=2), encoding="utf-8")
            findings = chk.check_turn_contract(root)
            self.assertTrue(any(f.rule == "turn-contract" and "bogusType" in f.message for f in findings), findings)
            contract_file.write_text(original, encoding="utf-8")
            self.assertEqual(chk.check_turn_contract(root), [])

            # Drift TypeScript policy default away from contract.
            ts_engine = root / "Clients/CantripGatewayMac/windows/src/main/host/checkpointEngine.ts"
            ts_orig = ts_engine.read_text(encoding="utf-8")
            ts_engine.write_text(ts_orig.replace("minToolCalls: 25,", "minToolCalls: 99,"), encoding="utf-8")
            findings = chk.check_turn_contract(root)
            self.assertTrue(any("minToolCalls" in f.message for f in findings), findings)
            ts_engine.write_text(ts_orig, encoding="utf-8")

            # Point a capability row at a non-existent proof test.
            caps_file = root / "Specs/turn-events/capabilities.v1.json"
            caps_orig = caps_file.read_text(encoding="utf-8")
            caps_file.write_text(caps_orig.replace("testClaudeCodeIsNativeOnEveryCount", "testDoesNotExist"), encoding="utf-8")
            findings = chk.check_turn_contract(root)
            self.assertTrue(any("does not exist" in f.message for f in findings), findings)


class BackendContractCheckTests(unittest.TestCase):
    """Rule 12b: a backend can't be missing from the contract, and a failed replay fails `make check`."""

    def setUp(self) -> None:
        import shutil
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        shutil.copytree(REPO_ROOT / "Specs/turn-events", self.root / "Specs/turn-events")
        for rel in ("Scripts/backend_contract.py", "Sources/Cantrip/Settings.swift", "BACKEND-ONBOARDING.md"):
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO_ROOT / rel, self.root / rel)

    def _edit(self, rel: str, change) -> str:
        path = self.root / rel
        before = path.read_text(encoding="utf-8")
        value = json.loads(before)
        change(value)
        path.write_text(json.dumps(value), encoding="utf-8")
        messages = " ".join(f.message for f in chk.check_backend_contract(self.root)[0])
        path.write_text(before, encoding="utf-8")
        return messages

    def test_files_that_do_not_add_up_fail(self) -> None:
        self.assertEqual(chk.check_backend_contract(self.root), ([], []))
        codex, table = "Specs/turn-events/fixtures/backends/codex.json", "Specs/turn-events/capabilities.v1.json"
        self.assertIn("No recorded case for tool.fails", self._edit(codex, lambda v: v["cases"].pop("tool.fails")))
        self.assertIn("empty wire", self._edit(codex, lambda v: v["cases"]["tool.fails"].update(wire=[])))
        self.assertIn("doesn't say where", self._edit(codex, lambda v: v["cases"]["tool.fails"].update(source="guess")))
        self.assertIn("doesn't declare `images`", self._edit(table, lambda v: v["backendContract"]["backends"]["Codex"].pop("images")))
        self.assertIn("leaves out `text`", self._edit(table, lambda v: v["backendContract"]["backends"]["Codex"].update(text="can't")))
        self.assertIn("each backend once", self._edit(table, lambda v: v["backendContract"]["notCovered"].pop("ACP")))
        self.assertIn("Codex steering", self._edit(table, lambda v: v["backendContract"]["backends"]["Codex"].update(steering="can't")))
        (self.root / codex).unlink()
        self.assertTrue(any("Fixtures exist for" in f.message for f in chk.check_backend_contract(self.root)[0]))

    def test_a_failed_replay_fails_and_only_a_pass_is_remembered(self) -> None:
        from unittest import mock
        contract = chk._backend_contract(self.root)
        failed = "BACKEND CONTRACT FAIL Codex tool.fails: no tool\nBACKEND CONTRACT FAILED cases: Codex 11/12\n"
        passed = "| Item | Codex |\n|---|---|\n| tool | pass |\nBACKEND CONTRACT PASS cases: Codex 12/12\n"
        runs = [(1, failed), (0, "Executed 0 tests\n"), (1, "x.swift:1:1: error: no such name\n"), (1, passed), (0, passed)]
        with mock.patch.dict("os.environ", {"CANTRIP_BACKEND_CONTRACT_CACHE": str(self.root / "cache")}), \
                mock.patch.object(chk, "_backend_contract", return_value=contract), \
                mock.patch.object(contract, "can_run", return_value=True), \
                mock.patch.object(contract.subprocess, "run") as run:
            os.environ.pop("CANTRIP_BACKEND_CONTRACT_IN_GATE", None)
            run.side_effect = [mock.Mock(returncode=code, stdout=text) for code, text in runs]
            for expected in ("Codex tool.fails: no tool", "no result", "no such name", "swift test ended with status 1"):
                findings, _ = chk.check_backend_contract(self.root, run_swift=True)
                self.assertTrue(any(expected in f.message for f in findings), findings)
            self.assertEqual(chk.check_backend_contract(self.root, run_swift=True), ([], ["BACKEND CONTRACT PASS cases: Codex 12/12"]))
            self.assertIn("unchanged since", chk.check_backend_contract(self.root, run_swift=True)[1][0])
            self.assertEqual(run.call_count, 5)
            with (self.root / "Specs/turn-events/replay_agent.py").open("a") as file:
                file.write("# changed\n")
            run.side_effect = [mock.Mock(returncode=1, stdout=failed)]
            self.assertTrue(chk.check_backend_contract(self.root, run_swift=True)[0])


class SessionTabSuiteTests(unittest.TestCase):
    """Until 2026-12-23 one failing test ended `make test-session-tabs`, and CI ran only a subset of it."""

    WHOLE_SUITE = "        run: make test-session-tabs\n"
    SUBSET = "        run: CANTRIP_TAB_TEST_ONLY=child-busy-merge make test-session-tabs\n"

    def test_ci_runs_the_whole_suite(self) -> None:
        workflow = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn(self.WHOLE_SUITE, workflow)
        self.assertNotIn(self.WHOLE_SUITE, self.SUBSET, "the subset CI ran before doesn't count")

    @staticmethod
    def _outside_the_runner(source: str) -> list[str]:
        """Lines of the full suite that call a test without the runner, or under another test's name."""
        body = source.split("var suite = SuiteRunner()\n", 1)[1].split("try suite.finish()", 1)[0]
        wrapped = re.compile(r'\s*try await suite\.run\("(test\w+)"\) \{ (?:try )?(?:await )?\1\([^)]*\) \}$')
        return [line for line in body.splitlines() if "test" in line and not wrapped.match(line)]

    def test_every_test_goes_through_the_runner(self) -> None:
        source = (REPO_ROOT / "Tests/SessionTabTests/main.swift").read_text(encoding="utf-8")
        self.assertEqual(self._outside_the_runner(source), [])
        line = '        try await suite.run("testPromptPaging") { try testPromptPaging() }\n'
        self.assertIn(line, source)
        for broken in ("        try testPromptPaging()\n", line.replace('"testPromptPaging"', '"testClaudeUsage"')):
            self.assertEqual(len(self._outside_the_runner(source.replace(line, broken))), 1, broken)


if __name__ == "__main__":
    unittest.main()
