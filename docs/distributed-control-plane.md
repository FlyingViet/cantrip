# Distributed control plane: from one host to a cluster of peer devices

| | |
|---|---|
| **Status** | Approved 2026-12-21; phases 1 and 2 in progress, phase 3's [entry spike](#phase-3-entry-spike-results-2026-12-23) done. The owner approved phases 1 to 5 as written and the recommended answer to every item in [section 18](#18-decisions-needed-before-phase-1). |
| **Date** | 2026-12-21 |
| **Decision record** | [ADR 0001](adr/0001-distributed-control-plane.md), changed by [ADR 0002](adr/0002-witness-and-standby-copy.md) |
| **Evidence base** | Repository at commit `9ecb7594` (`origin/main`). Citations are `path:line` at that commit, except section 19, which cites commit `98b5d167`. |

This document describes how Cantrip grows from one host that does everything into
a cluster that can span any number of the owner's devices, while a single device
stays the default and costs nothing extra. It is a design and a phased plan;
phase 1 is being built against it.

**How to read the claims.** A statement about what Cantrip does today carries a
`path:line` citation or names the command that shows it. Statements about
third-party software come from that project's documentation and are listed in
[Unverified claims](#17-unverified-claims-and-what-would-verify-them) until a
spike confirms them on real devices. Everything else is a proposal.

## Contents

1. [Summary](#1-summary)
2. [Goals, non-goals and principles](#2-goals-non-goals-and-principles)
3. [Current state](#3-current-state)
4. [Topologies: one device, two devices, three or more](#4-topologies-one-device-two-devices-three-or-more)
5. [Roles](#5-roles)
6. [State model and the replicated coordinator](#6-state-model-and-the-replicated-coordinator)
7. [Capabilities and placement](#7-capabilities-and-placement)
8. [Private data stays on its device](#8-private-data-stays-on-its-device)
9. [Session mobility](#9-session-mobility)
10. [Device onboarding and offboarding](#10-device-onboarding-and-offboarding)
11. [Cluster secrets](#11-cluster-secrets)
12. [The client endpoint](#12-the-client-endpoint)
13. [Cluster-wide leases and deploy holds](#13-cluster-wide-leases-and-deploy-holds)
14. [Rolling upgrades with mixed versions](#14-rolling-upgrades-with-mixed-versions)
15. [Failure scenarios](#15-failure-scenarios)
16. [Phased plan](#16-phased-plan)
17. [Unverified claims and what would verify them](#17-unverified-claims-and-what-would-verify-them)
18. [Decisions needed before phase 1](#18-decisions-needed-before-phase-1)
19. [Settings and migration](#19-settings-and-migration)

---

## 1. Summary

- **One device is a complete cluster.** A fresh install holds every role in one
  process tree with no extra process, port, replication or election. Windows-only
  works the same way. Nothing below changes that default.
- **Devices are peers with roles.** Any device can be a coordinator, session
  runner, executor or service host, limited only by what it is able to do
  (capabilities) and what the owner allows.
- **State is split in three.** A small *coordination kernel* (membership, who
  owns what, leases, holds, secrets) is the only thing replicated. Session
  transcripts and event logs stay on the device running the session and move
  only through an explicit handoff. Private data never moves.
- **Replication is recommended only from three always-on voters upward**, using
  rqlite (Raft over SQLite) as a sidecar that starts only in that topology.
  Three always-on hosts need nothing else; two hosts can add a lightweight
  **witness-only** voter on any small always-on device (a Raspberry Pi, an old
  Mac, a Linux box, a Windows PC, or a NAS container). Two always-on devices
  without a witness get capacity plus continuous standby replication and
  one-step manual promotion, shipping in the same phase. No topology needs a
  NAS.
- **The Raft leader is not the Cantrip coordinator.** The coordinator is a lease
  row in the kernel with an epoch that serves as the fencing token. A
  witness-only voter can lead the store and never coordinate work.
- **Sessions move at checkpoints.** A context checkpoint already replaces the
  backend's context with a written summary, so it is the natural point to continue
  on another device; the working tree travels as git refs between devices and
  never through the public remote.
- **Clients keep a member list.** Every node accepts client connections and
  forwards to the leader; clients also learn the member list and reconnect
  directly. A Tailscale service name is an optional alias, not the mechanism.
- **Onboarding is one command and one approval tap.** Capability probing, role
  assignment, config sync and a canary period are automatic. AI backend sign-ins
  and OS privacy grants stay manual on each device by design.
- **Secrets are sealed to device keys and kept in the kernel**, so every allowed
  device can use them with no extra server, and a device outside a secret's
  scope cannot read it. AI backend logins are not shared.
- **Five phases, each shippable alone:** device identity and registry; remote
  session runners; replicated coordinator and client failover; services that
  follow health; rolling upgrades.

---

## 2. Goals, non-goals and principles

### Goals

1. Spread work across as many devices as the owner adds, so no single machine's
   memory is the ceiling.
2. Keep working when any one device is off, asleep, restarting or being upgraded.
3. Add or remove a device with almost no manual steps, without weakening trust.
4. Keep one way to reach Cantrip from every client, whichever device is leading.
5. Keep macOS and Windows hosts on the same contract, checked by shared fixtures.

### Non-goals

- Multi-user or multi-tenant operation. The cluster belongs to one owner.
- Running the session engine on Linux. The headless host is macOS only
  (`docs/headless.md:5`); Linux devices take part as witness-only voters, SSH
  or Docker executors and service hosts.
- Moving private data between devices to make a session portable.
- Sharing AI backend logins between devices (owner decision, see
  [section 10.4](#104-steps-that-stay-manual-by-design)).
- Designing around the current workstation crashes. They come from temporary
  benchmark work on one project and are expected to end with it. The design
  treats every device as able to fail at any time, which covers them without
  special cases.

### Principles

- **Single device first.** Every cluster feature is an addition that is absent,
  not merely idle, on one device.
- **Private data is pinned.** What an OS privacy grant unlocks stays on the
  device that holds the grant.
- **Fail closed on doubt.** A job whose outcome is unknown is never re-run
  automatically. This is already the fleet rule
  (`Sources/Cantrip/Fleet/FleetRunnerAndCLI.swift:16-20`, `:352-360`).
- **Cost aware and NAS-free.** No NAS or dedicated server is required anywhere
  a user-facing guarantee depends on it. The store sidecar exists only in the
  three-voter topology, and a witness-only voter fits on any small always-on
  device already on hand. Shared usage limits are tracked once for the cluster
  so two devices do not burn the same quota blindly.
- **Failures become gates.** Each phase adds model-checked or replayed
  obligations to `Verification/ledger/`, as `AGENTS.md` requires.
- **Parity.** Wire contracts are defined once with fixtures that both the Swift
  host and the TypeScript host replay.

---

## 3. Current state

### 3.1 The fleet, by role

Device facts in this table come from the operator's local fleet configuration
and a snapshot the owner supplied; they are not in the repository. Hosts are
described by role only.

| Device | Role today | Notes |
|---|---|---|
| Always-on desktop A (16 GB) | The whole control plane: engine, queue, state, waiters, build queue, gates, simulators, remote endpoint | Snapshot supplied by the owner: about 10 of 16 GB in use with 2 GB of swap, roughly 0.9 GB of it in agent CLI processes. |
| Always-on workstation (48 GB) | Builds and voice; SSH worker | Same snapshot: about 9 of 48 GB in use. Fastest route to desktop A is a Thunderbolt bridge. |
| Laptop (16 GB) | SSH worker | Often offline. |
| Windows PC | SSH worker; can also run the Windows host | Often offline. |
| Two NAS boxes | Docker hosts for other services | Always on. Not part of Cantrip today. |

`cantrip fleet status`, run while writing this, listed four workers with two
online; the laptop and the Windows PC failed their SSH probes.

### 3.2 What runs where, and what ties it to one host

| Area | Today | Evidence | What makes it single-host |
|---|---|---|---|
| Host process | One host per user: the menu bar app, `--headless` or the `--engine` login agent, whichever starts first | `Sources/Cantrip/HostLock.swift:12-22` | A `flock` on a local lock file. |
| Main database | `state.sqlite` under Application Support; payloads over 64 KB go to a `blobs/` folder beside it | `Sources/Cantrip/CantripPaths.swift:81-89` | A local file. |
| Database engine | System SQLite through the C API, one write connection and one read-only connection; WAL, `synchronous=NORMAL` | `Sources/Cantrip/State/StateDatabase.swift:1043-1048` | In-process access; no network path. |
| Schema | `PRAGMA user_version`; a database newer than the binary is refused | `Sources/Cantrip/State/StateDatabase.swift:1058-1070` | No cross-version rule beyond refusing. |
| Tables | `sessions` (with `last_seq`), `messages`, `session_events`, `tasks`, `workspace_records`, `artifacts`, `handoffs`, `background_runs`, `background_jobs`, `idempotency_keys`, `turn_checkpoints`, plus full-text indexes | `Sources/Cantrip/State/StateDatabase.swift:71-326` | Transcripts, events and coordination live in one file. |
| Write rate | Streamed text is coalesced to about one row per 300 ms; tool, queue and turn events are written at once | `Sources/Cantrip/State/StateStore.swift:625-634` | Far too chatty to put through consensus. |
| Run journal | Turn events in `session_events`; after a restart the active run and queue are rebuilt and the run resumes at most twice | `Sources/Cantrip/RunJournal.swift:7-30`, `Sources/Cantrip/ChatSession.swift:214` | Resume assumes the same machine. |
| Resume | A resume preamble carries the original request, the steps taken and the last context checkpoint; some backends rely on their own stored session | `Sources/Cantrip/Session/ChatSessionRecoveryAndActions.swift:675-690`, `:706-720` | Backend session stores are per machine. |
| Context checkpoints | After at least 25 tool calls and a 180,000-token context (with backstops), the agent writes a checkpoint and continues in a fresh context. Claude Code only today | `Sources/Cantrip/ContextCheckpoint.swift:10-26`; commits `8cb9c539..9ecb7594` | The continuation names local paths, lease IDs and simulator IDs. |
| Tree checkpoints | Git trees, including untracked files that are not ignored, pinned under `refs/cantrip/checkpoints/<tab>/<id>/{before,after}` | `Sources/Cantrip/TurnCheckpoints.swift:252-254`, `:319-324` | Refs live in the local clone. |
| Child tab worktrees | Created under the cache folder on `cantrip/child/…` branches | `Sources/Cantrip/ChildTabCoordinator.swift:20` | Local paths. |
| Fleet | `cantrip fleet status/pick/run/fanout/route/ssh/scp/rsync`; workers are `local` or `ssh`; OS `macos`, `windows` or `linux` | `Sources/Cantrip/Fleet/FleetRunnerAndCLI.swift:646-661`, `Sources/Cantrip/Fleet/FleetLoadBalancer.swift:9-42` | Workers are passive SSH targets listed in a hand-edited `workers.json` (`:76-82`). |
| Capability routing | A worker qualifies when the required set is a subset of its capabilities; eight capabilities are macOS-only | `Sources/Cantrip/Fleet/FleetLoadBalancer.swift:127-141` | Capabilities are typed by hand, not probed. |
| Headroom score | RAM 40, CPU 30, free slots 20, disk 10, small local bonus, memory-pressure penalty | `Sources/Cantrip/Fleet/FleetLoadBalancer.swift:521-549` | Reusable as is. |
| Routes | Thunderbolt, then Ethernet, then Tailscale | `Sources/Cantrip/Fleet/FleetSSHRoute.swift:21` | Reusable as is. |
| Leases | `cantrip lease` acquire, release, renew; a JSON file on the host; TTL 30 s to 12 h; reclaimed on expiry or owner exit | `Sources/Cantrip/ResourceLeases.swift:64-80`, `:147-165` | Visible to one host only; identified by a random UUID, so there is no fencing token. |
| Exclusive worker leases | `fleet-exclusive:<worker>` and names listed per worker keep gates off it | `Sources/Cantrip/TieredGates+Fleet.swift:210-222`, `docs/headless.md:205-212` | Must be held on the dispatching host. |
| Build queue | Shims serialise `xcodebuild`, `swift build`/`test` and `swiftc`; 2 slots by default, 4 at most | `Sources/Cantrip/BuildQueue.swift:16-22` | Lock files on one host. |
| Gates | Lanes, a frozen snapshot, and optional offload that pushes the commit to `refs/cantrip/gate` on the worker and runs it over SSH | `Sources/Cantrip/TieredGates+Fleet.swift:611-642` | Simulator, signing, notarisation and upload gates never leave the host (`Sources/Cantrip/TieredGates+Scheduling.swift:119-123`). |
| Simulators | A leased pool with per-tab ownership | `Sources/Cantrip/SimulatorPool.swift` | The pool is local. |
| Upcoming and waits | A JSON store; a wait is a local process identified by pid and start time | `Sources/Cantrip/UpcomingSchedule.swift:7-12` | Process waits cannot outlive their machine. |
| Updates | Version from `git describe`; a build made while Cantrip runs is staged and installed at the next launch; `cantrip restart --when-idle` or `--now` | `Scripts/assemble-app.sh:26-30`, `Makefile:331-336`, `Sources/Cantrip/QueueAndRestartCLI.swift:18-24` | One host, one version. |
| Secrets | A Bitwarden folder is the source of truth; the Keychain is the runtime cache; commands get values through `cantrip secret run`; output is masked | `Sources/Cantrip/Secrets.swift:4-7`, `Sources/Cantrip/SecretKeychain.swift:5-8`, `Sources/Cantrip/SecretMasking.swift:5-7` | The cache is one machine's Keychain. |
| Windows host | A full local host in the Windows app with its own lease file and run journal; no fleet, build queue or gate offload | `Clients/CantripGatewayMac/windows/src/main/host/autonomyEngine.ts:246-250`, `host/runJournal.ts` | Standalone. |

Note: `AGENTS.md` still names a root `windows/` folder and `windows/PARITY.md`.
Neither exists at this commit; the Windows host lives under
`Clients/CantripGatewayMac/windows/src/main/host/`. That is a documentation
drift to fix separately.

### 3.3 Network surface and clients

| Item | Today | Evidence |
|---|---|---|
| Remote API | HTTP on loopback only, default port 8765; one shared bearer token | `Sources/Cantrip/RemoteControlServer.swift:287-295`, `:1033-1037` |
| LAN listener | TLS-PSK on all interfaces with Bonjour; the key derives from the token | `Sources/Cantrip/RemoteControlServer.swift:572-576`, `Sources/Cantrip/RemoteLANProtocol.swift:7` |
| Tailscale HTTPS | Set up by hand with Tailscale Serve; the code only reads the resulting URL | `docs/headless.md:79`, `Sources/Cantrip/CantripCLI.swift:2062-2066` |
| Watch voice | Loopback listener published through Tailscale Funnel; requests are signed with a per-watch P-256 key | `Sources/Cantrip/WatchInternetRoute.swift:4-12` |
| Pairing | A single-use ticket valid 300 s returns the host's one shared token; phones have no per-device credential | `Sources/Cantrip/PairingTickets.swift:25-29`, `Sources/Cantrip/RemoteControl/RemotePairingRoutes.swift` |
| Client hosts | iPhone, iPad, Familiar and the Home window share one saved-server model with a URL, a direct LAN address and a fallback URL per host | `Clients/CantripIOS/Sources/ServerProfiles.swift:13-26` |
| Route order | Bonjour LAN, primary remote, direct address, fallback remote | `Clients/CantripIOS/Sources/Remote/CantripRemoteTransport.swift:249-260` |
| Event stream | Server-sent events with a per-session `seq`; a reconnect replays from memory or SQLite, or sends one `resync` when the gap exceeds 128 | `Sources/Cantrip/RemoteControl/RemoteSSEBroker.swift:186-192`, `Sources/Cantrip/State/StateStore.swift:198-204` |
| Push | The host calls APNs itself with a key file in the user's config folder | `Sources/Cantrip/RemoteNotifications.swift:84-90` |
| Versioning | No API version is exchanged; clients infer missing features from a 404 | `Clients/CantripIOS/Sources/Remote/CantripRemoteAPI.swift:391-396` |
| Private sources | A privacy rule routes `personal`, `mail`, `messages` and similar sources to local models | `Sources/Cantrip/PrivacyGateSettings.swift:135-137` |

The Builds page, the operations board and the share service that run beside
Cantrip have no listener in this repository; Cantrip only reads the Builds
page's manifests (`Sources/Cantrip/CantripHomeBuilds.swift`). Their hosting is
operator configuration and is treated in [section 5](#5-roles) as external
services the cluster can place.

### 3.4 Work in flight that this design builds on

Both items below are in sibling branches that had no commits on `origin/main`
when this was written, so they are described from their working notes and are
**unverified**.

- **Shared turn-event contract.** Normalises turn events and context
  checkpoints across every backend and both hosts, with shared fixtures. Phase 2
  uses it as the runner-to-coordinator wire format.
- **Release train and deploy holds.** Batches finished child tabs onto one
  integration checkout and lets explicit holds block a deploy. Phase 5 turns its
  install stage into a per-node step.

### 3.5 What this adds up to

Slots, backoff, telemetry, leases, the build queue and the simulator pool are
each a lock-protected file on one host. Nothing coordinates two dispatching
hosts and nothing carries a fencing token. The session engine, the durable
state, the client endpoint and every agent CLI process share one 16 GB machine.
The pieces that already point the right way are the capability match, the
headroom score, the route order, the unknown-outcome rule, the gate push over
git, the per-session `seq` with `resync`, and context checkpoints.

---

## 4. Topologies: one device, two devices, three or more

The topology is derived from membership. Nobody picks a mode by hand.

**No topology requires a NAS, and no user-facing guarantee assumes one.** The
single-device, single-plus-helpers and three-or-more-always-on-device
topologies need no NAS at all. A two-always-on-device setup needs no NAS
either: it runs primary and standby with first-class manual promotion, or pairs
a lightweight witness-only voter on any small always-on device ([section 5.1](#51-witness-only-voter)),
where a NAS container is simply one option among many.

**An optional NAS member.** Where the owner already runs a NAS with Docker, it
can join from phase 1 as a *Linux member* (`cantrip-member`, [section 5](#5-roles)):
a small container that holds a device key, is approved with the same one tap,
reports its probe and health, and takes restricted roles only. It adds capacity
and an optional storage target; it never becomes something a topology or a
guarantee depends on. Removing it changes nothing for the other devices.

| Topology | Coordinator | Kernel storage | Failover | Extra moving parts |
|---|---|---|---|---|
| **Single** (default) | The one device | Local SQLite | None needed | None |
| **Single plus helpers** | One fixed device | Local SQLite on the coordinator | None. Helpers add capacity | A node channel to each helper |
| **Pair with manual standby** | Primary, chosen by the owner | Local SQLite on the primary, continuously copied to the standby | Manual promotion (`promote` or phone tap) | A copy stream (no third device) |
| **Cluster** (3 or 5 voters) | Whichever eligible host holds the lease | Replicated store across 3 or 5 voters (hosts or witness-only) | Automatic | One sidecar per voter (no NAS required) |

### 4.1 Single device

One device holds all four roles in one process tree, exactly as today.

- The kernel is a set of tables in a local SQLite file, opened in process.
- There is no sidecar, no cluster listener, no heartbeat and no election. The
  coordinator epoch exists in the data model and is fixed.
- `cantrip cluster status` shows one device with every role.
- Zero setup: installing Cantrip is the whole procedure. No NAS and no
  Tailscale are needed.
- The same holds for a **Windows-only** device. The Windows host implements the
  same local kernel in TypeScript and is checked against the same fixtures.

This is enforced, not assumed: phase 1 adds a gate that fails if a single-device
host starts an extra process, opens an extra port, or regresses start time or
idle memory beyond a fixed budget.

### 4.2 Single plus helpers

The most common small setup: one always-on device plus a laptop or a PC that
comes and goes. The coordinator never moves. Helpers run sessions and jobs when
they are awake. This is what phases 1 and 2 deliver, and it needs no NAS, no
witness and no replication at all.

### 4.3 Two always-on devices

Two voters cannot form a majority when one dies: a majority of two is two. A
two-voter store is therefore *less* available than one device, because losing
either one stops both. Cantrip refuses to configure an automatic two-voter
quorum and explains why.

There are two first-class choices, and both ship in phase 3:

1. **Add a witness-only voter (automatic failover, no NAS required).** A third
   voter that stores only the small kernel log and runs no Cantrip app,
   sessions or work ([section 5.1](#51-witness-only-voter)): a Raspberry Pi, an
   old Mac, a Linux box, a Windows PC, or a NAS container. This forms the
   three-voter cluster of section 4.4 with automatic failover.
2. **Primary and standby with manual promotion (no third device).** Both
   devices actively run sessions and jobs while healthy, and the primary's
   kernel is copied continuously to the standby over the mutual device-key
   channel alongside the peer-to-peer checkpoint and working-tree bundles from
   phase 2. If the primary dies, the owner promotes the standby with
   `cantrip cluster promote <device>` (subject to the same interactive-console
   and local-biometric rules as `approve`, [section 10.2](#102-trust)) or a
   biometric-gated approval tap on a paired phone after confirming the old
   primary is off or unreachable. The signed promotion binds `(target device,
   old epoch, new epoch, approving device's highest-seen membership epoch and
   revocations, nonce, expiry)`: the standby applies any newer signed
   revocations before coordinating so a recent device removal cannot be lost in
   the async copy window. Promotion raises the coordinator epoch, makes the
   standby the active coordinator, and paired clients follow the member list to
   it. If both devices were in fact alive across a partition, peers, runners
   and clients enforce fencing by `(epoch, holder ID)` (breaking any equal-epoch
   tie deterministically); once reconnected, the deposed primary stops
   coordinating and saves its post-split changes as an encrypted, device-local,
   expiring review snapshot (never replicated or auto-replayed; items are
   imported individually, and membership, revocations, client verifiers and
   secret scopes are never imported from the loser).
   As built, the phone tap works while the paired app is open or opened: it
   follows to the standby, which offers the takeover, and nothing is signed
   until the owner uses Face ID or Touch ID
   ([section 12.5](#125-pairing-and-owner-identity-on-every-node)).

### 4.4 Three or more voters

- Voters are always-on, wired devices. Three by default, five at most, always
  an odd number.
- Three or more always-on Cantrip hosts (for example two Macs and an always-on
  Windows PC or third Mac) form a complete voter quorum by themselves and need
  no NAS and no witness at all.
- Laptops and other devices that sleep are never voters. They join as
  ephemeral runners.
- Where an owner has only two always-on work machines, a **witness-only voter**
  ([section 5.1](#51-witness-only-voter)) supplies the third vote so a quorum
  never requires three workstations awake. Running that witness as a NAS
  container is one option, not the baseline.
- A fourth always-on device or second witness sits as a non-voting standby that
  replaces a lost voter with `cantrip cluster voters add`. Four active voters
  tolerate no more failures than three.
- Devices beyond the voters are unlimited. They hold no vote and add no cost to
  elections.

### 4.5 Moving between topologies

- **Single to manual-standby pair:** approving a second always-on host without
  a third voter starts continuous kernel copy from primary to standby.
- **Single or pair to three-voter cluster:** approving a third always-on voter
  (full host or witness-only) exports the local kernel tables into the
  replicated store in one step that can be rolled back, then retires the
  one-way standby copy stream.
- **Shrinking or replacing a voter:** replacing a lost witness in a three-voter
  cluster follows a replace-then-remove order (pair and add the new voter
  before removing the old one so quorum stays at three). Removing a voter
  without a replacement transitions the remaining two hosts into a
  manual-standby pair (never a two-voter store), or back to single mode via
  `cantrip cluster voters off`, which moves the kernel back into local SQLite on
  the main device.
- **As built:** the owner names the voters (`cantrip cluster voters add`);
  approving a device alone starts nothing. The coordinator signs the list,
  numbers it, and gives it to one voter at a time, itself last of those that
  vote already. If the first voters don't get their stores ready within two
  minutes, the list is dropped and nothing has changed.
- **A removed voter** (`cantrip cluster remove`) may be stolen, so it loses its
  vote at once, before any replacement is ready. With three voters the main
  device keeps the records alone from then on; with five, the store forgets it
  and the others restart with a list that no longer has its certificate.

---

## 5. Roles

| Role | Does | Needs | Count |
|---|---|---|---|
| **Coordinator** | Keeps the directory of sessions and work, places work, dispatches the queue, fires scheduled steps, grants leases, serves clients, sends push | The session engine (macOS or Windows host) and the coordinator lease | Exactly one at a time |
| **Session runner** | Runs agent turns: backend CLI processes, the run journal, the working tree | The engine, a verified backend sign-in, the repository | Any number |
| **Executor** | Runs builds, gates, simulators, benchmarks and other jobs | The capability the job declares | Any number |
| **Service host** | Hosts a long-running service: Builds page, operations board, share, the local model API, voice | The service's requirements and its data | One per service |
| **Voter** | Stores the kernel log and votes | Always on. Either a full Cantrip member or a lightweight witness-only voter ([section 5.1](#51-witness-only-voter)) | 3 or 5 |

A device holds any combination its tier permits. Three tiers exist:

- **Members** run a Cantrip host (macOS or Windows), hold a device key and can
  take any role their capabilities allow.
- **Witness-only voters** run the standalone `cantrip-witness` binary or
  container, hold a device key scoped strictly to voting and upgrade health,
  and never run the Cantrip app, sessions or jobs ([section 5.1](#51-witness-only-voter)).
- **Linux members** run the standalone `cantrip-member` binary or container
  (Linux `amd64` and `arm64`; phase 1). It is the seed of the phase 3
  `cantrip-witness`: it holds a device key, joins with one tap, reports the
  probe (OS, architecture, cores, memory, disk, Docker) and its health with the
  protocol version, and obeys cordon, drain and remove. Its roles are limited
  by the tier, not only by probe results: **executor for non-private Linux and
  Docker work** and, if the owner turns it on, **storage** (state backups and a
  bare repository mirror). It is never a coordinator, session runner, service
  host for private data, signer or simulator host, and it never advertises
  `backend:*`, `private:*`, `signing`, `notarization`, `testflight` or
  `simulator`, whatever it claims. It receives only secrets whose scope names it
  explicitly or names the `linux-member` role; "all members" scopes do not
  include it. A NAS container is the expected first home, but any Linux box
  runs the same image, and nothing requires one.
- **Attached workers** are SSH or Docker targets with no Cantrip installed,
  managed through one member. This is today's fleet model
  (`Sources/Cantrip/Fleet/FleetLoadBalancer.swift:9-42`) and it stays, so a
  Windows PC with only OpenSSH or a Linux or NAS box with Docker keeps working
  as an executor or service host.

The division of labour that makes failover cheap: **runners own their turns end
to end.** A runner executes the turn, writes events to its own database and
buffers them if the coordinator is unreachable. The coordinator knows where a
session lives and relays its stream, but a turn never depends on the coordinator
being alive from one tool call to the next.

### 5.1 Witness-only voter

A witness-only voter gives a two-device setup automatic failover without a
third workstation and without assuming a NAS.

- **Form factor and platforms.** Shipped as one small standalone binary,
  `cantrip-witness`, bundling only the cluster identity/upgrade shim and the
  store voter sidecar, plus an OCI/Docker image built from the same binary. No
  Cantrip app, GUI, session engine, AI backend CLI or git toolchain is
  installed. Prebuilt for Linux (`arm64`, `amd64`), macOS (`arm64`, `x86_64`)
  and Windows (`x86_64`, `arm64`), it runs on a Raspberry Pi, an old Mac, a
  small Linux box, a spare Windows PC, or as a container on a NAS. A NAS
  container is therefore just one packaging of the same witness, not a special
  architecture.
- **Install and pairing.** Installed as a background service (`cantrip-witness install`
  wires up `systemd`, `launchd` or a Windows Service) or started from the
  container image (`Witness/Dockerfile`, which includes `ca-certificates` for
  HTTPS verification), then paired with `cantrip-witness join [<address>]` or
  tailnet/Bonjour discovery. When running the container on a NAS without
  Tailscale MagicDNS, map every potential coordinator hostname (for example
  `desk-a.example.ts.net` and `desk-b.example.ts.net`) via `ExtraHosts` /
  `--add-host` or custom DNS so the witness can join and follow a new leader
  on failover. Pairing uses the exact same biometric-gated
  one-tap approval on an owner device as member onboarding
  ([section 10.2](#102-trust)), including the short confirmation code when
  joining off-tailnet. The signed approval binds `role: witness-only`: every
  node enforces that key as a voter only, refusing any runner, executor,
  coordinator, client-gateway or secret-recipient request unless the owner
  later installs a full host and signs a new role-widening approval.
- **Resource budget.** Built for low-power spare hardware and enforced by a
  phase 3 gate: under **64 MB idle RSS** (shim plus store sidecar on the small
  kernel), under **1 percent idle CPU** on a Raspberry Pi-class ARM board,
  under **200 MB of disk** including binary, WAL and snapshots (the kernel
  tables themselves stay in the single-digit megabytes), and only a few
  kilobytes per second of Raft heartbeat and low-rate kernel traffic.
- **What data it holds — and never holds.**
  - *Holds:* only the coordination kernel log ([section 6.1](#61-three-classes-of-state)):
    membership records, public keys, advertised capability strings, the
    coordinator lease and epoch, opaque session-directory rows, work placement
    and intent records, cluster leases, deploy holds, paired-client verifiers
    and upgrade state.
  - *Cluster secrets:* held **only as signed ciphertext envelopes it cannot
    open**. Because a witness-only voter executes no work and is never added to
    any secret's recipient list ([section 11.2](#112-design)), no data key is
    ever sealed to its device key; capturing its disk yields secret names,
    scopes and unreadable ciphertext, never plaintext values.
  - *Session state:* **never.** Transcripts, `session_events`, prompts, queue
    payloads, run journals and working-tree git refs stay on session runners.
  - *Pinned private state:* **never.** Private sessions appear in the kernel
    only as an opaque ID, owning device and state; mail, messages, calendar,
    contacts and personal conversations never reach a witness.
- **Upgrade.** Upgraded one voter at a time by `cantrip cluster upgrade`
  ([section 14.2](#142-order-and-safety)) under the same majority-quorum
  preflight check as full voters. A binary install pins the release signing key
  and the kernel's monotonic minimum version (so a rollback can never downgrade
  below a security floor), verifies the signed artifact and verification stamp,
  swaps `cantrip-witness` and its store sidecar atomically, restarts its
  service and passes a store-health check before the rollout moves on. A
  container install is updated externally by pulling the matching signed image
  digest on its host (no member ever mounts or controls the witness host's
  Docker socket); its version is verified over the authenticated voter channel
  and remains compatible across the standard two-version window.
- **How it shows in `cantrip cluster status`.** Listed in the `DEVICE` table
  with role `voter (witness-only)`, state (`ready`, `offline`, `upgrading`,
  `removed`), its `cantrip-witness` version, and `—` under `LOAD` because it
  exposes zero session or build slots. It is omitted from `CAPABILITIES` and
  `BACKENDS` work-placement lists and counted in the header voter quorum (for
  example `kernel 3 of 3 voters (1 witness-only)`). A witness running in a NAS
  container renders identically to one on a Raspberry Pi or spare PC.

---

## 6. State model and the replicated coordinator

### 6.1 Three classes of state

| Class | Contents | Where it lives | Write rate |
|---|---|---|---|
| **Coordination kernel** | Members and their keys; capabilities; the coordinator lease and epoch; the session directory (owner, session epoch, state, last checkpoint reference); placed work and its intent records; cluster leases; deploy holds; scheduled steps; paired clients; sealed secrets and their audit log; upgrade state; shared usage-limit state | Replicated to voters in a cluster; local SQLite otherwise | Low: per turn, per job, per lease renewal |
| **Session state** | Transcripts, the event log, the run journal, tree checkpoints, working trees, the backend's own session files | The runner that owns the session, in its existing `state.sqlite` | High: several rows a second while streaming |
| **Pinned private state** | Anything read through an OS privacy grant, and the sessions that read it | The device holding the grant, permanently | Any |

Only the kernel is replicated. Putting the whole of `state.sqlite` through
consensus is rejected for three reasons: its write rate
(`Sources/Cantrip/State/StateStore.swift:625-634`), the size of transcripts and
blobs, and privacy, since every voter — including a witness-only device — would
receive private conversation text.

**What the kernel may hold.** Identifiers, device names, capability names,
states, timestamps, epochs and sealed ciphertext. Every session-directory row
holds only an opaque ID, the owning device, epoch and state — titles, previews,
queue text and prompts stay on the owning runner and are served live. Because a
low-trust witness-only voter can lead the Raft store, security-governing kernel
records (membership, roles, revocations, paired-client verifiers, secret
envelopes, coordinator/promote claims and minimum-version floors) are signed by
an owner or holder key and carry monotonic epochs checked by every reader, so a
compromised store voter can at most withhold data, never forge or roll back
trust state. The lease row itself is not signed, so such a voter can also force a
takeover by another eligible host or stop writes. It can't end the voting: closing
the store takes the coordinator's signature. The coordinator undoes a plain forged
close and goes on, but a voter that writes a later epoch into the lease row leaves
the store stuck, with no built-in repair yet. A device that takes over adds every removal it heard of itself, in case a
voter kept one back.

The kernel is reached through one interface, `KernelStore`, with ordered writes,
compare-and-set and change notification. It has a local SQLite backing and a
replicated backing. Phases 1 and 2 use only the local one, so the choice of
replicated store can be confirmed by a spike before phase 3 without blocking
earlier work.

### 6.2 Options for the replicated backing

| | rqlite | dqlite | LiteFS | Litestream plus a lease-based warm standby | etcd beside SQLite |
|---|---|---|---|---|---|
| What it is | Raft over SQLite, reached over HTTP; one Go binary | Raft over SQLite as a C library | A FUSE filesystem that ships SQLite transactions | Streams the write-ahead log to a replica; restore to fail over | A Raft key-value store built for leases and elections |
| macOS | Yes (Homebrew build) | No. Uses a Linux-specific async I/O call | No. Needs FUSE on Linux | Yes | Builds exist; not a production tier |
| Windows | Yes, with a less formal build process | No | No | Yes | Experimental |
| Linux / witness-only (Pi, PC, container) | Yes | Yes | Yes | Yes | Yes |
| Replication | Synchronous by majority | Synchronous by majority | Asynchronous | Asynchronous | Synchronous by majority |
| Automatic failover | Yes | Yes | Lease-based, with possible loss of recent writes | No. It is backup and restore | Yes |
| Fits today's code | Kernel access must go through HTTP. Fine for a small kernel; wrong for `state.sqlite` | Would need a Swift binding and a Linux-only build | Not on a Mac | No code change: it copies an ordinary SQLite file | A second data model beside SQLite |
| Same client on Swift and TypeScript | Yes: plain HTTP and JSON | No | Not applicable | Not applicable | Through its JSON gateway |
| Split-brain safety | Majority quorum | Majority quorum | Depends on an external lease service | Needs an external arbiter for the lease | Majority quorum |
| Cost | One sidecar per voter | n/a | n/a | One 45 MB process per copy | A heavier sidecar per voter |
| Verdict | **Recommended for three or more voters** | Ruled out by platform | Ruled out by platform | Dropped 2026-12-23: a second process in a pair ([ADR 0002](adr/0002-witness-and-standby-copy.md)) | Workable, weaker platform support |

Building Raft into the hosts directly was also considered and rejected: there is
no mature Swift implementation, and two independent implementations (Swift and
TypeScript) that must interoperate is the riskiest possible way to get
consensus.

### 6.3 Recommendation

- **One device, or one coordinator plus helpers:** local SQLite. No replication.
- **Three or five voters:** rqlite, started as a sidecar only in this topology
  (on full host voters and inside `cantrip-witness`), holding only the kernel.
- **Two always-on devices without a witness:** local SQLite on the primary with
  a continuous copy to the standby, built into Cantrip, and first-class manual
  promotion, shipping in phase 3 alongside the three-voter store.
- **Backups:** the same copy mechanism can back up a runner's session state to
  a peer device or optional storage such as a NAS. It is off by default, and
  never enabled for pinned private state unless the owner opts in per device
  with a key that stays on that device.

Why rqlite rather than the alternatives: it is the only option with synchronous
majority replication that runs on macOS, Windows and Linux (bare-metal or
container); its HTTP interface gives the Swift host and the TypeScript host one
identical client with no native binding; and a witness-only voter needs no
session engine.

Why an asynchronous copy alone is not enough for automatic cluster failover: it
does not wait for a second device, so an unattended takeover can lose writes the coordinator already
acknowledged, which for a work queue means a lost or doubly-dispatched job; and
an automatic lease still needs something linearizable to hold it, which is the
very thing being chosen. Paired with explicit owner promotion and an epoch
raise, however, continuous copy fits the two-device manual-standby topology
cleanly without requiring a third device.

### 6.4 The store's leader is not Cantrip's coordinator

Any voter can lead the store, including a witness-only voter that runs no
Cantrip engine. The coordinator is a separate, single row in the kernel:

```
coordinator(epoch, holder, renew_count)
```

- **Renew.** The holder updates `renew_count` every few seconds with a
  conditional write that names its own epoch. If the write changes no row, it
  has been replaced and steps down at once.
- **Take over.** A candidate watches the row. If `renew_count` has not moved for
  the lease period, measured on the candidate's own monotonic clock, it writes
  `epoch + 1` with itself as holder, conditional on the values it last saw.
  Only one candidate's write can succeed.
- **No clock comparison.** Devices never compare wall clocks. Each measures
  elapsed time locally with a clock that keeps counting through sleep, so a
  device that wakes after a nap knows it must stop acting before it does anything.
- **Preference.** Candidates wait a short delay ordered by a priority list, so
  the coordinator settles on the intended device and does not flap.
- **The store's lead follows the coordinator.** Losing the voter that leads the
  store stops every write for two to three seconds, until the others have elected
  another. So a voter that finds itself leading hands that over to the
  coordinator, without which nothing is written anyway (about 50 ms, in which a
  write is tried again). Any other device, a witness too, can then be lost without
  a pause. Nothing depends on it: until then, and with no coordinator, any voter
  leads.

The epoch is the **fencing token**:

1. Every kernel write by the coordinator is conditional on its epoch in the same
   atomic request. A deposed coordinator's writes fail in the store itself.
2. Every command to a runner or executor carries the epoch. A device rejects any
   epoch lower than the highest it has seen.
3. Each session has its own epoch for ownership. A runner that lost a session
   cannot push to the session's refs or append to its log.
4. Actions on the outside world (a push to the public remote, a deploy, an
   upload, a sent message) first record an intent with an idempotency key and
   the epoch. After a failover, an intent without a recorded result is reported
   as "outcome unknown" and waits for the owner. It is never replayed. This
   gives the existing fleet rule a durable record, which it lacks today
   (`Sources/Cantrip/Fleet/FleetRunnerAndCLI.swift:352-360`).

Starting values, to be tuned by the spike: a 10-second lease renewed every 3
seconds, so a dead coordinator is replaced within about 15 seconds.
As built, on one Mac, in several runs of 20 kills each: 11.9 to 13.0 s p95 with three
hosts, 14.2 to 17.0 s with two hosts and a witness. A browser, the Windows app's
router and the iPhone, iPad and Mac apps were each served again within 18.6 s. Liveness
heartbeats between devices stay in memory and are not written to the store; only
state changes are.

### 6.5 macOS constraints the design respects

| Constraint | Consequence |
|---|---|
| A sleeping device cannot vote or renew | Voters must not sleep; laptops are never voters; onboarding checks power settings before granting a vote. |
| Simulators, signing and GUI-bound work need a logged-in session | These capabilities are advertised only when the session exists, and automatic login after a reboot is a one-time admin step. |
| OS privacy grants are per app and per device and cannot be given by software | Private capabilities are opt-in on each device and cannot be delegated ([section 8](#8-private-data-stays-on-its-device)). |
| Signing keys live in each device's Keychain | Signing is a capability of the devices that have the identity. Keys are never exported by Cantrip. |
| A bundled sidecar must be signed and notarised with the app | Part of the phase 3 spike. |
| Local-network permission prompts for helper binaries | Part of the phase 3 spike; may affect how the sidecar is launched. |

---

## 7. Capabilities and placement

### 7.1 Advertised capabilities

Devices advertise; work declares requirements; the coordinator matches. The
existing strings and subset rule stay
(`Sources/Cantrip/Fleet/FleetLoadBalancer.swift:108-141`). What changes is where
values come from.

| Kind | Examples | Source |
|---|---|---|
| Toolchain | `xcode` with versions, `simulator` with runtimes, `swift-macos`, `swift-ios`, `node`, `python`, a Windows toolchain | Probed |
| Hardware | `ram`, `disk`, `cores`, `gpu-metal`, `gpu-cuda`, `arch`, `os` | Probed |
| Credentials on the device | `signing`, `notarization`, `testflight` | Probed for presence only |
| Backends | `backend:<name>` for each AI backend | Probed, and only once the sign-in is verified |
| Private data | `private:mail`, `private:messages`, `private:calendar`, `private:contacts`, `private:mcp:<server>` | Granted by the owner on that device, then verified by probing |
| Session | `gui-session`, `always-on`, `ephemeral` | Probed from power and login state |
| Service | `service:<name>` | Assigned |

Self-declared capabilities are accepted only for attached workers, as today.
For members, a probe is the source of truth and is re-run on a schedule and
after any upgrade.

### 7.2 Requirements and scoring

A unit of work declares hard requirements (capabilities, OS, minimum free
memory, private data, backend) and soft preferences. Placement is:

1. **Filter** by hard requirements, device state (ready, not cordoned, not in a
   canary restriction), exclusive leases and deploy holds.
2. **Score** with the existing headroom formula
   (`Sources/Cantrip/Fleet/FleetLoadBalancer.swift:521-549`).
3. **Adjust** for affinity: the repository is already cloned, build caches are
   warm, the session's last owner. A device with slow or metered connectivity is
   penalised.
4. **Admit.** The chosen device makes the final call against its own local
   slots, build queue and simulator pool. Those stay per device; the coordinator
   asks instead of reading another machine's lock files.

Rules that hold regardless of score:

- Simulator, signing, notarisation and upload work is placed only on a device
  that advertises the capability. Today it never leaves the host
  (`Sources/Cantrip/TieredGates+Scheduling.swift:119-123`); in a cluster it may
  go to another device that genuinely has it.
- A device holding an exclusive lease for benchmark or measurement work takes no
  other work, as today (`Sources/Cantrip/TieredGates+Fleet.swift:210-222`).
- Shared usage limits are recorded in the kernel, so when a backend is limited
  on one device the others know before trying.

---

## 8. Private data stays on its device

1. **A private capability belongs to the device that holds the OS grant.** It is
   opt-in per device and cannot be delegated or proxied.
2. **Work that needs private data runs on that device.** The alternative,
   running the session elsewhere and calling the private tool remotely, would
   put the tool's result into a model context on another device. It is not
   offered.
3. **A session that reads private data becomes pinned.** Its transcript,
   checkpoints and refs never leave. It cannot be moved or failed over. If its
   device is off, the session waits.
4. **The kernel never holds private content**, only an opaque ID, the owning
   device and a state ([section 6.1](#61-three-classes-of-state)).
5. **Clients are the owner's own screens, not nodes.** Private content still
   reaches the owner's phone as it does today. When the device a client is
   connected to is not the session's owner, the recommended behaviour is that
   the client connects directly to the owning device for that session
   ([section 12](#12-the-client-endpoint)), so the content does not pass through
   a third device even in memory.
6. **Two devices may each hold the same grant.** Each reads its own copy from
   the OS. Cantrip does not copy private data between them.
7. **What crosses from a personal conversation into coding work is already
   governed** by the existing privacy routing
   (`Sources/Cantrip/PrivacyGateSettings.swift:135-137`). In a cluster the same
   boundary becomes the boundary between devices: only what may cross that rule
   may cross devices.
8. **Private secrets are sealed only to their devices** ([section 11](#11-cluster-secrets)).

This design does not change which model backend sees what. A private session
still follows the owner's local-or-cloud routing rules on its own device.

A deterministic gate backs rules 2 to 4: randomised placement runs must produce
zero placements of private work off its device, and an attempt to export a
pinned session must fail closed.

---

## 9. Session mobility

### 9.1 What a session is made of

| Part | Today | Portable? |
|---|---|---|
| Transcript and event log | `messages` and `session_events` rows | Yes, as data |
| Per-session event sequence | `sessions.last_seq` (`Sources/Cantrip/State/StateDatabase.swift:97`) | Yes, and it must continue unbroken |
| Context checkpoint | A written block in the transcript (`Sources/Cantrip/ContextCheckpoint.swift`) | Yes, once local references are rewritten |
| Working tree | A checkout or worktree; tree checkpoints under hidden refs (`Sources/Cantrip/TurnCheckpoints.swift:253-254`) | Yes, through git |
| Backend session files | Each CLI's own folder on that machine | No. Not copied |
| Leases, waits, simulators | IDs local to the host | Requested again by name on the target |
| Process waits | A local process | No |

### 9.2 Why the checkpoint is the handoff point

A context checkpoint already ends one backend session and starts a fresh one
from a written summary of goal, state, open waits, next steps, evidence and
workspace. Continuing on another device is the same operation with a different
machine underneath. Nothing has to be copied out of a CLI's private store, which
is why the handoff does not depend on any backend's file format.

### 9.3 The handoff bundle

A session moves as one bundle sent directly from the old owner to the new one
over the node channel:

- session ID and the new session epoch;
- transcript rows and events up to `last_seq`;
- the latest context checkpoint, with the workspace section expressed in logical
  terms (repository key, branch, lease *names*, a simulator *requirement*), which
  the target rewrites to its own paths and IDs;
- a working-tree commit, including untracked files that are not ignored (tree
  checkpoints already capture these, `Sources/Cantrip/TurnCheckpoints.swift:319-324`),
  pushed to a session ref on the target the same way a gate commit is pushed
  today (`Sources/Cantrip/TieredGates+Fleet.swift:637-642`);
- the queue, backend and model settings.

Working-tree refs travel directly device to device (and optionally to a private
bare mirror on another always-on peer or NAS when configured, never required).
They are **never pushed to the public remote**, since an unfinished tree can
contain anything. Ignored files such as local environment files do not travel;
a session that needs one declares it, and the value comes from cluster secrets.

### 9.4 Levels of mobility

| Level | When | How | Loss |
|---|---|---|---|
| Pinned | Private data, GUI-bound work, a folder that is not a repository | Does not move | None; it waits |
| Move between turns | The session is idle | Bundle, then the next turn starts on the target with the resume preamble that exists today (`Sources/Cantrip/Session/ChatSessionRecoveryAndActions.swift:675-690`) | None |
| Move at a checkpoint | Mid-turn, on drain or rebalancing | The coordinator asks for a checkpoint now; the turn continues on the target | None |
| Recover after loss | The runner died or vanished | The new owner starts from the last bundle the old one shipped | Work since the last checkpoint |

To bound that last loss, a runner ships its checkpoint and working-tree ref to a
peer whenever it writes one, not only when asked to move.

### 9.5 Preconditions

- The shared turn-event contract ([section 3.4](#34-work-in-flight-that-this-design-builds-on)),
  so checkpoints work on every backend and on both hosts.
- A repository registry in the kernel mapping a repository key to its remote and
  its path on each device. A device clones on demand.
- The backend is signed in on the target. A device without a verified sign-in
  for a backend is not a candidate for sessions on that backend.

### 9.6 Ownership safety

A session has one owner, recorded in the kernel with a session epoch. A move or
a recovery raises it. An old owner that comes back finds a higher epoch: it
stops the turn, cannot push to the session ref, and keeps its local work as an
orphan ref for manual recovery. External actions with no recorded result are
surfaced, never repeated.

### 9.7 As built in phase 2

Where the build is more exact than, or differs from, 9.1 to 9.6:

- **Copies go out more often than checkpoints.** A runner sends one when the tab
  arrives, when a turn starts and ends, and after a finished step at most once a
  minute (a tenth of the time for a project that takes long to pack). A backend
  writes a context checkpoint too rarely to bound the loss. The coordinator keeps
  one whole copy per tab and no peer does.
- **A recovery lands on the coordinator**, where the copy is. From there the tab
  moves on like any other. The grace period is three minutes, and this device's own
  sleep doesn't count towards it.
- **Only a tab that was working is recovered by itself.** An idle one waits for its
  device; choosing the main device brings it home from its copy.
- **A runner that restarts starts nothing** until the coordinator's signed answer
  says that the tab is still its own. The answer and the take-over hold the same
  kernel lock, so one of them comes first.
- **A tab that turns private takes its copy back**, and there is nothing to go on
  from afterwards. It still asks the coordinator before it acts outside its device,
  without saying what it does, so it can't act beside a tab that went on.
- **Event numbers jump by 100,000 on a recovery.** A client may have seen numbers
  the lost device gave out after its last copy. A client that is ahead of the tab
  gets one `resync`, never "you have everything"
  (`Specs/tla/SSERemoteOwner.tla`).
- **A device that is removed or leaves** stops the tabs it runs and keeps them as
  its own. The coordinator reopens each as it was when it left, and asks before
  anything the device did since is done again.
- **Sleep hands over working tabs only.** The device holds macOS's sleep notice
  for up to 24 seconds (macOS allows 30) and tells the coordinator, which moves each
  working tab home at its next step. Idle tabs stay: they lose nothing by waiting.
  What misses the 24 seconds is recovered like a lost device's.
- **Automatic placement is a move before the first message** (section 7.2). It is off
  until the owner turns it on, and only a new tab's first message from the user, in a
  Git project, chooses. The score is half free memory and half free slots (working tabs
  count as taken), plus a tenth of the scale for a device that has the repository. Warm
  build caches, the last owner and slow links are not weighed: the probe doesn't report
  them. The other device has a minute to get ready; then the message runs here.
- **Item 8 is measured per working tab.** Every five minutes the coordinator notes the
  footprint of the agent programs it started (compressed and swapped memory count), its
  swap, and the tabs working here and elsewhere. `cantrip cluster memory` divides by all
  working tabs, so a quiet day isn't a saving, and compares with the samples taken while no
  tab worked elsewhere. It gives a verdict only after 24 measured hours. A single device
  measures nothing.
- **Drain brings every tab home**, idle ones too, and a device counts as drained only
  when none is left there, or at the drain's deadline.
- A member is a device the owner approved, and what its agents wrote becomes part of
  a tab's context when it comes home. What it sends can't widen the tab's
  permissions, open another project, leave the project's folder through a link or
  move a branch the main device already had.

---

## 10. Device onboarding and offboarding

Target: as automatic as security allows.

### 10.1 Discovery

A fresh install never joins a cluster unasked. It can offer itself, and then an
owner adopts it (owner decision, 2026-12-21; until then a fresh install could
only ask to join).

- **Ready to adopt.** A device that is in no cluster can show a *Ready to adopt*
  screen: on first run, or later from Settings › Devices. The screen shows a
  six-digit code, and only while it is open does the device announce itself on
  the local network. A main device lists it under *Add a device* while its
  own Devices page is open. The rules are in
  [section 10.2](#102-trust), *Adopting on the local network*.

- **Tailnet.** It asks the local Tailscale client for peers and requests a small
  discovery document from each. The document holds a cluster ID, a display name
  and supported protocol versions, and nothing else. A member serves it only to
  a peer that Tailscale reports as the owner's own device or as carrying the
  cluster's tag, never to a device shared in from another tailnet.
- **Local network.** Bonjour, which the LAN listener already uses
  (`Sources/Cantrip/RemoteLANProtocol.swift:7`).
- **Manual.** `cantrip cluster join <address>` or a QR code from an existing
  member.

If a cluster is found, first-run setup offers "Join this cluster" and shows the
cluster's name and the fingerprint of its key. The owner confirms on the new
device before it accepts any config or secret, so a device cannot be drawn into
someone else's cluster. Declining leaves a normal single device. For adoption,
opening the screen and reading its code out is that confirmation: a main device
that was not given the code cannot finish.

### 10.2 Trust

Being on the network is never enough.

1. The new device creates a device key pair. The private half stays in the
   Keychain on a Mac or the Windows credential store.
2. It sends a join request with its public key and a nonce.
3. The leader checks the caller's tailnet identity with the local Tailscale
   client. This is asked of Tailscale, not claimed by the device.
4. The request appears as an approval card on the owner's paired devices. The
   card shows the identity Tailscale verified, not the name the device sent;
   any text the device supplied is truncated and shown as plain text.
5. **One tap**, behind the biometric approval the clients already use
   (`ROADMAP.md:45`), admits the device. The paired device signs the approval, so any node can check it
   and a single compromised node cannot admit a device alone.

What makes one tap sound:

- **The signature covers the whole request:** request ID, the new device's
  public key, its tailnet node ID, the roles being granted, the nonce and an
  expiry. An approval cannot be replayed for another key or widened to other
  roles.
- **The signing key is itself gated by biometrics** in the secure hardware of
  the approving device, not only by a screen in the app.
- **A request arriving over the tailnet** is already bound to a verified device,
  so the tap is enough.
- **A request arriving any other way** (Bonjour, a manual address) has no
  verified identity. The new device shows a short code and the owner types it
  into the approval card; the code is bound into the signed approval.
- **Limits.** A request expires after five minutes and allows three attempts at
  the code. One pending request per device, and requests are rate limited, so
  approval cards and notifications cannot be flooded.
- **An approval signed by an owner device that has since been revoked** is
  refused.

`cantrip cluster approve` and `cantrip cluster promote` on an existing member's
console are the fallbacks when no paired device is at hand. Both require an
interactive terminal and a local password or biometric prompt, and both are
refused when run by an agent, inside the agent sandbox, through the remote API
or under `cantrip secret run`.

**Adopting on the local network.** The usual way to add a device at home. The
terminal command stays for a device somewhere else.

1. The new device shows *Ready to adopt* with a six-digit code and announces
   `_cantrip-adopt._tcp` with Bonjour. The announcement holds a random ID and
   nothing about the owner; the device answers a hello with its name, system,
   device public key, a nonce and an expiry.
2. The main device browses for it only while its Devices page is open, on
   itself or on a paired phone that is showing it: three seconds when *Find a
   Device to Adopt* is pressed, and the same short look every 20 seconds while
   the page stays open. Nothing browses in between, and a device that stops
   answering leaves the list after a minute.
3. The owner taps **Adopt**, types the code and confirms with the same biometric
   approval as a join. The approval is signed first. It covers the new device's
   public key, roles, nonce, expiry and the code, exactly as for a join.
4. The main device checks that signature before it contacts the new device, so
   nobody without an owner's key can spend a guess. Then both sides prove the
   code to each other and the join is admitted by the same kernel call, with the
   same roles, as any other.

| Rule | How it holds |
|---|---|
| **The code proves both sides and keys the encryption** | A password-authenticated key exchange: CPace over X25519 with SHA-512, the main variant of the CFRG draft, on the X25519 and SHA-512 both hosts already have in libsodium plus the draft's small hash-to-curve step. Its result keys everything sent afterwards. The code is never sent and is not used as a TLS pre-shared key: six digits could be guessed offline from one captured handshake. With CPace an attacker who records or relays traffic learns nothing to test guesses against, and an active one gets one guess per attempt. |
| **Bound to the device on screen** | Both device public keys, the nonce and the expiry go into the exchange. Swapping any of them on the way makes the proof fail. |
| **Few guesses** | A wrong code ends the attempt on both sides. The third wrong one replaces the code; the tenth closes the screen. The code also changes every five minutes. |
| **Local between the two devices** | The listener and the main device's connection use Wi-Fi and Ethernet interfaces only, and each side refuses a peer whose address is not in the subnet of the interface it came in on. Tailscale addresses (and any tunnel interface), relays and loopback are refused. The rule is about the two devices, not about the person: an owner's phone may look, set itself up and approve from anywhere (*Approving from anywhere*, below). |
| **Never in a cluster before** | A device that is a member, coordinates a cluster or has a pending request does not show the screen, announce or answer. One that left or was removed keeps a mark, and is adoptable again only after the owner turns on **Allow adopting this device** at that device. The same switch turns adoption off on a device that was never in a cluster. It can't be changed from another device or by an agent. |
| **Owners only** | Adopt is refused for agents, hooks, the sandbox and `cantrip secret run`, exactly like `cantrip cluster approve`. There is no command that opens the screen or prints the code. Opening the screen, and allowing adoption again, each need the new device's owner too (Touch ID or password, Windows Hello, or Face ID on an iPhone as below): whoever reads the code can take the device, and a program running as the owner could press the button. |
| **The code stays with the owner** | It is kept in memory only, and is not in the log, the settings API, the hello or a crash report. View Mac and Cantrip's own screen captures leave the window out. The one other place it can appear is the owner's iPhone, sealed for it on the way. |
| **Never open unseen** | The Devices page says while a device is ready to adopt, and any paired device can stop it. It stops by itself after 15 minutes. |

Two limits. A Tailscale subnet router or a VPN that rewrites addresses makes a
distant peer look local, because it really does connect from a local address;
then the code and the owner's approval are what protect the device. On Windows
only physical adapters count, so a PC whose network runs through a Hyper-V
virtual switch can't adopt or be adopted this way and uses the join command, and so
does a PC without Windows Hello. Someone on the same network can also get in the
way, by holding the new device's few connections or announcing fake devices; that
delays an adoption but can't complete one. Software that already runs as the owner
with its own screen-recording permission can read any window, this one included. And after
adoption a member still talks to the main device over its encrypted address
(Tailscale Serve), as every full member does, so the main device offers Adopt
only when it has one, and the new device checks that it can reach it before
accepting.

*The first cluster.* On the main device its own owner confirms, and the cluster
starts once both sides proved the code. *Use This Device to Approve* on a phone
creates a cluster of one. The phone may approve in it at once when it proves
itself as below; otherwise it waits, and the owner confirms it on the main
device before it can adopt anything.

**Approving from anywhere** (owner decision, 2026-12-21, replacing the rule of
earlier that day that the phone had to be on the local network). An owner's
paired phone approves from any network: cellular, Tailscale or a relay. The
network it is on says nothing about who holds it, so these rules carry the
weight instead:

| Who | May do | From where | Proof |
|---|---|---|---|
| A phone that can approve | Approve a join, Adopt, remove, change a signed setting | Anywhere | Its signature, from a key in its secure hardware that Face ID unlocks |
| The **first** phone ever, an iPhone or iPad running Cantrip, while the main device is still alone | Become an approver without a visit to the main device | Anywhere | An app attestation (below) and a signature by its new key |
| Any later phone, or a client that can't attest | Ask to become an approver | Anywhere | The owner confirms it on the main device, which shows the key's fingerprint and marks a client that didn't attest *Unverified* |
| An iPhone or iPad paired with a **new** device | Get that device's adoption code | Anywhere | Face ID and an app attestation |
| Any paired client | Look for devices; stop a device offering itself | Anywhere | The pairing token. Neither gives anything away |
| An agent, a hook, the browser | None of the approvals, and never the code | | |

*What proves the phone is the owner's.* The pairing token alone can't: an agent
on the device may be able to read it, and a new device has no cluster and so
knows no approver keys. Apple's **App Attest** adds what an agent lacks. An
iPhone's secure hardware makes a key and Apple certifies that it belongs to the
genuine Cantrip app on genuine hardware, for one statement the host chose. A
program on a Mac or PC can't produce that, whatever files it can read. The app
itself refuses to ask for the statement before Face ID, and because the app is
certified to be the genuine one, that refusal can be relied on. Any host can
check the result offline against Apple's published root certificate; nothing is
configured and nobody is asked over the network. It proves a person with a real
iPhone and Cantrip, not which person: see *What this leaves open*.

1. The phone asks for a challenge (`cluster.challenge`): a random nonce, used
   once, valid for five minutes, and the host's device public key.
2. After Face ID (biometrics only, no passcode, and never as an iPhone app on a
   Mac) it attests one canonical text, whose first line names its purpose. To
   set itself up: `phone-enroll` with the host's key, the nonce, and its
   approver ID, name and public key. To get a code: `phone-code` with the host's
   key, the nonce, its name and a public key made for this one answer.
3. The host takes the nonce out of its own list first, so it counts once
   whatever follows, and refuses one that isn't there or has expired. It checks
   the certificate chain up to Apple's App Attest root and its dates; that the
   attestation covers exactly that text; that the key, the credential ID and a
   counter of zero agree; that the app is exactly Cantrip's team and bundle ID;
   and that it is the production service. Apple's *validation category* has to
   say TestFlight or App Store. That check matters: a Mac can attest too, and a
   build signed with a developer certificate, which an agent on a developer's
   Mac could make, is category 3 and is refused. The certificate also has to name
   iOS (`iphoneos`). Apple shows that field but doesn't document it, so a
   certificate without it is refused rather than guessed about.
4. Setting up: the host also checks the phone's signature over the same text. It
   adds the phone as the coordinator only while the cluster has one device and
   **has never had an approver**. That is a permanent mark, checked and set in the
   same database transaction as the phone, so stopping a phone doesn't reopen
   the door and two phones can't both be first. Otherwise the phone waits for
   the main device, as before. A request without a proof can't replace a waiting
   one that has it, and the main device's Touch ID or Windows Hello prompt says
   when a device is unverified. The host says what it did in its log, and the
   phone is listed under *Who can approve*, where the main device can stop it.
5. A code: the host starts offering the device if it wasn't, and answers with
   the code and its expiry **encrypted to the phone's one-time key** (P-256 key
   agreement, HKDF-SHA-256 bound to the attested text, AES-256-GCM), signed with
   the device key the challenge named. Whoever holds the pairing token and reads
   the answer sees only that. The phone checks the signature, shows the code on
   its own Devices page, and offers it when the owner adopts **the device with
   that same key**. It never goes to a chat, a notification or the clipboard, and
   the page covers it while iOS reports that the screen is being recorded or
   mirrored. The Adopt sheet then says the code is filled in, without its digits.
   No window opens on the new device, where nobody may be looking; its
   Devices page and a notice say which phone the code went to, never the code.

**Action cards** (2026-12-22). A phone that can approve also
approves the host's action cards from any network. For each approval it asks
for a challenge (`POST /api/v1/actions/{id}/challenge`), then signs and attests
one `phone-card` text: the host's key, the nonce, the card's ID, revision and
payload digest, a hash of what the card said on the phone, and its approver ID.
The host builds that text from its own card, takes the nonce first, checks the
attestation as in step 3, and accepts only a phone whose enrolment carries the
founding device's signature. A member learns those phones from the
coordinator's heartbeat. The phone keeps the key each paired Mac first showed it,
signs nothing when a different one comes back, and names the Mac when it asks
for Face ID. A request without a proof is refused at once with the
ways to approve. A dialog opens on the host only when a client asks for it
(`confirm: "mac"`), one at a time and never on the main thread; its *Approve*
counts for the revision it showed.

What this leaves open:

- A phone that can approve now also approves action cards, including one that
  lets a repository's merge checks run commands on that Mac. Stopping it ends that
  too; a member that can't reach the coordinator learns of it at its next
  heartbeat.
- A client with only the pairing token can open the dialog on the Mac's screen.
  It approves nothing unless someone there presses *Approve*.
- Someone who has **both** a device's pairing token and an iPhone with the
  genuine app could set up that phone as the first approver of a main device
  that never had one, or get a new device's code. That is more than the token
  gives by itself: an approver decides which devices join and signs shared
  permissions, and changing the token doesn't undo it. For a new device the
  approver's signature is no obstacle either, because the thief's own main
  device can sign, though it still has to be on the new device's local network.
  The limits are that the door closes for good with the first approver, that
  each use is announced on the device, and that a build with this code goes only
  to internal testers. That last limit ends with an external TestFlight build or
  an App Store release, when anyone can get the app. **Before either**, both
  uses need a secret read at the device (a pairing QR made after Touch ID, or
  Windows Hello). It isn't built, because it can't help an owner who is away.
- An agent that can upload TestFlight builds could ship a changed app, which
  Apple would certify as genuine. Whoever holds the upload credentials is
  trusted with these approvals.
- A screenshot, or iPhone Mirroring if iOS doesn't report it, can show the code
  while the owner has it open.
- A client with only the pairing token can ask to become an approver on a device
  without a cluster, which starts a cluster of one there. It then waits and can
  approve nothing, but that device can't be adopted until its owner deals with the
  request. It's refused while the device is ready to adopt.
- The phone learns the host's key with the challenge, not when it pairs. A
  paired device that was taken over could pass on another one's challenge.
- Removing the app, or setting up Face ID again, ends a phone's key; the next
  one is a later phone and is confirmed on the main device.

A phone that can't attest (an old iOS, no connection to Apple) is told so and
uses the device's own screen. Windows and browser clients can't attest, so they
don't get a code.

**Recovery key.** When the second device joins, the cluster creates an offline
recovery key that the owner stores outside the cluster, for example in a
password manager. It can sign an approval or a removal when no owner device
survives. Without it, losing the only owner device would leave nobody able to
remove it.

**Automatic approval** is off by default. When the owner turns it on, a device
is admitted without a tap only if the request arrives over the tailnet and
Tailscale reports that the device carries the cluster's tag. Two notes:

- In Tailscale a tagged device no longer has a user identity; the tag replaces
  it. So "owned by the same user *and* tagged" cannot both be observed. The tag
  is the owner's assertion, because only a tag owner can apply it.
- An automatically approved device starts as a runner and executor only, for
  work that needs no secret. A vote, a service-host role, signing work and
  **every** secret, including those scoped to all members, wait for the tap.

### 10.3 Automatic after approval

| Step | What happens |
|---|---|
| Capability probe | OS and version, architecture, memory, disk, cores, GPU, installed Xcode versions, simulator runtimes, presence of signing identities, the Windows toolchain, installed backends and whether each is signed in, power source and sleep settings, available routes. |
| Role assignment | A desktop that stays on is a runner and executor and is *offered* as a voter. A laptop or anything on battery is an ephemeral runner and executor and is never a voter; its turns move at a checkpoint when it sleeps. A `cantrip-witness` device joins strictly as `voter (witness-only)` and skips config sync, secret re-sealing, repository cloning and the gate canary, running a store-quorum health check instead. A `cantrip-member` (Linux member, for example a NAS container) joins as `executor (linux)` plus `storage` if the owner enables it, skips config sync and the gate canary, and receives only secrets scoped to it. Another device with no engine is an attached executor or service host only. |
| Config sync | Cluster-scoped settings, agent policy, the skills and rules library, server definitions without credentials, and the repository registry. Device-scoped settings and private grants do not sync; "device, seeded" settings are offered to the new device as starting values. The scope of every existing setting, the sync and conflict rules and the one-time migration are in [section 19](#19-settings-and-migration). Anything that can cause code to run on a device (hooks, tool-server commands, skills, policy) is versioned and signed with an owner device's approval; a device applies only signed versions, so one compromised member cannot push commands to the rest. |
| Secrets | Secrets whose scope includes the new device are re-sealed to its key by a device that can already read them ([section 11](#11-cluster-secrets)). |
| Repositories | Cloned on first need, not up front. Worktrees are created per session. |
| Canary period | The device takes light work first: read-only tasks and light gates. Its first gate results are compared with a trusted device running the same commit. After a set number of agreeing results it takes heavy work. Disagreements or failures send it back to canary and raise an alert. |

### 10.4 Steps that stay manual by design

| Step | Why it stays manual |
|---|---|
| **The owner signs in to each AI backend on the device** | Owner decision: backend logins are not shared through the cluster. Each device has its own login, so one device can be signed out without touching the others, and rotating refresh tokens are never shared between machines. A device stays **out of session-runner placement for a backend until that backend's sign-in on the device is verified** by the probe. |
| **Granting access to private data** | The OS does not let software grant it, and per-device opt-in is the privacy boundary. Without the grant the device simply has no private capability. |
| **Automatic login and disk unlock after a reboot** | An admin choice with security consequences. It is needed only where unattended recovery of a GUI session matters (simulators, signing). |
| **Signing certificates and profiles** | Private signing keys are installed by the owner. Cantrip detects them and never exports them. |
| **Tailscale sign-in and tagging** | Belongs to the tailnet's admin. |
| **Turning on SSH for an attached worker** | An OS setting; only needed for the agentless tier. |
| **Power settings on a voter** | A device may only vote if it does not sleep; the owner confirms this once. |

The probe reports each pending manual step by name in `cantrip cluster status`
and on the device's row of the Devices page in Settings
([section 19.4](#194-the-devices-page)), so nothing is silently missing.

### 10.5 Offboarding

Planned removal:

1. `cantrip cluster drain <device>`: no new placements; running turns finish or
   checkpoint and move; jobs finish or are cancelled at the deadline; leases are
   released; services move; the coordinator lease is handed over if held.
2. `cantrip cluster remove <device>`: its key is revoked in the kernel and
   refused by every node; it is removed from the voters one membership change at
   a time and never below a majority; secrets sealed to it are re-keyed.
3. The device erases its cluster material: key, synced config, kernel copy and,
   if asked, cached repositories.

A lost or stolen device: `cantrip cluster remove <device> --lost`, approved from
a paired device or with the recovery key. The key is revoked at once and the
membership epoch rises, so every node refuses the device, including nodes that
were offline when it happened and learn the new epoch on return. Its sessions
resume elsewhere from their last shipped checkpoint, and every secret it could
read is listed for rotation at its source, because revocation cannot recall a
value the device has already seen. On the lost device itself, disk encryption is
the only thing protecting its key at rest. The owner is reminded to sign the device out of each AI backend
and remove it from the tailnet.

### 10.6 Commands and the status view

```
cantrip cluster status [--json]
cantrip cluster join [<address>]              # on a new host member away from home; at home, Adopt it (10.2)
cantrip-witness join [<address>]              # on a new witness-only voter
cantrip-member join <address>                 # on a new Linux member (container or binary)
cantrip cluster approve <request>             # on a member, or one tap on a paired device
cantrip cluster cordon | uncordon <device>    # stop or resume new placements
cantrip cluster drain <device> [--deadline 10m]
cantrip cluster remove <device> [--lost]
cantrip cluster voters add | remove <device>
cantrip cluster promote <device>              # promote standby in a 2-device pair (or phone tap)
cantrip cluster upgrade [--device <device>] [--pause | --resume | --abort]
cantrip cluster dissolve                      # back to one device
```

Device states: `joining`, `canary`, `ready`, `cordoned`, `draining`, `drained`,
`suspect`, `asleep`, `offline`, `removed`. As built, a `ready` or `canary` device that
hasn't reported for a minute shows as `not-reporting` with its last report; the stored
state stays as it was ([how](cluster.md)).

The same view, with the same actions, is the Devices page in Settings on every
client ([section 19.4](#194-the-devices-page)). Adopting has no command: it needs
the code on the new device's screen and an owner's tap, so it lives only there.

An illustration of the status view (not real output; a witness running on a
Raspberry Pi, spare PC or NAS container renders the same `voter (witness-only)`
row):

```
Cluster · 5 devices · coordinator desk-a (epoch 42) · kernel 3 of 3 voters (1 witness-only)

DEVICE      ROLES                               STATE    VERSION   LOAD
desk-a      coordinator runner executor voter   ready    1.4-12    6 of 16 GB · 1 of 2 slots
desk-b      runner executor service voter       ready    1.4-12    9 of 48 GB · 0 of 4 slots
laptop      runner executor (ephemeral)         asleep   1.4-12    last seen 3 h ago
pc          runner executor (ephemeral)         offline  1.4-11    last seen 2 d ago
witness-a   voter (witness-only)                ready    1.4-12    —

CAPABILITIES
desk-a      xcode simulator signing testflight private:mail private:messages
desk-b      xcode gpu-metal voice
laptop      swift-macos
pc          windows gpu-cuda

BACKENDS (signed in)
desk-a      all four
desk-b      two of four · sign in to enable the others
laptop      one of four

NEEDS YOU
desk-b      grant private-data access to enable private capabilities (optional)
HOLDS
deploy hold on desk-a until the measurement reports
```

---

## 11. Cluster secrets

Secrets for services and projects should be available on all of the owner's
devices. AI backend logins are excluded by owner decision
([section 10.4](#104-steps-that-stay-manual-by-design)).

### 11.1 What exists today

A Bitwarden folder is the source of truth; each item is cached in the host's
Keychain; a command receives values through `cantrip secret run` as environment
variables or files; models, clients and logs see only names; output is masked
(`Sources/Cantrip/Secrets.swift:4-7`, `:386-390`,
`Sources/Cantrip/SecretKeychain.swift:5-8`,
`Sources/Cantrip/SecretMasking.swift:5-7`, `docs/privacy-and-memory.md:523-554`).
The cache exists on one machine.

### 11.2 Design

1. **A native sealed store in the kernel.** Each secret is encrypted once with a
   random data key, and that key is sealed separately to the device key of every
   member allowed to read it. The ciphertext lives in the kernel, so it
   replicates with it, needs no extra server or NAS, and stays readable on
   every recipient device even when other hosts are down. A witness-only voter
   is never a recipient and holds only signed ciphertext it cannot open.
2. **Proven primitives only.** Sealing uses libsodium sealed boxes or age
   recipients, and an authenticated cipher from the same library for the value.
   Device private keys live in the Keychain on a Mac and the credential store on
   Windows. No cipher or key-agreement scheme is written for this.
   - **Every version is a signed envelope.** Sealing alone does not say who
     wrote a value, so a voter that cannot read a secret could still swap or
     roll back its ciphertext. Each version is signed by the device that wrote
     it, with the secret's ID, version number and scope covered by the
     signature. A reader checks that the signer is a current member inside the
     secret's scope and that the version is not older than one it has seen.
   - **Scope and membership records are approved by an owner device.** A device
     re-seals a secret for a newcomer only against those signed records, so no
     member can widen a scope by itself.
3. **Per-secret scope.** A scope names devices, roles or both: for example "all
   members", "devices with `signing`", or one named device. Roles resolve to
   devices when the secret is sealed. A private-data secret is scoped to its
   device and is never sealed to another. Because scope is enforced by who holds
   a sealed copy of the key, a device outside the scope cannot read the secret
   even with the whole kernel in hand.
4. **Delivery.** Values are handed to a process as environment variables at
   launch, through the existing `cantrip secret run` path. That path can also
   hand a value over as a one-read pipe or a private file
   (`Sources/Cantrip/Secrets.swift:386-390`), which is preferred where the
   command accepts it, because environment variables are inherited by child
   processes. Values are never written into prompts, transcripts, logs or the
   repository. Existing masking stays on as a second line of defence; it is
   best effort and will not catch every re-encoding of a value.
5. **Agents do not see raw values.** A secret goes to the specific command that
   needs it, not into an agent's ambient environment. An agent runs as the same
   user, so the store is also closed to it directly: the device key is readable
   only by Cantrip's own signed binary, as the Keychain cache is today
   (`Sources/Cantrip/SecretKeychain.swift:5-8`); the kernel files are owner-only;
   and the agent sandbox denies both. This is backed by a gate: a canary secret
   is injected into a job, and an agent turn that is told to reveal its
   environment, read the kernel files and read the device key must not surface
   the canary in the transcript, the event stream, the journal or any log.
6. **Audit, rotation and revocation.**
   - Each delivery is recorded: secret, version, device, the job or session,
     and time. Entries form an append-only chain in which each entry includes
     the hash of the one before and is signed by the delivering device. The
     entry is written to the device's local chain before the value is released,
     and copied to the kernel when it is reachable, so an outage never blocks a
     job and a later edit to the log is detectable.
   - Rotation writes a new version and re-seals it; old versions are kept only
     as long as a running job needs them.
   - Removing a device removes its sealed copy, re-keys every secret it could
     read, and lists those secrets for rotation at their source.
7. **New devices.** After approval, any device that can already read a secret
   re-seals its key for the newcomer if the scope includes it. If no reader is
   online, the secret is pending for that device and status says so.
8. **One device.** With a single device the store is the local kernel plus the
   Keychain, and behaves as the cache does today.

Two limits, stated plainly:

- **The audit log is cooperative.** Decryption happens on the device, so the log
  is written by Cantrip's own code at delivery. The chain makes tampering with
  past entries detectable, but a compromised device that holds a key can still
  decrypt without logging. A server that mediates every read could enforce the
  log, at the price of being a server that must be up. For one owner's devices
  the trade is judged worth it.
- **Names are visible to voters.** A voter that cannot read a secret still sees
  its name and scope. Names should not carry sensitive detail.
- **Revocation cannot unsee.** A removed device may have kept values it read.
  That is why removal produces a rotation list instead of claiming safety.

### 11.3 Alternatives

| | Native sealed store (recommended) | Vaultwarden, self-hosted | Bitwarden Secrets Manager (cloud) | Infisical, self-hosted | OpenBao or Vault on a NAS | SOPS with age in git |
|---|---|---|---|---|---|---|
| Extra server | None | One container | Vendor cloud | App plus PostgreSQL plus Redis | One server; three for high availability | None |
| Works without a NAS or extra server | Yes | No, if hosted there | Yes (cloud required) | No, if hosted there | No, unless clustered | Yes |
| Works offline | Yes | On the LAN | No | On the LAN | On the LAN | Yes |
| Per-device scope | Cryptographic, by recipient | By account or collection | By machine account | By identity and environment | By policy | Cryptographic, by recipient |
| Read audit | Cooperative | Server events | Server events | Server audit log | Server audit log, enforceable | None |
| Rotation and revocation | Re-key plus rotation list | Manual | Manual, per token | Built in for some sources | Built in, including dynamic secrets | Re-encrypt and commit; old ciphertext stays in history |
| Operating burden | None beyond Cantrip | Low | None | High for a home | Highest: unsealing after every restart | Low, needs care with history |
| Fit | Matches "no extra server or NAS" and "works offline" | A password manager, not a machine-secrets service | Puts machine secrets in a cloud, against local-first | More than this fleet needs | Strongest audit, heaviest to run | Closest in spirit; lacks audit and runtime scope |

**Recommendation:** the native sealed store. It is the same idea as SOPS with
age, sealing to recipients, kept in the kernel instead of git so that scope,
audit and rotation have a home. Bitwarden in the cloud stays where it is for
human logins through the read-only tool the owner already uses; it is not used
for machine secrets.

One decision follows from the current code: today's machine secrets are authored
in a Bitwarden folder. Either the native store becomes the source of truth after
a one-time import (recommended, so machine secrets have a single local home), or
the folder stays the place secrets are written and the native store only
distributes them.

---

## 12. The client endpoint

iPhone, Watch, Familiar, the Home window, the Windows client and the browser
client all need one way in that survives a change of leader.

### 12.1 Three ways for a client to find the leader

| | A. Any-node gateway | B. Client-side member list with redirect | C. Tailscale service name |
|---|---|---|---|
| How it works | Every member accepts client connections and forwards to the leader, and to a session's owner for its stream | The client stores the list of members, tries them in order, and any member answers with the current leader | One name and virtual address in the tailnet, advertised by whichever device leads |
| Client changes | A device key, issued automatically over the existing pairing. Other members go in today's fallback address | A list refresh and following a leader hint, in each client code base | None beyond a new address |
| Extra hop | Yes, when the contacted member is not the leader | No | No |
| Works on the LAN and through a fallback tunnel | Yes | Yes | No. Tailnet only |
| Depends on | Knowing at least one live member | Nothing external | Tailscale; hosts must use tag-based identity; the advertisement must be approved; failover speed is set by Tailscale |
| Private content | Passes through the contacted member in memory | Client talks to the owning device directly | Follows the leader, then as in A |
| Weakness | A single remembered address is still a single point of failure | More client work, in two code bases | Ties the mechanism to one vendor; unusable for a non-tailnet setup |

### 12.2 Recommendation: B on top of A, with C as an optional alias

1. **Every member is a gateway (A).** Any member is a valid way in for a client
   that holds a device key ([section 12.5](#125-pairing-and-owner-identity-on-every-node)).
   The key is issued automatically over the client's existing pairing the first
   time an updated client connects, with no re-pairing. Until member lists
   arrive, a client can already save a second member in the fallback address it
   supports today (`Clients/CantripIOS/Sources/ServerProfiles.swift:13-26`).
2. **Clients learn the member list (B).** A client receives the list at pairing
   and refreshes it on every connection. It tries members by the existing route
   preference (`Clients/CantripIOS/Sources/Remote/CantripRemoteTransport.swift:249-260`),
   and each response names the current leader so the client can go straight
   there. For a private session it connects directly to the owning device.
3. **A Tailscale service name (C) is one more entry in the list** for owners who
   want a single memorable address. It is not required, and devices that would
   have to switch to tag-based identity for it do so only if the owner chooses.

Forwarding has rules of its own:

- Members authenticate each other with their device keys in both directions.
  The client's token is never used between members.
- A forwarded request carries the client's identity as a claim signed by the
  member that authenticated it, and the receiver checks the client is still
  paired. Only the coordinator forwards: a client's request for a tab that
  another Mac runs. It signs the claim together with the method, the target with
  its query, the headers and the body, for one waiting request of that member.
  A claim that is missing, unknown, of a removed client or changed on the way is
  refused. A client that still uses the shared token is named as that. An
  older coordinator, which has no list of clients, names none
  (`Sources/Cantrip/Cluster/ClusterClientKeys.swift`, `refusal`). The claim
  proves that the coordinator said so, not that the client asked: a compromised
  coordinator could invent requests for any client. Clients talk to the
  coordinator directly whenever they reach it. The Windows host runs no tabs for
  the cluster, so it forwards and receives none.
- The member-to-member listener is separate from the client API, bound only to
  the routes members use, and absent until a device has joined a cluster.
- Joining a cluster never turns on remote control or the LAN listener on a
  device. Those remain the owner's settings.

The reasoning: A alone leaves one remembered address as the weak point; C alone
excludes the LAN and fallback routes the clients already use and makes a vendor
feature a correctness dependency; B is the only option that is correct by itself
on every route, and A makes it deployable before every client is updated.

The iPhone, iPad, Familiar and Home window clients share one remote stack, so
B is implemented once there and once in the Windows client. The Watch reaches
the host through the phone or its own signed route
(`Sources/Cantrip/WatchInternetRoute.swift:4-12`); that route is published by
the leader and moves with it.

### 12.3 Reconnecting during a failover

- The client's stream drops. It retries across the member list with backoff.
- A member that has no leader yet answers "electing, retry shortly", not an
  error. The client shows "Reconnecting".
- Messages the user sends meanwhile wait in the client's outbox and are sent
  with their idempotency key, which the host already deduplicates
  (`idempotency_keys`, `Sources/Cantrip/State/StateDatabase.swift:232`).
- Target: connected again within 60 seconds of a leader loss, with no user
  action.

### 12.4 Resuming streams from the last sequence seen

Sessions already carry a per-session sequence that survives restarts
(`Sources/Cantrip/State/StateStore.swift:198-204`), and clients keep their
cursor per session. The cluster keeps three rules:

1. **The owner assigns the sequence.** The session's runner numbers events. The
   gateway and the leader never do, so a change of leader cannot disturb it.
2. **The sequence continues across owners.** `last_seq` travels in the handoff
   bundle and the new owner continues from the next number.
3. **Doubt means resync.** If the new owner cannot prove it has every event up
   to the client's cursor, for example after recovering from a lost runner, it
   sends the existing `resync` event and the client fetches a snapshot
   (`Sources/Cantrip/RemoteControl/RemoteSSEBroker.swift:186-192`). A gap is
   never papered over.

On reconnect the client presents its cursor exactly as today. The member it
reached forwards the replay request to the session's owner, which answers from
its durable log. Cluster-wide views (the tab list, status) are snapshots built
from the kernel, re-sent whole after a reconnect.

### 12.5 Pairing and owner identity on every node

Today a client holds one shared token for one host, and the LAN key derives from
it (`Sources/Cantrip/RemoteControlServer.swift:572-576`, `:1033-1037`).

- **Paired clients move into the kernel.** Each record holds a device ID, its
  kind, a verifier for its credential (a public key, or a hash for the legacy
  token), whether it is an owner device, its push subscription and a revocation
  time. The kernel never holds a credential a voter could use. Every member
  reads the same records, so pairing with one member is pairing with the cluster
  and survives any failover.
- **Per-device keys come first.** Phones and desktops get the same kind of
  device key the Watch already has, before any second member serves clients.
  That allows one device to be revoked without re-pairing the rest, and it is
  what signs a device-join approval ([section 10.2](#102-trust)).
- **How it is built** (December 2026, both hosts). A client signs a challenge
  that is good once, for one minute, on the device that gave it, and gets a pass
  for that device that ends after an hour or with a restart. To enrol its key it
  also shows the shared token of the device it paired with, so an updated client
  does it by itself. Whoever holds the token can therefore still add a client
  until the owner replaces the token; Settings › Devices lists every client.
  Paired with the coordinator, a client may use every full member; paired with
  another member, only that one, also after that member becomes the coordinator.
- **Removing one client** takes an owner's signature. Its key is refused for
  good, its connections and notifications end, and each device whose token it
  knew replaces that token; clients with a key of their own notice nothing. A
  member that missed the removal hears of it at its next check-in. A member that
  hasn't heard its coordinator for five minutes stops serving the cluster's
  clients except those paired with it, because it can't know who was removed.
- **The shared token is not spread around.** Handing today's one token to every
  member would let a single compromised member act as any client and
  impersonate other members on the LAN. Through phases 1 and 2 only the one
  coordinator serves clients, so the token stays where it is. In phase 3 a
  client that still uses the token is served only by the member it paired with;
  clients with a device key get failover. Each member's LAN key is derived
  separately from its own ID. The token is retired once every client holds a
  key, with a stated end date.
- **How an app follows** (`CantripClusterFollower.swift` for iPhone, iPad,
  Familiar and the Home window; `clusterClient.ts` for Windows). It makes its
  key once the tab list says `clusterClients`, so a single device gets no extra
  request. Every answer names the coordinator and its epoch; when the one in use
  is gone, or names a newer one, the app asks every member at once and goes on
  with the highest epoch that says it coordinates itself. It never goes back to
  a lower epoch, never shows the pairing token to another member and uses no
  address without encryption. Reads are repeated there. A change is repeated
  only if it certainly never left the app; a queued message that may have
  arrived is held for the owner to look at, because the new coordinator can't
  tell whether the old one had it.
- **Who may lead a client** (December 2026). Being a member isn't enough: any
  member could say it coordinates and collect what the owner types. While it is
  connected, an app remembers the coordinators and standbys it heard of from the
  coordinator, with their keys, the epoch and the removed keys (`knows`). It
  goes on with one of those. Any other device has to show, in its sign-in
  answer (`proof`), a chain of role grants signed by owners the app already
  knows, none older than its epoch. The Mac host, the Windows app and the Swift
  apps judge the same cases (`Tests/Fixtures/cluster/grants.json`). A grant is
  public, so a device also signs its sign-in answer, with the app's nonce, with
  the key that the grant names; an app sends nothing to one that can't. That
  matters on the LAN port, whose keys every former coordinator has held. The
  browser page asks for no signature: it uses HTTPS only. Two limits:
  an app that was closed since before a member joined doesn't know that member's
  address and can't follow it, and one that was closed while a standby was
  replaced still believes the old standby's grant. Stopping a standby
  (`standbyOff`) doesn't take its grant back either; removing the device does.
- **Taking over from a phone** (December 2026, both hosts). When the coordinator
  is gone, the standby's sign-in answer to an approver's app names what it could
  take over (`takeover`). The app shows it above the chat and on the Devices
  page. `POST /api/v1/cluster/takeover` returns the promotion to sign. The app
  checks that it is for this cluster, this device and a higher epoch, adds the
  removals it knows of, and signs it with the same approval key as a join, after
  Face ID or Touch ID. `POST /api/v1/cluster/takeover/approve`
  applies it. The standby refuses while it still hears the coordinator. A lost
  answer is looked up, never sent twice. Familiar, the browser page and the
  Windows app follow afterwards but can't start a takeover.
- **The browser page** (`RemoteWebApp+Cluster.swift`) follows by the same rules
  and stays at the address it was opened at. Its key is one the browser doesn't
  give out. A host lets the page of another full member read its answers (it
  names that one origin, never `*`), and the page's policy lets it ask addresses
  in the same tailnet only. What a request may do still depends on its pass. A
  service worker keeps the page for a reload while its device is away. A change
  whose answer was lost is never repeated: a browser can't tell whether it left.
- **Owner identity is a set of owner devices**, not a property of the leader.
  Approvals are signatures any node can verify.
- **Push follows the coordinator.** The push key becomes a cluster secret sealed
  to coordinator-capable members, and subscriptions live in the kernel, so
  notifications continue after a failover.
- **When the coordinator itself goes quiet** (macOS). One full member watches it
  through its own heartbeats and alerts in its place. It gets no key: the answer
  to its heartbeat carries a provider token that Apple takes for an hour and the
  registrations to alert, held in memory. A planned restart is in that answer too.
- **How the alerts are built** (December 2026, both hosts). Where a client's
  alerts go is in its row, so a removed client's go with it. Apple's key is the
  sealed secret `cantrip.apns`, with the list of apps it may alert, readable by
  the coordinator and the devices that can take over; it is sealed again when that list changes, and nothing is
  sealed while no device can take over. The coordinator alone sends to the
  clients paired with it; a member sends only to those paired with itself. An
  alert carries the mark the app registered instead of the sending device's
  token, so the app knows it whichever device sent it. The key enters the
  cluster only while a Mac that has it in `apns.json` coordinates. A Windows
  coordinator sends no badge count. Removing a device that could take over seals
  the key again without it, but that device may have read it before: the removal
  says so, and only revoking the key at Apple takes it back.
- **Certificates.** Each member serves its own name. Nothing needs a certificate
  to move.

### 12.6 Versioning

There is no API version today (`Clients/CantripIOS/Sources/Remote/CantripRemoteAPI.swift:391-396`).
The cluster adds one: the health response gains the protocol version, the
cluster ID, the member list revision and the leader. Clients ignore unknown
fields, so this is additive.

---

## 13. Cluster-wide leases and deploy holds

### 13.1 Leases

| | Today | In a cluster |
|---|---|---|
| Storage | A JSON file on the host (`Sources/Cantrip/ResourceLeases.swift:147-165`) | The kernel |
| Scope | The host | `device` (default, unchanged) or `cluster` |
| Identity | A random UUID | The same, plus a **generation** that only increases per resource |
| Expiry | TTL, owner exit, tab close (`:64-80`) | The same, plus owner device declared lost |
| Use by gates | Read from the dispatcher's file (`Sources/Cantrip/TieredGates+Fleet.swift:210-222`) | Read from the kernel by placement, on any device |

- `cantrip lease acquire <resource> --scope cluster` takes a lease every device
  honours. `fleet-exclusive:<device>` and the per-device exclusive names keep
  their meaning and become visible everywhere.
- A holder presents its generation when it acts. A device rejects a generation
  older than the newest it has seen, so a holder that paused past its TTL cannot
  act on a lease someone else now holds.
- Device-local resources (build slots, simulator leases) stay with the device
  that owns them. The cluster asks; it does not reach in.
- If no quorum is available, no new cluster lease is granted. Exclusive work
  waits and does not guess.

### 13.2 Deploy holds

Deploy holds are in flight in a sibling branch ([section 3.4](#34-work-in-flight-that-this-design-builds-on)).
The cluster adds scope:

- `cluster`: nothing is upgraded anywhere.
- `device:<id>`: that device is skipped; the rest may proceed.
- `role:coordinator`: the coordinator is not restarted and leadership is not
  moved.

A hold has a source (a wait, a lease, a person, a measurement), a reason and an
optional end time, and lives in the kernel so every device sees the same answer.
A rolling upgrade reads holds before each device. `cantrip cluster status` lists
them.

---

## 14. Rolling upgrades with mixed versions

### 14.1 Compatibility rules

- **Protocol.** Every member states a cluster protocol version when it connects.
  A member supports the current version and the one before. Older members are
  refused with a clear message.
- **Features.** A feature that needs every member turns on only when the lowest
  version in the cluster supports it. Until then members behave as the older
  version.
- **Kernel schema.** Changes are spread over two releases: first add, with both
  shapes written and read; then, once no member needs the old shape, remove.
  A member never refuses a kernel because it is one step newer. This replaces
  today's rule of refusing any newer database
  (`Sources/Cantrip/State/StateDatabase.swift:1058-1070`) for the kernel only;
  the per-device session database keeps its rule.
- **Session moves.** A session moves only between members whose versions both
  understand its bundle; otherwise it stays where it is until its target is
  upgraded.
- **Both hosts.** The macOS host and the Windows host are built from the same
  commit by the release train. Contract fixtures from the previous release are
  replayed against the current one and the reverse, on both hosts.

### 14.2 Order and safety

1. **Build once.** A device with the signing capability builds and signs the
   artifact and records its verification stamp. Other devices install that
   artifact and check its signature and stamp; they do not rebuild.
2. **One device at a time:** cordon, drain (turns finish or move at a
   checkpoint), install through the existing staged-update path
   (`Makefile:331-336`) and `cantrip restart --when-idle`
   (`Sources/Cantrip/QueueAndRestartCLI.swift:18-24`), health check, canary
   soak, uncordon.
3. **Order:** an ephemeral or non-voting device first as the canary, then voters
   that are not the coordinator, then the coordinator last after handing its
   lease to an upgraded member.
4. **Quorum check.** A voter is not restarted if doing so would leave fewer than
   a majority. With one voter already down, the upgrade waits.
5. **Holds.** A device under a deploy hold is skipped and reported.
6. **Stop on failure.** A failed health check pauses the rollout and reinstalls
   the previous build on that device. Nothing proceeds without the owner.
7. **Offline devices** are upgraded when they return, before they take work, if
   they are more than one version behind.

The store sidecar and any witness-only voters are upgraded by the same loop,
one voter at a time ([section 5.1](#51-witness-only-voter)).

What exists today, and where it differs, is under [phase 5](#phase-5-rolling-upgrades-with-mixed-versions).

---

## 15. Failure scenarios

| Scenario | Expected behaviour | Loss |
|---|---|---|
| **Coordinator device dies** | Its lease stops renewing. Within about 15 seconds an eligible member takes the lease with the next epoch and rebuilds dispatch from the kernel. Runners elsewhere never stopped. Clients reconnect through any member and resume from their cursors. Sessions that were running *on* the dead device resume on another from their last shipped checkpoint if movable, or wait if pinned. Intents without a result are shown as "outcome unknown". | No acknowledged kernel write. For sessions on that device, work since their last checkpoint. |
| **Network partition** | The side with a majority of voters continues and, if needed, elects a coordinator with a higher epoch. A coordinator on the minority side cannot renew, stops dispatching within the lease period and tells its clients it is read-only. Runners on the minority side keep their current turns going and buffer events, but receive no new work and no new cluster lease. When the network heals, the higher epoch wins; stale commands are rejected; buffered events are delivered in order. | None in the kernel. No job is dispatched twice. |
| **Witness-only voter lost** (Pi, spare PC or NAS container) | Two of three voters remain, so nothing changes for work. Status shows the kernel as degraded (`2 of 3 voters`) and an alert is raised. The rolling upgrade refuses to restart either remaining voter. The owner repairs the device or pairs a replacement witness (`cantrip-witness join` and `cantrip cluster voters add`). Working-tree refs continue device to device; secrets are unaffected. | None. |
| **Primary dies or splits in a two-device manual-standby pair** | Turns already running on the standby continue. Unattended takeover does not run (preventing two-node split brain). Paired clients show the primary unreachable and offer standby promotion once the owner confirms the primary is off or unreachable (`cantrip cluster promote <standby>` or one biometric-gated tap on a paired phone). Promotion raises the coordinator epoch; the standby coordinates from its continuous kernel copy and resumes movable sessions from their last shipped checkpoint. If both devices were actually alive across a network split, reconnecting exposes the higher epoch: the old primary fences itself off at once and keeps its post-split kernel and session changes as a reviewable snapshot, never merging silently. | Kernel writes in flight during the brief async copy window before primary failure, and session work on the primary since its last shipped checkpoint. Divergent post-split work on a partitioned primary is preserved in a reviewable snapshot, not discarded. |
| **Laptop sleeps mid-turn** | On the sleep notice the runner asks for a checkpoint, ships the bundle and releases the session if time allows, and the turn continues elsewhere. If it sleeps before finishing, the coordinator marks it asleep and waits a grace period, since laptops often return. After the grace period the session epoch is raised and the session resumes elsewhere from the last shipped checkpoint. When the laptop wakes it sees the higher epoch, stops, and keeps its local work as an orphan ref. | Nothing on a clean handoff. Otherwise work since the last shipped checkpoint, which stays recoverable on the laptop. |
| **Runner process crashes, device stays up** | The device restarts the runner, which resumes from its journal as today (`Sources/Cantrip/ChatSession.swift:214`). The session does not move. | As today. |
| **Quorum lost (two of three voters down)** | The kernel is read-only. Each device continues the turns it already owns and serves clients connected to it directly. No new placements, no cluster leases, no deploys. The owner can force one device to single mode, which raises the epoch and requires an approval from a paired device. | No acknowledged write. Work continues locally. |
| **A removed device comes back** | Its key is refused by every member. It holds nothing it can use: its sealed secrets were re-keyed and rotated. | None. |
| **Clocks disagree** | No effect on safety. Leases never compare wall clocks. | None. |
| **Tailscale is down, the LAN is up** | Members reach each other over Thunderbolt or Ethernet, which already rank first (`Sources/Cantrip/Fleet/FleetSSHRoute.swift:21`). Clients on the LAN use the LAN route. | None on the LAN. |
| **A device fails mid-upgrade** | The rollout pauses. That device reinstalls the previous build. The rest of the cluster runs on, in a mix of two adjacent versions, which is supported. | None. |
| **The device with private data is off** | Private sessions and Home conversations that depend on it wait. They are not failed over, by design. Other work continues. | None; availability of private work only. |

---

## 16. Phased plan

Each phase ships and is useful alone. No phase requires a later one. Every phase
ends with the single-device gate still passing, both hosts passing the same
fixtures, and its new obligations recorded in `Verification/ledger/` with a
negative control.

Sizes are relative to each other, not estimates of time.

### Phase 1: device identity, capability registry, onboarding and offboarding

*One coordinator, as today. No replication.* Size: medium.

Delivers:
- The kernel interface with its local SQLite backing, on both hosts.
- Device keys; `cantrip cluster join`, `approve`, `status`, `cordon`, `drain`,
  `remove`; approval by one tap on a paired device.
- The capability probe; placement that reads the registry; `workers.json` kept
  for attached SSH workers.
- The backend sign-in check that gates runner placement.
- Cluster-scoped leases with generations; deploy-hold scopes.
- The sealed secret store with signed versions, its delivery path and its
  audit chain; signed config sync; the offline recovery key.
- A protocol version in the health response.
- The optional Linux member `cantrip-member` (linux `amd64` and `arm64` builds
  and a container image), with device keys, one-tap join, the probe (OS,
  architecture, cores, memory, disk, Docker), health with the protocol version,
  cordon, drain and remove, and delivery of only the secrets scoped to it. Its
  roles are restricted to non-private Linux and Docker execution and optional
  storage ([section 5](#5-roles)). It is the seed of the phase 3
  `cantrip-witness`. No topology requires it.
- Settings: scopes in the manifest, the Devices page, cluster settings with
  revision checks, and the one-time migration of today's configuration
  ([section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate)).

Done when:
1. A fresh install with no cluster starts no extra process and opens no extra
   port; `cantrip cluster status` shows one device with every role; start time
   and idle memory are within 2 percent and 5 MB of the baseline taken before
   the phase. The gate fails when a sidecar is deliberately started. The one
   listener a device without a cluster may open is the adoption listener, and
   only while its *Ready to adopt* screen is showing; the main device browses
   only while its Devices page is open. Both stop when the screen closes.
2. Every member-capable device in the fleet joins with one command and one tap,
   with no hand-edited file. The probe's report matches a manual check of Xcode
   versions, simulator runtimes, memory, disk, GPU and Windows toolchain on each.
3. A join is refused with no approval, a wrong code, a replayed approval, an
   approval widened to other roles, an approval from a revoked owner device, or
   a revoked device key; and `cantrip cluster approve` is refused when run by an
   agent or without a terminal. Each is a test with a negative control.
4. Over 10,000 randomised placements, zero place private, signing or simulator
   work on a device lacking the capability, and zero place a session on a device
   whose sign-in for that backend is unverified.
5. `drain` leaves zero running jobs on the device by the deadline and no new
   placement afterwards; after `remove`, the device's key is refused by every
   member within 5 seconds.
6. A cluster lease taken on one device blocks another; generations only rise; an
   action with a stale generation is rejected.
7. The canary-secret gate passes: a value injected into a job appears in no
   transcript, event stream, journal or log, including when an agent turn tries
   to read its environment, the kernel files and the device key. A device
   outside a secret's scope cannot decrypt it given the full kernel. A swapped
   or rolled-back secret version, an unsigned config change and an edited audit
   entry are each detected and refused.
8. A member one protocol version behind joins and works; two behind is refused
   with a message naming the fix.
9. The Windows host passes the same kernel and protocol fixtures as the macOS
   host.
10. The `single-device-settings-parity` gate passes on both hosts and fails on
    its negative control ([section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate)).
    Migrating a fixture of today's configuration keeps every worker's gate
    offload exactly as it was, including off; a stale-revision save of a cluster
    setting gets 409; a signed setting changed without an owner signature is
    refused by every member; and the Devices page shows the same members,
    sign-ins, secrets (names and scopes only) and holds on the Mac app, the
    iPhone and iPad client, the Windows client and the browser.
11. Where the owner has a NAS with Docker, a `cantrip-member` container on it
    joins with one command and one tap, its probe matches a manual check of
    architecture, memory, disk and Docker, and it is listed with its restricted
    roles. Over the same randomised placements, zero private, signing,
    simulator or AI-session work is placed on it, and it cannot decrypt a
    secret not scoped to it. Every other item passes with no NAS present.

### Phase 2: remote session runners and session mobility

*Still one coordinator.* Size: large. Depends on the shared turn-event contract.

Delivers: sessions that run on any member; the handoff bundle; moves between
turns and at checkpoints; recovery after a runner is lost; the repository
registry with clone on demand; sleep handling for ephemeral devices; per-tab
settings carried in the session record
([section 19.6](#196-migration-from-todays-configuration)).

Done when:
1. A coding session with no private data runs a complete turn on a second
   device, and the client's normalised event stream equals a local run's for the
   same fixture, on the iPhone client, the Home window and the Windows client.
2. An idle session moves between two devices that already have the repository
   in under 30 seconds, and its next turn passes the same task check as an
   unmoved session.
3. A session moves at a checkpoint mid-turn and finishes on the target; the
   intent log shows each external action exactly once.
4. With the runner device killed mid-turn, the session resumes elsewhere from
   its last shipped checkpoint within the grace period plus 60 seconds; the old
   runner, restarted, is refused when it pushes or appends.
5. Simulated lid close: the clean path hands off with no loss; the forced path
   recovers as in item 4. Both are tests.
6. A pinned session refuses to move and its bundle export fails closed.
7. A client that reconnects mid-turn to a session owned by another device
   receives every event exactly once, or one `resync`; the stream replay model
   is extended to a remote owner and checked.
8. On the 16 GB control host, with coding sessions placed elsewhere, memory used
   by agent CLI processes falls by at least 70 percent under the same workload
   and swap stays at zero over 24 hours, measured by fleet telemetry.

### Phase 3: replicated coordinator, witness-only voter, manual standby and the client endpoint

Size: large. Starts with a spike whose results are appended to this document.

Entry spike (decides whether the recommendation stands):
- Three voters, tested both with three full hosts and with two hosts plus a
  `cantrip-witness` witness-only voter (as a standalone binary on low-power
  hardware and as a container). Measure failover time, witness and sidecar
  memory against the [section 5.1](#51-witness-only-voter) budget, and write
  latency for a lease renewal.
- Two-device manual-standby pair: measure continuous kernel copy lag and
  end-to-end promotion recovery.
- Confirm the sidecar can be signed and notarised inside the app, how the
  local-network prompt behaves, and that the Windows host sidecar and
  multi-platform `cantrip-witness` builds are acceptable.
- A model-checked specification of the coordinator lease, manual-standby epoch
  fencing across a post-split reconnect, and session ownership under
  `Specs/tla/`, each with a broken variant the checker must reject.

#### Phase 3 entry spike: results (2026-12-23)

**Store: go.** rqlite 10.10.2 holds as the replicated store for three voters, so
section 6.3 stands for it. **Two parts were no-go as written:** a witness built
on today's Node member, and Litestream for the manual-standby pair. **The owner
decided both on 2026-12-23** (below, and [ADR 0002](adr/0002-witness-and-standby-copy.md)).

Measured on throwaway clusters with stand-in coordinators using section 6.4's
lease (10 seconds, renewed every 3). "NAS" is a container on an x86-64 NAS; the
hosts were processes on one 16 GB Mac.

| Question | Result | Target | Verdict |
|---|---|---|---|
| Failover, three hosts (one Mac) | 20 kills: 9.0 s median, 10.7 s p95, 13.0 s worst | 30 s p95 | Go |
| Failover, two hosts plus a third voter that can't coordinate (one Mac) | 20 kills: 9.3 s median, 10.2 s p95 and worst | 30 s p95 | Go |
| The same with the third voter on the NAS, mutual TLS | 5 kills: 8.5 to 10.6 s, also after the NAS led the store | 30 s p95 | Go |
| Acknowledged writes lost | 0 of 1,362 over the first 40 kills; no epoch used twice | 0 | Go |
| Lease write | One Mac 30 ms median; with the NAS 34.5 ms median, 76.7 ms p95, 142.6 ms worst | Well under 3 s | Go |
| Store memory | 32 to 35 MB on macOS, 24 to 33 MB in the container | Part of 64 MB | Go |
| **Witness memory, Node shim** | 80 to 88 MB with the store; Node's low-memory flags didn't help | 64 MB | **No-go** |
| Witness memory, small compiled shim (Go, stand-in) | 35 MB with the store; 0.11% of a core with no peers | 64 MB, 1% | Go |
| Witness disk | Store 38 MB and shim 7 MB, plus 3.3 MB of data | 200 MB | Go |
| Clients without a certificate | Refused | Refused | Go |
| **Standby copy, Litestream 0.5.21** | 0.22 to 0.32 s behind, including a restore; a second process of 45 MB | No sidecar in a pair | **No-go** |
| Standby copy, built in (stand-in: changed rows sent after each commit) | 0.7 ms median, 9 ms worst over loopback; no extra process | No sidecar in a pair | Go |
| Signed and notarised in an app | A test app holding the store, built from source: accepted and stapled | Accepted | Go |

The owner's decisions, 2026-12-23:

1. **Decided: `cantrip-witness` is a small Go program.** It builds for all six
   witness platforms from one Mac. Go is a build tool for this purpose only, never
   something users install. Building the store for macOS from source needs it
   anyway: rqlite publishes no macOS build. Rejected: keeping Node and raising the
   budget to about 100 MB.
2. **Decided: the standby copy is built into Cantrip.** In a manual-standby pair
   the primary sends each commit's changes over the existing device-key channel.
   Litestream is dropped, which keeps Done-when item 6: no sidecar in a pair.

The rules are model-checked (`Specs/tla/`), each with a variant the checker rejects:

| Spec | Distinct states, no violation | Broken variant violates |
|---|---|---|
| `CoordinatorLease` | 317,252 | `OneCoordinatorPerEpoch` |
| `StandbyPromotion` | 41,632 | `NoSilentLoss` |
| `SessionOwnership` | 447,534 | `NoStaleAppend` |
| `SSERemoteOwner` (phase 2) | 103,174 | `LiveClientHasTheTab` |

The first two follow the built code since then: the gate replays seeded runs of
the real lease, takeover, copy, promotion and step-down through them.

Not measured: a Raspberry Pi-class board; two hosts on separate computers; the
store on Windows (rqlite publishes `amd64` only, so `arm64` needs our own build);
promotion end to end, which needs phase 2's recovery from a shipped checkpoint;
and the local-network prompt on a Mac that has never run Cantrip. Started by
Cantrip on a Mac that had already allowed it, the store reached the NAS and was
reached by it.

Delivers: the replicated kernel backing; the coordinator lease and epochs;
intent records; per-device client keys; every member as a gateway with mutual
authentication between members; client member lists and leader hints; paired
clients and push in the kernel; retirement of the shared token; the standalone
`cantrip-witness` binary and container image with one-tap pairing and rolling
upgrades; voter, witness and Promote controls on the Devices page and per-client
revoke in place of Replace Pairing Token ([section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate));
the refusal of automatic two-voter setups; first-class
primary-plus-standby continuous kernel copy and manual promotion
(`cantrip cluster promote` and paired-phone approval tap, epoch raise, and
reviewable snapshot preservation for a deposed primary's post-split changes).

Done when:
1. Killing the coordinator 20 times in a three-voter cluster (both with three
   hosts and with two hosts plus a witness-only voter): a new coordinator
   within 30 seconds at the 95th percentile; all five client kinds reconnect
   within 60 seconds with no user action; zero acknowledged kernel writes lost.
2. Across 1,000 randomised fault schedules in a deterministic simulation: never
   two coordinators in one epoch, no write from a stale epoch applied, no job
   dispatched twice. The model checker proves the same three properties.
3. With a witness-only voter stopped, the cluster stays writable, status shows
   degraded, and the upgrade preflight refuses to restart a second voter. A
   paired `cantrip-witness` instance stays within the memory and disk budget in
   section 5.1, holds zero secret recipient keys and zero session transcripts,
   and refuses any placement or role-widening message lacking a fresh
   owner-signed membership change.
4. Turns running on other devices are not interrupted by a coordinator failover
   or a manual standby promotion: zero of the test's running turns stop.
5. Pairing made before a failover or standby promotion still works after it,
   with no re-pair, and a push notification arrives from the new coordinator. A
   forwarded request with a forged or missing client claim is refused, and one
   client can be revoked without affecting the others.
6. The single-device gate from phase 1 still passes unchanged, and no store
   sidecar runs on a single device, a coordinator-plus-helpers setup, or a
   two-device manual-standby pair.
7. An attempt to configure an automatic two-voter store is refused with the
   explanation in section 4.3, pointing to witness-only pairing and
   manual-standby mode.
8. In a two-device manual-standby pair, killing the primary and promoting the
   standby (`cantrip cluster promote` or a biometric-gated phone tap) raises
   the epoch, reconnects paired clients within 60 seconds, and resumes movable
   sessions from their last shipped checkpoint. In a simulated split where both
   devices remain alive and the standby is promoted, healing the network fences
   off the old primary at once and preserves its post-split changes as a
   reviewable snapshot with zero silent overwrites.

### Phase 4: services that follow health

Size: medium.

Delivers: a service registry in the kernel; each service declares its
requirements and where its data lives; stable addresses through the gateway; a
service moves when its host drains or fails; service settings move from a device
page to a service page ([section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate)).

Done when:
1. Draining the device that hosts the Builds page makes the page reachable at
   the same address from another device within 60 seconds, with the same list of
   builds.
2. The same holds for the operations board and the local model API.
3. A service whose requirement no remaining device meets reports "no eligible
   host" and does not start somewhere unsuitable.
4. Simulator and signing work stays on devices with the capability throughout:
   zero misplacements.

**Phase 4: results** (2026-12-23, two hosts as two processes on one computer, with stand-ins for the Builds
page and the operations board and Cantrip's own model API):

| Item | Check | Observed |
|---|---|---|
| 1, 2 | `ClusterServicesTwoDevicesXCTests.testADrainMovesTheServicesAndKeepsTheirAddressesAndData` | All three on the other device 1.9 to 2.1 s after the drain, same address, same list, rows and models; longest wait of a caller 1.9 s; never two copies |
| 3 | `...testAServiceWithNowhereToGoSaysSoAndStartsNowhere` | "No eligible host" with each device's reason, `503` at the address, never started elsewhere |
| 4 | `ClusterServicesXCTests`, and its twin on the Windows host | 0 of 20,000 random clusters misplaced; a chooser without requirements misplaced 5,129 |
| Host fails | `...testAHungDeviceLosesItsServicesBeforeAnotherStartsThem` | On the other device 30 to 32 s after it hung; nothing overlapped, nothing came back when it woke |
| Service page | `CantripClusterDevicesUITests.testAServiceMovesFromItsOwnPage`, `ClusterWebSettingsXCTests`, `cluster-client.test.ts`, `ClusterApprovalTests` | iPhone, iPad and Duo moved it there and back and followed the move; web, Windows and the Mac window list each service with live buttons |

What was built differs from the plan in these ways:

- **Services run on Macs only.** A Windows host has the same registry, placement rules and pages, and runs none.
- **The address is on the coordinator**, which passes requests on. It survives a drain of the coordinator, whose
  Cantrip keeps running, but not its failure: that needs phase 3.
- **The registry is a signed setting** (`services.registry`), approved like tool servers, since it makes programs run.
- **Answers are finished before a service stops.** When it moves, new requests wait and the ones it has get up to
  10 seconds to finish; then it stops.
- **A data folder is copied** when its service moves and every five minutes otherwise. After a failure, changes
  since the last copy are lost; the service's page says how old it is.
- **The Apple Watch route has a service page but stays on the coordinator**: it publishes the address clients
  already use, so it has nowhere better to run.

### Phase 5: rolling upgrades with mixed versions

Size: medium. Depends on the release train and deploy holds.

Delivers: `cantrip cluster upgrade`; build once and distribute; the ordered,
health-gated rollout; automatic pause and reinstall; hold awareness; the
two-version fixture replay in CI; upgrade controls on the Devices page.

Done when:
1. A full upgrade with a long turn running on every device loses zero turns, and
   clients see nothing worse than "Reconnecting" for under 60 seconds in total.
2. A deliberately bad build stops at the canary device, which returns to the
   previous build without help; no other device is touched.
3. A device under a deploy hold is skipped and reported, and the rollout
   completes when the hold lifts.
4. The upgrade refuses to restart a voter when that would break the majority.
5. CI replays the previous release's fixtures against the current build and the
   reverse, on both hosts, and blocks a release that fails either direction.

**Phase 5: results** (2026-12-23, throwaway clusters: three hosts as three processes on one computer, each with its own
home and app bundle; the bad builds are real bundles that end, hang or lose a capability):

| Item | Check | Observed |
|---|---|---|
| 1 | `ClusterUpgradeRolloutXCTests.testAUpgradesEveryDeviceUnderLongTurnsAndLosesNone` | No device restarted under its turn, all 3 turns were kept, and a client of the coordinator was cut off for 0.18 s in total. The test host starts faster than the whole app does |
| 2 | `...testCABuildThatEndsAtOnce...`, `...testDABuildThatNeverReports...`, `...testEABuildThatLosesACapability...` | Each stopped at the first device, which went back by itself; the other two were never restarted |
| 3 | `...testBSkipsAHeldDeviceAndFinishesWhenTheHoldLifts` | Held device skipped and named on the page, the other two done, and it finished once the hold lifted |
| 4 | `ClusterUpgradeXCTests.testAVoterIsNotRestartedWithoutAMajorityLeft`, and its twin on the Windows host | With one of three voters down neither other voter restarts, and the page says why. The voters are the test's own: real ones need phase 3 |
| 5 | `Scripts/cluster-contract-replay macos` and `windows`, in `ci.yml`, `gateway-windows.yml` and `release-mac.sh` | Both ways against `v1.1.46` and `windows-v0.5.11`. A renamed heartbeat field failed in both directions on both hosts |
| Controls | `CantripClusterDevicesUITests.testAnUpgradeIsPausedGoesOnAndIsStopped`, `ClusterWebSettingsXCTests`, `cluster-client.test.ts`, `ClusterApprovalTests` | Pause, Resume and Stop from the Devices page; only an owner who can sign may start one |

What was built differs from the plan in these ways:

- **The rollout runs on Macs.** The approved build is a signed Mac app, so a Windows PC and a Linux member are listed
  as *Update Cantrip on it* and *Update its container image*, and don't hold up the others. A Windows coordinator shows
  versions and starts no upgrade.
- **The coordinator restarts last, without handing over its lease.** There is nobody to hand it to until phase 3, so
  clients reconnect while it restarts.
- **Quorum is checked against the voters the kernel names**, which until phase 3 is the coordinator alone.
- **An owner approves the build** as a signed setting (`upgrade.build`), since it makes a program run on every device.
  Each device checks that signature and the digest of the whole app before it installs.
- **A guard goes back without the coordinator.** The build before stays beside the new one and watches it. If the
  device itself restarts during the trial, the new build starts the guard again; one that can't start at all after
  that has to be put back by hand.
- **Nothing is cancelled.** A device waits for its running work however long it takes; Pause lets a device that is
  already restarting finish. The first device is watched for ten minutes, each other one for a minute.
- **Stop gives the main device its staged update back**, so the same upgrade can be started again; a build that failed on
  a device is dropped instead.

### Dependencies between phases

```
Phase 1 ──► Phase 2 ──► Phase 3 ──► Phase 5
   │                       ▲
   └────────► Phase 4 ─────┘ (Phase 4 needs only Phase 1; it gains failover from Phase 3)
```

Phases 1 and 2 give the owner's fleet most of the practical benefit, moving
agent work off the 16 GB machine, with no replication at all.

---

## 17. Unverified claims and what would verify them

| Claim | Basis | Verified by |
|---|---|---|
| rqlite runs acceptably as a sidecar on macOS and Windows and inside `cantrip-witness` on Linux, macOS, Windows and containers within the section 5.1 budget | Measured 2026-12-23 on macOS and in an x86-64 container; not on Windows or a small ARM board | [Spike results](#phase-3-entry-spike-results-2026-12-23); the rest before phase 3 ships |
| rqlite offers non-voting nodes and selectable read consistency | Project documentation | Phase 3 spike |
| dqlite does not run on macOS | Project FAQ | No action; it is ruled out |
| LiteFS requires FUSE on Linux and replicates asynchronously | Project documentation | No action; it is ruled out |
| Litestream is backup and restore with a single writer, suitable for continuous primary-to-standby kernel copy | Measured 2026-12-23: it works, but as a second process | No action; dropped on 2026-12-23 ([ADR 0002](adr/0002-witness-and-standby-copy.md)) |
| A Tailscale service host must use tag-based identity, and services are available on personal plans | Tailscale documentation | Before offering the optional alias |
| A tagged Tailscale device has no user identity | Tailscale documentation | Before enabling automatic approval |
| A bundled sidecar can be signed and notarised with the app, and its local-network prompt is manageable | Signing and notarising measured 2026-12-23; the prompt not seen on a new Mac | [Spike results](#phase-3-entry-spike-results-2026-12-23); the prompt on a new Mac |
| The fleet's memory snapshot | Supplied by the owner, not re-measured | Phase 2 baseline measurement |
| The sibling branches' contents | Working notes only; no commits on `origin/main` | When they land |
| macOS asks once for local-network access before a device can announce itself or browse, and adoption explains a refusal | Not yet tested on real devices | Local adoption |
| CPace on both hosts matches the CFRG draft's test vectors | CFRG draft; a test runs its vectors | Local adoption |
| libsodium or age bindings are suitable in both Swift and TypeScript | Library documentation | Start of phase 1 |

---

## 18. Decisions needed before phase 1

**Answered on 2026-12-21.** The owner approved phases 1 to 5 as written and the
recommended answer to every item below:

| # | Decision | Answer |
|---|---|---|
| 1 | Phase order | Phases 1 to 5 as written. |
| 2 | Secret source of truth | The native store, after a one-time import of the existing folder. |
| 3 | Automatic approval of new devices | Off; one tap always required. |
| 4 | Private content in transit | Clients connect directly to the owning device for private sessions. |
| 5 | Sealing library | libsodium sealed boxes on both hosts. |
| 6 | Windows as a coordinator | Coordinator-capable from phase 3. |
| 7 | Offline recovery key | Kept in the owner's password manager. |
| 8 | Memory vault | Pinned to one memory-home device; runners get only the excerpts picked for a turn. `memoryEnabled` is cluster-wide. |
| 9 | Capacity limits | Cluster-wide totals, each device also capped by its own free memory. |
| 10 | Local and ACP model endpoints | Per device. |
| 11 | Gemini Flash routing | One cluster-wide choice, applied where the CLI is installed. |
| 12 | Device-hosted endpoints | Per device until phase 4. |
| 13 | State backups | Each device backs up its own state; every voter keeps kernel snapshots. |
| 14 | Adding a device from a single device's Settings | Changed by the owner on 2026-12-21: one *Add a device* section for adopting on the local network ([section 19.4](#194-the-devices-page)). First answer: no entry point. |

The owner also added an optional NAS member to phase 1 with restricted roles
([sections 4](#4-topologies-one-device-two-devices-three-or-more), [5](#5-roles),
[10.3](#103-automatic-after-approval) and [16](#16-phased-plan)). The rule that
no topology requires a NAS is unchanged.

Two more were answered on 2026-12-23, after phase 3's entry spike
([ADR 0002](adr/0002-witness-and-standby-copy.md)):

| # | Decision | Answer |
|---|---|---|
| 15 | What the witness is built with | A small Go program. Go is a build tool only, for this purpose only. |
| 16 | How a two-device pair copies the kernel | Built into Cantrip, over the device-key channel. No Litestream. |

The questions as they were put:

*Resolved on 2026-12-21:* Cantrip must not assume a NAS anywhere a user-facing
guarantee depends on it. Both two-device paths — primary-plus-standby with
manual promotion and the standalone `cantrip-witness` witness-only voter — ship
as first-class parts of phase 3 alongside the three-voter cluster
([sections 4.3](#43-two-always-on-devices), [5.1](#51-witness-only-voter) and
[16](#16-phased-plan)).

1. **Phase order.** Approve phases 1 to 5 as written, or amend.
2. **Secret source of truth.** The native store becomes the source after a
   one-time import of the existing folder (recommended), or the folder stays the
   place secrets are written.
3. **Automatic approval of new devices.** Off, with one tap always required
   (recommended as the default), or on for tagged tailnet devices with the
   restricted starting roles in section 10.2.
4. **Private content in transit.** Clients connect directly to the owning device
   for private sessions (recommended), or private content may pass through the
   gateway device in memory.
5. **Sealing library.** libsodium sealed boxes on both hosts (recommended for
   binding availability) or age recipients.
6. **Windows as a coordinator.** Coordinator-capable from phase 3 for parity
   (recommended), or runner and executor only.
7. **Where the offline recovery key is kept.** In the owner's password manager
   (recommended), printed, or not created at all, accepting that losing the only
   owner device then means rebuilding the cluster.

Settings scopes that are not obvious ([section 19.3](#193-every-existing-setting-by-page)):

8. **Memory vault.** The vault (`memoryPath`, its search index and Gemini
   consolidation) is pinned to one "memory home" device, and runners elsewhere
   receive only the excerpts picked for a turn (recommended, because the vault
   holds personal notes); or the vault is synced to every member. `memoryEnabled`
   is cluster-wide in both cases.
9. **Capacity limits.** `cantripHomeParallelRuns`, `childTabsPerParentLimit` and
   `childTabsOverallLimit` become cluster-wide totals, with each device also
   capped by its own free memory (recommended); or they stay per device.
10. **Local and ACP model endpoints.** `localBaseURL`, `localModel` and
    `acpAddress` are per device (recommended, since a loopback address means a
    different server on each device); or cluster-wide, for a model server shared
    on the network.
11. **Gemini Flash routing** (`agyAuxiliaryRouting`). One cluster-wide choice,
    applied only on devices where that CLI is installed (recommended); or per
    device.
12. **Device-hosted endpoints.** The Apple Watch internet route and the
    OpenAI-compatible API stay per device until phase 4 makes them services
    (recommended); or they become services in phase 1.
13. **State backups.** Each device backs up its own state with its own folder
    and interval, and every voter keeps kernel snapshots (recommended); or one
    device backs up everything.
14. **Adding a device from a single device's Settings.** No entry point: joining
    starts on the new device and is approved by one tap, so a single device's
    Settings stay identical (recommended); or one optional "Add a device" action
    under About, which the parity gate would then have to allow. *Decided
    2026-12-21: one "Add a device" section, for adopting on the local network
    ([section 19.4](#194-the-devices-page)).*

---

## 19. Settings and migration

The sections above describe the cluster. This one says what the owner sees in
Settings, where every existing setting lives once there is more than one device,
and how today's configuration carries over. The rule from
[section 2](#2-goals-non-goals-and-principles) holds here too: **a single device
looks and behaves exactly as it does today.**

Citations in this section are `path:line` at commit `98b5d167` on `origin/main`.
`SettingsManifest.swift` and `Settings.swift` are in `Sources/Cantrip/`.

### 19.1 How Settings work today

- **One manifest, every client.** `SettingsManifest.pages(_:local:)`
  (`SettingsManifest.swift:332`) builds seven pages (Macs, Models, Tools &
  sign-ins, Home & tabs, Memory, Location, Appearance, About & Updates;
  `SettingsManifest.swift:725-829`). The Mac app draws them locally; paired
  clients read and write them through `GET/POST /api/v1/settings`
  (`RemoteControl/RemoteRouter.swift:259`): the iPhone, iPad and Home window
  client (`Clients/CantripIOS/Sources/Remote/CantripRemoteAPI.swift:435-442`,
  `Clients/CantripIOS/Sources/Settings/CantripSettingsManifest.swift:56`), the
  Windows client (`Clients/CantripGatewayMac/windows/src/gateway/ui/settings/MacSettings.tsx:1`)
  and the browser (`RemoteControl/RemoteWebApp+Settings.swift:178`). The
  Windows host serves the same route (`Clients/CantripGatewayMac/windows/src/main/host/server.ts:477`).
- **Access levels.** A field is changeable from `anywhere`, only `atMac`, or
  seen only by the Mac's own window (`macApp`) (`SettingsManifest.swift:74-81`).
- **Optimistic concurrency.** Every value is hashed into a revision
  (`SettingsManifest.swift:323-327`); a save carrying a stale revision gets 409,
  and a change that could cut a remote device off (ports, the pairing token) is
  undone unless that device confirms it over its new route
  (`SettingsManifest.swift:202-207`).
- **Values live in the Mac's preferences** (`AppSettings`, `Settings.swift`),
  except the pairing token (Keychain, `Settings.swift:202`,
  `Settings.swift:1626`). Rich settings keep their own stores and routes: model
  tiers (`Settings.swift:617`, `/api/v1/model-tiers`), agent policy
  (`AgentPolicy.swift:1007-1008`, `/api/v1/policy`), tool servers
  (`MCPManager.swift:20`, `/api/v1/mcp`), skills, rules and secrets
  (`RemoteControl/RemoteRouter.swift:132-173`).
- **Per-tab model settings** are stored per tab, one selection per backend
  (`SessionTabMetadata.swift:17-45`, key at `SessionTabMetadata.swift:128`).
- **Workers** come from `~/.cache/Cantrip/fleet/workers.json`
  (`Fleet/FleetLoadBalancer.swift:6-82`), including each worker's
  gate-offload terms (`Fleet/FleetLoadBalancer.swift:41`, `:65-74`), which are
  off unless set.
- **Windows host settings** are one `HostConfig` record
  (`Clients/CantripGatewayMac/windows/src/main/host/hostConfig.ts:24-55`), with
  the pairing token and local-model key encrypted by the OS
  (`hostConfig.ts:57-63`).

### 19.2 Scopes

Every setting gets exactly one scope.

| Scope | Meaning | Where the value lives |
|---|---|---|
| **Cluster** | One value for every member. | Kernel settings table, with a revision. |
| **Cluster, signed** | Cluster, and the setting can make code run or widen what agents may do, so a change needs an owner device's signature ([section 10.3](#103-automatic-after-approval)). | Kernel, as a signed version. |
| **Device** | Each member has its own value, changed on that member's page. | The member's own preferences, as today. |
| **Device, seeded** | Device, but a joining member starts from the founding device's value instead of the built-in default. | As Device. |
| **Pinned** | Tied to private data or an OS grant on one device. Never copied or synced; other devices see only whether it is on. | That device only. |
| **Session** | Belongs to a tab and travels with it when it moves ([section 9](#9-session-mobility)). | The session record and its handoff bundle. |
| **Secret** | A credential. Values are never shown; only name, scope and status. | The sealed store ([section 11](#11-cluster-secrets)). |

Buttons run on, and status lines describe, the device whose page shows them.
A scope only takes effect once a second device joins; until then every value
stays where it is today ([section 19.6](#196-migration-from-todays-configuration)).

### 19.3 Every existing setting, by page

Generated from the field definitions in `pages(_:local:)` and the matching
`AppSettings` properties, not written from memory. "Field" is where the field is
built in `SettingsManifest.swift`; "Stored" is the `AppSettings` property in
`Settings.swift`. **Decision** marks a scope that is not obvious; each is listed
in [section 18](#18-decisions-needed-before-phase-1).

**Macs** (becomes the Devices page when clustered; [section 19.4](#194-the-devices-page))

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `remoteControlEnabled` | SettingsManifest.swift:342 | Settings.swift:44 | Device | Each member runs its own listener; `atMac` stays. |
| `remoteControlPort` | SettingsManifest.swift:345 | Settings.swift:52 | Device | Guarded change, as today. |
| `remoteLANPort` | SettingsManifest.swift:351 | Settings.swift:57 | Device | Guarded change, as today. |
| `remoteLANStatus`, `remoteControlError` | SettingsManifest.swift:358, :365 | Settings.swift:63, :39 | Device (status) | |
| `rotatePairingToken` | SettingsManifest.swift:367 | Settings.swift:202 | Device until phase 3, then replaced | Phase 3 retires the shared token; the action becomes "revoke this client" per paired client. |
| `revokePairingTickets` | SettingsManifest.swift:376 | — | Device until phase 3, then Cluster | Tickets move into the kernel with paired clients. |
| `showPairingCode` | SettingsManifest.swift:380 | — | Device (action) | From phase 3 a ticket from any member pairs with the whole cluster. |
| `watchInternetRouteEnabled` | SettingsManifest.swift:384 | Settings.swift:515 | Device, then service — **Decision** | Publishes one device's port. On a service page since phase 4; it stays with the coordinator. |

**Models**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `adaptivePromptConstruction` | SettingsManifest.swift:735 | Settings.swift:624 | Cluster | |
| `backend` | SettingsManifest.swift:389 | Settings.swift:308 | Cluster | Default for new tabs; placement only picks devices signed in to it. |
| `allowActions` | SettingsManifest.swift:391 | Settings.swift:794 | Cluster, signed | Widens what agents do without asking. |
| `smartTierRoutingEnabled` | SettingsManifest.swift:742 | Settings.swift:622 | Cluster | |
| `claudeModel`, `claudeEffort` | SettingsManifest.swift:393, :396 | Settings.swift:324, :329 | Cluster | A model a device's login cannot use makes that device ineligible, not the setting wrong. |
| `claudePermissionMode` | SettingsManifest.swift:403 | Settings.swift:342 | Cluster, signed | |
| `copilotModel`, `copilotEffort`, `copilotContextTier` | SettingsManifest.swift:407, :413, :422 | Settings.swift:388, :396, :410 | Cluster | |
| `copilotAllowTools` | SettingsManifest.swift:431 | Settings.swift:392 | Cluster, signed | |
| `copilotAllowSubagents`, `copilotMCPApps` | SettingsManifest.swift:433, :435 | Settings.swift:496, :501 | Cluster | |
| `codexModel`, `codexEffort` | SettingsManifest.swift:441, :445 | Settings.swift:692, :684 | Cluster | |
| `codexPermissionMode` | SettingsManifest.swift:449 | Settings.swift:689 | Cluster, signed | |
| `agyModel`, `agyEffort` | SettingsManifest.swift:455, :458 | Settings.swift:700, :704 | Cluster | |
| `agyPermissionMode` | SettingsManifest.swift:460 | Settings.swift:708 | Cluster, signed | |
| `agyAuxiliaryRouting` | SettingsManifest.swift:468 | Settings.swift:753 | Cluster — **Decision** | Sends routing messages to a third party; shown only where that CLI is installed. |
| `refreshClaudeModels`, `refreshCopilotModels`, `refreshCodexModels`, `refreshAntigravityModels` | SettingsManifest.swift:401, :437, :452, :464 | — | Device (action) | Catalogs depend on each device's own login; the cluster page shows which devices offer each model. |
| `localBaseURL`, `localModel` | SettingsManifest.swift:472, :474 | Settings.swift:779, :782 | Device — **Decision** | A `localhost` address means a different server on every device. |
| `localAPIKey` | SettingsManifest.swift:476 | Settings.swift:785 | Secret | Moves to the sealed store, scoped to the device(s) using it. |
| `localSystemPrompt` | SettingsManifest.swift:481 | Settings.swift:788 | Cluster | |
| `acpAddress` | SettingsManifest.swift:484 | Settings.swift:361 | Device — **Decision** | Usually a loopback tunnel. |
| `acpDefaultProfileID`, `detectACPProfiles` | SettingsManifest.swift:487, :495 | Settings.swift:365 | Device | Profiles resolve to installed binaries. |
| `duplexVoiceModel`, `duplexVoiceEffort` | SettingsManifest.swift:881 | Settings.swift:445, :449 | Device | Runs where the voice capability is. |

**Tools & sign-ins**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `openAIEndpointEnabled`, `openAIEndpointPort` | SettingsManifest.swift:499, :501 | Settings.swift:148, :151 | Device, then service — **Decision** | A loopback API per device; one service with one address in a cluster since phase 4. |
| `openAIEndpointModel`, `openAIEndpointEffort`, `openAIEndpointContextTier` | SettingsManifest.swift:896, :910, :917 | Settings.swift:156, :160, :163 | Device | Follow that device's backend. |
| `openAIEndpointNote`, `openAIEndpointStatus` | SettingsManifest.swift:507, :513 | — | Device (status) | |
| `makeOpenAIEndpointKey`, `removeOpenAIEndpointKey` | SettingsManifest.swift:518, :525 | — | Secret (action) | The proxy key is a secret scoped to its device. |
| `claudePath`, `copilotPath`, `codexPath`, `agyPath` | SettingsManifest.swift:773-776 | Settings.swift:313, :352, :679, :696 | Device | `atMac` stays. |
| `backendAutoUpdate` | SettingsManifest.swift:777 | Settings.swift:510 | Cluster | Each device updates its own CLIs while none of its runs uses them. |
| `skillsAutoLink` | SettingsManifest.swift:781 | Settings.swift:835 | Cluster | The library itself is Cluster, signed. |
| `codeModeEnabled` | SettingsManifest.swift:785 | Settings.swift:839 | Cluster | |
| Muse status, feeds and actions | SettingsManifest.swift:1178-1214 | — | Device | Muse is signed in per device, like the AI backends. |

**Home & tabs**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `cantripHomeEnabled` | SettingsManifest.swift:539 | Settings.swift:66 | Cluster | One Home for the owner, run by the coordinator. |
| `cantripHomeParallelRuns` | SettingsManifest.swift:541 | Settings.swift:74 | Cluster — **Decision** | Today it protects one machine's memory. |
| `cantripHomeBackgroundNotifications` | SettingsManifest.swift:550 | Settings.swift:81 | Cluster | |
| `childTabsAutoFork` | SettingsManifest.swift:553 | Settings.swift:417 | Cluster | |
| `childTabsPerParentLimit`, `childTabsOverallLimit` | SettingsManifest.swift:555, :558 | Settings.swift:456, :464 | Cluster — **Decision** | Same question as background runs. |
| `buildQueueEnabled`, `buildQueueSlots` | SettingsManifest.swift:561, :563 | Settings.swift:470, :479 | Device | "Builds on this Mac". |
| `contextCheckpointsEnabled`, `contextCheckpointTokens` | SettingsManifest.swift:568, :570 | Settings.swift:484, :487 | Cluster | |
| `claudeWorkdir` | SettingsManifest.swift:575 | Settings.swift:319 | Device | Paths differ per device; the repository registry maps each repository to a path per device. |
| `copilotIdleReleaseMinutes` | SettingsManifest.swift:579 | Settings.swift:520 | Device, seeded | Trades that device's memory for speed. |
| `linkPreviewsEnabled` | SettingsManifest.swift:585 | Settings.swift:505 | Cluster | |

**Memory**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `memoryEnabled` | SettingsManifest.swift:588 | Settings.swift:822 | Cluster — **Decision** | |
| `memoryPath` | SettingsManifest.swift:590 | Settings.swift:825 | Pinned — **Decision** | The vault holds personal notes. |
| `memorySearchIndex` | SettingsManifest.swift:594 | Settings.swift:830 | Pinned, with the vault | |
| `agyMemoryConsolidation` | SettingsManifest.swift:599 | Settings.swift:758 | Pinned, with the vault | Sends notes to a third party. |
| `fileRAGEnabled` | SettingsManifest.swift:604 | Settings.swift:802 | Pinned | That device's Spotlight index. |
| `shareCalendar` | SettingsManifest.swift:606 | Settings.swift:806 | Pinned | An OS grant on that device. |

**Location, Appearance**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `shareLocation` | SettingsManifest.swift:613 | Settings.swift:798 | Pinned | `macApp`; every device sends its own. |
| `interfaceMode`, `panelOpacity`, `attachScreen`, `voiceMode` | SettingsManifest.swift:619, :625, :630, :633 | Settings.swift:49, :818, :810, :814 | Device | The app on that device, not the engine. |

**About & Updates**

| Key | Field | Stored | Scope | Notes |
|---|---|---|---|---|
| `launchAtLogin`, `launchAtLoginError` | SettingsManifest.swift:637, :642 | Settings.swift:1247, :38 | Device | |
| `backgroundEngine` | SettingsManifest.swift:860 | `BackgroundEngine.swift:23` | Device | A voter must keep its engine running. |
| `commandLineToolStatus`, `installCommandLineTool`, `openOnboardingWizard` | SettingsManifest.swift:649, :655, :661 | — | Device (action) | |
| `remoteDesktopEnabled` | SettingsManifest.swift:669 | `RemoteDesktop.swift:86` | Pinned | Screen and input of that device. |
| `agentWindowsEnabled` | SettingsManifest.swift:677 | `AgentWindows.swift:166` | Pinned | Apps on that device; turned on only at it. |
| `openScreenRecordingSettings`, `openAccessibilitySettings` | SettingsManifest.swift:673, :675 | — | Device (action) | |
| `storageUpkeepEnabled`, `storageSessionRetentionDays`, `storageSimulatorCleanup` | SettingsManifest.swift:677, :679, :684 | Settings.swift:86, :124, :90 | Device, seeded | |
| `storageStatus`, `cleanUpStorageNow` | SettingsManifest.swift:706, :707 | — | Device (status, action) | |
| `buildRoot` | SettingsManifest.swift:688 | Settings.swift:849 | Device | A disk mounted on that device. |
| `stateBackupDirectory`, `stateBackupIntervalHours` | SettingsManifest.swift:692, :696 | Settings.swift:133, :142 | Device — **Decision** | Each device's own state; kernel backups are a separate question. |
| `stateBackupStatus`, `runStateBackupNow` | SettingsManifest.swift:700, :704 | — | Device (status, action) | |
| `simulatorPoolPhone`, `simulatorPoolPhoneOS`, `simulatorPoolDuoOS` | SettingsManifest.swift:715, :717, :719 | Settings.swift:94, :97, :100 | Device, seeded | Only on devices with the `simulator` capability. |
| `simulatorPoolMaxBooted`, `simulatorPoolMinFreeMemoryGB`, `simulatorPoolWaitMinutes`, `simulatorPoolIdleMinutes` | SettingsManifest.swift:824-827 | Settings.swift:105, :108, :111, :115 | Device, seeded | |

**Not on a manifest page**

| Setting | Where | Scope | Notes |
|---|---|---|---|
| Model tiers | Settings.swift:617, `ModelTiers.swift:29` | Cluster | Part of the manifest revision (`SettingsManifest.swift:325`). |
| Usage-limit fallback order | Settings.swift:575 | Cluster | Each device skips backends it is not signed in to. |
| Council members and scope | Settings.swift:559, :569 | Cluster | |
| Full-duplex voice on, worker address | Settings.swift:435, :439 | Device | |
| Tool-result trimming, scoped agent context | `ModelToolResult.swift:5`, `ScopedContext.swift:6` | Cluster | |
| Browser previews | `BrowserPreview.swift:21` | Cluster | |
| Enabled plugins, plugin tool servers | `Plugins.swift:112`, `:127` | Device | Plugins are installed per app. |
| Agent policy | `AgentPolicy.swift:1007-1008` | Cluster, signed | |
| Tool-server definitions | `MCPManager.swift:20` | Cluster, signed; credentials become Secret | [Section 19.6](#196-migration-from-todays-configuration). |
| Skills library, project rules | `/api/v1/skills`, `/api/v1/rules` | Cluster, signed | |
| Private local model configuration | `PrivateLocalSettings.swift:16` | Pinned | |
| GitHub build runner settings | `RemoteControl/RemoteRouter.swift:137` | Device | Runners are registered per machine. |
| Pairing token | Settings.swift:202 | Device until phase 3 | Then per-client keys in the kernel ([section 12.5](#125-pairing-and-owner-identity-on-every-node)). |
| Per-tab backend, model selections, sandbox, child-merge timing, post-turn gate | `SessionTabMetadata.swift:17-45` | Session | |
| Fleet workers and gate offload | `Fleet/FleetLoadBalancer.swift:6-74` | Device registry | [Section 19.6](#196-migration-from-todays-configuration). |

The Windows host's `HostConfig` fields map by name: `backend`, `allowActions`,
model and effort fields, `backendAutoUpdate` and `usageFallback` are Cluster
(`allowActions` signed); `hostEnabled`, `remoteAccessEnabled`, `loopbackPort`,
`lanPort`, `tailscaleURL`, `keepRunningInBackground`, `launchAtLogin`,
`globalHotkey`, `defaultWorkdir` and the CLI paths are Device; `hostName`
becomes the device's display name in the registry; `memoryDir` is Pinned;
`localBaseURL` and `localModel` follow the decision for the Mac's; and the
encrypted local-model key is a Secret
(`Clients/CantripGatewayMac/windows/src/main/host/hostConfig.ts:24-63`).

### 19.4 The Devices page

When a second device joins, the Macs page becomes **Devices**. It is built from
the same manifest, so every client gets it without client-specific screens: the
Mac app, the Home window, the iPhone and iPad client, the Windows client and the
browser. It reuses the existing building blocks: linked sections with a summary
line (`SettingsManifest.swift:172-174`), info, toggle, choice and action fields,
destructive confirmation, and guarded changes. No new field kind is needed for
phase 1.

| Section | Contents |
|---|---|
| **Cluster** | Topology in words ("One device", "Primary and standby", "3 voters, 1 witness-only"), coordinator and epoch, kernel health, the owner's recovery key status. |
| **Members** | One linked row per device: name, roles, state ([section 10.6](#106-commands-and-the-status-view)), version, load. Opening a row shows its roles; voter status (voter, witness-only voter, not a voter; a laptop says "Laptops never vote"); capabilities; **backend sign-ins** with one line per backend: Verified, Not signed in, or Expired, plus "Takes sessions for this backend: yes / no, sign in on this device"; private-data grants; pending manual steps; and **Settings on this device**, which opens that device's Device and Pinned settings. |
| **Actions on a member** | Check again (re-run the probe), Cordon or Uncordon, Drain (with a deadline), Make voter or Stop voting (disabled with the reason for laptops and when it would break the majority), Promote (only on the standby of a two-device pair), Remove (destructive), Remove as lost (destructive). |
| **Add a device** | Devices on the local network that are showing *Ready to adopt*: name, system, and **Adopt** with the code field and the owner's approval ([section 10.2](#102-trust)). Browsing runs only while the page is open. The two devices have to share a network; the phone or browser showing the page doesn't. On a device without a cluster, *Get This Device Adopted* shows the code in its own window or, asked for on a paired iPhone, on that iPhone. While the device is ready to adopt the section says so, with *Stop Offering This Device*. |
| **Join requests** | Each pending request as an approval card with the identity Tailscale verified and, when needed, the code field ([section 10.2](#102-trust)). |
| **Secrets** | Name, scope ("All members", "Devices with signing", "Only desk-a"), version, last rotated, devices still waiting for a sealed copy. **Values are never shown or returned by the API**, as for `localAPIKey` today (`SettingsManifest.swift:476-480`). Actions: Change scope, Rotate, Show audit. |
| **Leases and holds** | Cluster leases (resource, holder, generation, expiry) and deploy holds (scope, reason, who set it, until). Actions: Lift hold; Break lease (destructive, needs the reason). |
| **Joining** | Automatic approval (off by default; [section 18](#18-decisions-needed-before-phase-1) item 3), how to add a witness-only voter, Dissolve cluster (destructive). |

Who may do what:

- Reading the page is open to every paired client.
- Anything that changes membership, roles, voters, secret scopes or
  automatic approval needs an owner device's signature: one biometric tap in
  the Mac app (Touch ID), the iPhone and iPad client (Face ID) or the Windows
  client (Windows Hello). The browser can view but not sign; it shows "Approve on
  a paired device". This adds one access level next to `atMac` and `macApp`.
- Agents cannot perform these actions, through `cantrip config` or the API, as
  for `cantrip cluster approve` today ([section 10.2](#102-trust)).

Layout per client:

- **Mac app and Home window:** sidebar entry Devices; members as a list with a
  detail pane.
- **iPad, and an iPhone Duo with both screens:** the same two-pane list and
  detail.
- **iPhone:** a list that pushes each member's page, back at the top left.
- **Windows client:** the same sections in its settings window.
- **Browser:** the same, read-only for signed actions.

The API grows in a backward-compatible way:

- `GET /api/v1/settings?device=<id>` returns that device's Device and Pinned
  settings, forwarded by the gateway. Pinned values are returned only as on or
  off.
- Each field carries `scope`. On every page, a Cluster field shows "All
  devices"; a Device field shows the device name.
- A client too old to know `scope` still renders and saves correctly, because
  the device parameter defaults to the device it is connected to.
- **The manifest adds one thing on a single device**: an *Add a device* section with
  *Find a device to adopt* and *Get this device adopted* (owner decision,
  2026-12-21, replacing [section 18](#18-decisions-needed-before-phase-1) item
  14). Without it a first cluster could only start in a terminal. No `scope`, no
  other page and no other field is added, and the parity gate
  ([section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate))
  allows exactly that section and still fails on anything else.

### 19.5 Sync and conflicts for cluster settings

1. **One writer.** Cluster values are rows in the kernel. Writes go through the
   coordinator and carry its epoch ([section 6.4](#64-the-stores-leader-is-not-cantrips-coordinator)),
   so a deposed coordinator's write is refused.
2. **Revision check, no merging.** The manifest keeps today's contract: a save
   names the revision it was based on and gets 409 when it is stale
   (`SettingsManifest.swift:202`). The revision covers the cluster values and the
   target device's values, so a save made from an old screen fails instead of
   overwriting a newer value. There is no last-writer-wins.
3. **Who may change them.**
   - Cluster: any paired client of the owner.
   - Cluster, signed: an owner device's signature, which a device checks before
     applying the value ([section 10.3](#103-automatic-after-approval)).
   - Device: that device, or a paired client addressing it. `atMac` keeps
     meaning "only on that device itself".
   - Pinned: only on that device.
4. **Applying.** Each member watches the settings revision and runs the same
   apply step it runs today (for example, refreshing the calendar when
   `shareCalendar` turns on, `SettingsManifest.swift:608-610`).
5. **Offline.** A member that cannot reach the coordinator:
   - keeps using its last known cluster values;
   - shows "Settings from 14:02 · can't reach the cluster" and makes Cluster
     fields read-only. Writes are not queued, so nothing can conflict later;
   - can still change its Device and Pinned settings;
   - catches up to the current revision on return.
6. **Two-device manual standby.** Only the primary writes. Settings changed on a
   deposed primary after a split are kept in the reviewable snapshot from
   [section 4.3](#43-two-always-on-devices), never applied silently.
7. **Mixed versions.** A member keeps settings it does not understand and does
   not drop them. Its page says "Needs version N" for any such setting
   ([section 14](#14-rolling-upgrades-with-mixed-versions)).

### 19.6 Migration from today's configuration

**When.** Nothing moves while there is one device. Migration runs once, on the
existing device, when the owner approves the second device. `cantrip cluster
migrate --dry-run` prints the plan first. Every step is recorded with a
fingerprint of its source. `cantrip cluster dissolve` writes the values back
into the remaining device's preferences.

| Today | After migration |
|---|---|
| **`workers.json`** (`Fleet/FleetLoadBalancer.swift:6-82`) | Each worker becomes a registry entry. A worker that later installs Cantrip and joins replaces its entry. The owner matches them on the approval card, never by hostname. Field mapping: `label` becomes the name; `os`, `arch`, `maxSlots` and `capabilities` are declared capabilities until a probe replaces them; `neverInterruptProcesses`, `diskPaths` and the free-memory and free-disk floors become that device's settings; `enabled: false` becomes cordoned; the SSH alias and routes stay with the device that uses them. As phase 1 already says, the file is still read for workers without Cantrip. |
| **Per-worker gate offload** (`gateOffload`, `Fleet/FleetLoadBalancer.swift:41`, `:65-74`) | Copied as-is: `enabled`, protected processes, exclusive leases, probe limit. **Absent or `false` stays off.** Migration never turns gate offload on, so the two Mac workers the owner has set to off stay off. A migration test with a negative control asserts this. |
| **Pairing token and Tailscale Serve** (Settings.swift:202; Windows `hostConfig.ts:60`) | Phases 1 and 2: unchanged. The founding device keeps the token, its Serve mapping and its ports, and stays the clients' endpoint. Phase 3: each paired client gets its own client key the next time it connects over its current route, using the token once to bootstrap. The shared token is retired only after every known client has moved, or when the owner confirms. Each member gets its own Serve mapping to its own port. The founding device's address stays valid as one member address, and the service alias is opt-in. Pending pairing tickets are not carried over; they expire in five minutes. |
| **Model tiers and smart routing** (Settings.swift:617, :622) | Copied verbatim as cluster values. A tier choice that names a model some device cannot use is not rewritten; placement prefers devices that offer it. The usage-limit fallback order (Settings.swift:575) is copied the same way. |
| **Agent policy** (`AgentPolicy.swift:1007-1008`) | Imported as signed version 1. The tap that approves the second device also signs it. Other devices apply only signed versions. |
| **Tool-server definitions** (`MCPManager.swift:20`) | Command, arguments and requirements become a signed cluster definition. `env` values that look like credentials (the existing check in `SecretScan.swift`) move to the sealed store, scoped to the founding device only, and are replaced by references. Scopes are never widened automatically; the owner widens them. A server whose command is missing on a device shows "Not installed on desk-b". A server that reads private data is pinned. The original file stays on the founding device as a read-only backup until dissolve. |
| **Per-tab model settings** (`SessionTabMetadata.swift:17-45`) | No change at migration. They become part of the session record and travel in the handoff bundle when a tab moves ([section 9.3](#93-the-handoff-bundle)). A tab that follows the default backend (`backend` nil) follows the cluster default. A tab pinned to a backend cannot move to a device that is not signed in to it. |
| **Everything else in AppSettings** | Cluster keys are copied from the founding device into the kernel. Device keys stay put. "Device, seeded" keys are offered to each new device as its starting values. Pinned keys never leave their device. |
| **Windows host** (`hostConfig.ts:24-63`) | The same mapping by field name ([section 19.3](#193-every-existing-setting-by-page)), whichever host founds the cluster. |

**A single device after the update.** Pages, sections, fields, order, labels,
values, the revision hash, the onboarding wizard's steps, `cantrip config` output
and every API response are identical to the release before, apart from the one
*Add a device* section of [section 19.4](#194-the-devices-page). Values stay in the same
store. This is checked by the gate in [section 19.7](#197-which-phase-delivers-what-and-the-single-device-settings-gate).

### 19.7 Which phase delivers what, and the single-device settings gate

| Phase | Settings changes |
|---|---|
| **1** | Scopes in the manifest; `?device=`; the Devices page with members, roles, states, capabilities, backend sign-ins and the placement they allow, join requests, cordon, drain and remove; secrets list with scopes and audit; leases and holds; the signed-action access level; cluster values in the kernel with revision checks; migration of `workers.json`, gate offload, model tiers, smart routing, fallback order, agent policy, tool servers and skills; the same pages served by the Windows host. |
| **2** | Per-tab settings in the session record and handoff bundle; the repository registry's per-device paths behind `claudeWorkdir`; each tab shows which device runs it. |
| **3** | Voter and witness status; Make voter and Stop voting; Promote for a two-device pair; per-client keys replacing Replace Pairing Token with per-client revoke; pairing tickets in the kernel; offline and post-split rules from section 19.5. |
| **4** | The Apple Watch internet route, the OpenAI-compatible API and other services become services with requirements; their settings move from a device page to a service page ("Runs on: any device with …"). |
| **5** | Upgrade, Pause, Resume and Abort on the Devices page; a version column; skipped devices under a hold. |

**Gate: `single-device-settings-parity`** (added to `Verification/ledger/` in
phase 1 and kept in every later phase, on both hosts). On a fresh single-device
install and on a sanitized fixture of today's configuration upgraded in place,
it fails if:

- `GET /api/v1/settings` (local and remote) differs from the previous release's
  snapshot in any page, section, field key, kind, order, access level or value;
- any field carries `scope` or a new requirement;
- the onboarding wizard gains a step;
- `cantrip cluster status` reports a pending manual step.

One section is allowed, and nothing else: the *Add a device* section for adopting on
the local network ([section 19.4](#194-the-devices-page)). The gate pins its
fields, takes it out and compares the rest with the unchanged snapshot. On first
run the wizard offers *Ready to adopt* as a button on its first step, not as a
new step.

Negative controls: a build that adds one optional "Cluster name" field to a
single-device manifest must fail the gate, and so must an extra field inside the
allowed section.
