# ADR 0001: Distribute the control plane across peer devices

| | |
|---|---|
| **Status** | Approved 2026-12-21; phase 1 in progress. |
| **Date** | 2026-12-21 |
| **Design** | [Distributed control plane](../distributed-control-plane.md) |

This is the first decision record in the repository. A record states one
decision, why it was made and what follows from it; the linked design holds the
detail and the evidence. Later records take the next number and are never
rewritten: a changed decision gets a new record that supersedes the old one.

## Context

One always-on desktop with 16 GB of memory runs everything: the session engine,
the durable state, the queue, waits, the build queue, gates, simulators and the
client endpoint. Other devices take part only as SSH workers listed in a
hand-edited file. Leases, slots and the simulator pool are lock-protected files
on that one host, with no fencing token and no view from any other device
(`Sources/Cantrip/ResourceLeases.swift:147-165`,
`Sources/Cantrip/Fleet/FleetLoadBalancer.swift:76-82`).

The owner wants work to spread across as many devices as the owner adds, treated
as peers. A single device must remain the default with no added setup or overhead,
and setups without a NAS must be first-class at every size — no user-facing
guarantee may assume a NAS exists. Private data must stay on the device that
holds it. The macOS and Windows hosts must stay on one contract.

## Decision

1. **Roles, not machines.** Any device can be coordinator, session runner,
   executor, service host or voter (either as a full host or as a lightweight
   witness-only voter that runs no Cantrip app, sessions or work), limited by
   probed capabilities and owner approval.
2. **Replicate only a small coordination kernel.** Membership, the session
   directory, placed work, leases, holds, paired clients and sealed secrets.
   Transcripts and event logs stay with the device running the session.
3. **Topology follows membership, and no topology requires a NAS.**
   - One device, or one coordinator plus helpers: local SQLite, nothing else.
   - Three or five always-on voters: rqlite as a sidecar holding the kernel,
     formed either by three or more full hosts or by two hosts plus a
     standalone `cantrip-witness` witness-only binary or container on any small
     always-on device (Raspberry Pi, old Mac, Linux box, Windows PC, or NAS
     container).
   - Two always-on devices without a witness: primary and standby with
     continuous kernel copy and first-class manual promotion
     (`cantrip cluster promote` or a phone approval tap) that raises the epoch
     and preserves any post-split changes on a deposed primary as a reviewable
     snapshot. Ships in phase 3 alongside the three-voter cluster.
4. **The store's leader is not the coordinator.** The coordinator is a lease row
   in the kernel. Its epoch is the fencing token carried by every write and
   every command. An external action records an intent first and is never
   replayed when its outcome is unknown. A witness-only voter can lead the
   store and never coordinate work.
5. **Private data is pinned.** Work that needs it runs on the device holding the
   OS grant; sessions that read it never move; the kernel holds no private
   content.
6. **Sessions move at checkpoints.** The handoff is a bundle of transcript,
   checkpoint and git refs sent device to device, never through the public
   remote.
7. **Clients keep a member list.** Every member is a gateway that forwards to
   the leader; clients learn the list and go direct. A Tailscale service name is
   an optional alias.
8. **Onboarding is one command and one approval tap.** Probing, role
   assignment, config sync and a canary period are automatic (with
   `cantrip-witness` pairing through the same one-tap approval, bound strictly
   to the witness-only role). AI backend sign-ins and OS privacy grants are
   done by the owner on each device; a device takes no sessions for a backend
   until its sign-in is verified.
9. **Secrets are sealed to device keys and stored in the kernel** as signed
   versions, with per-secret scope, delivery as environment variables at launch,
   a hash-chained audit log, rotation and revocation. Witness-only voters are
   never secret recipients and hold only ciphertext they cannot open. AI
   backend logins are excluded.
10. **Membership changes are signed by an owner device.** Joining takes one
    biometric-gated tap whose signature covers the whole request; config that
    can run code is signed too; an offline recovery key covers the loss of every
    owner device. Clients move from one shared token to per-device keys before
    more than one member serves them.
11. **Upgrades roll one device at a time** across two adjacent versions, with
    the coordinator last and deploy holds honoured.
