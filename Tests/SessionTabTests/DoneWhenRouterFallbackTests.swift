import Foundation

extension SessionTabTests {
    /// Copilot at its monthly quota failed every Done when check ("the router exited with status
    /// 1"), and paraphrased evidence quotes made good verdicts "invalid decisions". The check now
    /// runs through the backend fallback order and accepts trimmed quotes, never invented ones.
    @MainActor
    static func testDoneWhenRouterFallback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("donewhen-router-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func script(_ name: String, _ body: String) throws -> String {
            let url = dir.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        // Copilot 1.0.129 at its monthly quota, exactly as it printed on 2026-12-18.
        let copilot = try script("copilot", #"""
        echo '{"type":"session.start","data":{"selectedModel":"claude-haiku-4.5"}}'
        echo '{"type":"session.error","data":{"errorType":"quota","errorCode":"quota_exceeded","message":"You have exceeded your monthly quota (Request ID: FIXTURE)","statusCode":402}}'
        echo '{"type":"result","data":{}}'
        exit 1
        """#)
        // Claude Code's tool-free router, quoting the way Haiku did in the replay: emphasis
        // dropped, a label added, a clause skipped.
        let claudeMet = try script("claude-met", #"""
        case "$*" in *--safe-mode*--no-session-persistence*) ;; *) exit 9 ;; esac
        echo '{"met":true,"missing":"","issue":"","evidence":["Syntax check: `/bin/bash -n run.sh` → `SYNTAX_OK` (exit 0)","Zero-arg stub run: \"exit 0, selected `p52v`, `CG_METAL4=1`\""],"needsUser":false,"waitingFor":"","confidence":0.9}'
        """#)
        let claudeNotMet = try script("claude-notmet", #"""
        echo '{"met":false,"missing":"No populated-argument run is shown.","issue":"missingEvidence","evidence":[],"needsUser":false,"waitingFor":"","confidence":0.9}'
        """#)
        let claudeInvented = try script("claude-invented", #"""
        echo '{"met":true,"missing":"","issue":"","evidence":["Launched the game and reached the title screen at 60 FPS"],"needsUser":false,"waitingFor":"","confidence":0.9}'
        """#)
        let input = CantripHomeDoneWhen.Input(
            doneWhen: "Verify the script with zero optional arguments and report when the user can retry.",
            goal: "Fix the launcher.",
            replies: ["### Evidence\n- **Syntax check**: `/bin/bash -n run.sh` → `SYNTAX_OK` (exit 0).\n"
                      + "- **Zero optional arguments**: `/bin/bash run.sh` → exit 0, selected `p52v`, `CG_METAL4=1`, `ARGC=23`.\n"
                      + "The user can retry now."]
        )
        let quota = MessageRouter.Provider.copilot(command: copilot)

        // 1. Before: Home's own backend alone, at its quota. The check fails to run, with the reason.
        do {
            _ = try await CantripHomeDoneWhen.check(input, quota)
            precondition(false, "A router at its quota can't produce a verdict")
        } catch {
            let card = "The check didn't run (\(error.localizedDescription))."
            precondition(card.contains("exited with status 1: You have exceeded your monthly quota"), card)
            print("Done when, Copilot only: \(card)")
        }

        // 2. Through the fallback order: a real pass and a real fail verdict from Claude Code.
        let met = try await CantripHomeDoneWhen.check(input, .chain([quota, .claude(command: claudeMet)]))
        precondition(CantripHomeDoneWhen.outcome(of: met, sendBacks: 0) == .met, "\(met)")
        print("Done when, Copilot → Claude Code: met (evidence: \(met.evidence.joined(separator: " | ")))")
        let notMet = try await CantripHomeDoneWhen.check(input, .chain([quota, .claude(command: claudeNotMet)]))
        let sendBack = CantripHomeDoneWhen.outcome(of: notMet, sendBacks: 0)
        guard case .sendBack(let missing) = sendBack, missing.contains("No populated-argument run") else {
            preconditionFailure("A real fail verdict sends the work back: \(sendBack)")
        }
        print("Done when, Copilot → Claude Code: not met, sent back (\(missing))")

        // 3. Invented evidence is still refused, and every failure names its backend and reason.
        do {
            _ = try await CantripHomeDoneWhen.check(input, .chain([quota, .claude(command: claudeInvented)]))
            precondition(false, "Invented evidence must not pass")
        } catch {
            let text = error.localizedDescription
            precondition(text.contains("Copilot · claude-haiku-4.5: the router exited with status 1: You have exceeded")
                         && text.contains("Claude Code · haiku: the router's verdict was rejected: quoted evidence isn't in the replies"),
                         text)
            print("Done when, all failed: The check didn't run (\(text)).")
        }

        // 4. Home's router skips a backend the limit tracker has at its quota and keeps it last.
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackEntries, settings.agyAuxiliaryRouting)
        defer {
            (settings.backend, settings.limitFallbackEntries, settings.agyAuxiliaryRouting) = saved
            BackendLimitTracker.shared.clear(.copilot)
        }
        (settings.backend, settings.limitFallbackEntries, settings.agyAuxiliaryRouting)
            = (.copilot, [FallbackEntry(backend: BackendKind.claudeCode.rawValue)], false)
        let session = ChatSession()
        defer { session.cancel() }
        guard case .chain(let open) = session.routerProvider, case .copilot = open.first else {
            preconditionFailure("With Claude Code as a backup the router has a fallback: \(session.routerProvider.label)")
        }
        BackendLimitTracker.shared.markLimited(.copilot, message: "You have exceeded your monthly quota")
        guard case .chain(let limited) = session.routerProvider, case .claude = limited.first, case .copilot = limited.last
        else { preconditionFailure("A limited Copilot goes last: \(session.routerProvider.label)") }
        print("Home router with Copilot at its quota: \(session.routerProvider.label)")

        // 5. Quotes Haiku wrote for a real handoff on 2026-12-18 (C2FB5C3C) against its reply.
        let reply = "- **Populated optional arguments**: `HOME=\"$TMPHOME\" /bin/bash /Users/x/run.sh --custom-flag \"hello world\" --val=42` → exit 0, `ARGC=26`, forwarded `[24]=<--custom-flag>`, `[25]=<hello world>`, `[26]=<--val=42>` with quoting intact."
        for quote in [
            "populated optional arguments**: `HOME=\"$TMPHOME\" /bin/bash /Users/x/run.sh --custom-flag \"hello world\" --val=42` → exit 0",
            "Populated-arg run: \"exit 0, `ARGC=26`, forwarded `[24]=<--custom-flag>`, `[25]=<hello world>`, `[26]=<--val=42>` with quoting intact\"",
            "`HOME=\"$TMPHOME\" /bin/bash /Users/x/run.sh --custom-flag \"hello world\" --val=42` → exit 0, `ARGC=26`, forwarded `[25]=<hello world>` with quoting intact",
            "Populated optional arguments: ... `ARGC=26`, forwarded `[24]=<--custom-flag>`",
        ] { precondition(CantripHomeDoneWhen.grounded(quote, in: [reply]), "A trimmed quote is grounded: \(quote)") }
        for invented in ["make test: 42 passed, 0 failed", "exit 0, ARGC=23 and the game ran at 30 FPS on the Studio, verified on hardware",
                         "Launched the game and reached the title screen at 60 FPS"] {
            precondition(!CantripHomeDoneWhen.grounded(invented, in: [reply]), "An invented quote is refused: \(invented)")
        }
        print("Done when router fallback tests passed")
    }
}
