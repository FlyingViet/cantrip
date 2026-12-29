# Cantrip verification gate

A spec-first check of the protocols that keep breaking, and a gate that remembers every bug it
has been taught. The approach follows Anthropic's [Rattle](https://github.com/anthropics/rattle)
(write the spec, check the real code against it, keep a negative control for every claim); the
code is Cantrip's own, since Rattle verifies x86-64 Linux binaries, not Swift.

```sh
Scripts/verify-gate            # run everything, or reuse the stamp when the sources are unchanged
Scripts/verify-gate --ledger   # the same, and print every bug with its obligations and what is open
Scripts/verify-gate --no-cache # cold run
Scripts/verify-gate --full     # also the simulator suites and `make test`
Scripts/verify-gate --record-client missing        # run the client suites that have no result for these sources
Scripts/verify-gate --record-ci windows-tests=RUN  # or take a finished GitHub Actions run
```

The last line is the verdict:

```
[verify-gate] PASS obligations=40/40 cache_hit=yes source=46992f532e44 unresolved=5 time=0.1s
```

**A pass is not a claim that Cantrip is correct.** It says that every obligation in
[the ledger](ledger/) passed, and every negative control was caught, for exactly the
sources named by the fingerprint. The models are bounded, the mapping from Swift state to spec
variables is written by hand, and the inputs are synthetic. `unresolved_failures` and
`assumptions` in the ledger list what is known to be missing.

## What an obligation is

One check with a stated strength (its tier) and a negative control: the same check run against
a deliberately broken spec, implementation, trace or source, which it must reject. An obligation
whose control is not caught fails.

| Tier | What it shows | Where |
|---|---|---|
| MODEL CHECKED | TLC explored every state of a bounded TLA+ model and no invariant broke; TLC rejects the broken variant with a counterexample. The executable Python form of each spec reaches exactly the same number of states. | [`Specs/tla/`](../Specs/tla/), [`specs/`](specs/) |
| TRACE CONFORMANCE | Seeded runs of the real Swift code, recorded as spec-level states, are replayed through the executable spec: every step must be a transition the spec allows. The control injects a step from the broken variant. | `Tests/DuplexVoiceTests/VerificationTraceXCTests.swift`, [`specs/engine.py`](specs/engine.py) |
| DIFFERENTIAL | A pure function of the real code agrees with a small independent reference on every input in a corpus or grid. The control swaps in a broken implementation. | [`reference/`](reference/) |
| REPLAY FIXTURE | A recorded bug, reduced to a sanitized sequence, is rejected; the corrected sequence is accepted. | [`fixtures/traces/`](fixtures/traces/) |
| SOURCE CONTRACT | A line the stronger tiers rely on is still in the source, in order. The control breaks that line in a copy. The weakest tier: never a bug's only coverage. | [`checks/contracts/`](checks/contracts/) |

