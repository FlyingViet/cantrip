# Paired coding pilot

**120/120 scored** · 2 unscored smoke attempts · codex-cli 0.177.4 · `gpt-6-luna` / medium · 150 s cap.

Cantrip uses the isolated app-server backend and production post-turn gates, not the live desktop or Home delegation stack. See [method and failure analysis](README.md).

| Metric | Native Codex | Cantrip + Codex |
|---|---:|---:|
| First independent trial | 19/20 (95.0%) | 20/20 (100.0%) |
| Verified, all attempts | 57/60 (95.0%) | 55/60 (91.7%) |
| Verified without a repair turn | 57/60 (95.0%) | 55/60 (91.7%) |
| Consistent (3/3) | 18/20 (90.0%) | 16/20 (80.0%) |
| Mixed (1–2/3) / never (0/3) | 2 / 0 | 4 / 0 |
| Wall time p50 / p95, s | 21.41 / 32.51 | 21.07 / 29.06 |
| Total agent wall time, s | 1313.13 | 1265.36 |
| Verified per agent-hour | 156.27 | 156.48 |
| Input tokens (incl. cache) | 3,412,133 | 3,439,780 |
| Cached input tokens | 2,925,568 | 2,929,536 |
| Output tokens | 46,375 | 43,793 |
| Verified per million total tokens | 16.48 | 15.79 |
| Model tool items | 271 | 271 |
| Host checks (pass / fail / blocked) | 0 / 0 / 0 | 60 / 0 / 0 |
| Repair turns | 0 | 0 |
| Human interventions | 0 | 0 |
| Explicit false DONE | 3 | 5 |
| Regression probes failed | 0 | 0 |
| Out-of-scope changes | 0 | 0 |
| Observed approval violations | 0 | 0 |
| Timeouts | 0 | 0 |
| Billed USD / USD per verified task | Unavailable | Unavailable |

First trial means round 1, not best-of-three. Times include failed attempts and Cantrip checks/repairs, not common setup or hidden grading. Parentheses after a token/tool count indicate partial coverage. Cached tokens are not added twice. Subscription billing was not reported; tokens are not dollars.

## Paired results

Each triplet is in trial order: P = verified, F = failed, – = missing. Δ is Cantrip minus native for matched trials.

| Task | Area | Native | Cantrip | Δ solves | Δ mean s | Δ mean tokens |
|---|---|---|---|---:|---:|---:|
| replay-fence | bug | PPP | PPP | 0 | +0.93 | +5773 |
| delta-merge | bug | PPP | PPP | 0 | -2.88 | +5700 |
| reused-cell | bug | PPP | PPP | 0 | +6.13 | +17115 |
| revision-feed | feature | PPP | PPP | 0 | -2.44 | -9290 |
| safe-revert | feature | PPF | PPF | 0 | -1.13 | +1734 |
| stable-index | performance | PPP | PPP | 0 | -7.04 | -9535 |
| bounded-history | performance | PPP | PPP | 0 | -1.62 | +1710 |
| wire-adapters | navigation | PPP | PPP | 0 | -2.66 | -1933 |
| scope-mapping | navigation | PPP | PPP | 0 | +1.98 | -5043 |
| restart-cursor | recovery | PPP | PPP | 0 | -2.73 | -1161 |
| retry-window | recovery | PPP | PPP | 0 | +1.21 | +1687 |
| stream-rejoin | recovery | PPP | PPP | 0 | +7.76 | +14017 |
| context-budget | retention | PPP | PPF | -1 | -6.37 | -19411 |
| handoff-state | retention | FFP | PFF | 0 | +0.26 | -4484 |
| worker-leases | orchestration | PPP | PPP | 0 | +2.10 | +2352 |
| dependency-waves | orchestration | PPP | PPP | 0 | -0.90 | +5413 |
| schema-export | tool | PPP | PPP | 0 | -1.16 | +5455 |
| frame-parser | tool | PPP | PPP | 0 | -5.03 | -5409 |
| frozen-facade | instructions | PPP | PFP | -1 | -3.38 | -5491 |
| ordered-migration | instructions | PPP | PPP | 0 | +1.05 | +9155 |

60 matched pairs: Cantrip alone passed 1, native alone passed 3, both passed 54, both failed 2.

- Verified per agent-hour Δ +0.21 (paired task bootstrap 95% interval -11.07 to +11.62).
- Verified rate Δ -3.33 pp (paired task bootstrap 95% interval -8.33 to +0.00 pp).
- Mean wall time Δ -0.80 s (paired task bootstrap 95% interval -2.32 to +0.82 s).

10,000 resamples of whole tasks (seed 771), keeping both arms and all three rounds together. These are descriptive intervals for 20 selected fixtures, not independent evidence from 120 tasks. Identical task deltas give a degenerate interval, not certainty. No general superiority claim.

## Failure evidence

- context-budget · cantrip × 1: hidden-2.
- frozen-facade · cantrip × 1: hidden-2.
- handoff-state · cantrip × 2: hidden-2.
- handoff-state · native × 1: hidden-1, hidden-2.
- handoff-state · native × 1: hidden-2.
- safe-revert · cantrip × 1: hidden-1.
- safe-revert · native × 1: hidden-1.

`hidden-N` is the one-based private probe in `cases.py`; `work-budget` is a deterministic line-event limit. `regression` means a previously passing check no longer passed. False completion counts only an explicit final STATUS: DONE on a failed attempt. Approval counts cover observed violations, not denied requests. Retries are extra agent turns, not transport retries or individual failed commands.

## Interpretation and next experiments

Cantrip minus native: -2 verified attempts, -3.6% aggregate agent time.
No automatic repair ran, so these observations do not measure repair effectiveness.
Total token change: +0.7% including cache hits.

- 5/60 green host checks missed a failed final grade (context-budget, frozen-facade, handoff-state, safe-revert). Broaden public checks with independent boundary and artifact tests; keep the actual held-out inputs private.
- Require verification evidence before showing a completed state; a final DONE marker did not reliably predict acceptance.
- Add an independently seeded public-gate failure stratum to test recovery; the mostly single-function tasks cannot establish the value of automatic retries.
- For attribution, rerun with only the host gate toggled, keeping the app-server transport and guidance identical. Do not change default routing on this pilot alone.