12. **Settings follow scope, and one device sees no change.** Every setting is
    cluster-wide (signed where it can run code or widen what agents may do),
    per device, pinned to its device, per session, or a sealed secret. The
    shared settings manifest gains a Devices page (members, roles, voter and
    witness status, backend sign-ins, secret names and scopes, leases and
    holds, join, drain and promote) served identically to the Mac, Windows,
    iPhone, iPad and browser clients. Cluster values are written only through
    the coordinator with revision checks and no silent merging; a member that
    is offline keeps its last values and cannot change cluster ones. Today's
    configuration migrates once, when the second device is approved, keeping
    every worker's gate-offload choice as it is. A gate fails if a single
    device shows any new setting
    ([section 19 of the design](../distributed-control-plane.md#19-settings-and-migration)).

## Options considered for the replicated kernel

| Option | Outcome |
|---|---|
| rqlite | Chosen for three or more voters: synchronous majority replication on macOS, Windows and Linux (including `cantrip-witness` and containers), and one HTTP client for both hosts. |
| dqlite | Rejected: Linux only. |
| LiteFS | Rejected: needs FUSE on Linux; asynchronous. |
| Litestream with a lease-based warm standby | Kept for the phase 3 two-device manual-standby pair (paired with owner-triggered epoch promotion) and for optional backups. Rejected as an automatic-failover cluster store: asynchronous, and an unattended lease would still need a linearizable home. |
| etcd beside SQLite | Workable; weaker support on macOS and Windows and a second data model. |
| Raft built into both hosts | Rejected: two implementations that must interoperate. |
| Replicating all of `state.sqlite` | Rejected: write rate, size and privacy. |

## Consequences

**Good**

- A single device is unchanged and pays nothing.
- Setups without a NAS are first-class at every size: single device,
  coordinator plus helpers, a two-device manual-standby pair, two devices plus
  a lightweight witness-only voter on any small always-on hardware, or three or
  more full hosts.
- Moving agent work off the 16 GB machine needs only the first two phases and no
  replication.
- Losing any one device stops no work except the private sessions pinned to it
  (with automatic failover at three or more voters and one-tap manual promotion
  for a two-device pair).
- A new device is useful within minutes of one approval.
- Settings stay one manifest for every client, and a single device's Settings
  are unchanged, enforced by a gate.

**Costs and risks**

- A sidecar per voter in the three-voter topology, plus the standalone
  `cantrip-witness` binary and container image across Linux, macOS and Windows,
  which must be signed, shipped and upgraded with the app.
- A two-device pair without a witness requires an owner promotion step when the
  primary fails rather than unattended takeover, trading automatic failover for
  split-brain safety without a third device.
- Client work in two code bases for member lists and leader hints.
- Private work has no failover, by design.
- The secret audit log is cooperative, not enforced by a server; tampering is
  detectable, silent reads by a compromised device are not.
- Config changes that can run code, and new devices, each need an owner tap.
- Some settings had no obvious scope; the owner settled them (section 18,
  items 8 to 14).
- An optional Linux member (`cantrip-member`, for example a NAS container) joins
  from phase 1 with restricted roles: non-private Linux and Docker execution
  and optional storage, never sessions, private data, signing or simulators. No
  topology requires it.
- The recommendation for the store rests on documentation until the phase 3
  spike measures it on real devices.

## Verification

Each phase adds obligations to `Verification/ledger.json` with negative
controls, and phase 3 adds model-checked specifications of the coordinator lease
and session ownership under `Specs/tla/`. The measurable conditions per phase
are in [section 16 of the design](../distributed-control-plane.md#16-phased-plan).

## Decisions taken on approval (2026-12-21)

The owner approved phases 1 to 5 as written and the recommended answer to every
item in [section 18 of the design](../distributed-control-plane.md#18-decisions-needed-before-phase-1):

1. Phases 1 to 5 in the order written.
2. The native sealed store is the source of truth for machine secrets after a
   one-time import of the existing folder.
3. Automatic approval of new devices is off; one tap is always required.
4. Private sessions: clients connect directly to the owning device.
5. libsodium sealed boxes on both hosts.
6. Windows is coordinator-capable from phase 3.
7. The offline recovery key is kept in the owner's password manager.
8. The memory vault is pinned to one memory-home device; runners receive only
   the excerpts picked for a turn; `memoryEnabled` is cluster-wide.
9. Capacity limits are cluster-wide totals, each device also capped by its own
   free memory.
10. Local and ACP model endpoints are per device.
11. Gemini Flash routing is one cluster-wide choice, applied where the CLI is
    installed.
12. Device-hosted endpoints stay per device until phase 4.
13. Each device backs up its own state; every voter keeps kernel snapshots.
14. No "Add a device" entry point on a single device; joining starts on the new
    device.

Owner addition: an optional NAS member in phase 1 with restricted roles (see
Consequences).