Three support categories hold what the gate folds in or keeps for itself: EXISTING SUITE
(`make check`, the seeded `ChildTabMergeFuzzXCTests`, the SSE and relay regression suites),
RECORDED SUITE (a client suite that ran outside the gate, [below](#how-client-suite-results-enter-the-stamp))
and GOVERNANCE (fixtures match their generators, the ledger is consistent). `make check-formal` is
the MODEL CHECKED tier's engine, so its two older specs are checked on every run too. The
simulator fuzz suites (`DuplexVoiceFuzzTests`, `WatchDuplexFuzzTests`), `make test` and the
feature map run through `Scripts/cantrip-verify` with `--full`; they are referenced, not required
for the stamp, because they need simulators.

## How client suite results enter the stamp

The gate never runs a client suite: it requires a finished result, recorded for exactly the client sources being stamped.

An iPhone suite needs a simulator and minutes of building, too much for every gate run. So it runs
once per version of the client code, and the gate reads what it said.

| Suite | What runs | Recorded from |
|---|---|---|
| `ios-tests` | the Hermes unit tests the ledger's client bugs name | `cantrip-verify run ios-client-gate` |
| `familiar-tests` | `CantripFamiliarTests` | `cantrip-verify run familiar-suite` |
| `familiar-stack-audit` | the arm64 stack audit of a Release archive of Familiar | `cantrip-verify run familiar-stack-audit` |
| `mac-home-tests` | `CantripGatewayMacTests` | `cantrip-verify run macos-gateway-home` |
| `windows-tests` | the Windows vitest suite | `cantrip-verify run windows-unified-host-client`, or a Gateway Windows app run |

1. **Record.** `Scripts/verify-gate --record-client NAME` hashes the suite's inputs (the folders and
   files it compiles or reads, plus its command in `docs/feature-map.json`), runs it through
   `Scripts/cantrip-verify`, which leases and releases the simulator, and hashes the inputs again. If
   they moved, nothing is recorded. `missing` stands for every suite without a pass for these sources.
   `--record-ci NAME=RUN` takes a finished GitHub Actions run instead: it must be the suite's
   workflow, have succeeded, and have run on a commit whose inputs are byte for byte the ones here.
2. **Keep.** A pass is one line in [`client-results.jsonl`](client-results.jsonl): suite, input hash,
   verdict, tests passed per class, and where it ran. Commit it with the change, so another Mac or a
   fresh clone can stamp the same sources. It is also kept in the gate's cache folder, for other
   checkouts here. The file merges by keeping both sides' lines (`.gitattributes`).
3. **Require.** Each RECORDED SUITE obligation names the test classes that prove its bug
   ([`checks/client-suites/`](checks/client-suites/)). It passes only if the newest result for the current
   inputs passed and every named class ran with no failure.

What fails the gate: no result, a result for other inputs (any edit to the client's code makes it
stale), a failed result, or a named class or test that didn't run. The message names the suite and the
command that records it. A failure is kept in the cache folder only, outranks an older pass, and also
voids a stamp already given to those sources. `--no-cache` doesn't re-run client suites.

Every one of these obligations has its negative control on each run: the same check is given a
missing, a stale and a failed result, and one without a named class, and must refuse all four.
`gate-client-inputs-complete` checks that a suite's inputs hold every source its project compiles and
every file its tests read outside their folder.

What that means day to day:

- A change to the host alone needs no client run: the inputs are the same, so the result still counts.
- A change to client code needs `--record-client missing` before the gate passes. The shared
  code in `Clients/CantripIOS/Sources` is in every Apple client, so editing it makes four results stale.
- Two client changes that were each recorded still need a new result once merged: nothing has run
  the combination.
- Not in the hash: the Xcode version (it is written in the line), and the package versions Xcode
  resolved, which this repository doesn't track. UI tests and device checks aren't recorded; what still
  needs one stays in `unresolved_failures`.

## The ledger

[`ledger/`](ledger/) lists each recurring bug with its references, install status and
obligations, plus:

- `unresolved_failures`: what is not fixed, not proven or not installed, each with its evidence
  and what would close it. A `probe` is an obligation that is expected to fail while its gap is
  open; when it starts passing the gate fails until the ledger is updated.
- `assumptions`: what no obligation checks.

The ledger fails closed. The gate fails when an obligation the ledger names did not run or did
not pass, when a `fixed` bug has no obligation that executes real code, when a negative control
is missing or not caught, or when an obligation or entry present at the last commit is gone
without a `retired` record that says why.

### One file per entry

Every entry of a list is a file named after its ID, so nothing has to be added in the middle of a shared one:

| Folder | One file is |
|---|---|
| `ledger/obligations/` | an obligation: `tier`, `exercises`, `summary` |
| `ledger/entries/` | a bug, with its install state and obligations |
| `ledger/unresolved/`, `ledger/retired/` | an open gap; an ID that is gone, with the reason |
| `checks/suites/` | XCTest `classes` the gate runs, and `what` they prove. Naming a class here is what makes the gate run it. |
| `checks/contracts/` | a SOURCE CONTRACT: `clauses` and the `mutation` that must break it |
| `checks/client-suites/` | a RECORDED SUITE: the test classes each client suite must show passing |
| `gate/checks/*.py` | an obligation that needs code: `check(run)` returns its result |

Two branches that add different entries merge, rebase and cherry-pick by themselves, with the same
result in either order. `.gitattributes` (`-merge`) makes an entry that both changed a conflict even
where their lines don't touch: git leaves your side in place without markers; take one side, add what
the other changed (`git show :3:PATH`) and `git add` it. This was chosen over a merge driver, which
every clone and worktree would have to configure before it did anything, and over `merge=union`, which
keeps both versions of a changed entry. `make check` and the gate refuse what git can't see: an ID used
twice, a file that isn't its entry (cut short, conflict markers, a missing or unknown field) or that is
named after another ID.

### Adding an obligation (every bug fix and behaviour change)

1. Decide the strongest tier that fits. A protocol bug: extend the TLA+ spec and its Python form
   in `specs/`, and record the real code in `VerificationTraceXCTests`. A pure function: add
   inputs to the corpus or grid and, if needed, the reference. Anything: a replay fixture of the
   bug as it happened (`fixtures/make_fixtures.py`; no names, messages, tokens or paths).
2. Give it a negative control that fails against the bug. Run it and see it fail.
3. Add the obligation's and the bug's files (above). If the fix is not proven by real
   code, not installed, or not yet made, add a file in `ledger/unresolved/` with the evidence.
4. `Scripts/verify-gate --ledger`, then `make check`.

Never delete or loosen an obligation to get a pass. Replace it with a stronger one and record
the old id under `retired` with the reason.

## Stamp, fingerprint and installs

A pass writes a stamp keyed by the SHA-256 fingerprint of every file git tracks or would track,
read from the working tree, so uncommitted edits and new files count. Documentation, generated
charts and CI configuration are left out. Suites cache their own results
under a hash of just their inputs, so an edit to a Python file does not re-run TLC.

| Path | What it checks |
|---|---|
| `make app` | `verify-stamp` runs first: no stamp for the current sources, no build. The message names the files changed since the last pass. The stamp is written into the bundle before signing, and the signed binary's hash is recorded against it. |
| `Scripts/release-mac.sh` | The same three steps as `make app` (stamp required, embedded before signing, signed binary recorded), so a private Developer ID build staged on a source install passes the restart check. |
| `./install.sh`, `Scripts/self-update.sh` | Run the gate, then `make app`. |
| Update or Rebuild from a paired device | Runs `make verify-gate`, then `make app`; a failed gate ends the job with its report and nothing is built. |
| `cantrip restart`, `cantrip daemon restart` | Refuse to install a staged build whose embedded stamp is missing, failed, or was not made for that binary. Release (Developer ID) installs are outside the gate. |
| `Scripts/verify-gate --check-app Cantrip.app` | Says whether an installed app's binary is one the gate vouched for, and whether this checkout has moved on since. |

The override is explicit and logged, never silent: `CANTRIP_VERIFY_OVERRIDE="why" make app`
(or `./install.sh`), and `cantrip restart --unverified "why"`. Each use appends a line to
`~/.cache/Cantrip/verify-gate/overrides.log`. A build made under an override carries that in
its stamp, and `--check-app` never reports it as verified.

Not checked against the stamp: the restart a paired device asks for, the **Restart to Install**
button and the swap of a staged build at launch. They install what `make app` staged, and
`make app` is gated; a build staged under an override goes through them without a second prompt.

Stamps, suite results, build records and the override log live in
`~/.cache/Cantrip/verify-gate` (`CANTRIP_VERIFY_CACHE` moves it). This is a process control, not
a security boundary: anyone who can write that folder can write a stamp.

Requirements: Python 3, Java for TLC (`tla2tools.jar` is fetched once into
`~/.cache/Cantrip/tools`), and Xcode for `swift test`. A cold run takes a few minutes on a
16 GB Mac mini with `-j4`; an unchanged checkout takes under a second.

## Layout

```
Verification/
  ledger/               bugs, obligations, unresolved failures, assumptions: one file each
  checks/               what the gate runs or requires for each obligation without code: one file each
  client-results.jsonl  finished client suite runs, one line each, keyed by the sources they ran on
  specs/                executable forms of the TLA+ specs, and the trace checker
  reference/            independent reference implementations and the phrase corpus generator
  fixtures/             generated, sanitized replay fixtures and the limit-phrase corpus
  gate/                 fingerprint, stamp store, suites, obligations (checks/: one module each), ledger rules, CLI
Tests/VerifyGateTests/  the gate's own tests (make test-verify-gate)
```
