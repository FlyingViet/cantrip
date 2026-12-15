# Separate Claude Code matched comparison

This does **not** fill Codex rows or change the January resume. The Codex
pause is verified by digest, not selected by performance. The first 375
attempts finished 125 triples; attempt 376 was the first configuration of
the next triple. Rerun that entire triple under Claude plus the last 24:
25 task/repetition blocks × 3 configurations = **75 scored attempts**.
The first three count as the live smoke; no additional live smoke calls.
Five tasks have two remaining repetitions, five have three. Only the two
holdout families are represented; this is not a fresh holdout for Codex.

`matched.py build` exports the immutable original (`d6789b05`) and improved
(`57b155bc`) production Swift sources into temporary directories. It compiles
the same test-only `ClaudeMatchedXCTests` adapter in each. Neither replaces the
existing Codex test bundles. Standalone uses the installed Claude Code CLI
directly; both Cantrip configurations use `ClaudeCodeBackend`, its real
mid-turn injection and `MainTabGateEngine` with the pinned public probes,
diagnostics and bounded repair policy. A common transport pins the model,
effort, tool surface and measures the same stream events. It is not a
measurement of the live desktop. The same prompt pair, fixture, independent
hidden grader, and 150-second wall deadline apply to each configuration.

Only the installed Claude client uses its normal first-party Max sign-in.
No API keys are supplied. Before each trial, require the pinned CLI digest,
Max login, model/effort support, all usage windows below 95%, paid usage
disabled and 20 GiB free. One worker, no fallback or auto-updates. Each
attempt uses a new temporary test home and repository; the signed client
retains its sign-in environment with persistence, memory, hooks, user settings,
Chrome and shared MCP disabled. No general shell, browser or native file tools
are available. A local stdio server allows synthetic reads, scoped code writes,
and read-only offline Python checks/samples. It never receives private tests.
No candidate code or transcripts are written to the results checkpoint.

From the repo root on the original Mac, with the exact paused Codex
checkpoint available read-only:

```sh
python3 -B Scripts/coding-pilot/v2/claude/test_matched.py
python3 -B Scripts/coding-pilot/v2/claude/matched.py build
python3 -B Scripts/coding-pilot/v2/claude/matched.py controls
# Explicit live opt-in only. Do not run concurrently.
python3 -B Scripts/coding-pilot/v2/claude/matched.py smoke --subscription-only
python3 -B Scripts/coding-pilot/v2/claude/matched.py run --subscription-only
python3 -B Scripts/coding-pilot/v2/claude/results.py
```

The private checkpoint lives at `.build/claude-matched/results.json`.
Reissue `run` after a resolved infrastructure stop with unchanged pins.
An interrupted pending trial requires inspection; do not clear it automatically.
`results.py` can also take an exported Claude checkpoint and needs no login.
Compare only within this cohort. Cache counts are included once; estimated
API dollars are not subscription charges.
