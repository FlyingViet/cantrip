# ADR 0001: Distribute the control plane across peer devices

| | |
|---|---|
| **Status** | Proposed. Awaiting the owner's approval. |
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

The owner wants work to spread across as many devices as he adds, treated as
peers. A single device must remain the default with no added setup or overhead.
Private data must stay on the device that holds it. The macOS and Windows hosts
must stay on one contract.

## Decision

1. **Roles, not machines.** Any device can be coordinator, session runner,
   executor, service host or voter, limited by probed capabilities and owner
   approval.
2. **Replicate only a small coordination kernel.** Membership, the session
   directory, placed work, leases, holds, paired clients and sealed secrets.
   Transcripts and event logs stay with the device running the session.
3. **Topology follows membership.**
   - One device, or one coordinator plus helpers: local SQLite, nothing else.
   - Three or five always-on voters: rqlite as a sidecar holding the kernel. A
     NAS container can be a voter.
   - Two always-on devices without a witness: no automatic election. Manual
     promotion of a standby, built only if needed.
4. **The store's leader is not the coordinator.** The coordinator is a lease row
   in the kernel. Its epoch is the fencing token carried by every write and
   every command. An external action records an intent first and is never
   replayed when its outcome is unknown.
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
   assignment, config sync and a canary period are automatic. AI backend
   sign-ins and OS privacy grants are done by the owner on each device; a device
   takes no sessions for a backend until its sign-in is verified.
9. **Secrets are sealed to device keys and stored in the kernel** as signed
   versions, with per-secret scope, delivery as environment variables at launch,
   a hash-chained audit log, rotation and revocation. AI backend logins are
   excluded.
10. **Membership changes are signed by an owner device.** Joining takes one
    biometric-gated tap whose signature covers the whole request; config that
    can run code is signed too; an offline recovery key covers the loss of every
    owner device. Clients move from one shared token to per-device keys before
    more than one member serves them.
11. **Upgrades roll one device at a time** across two adjacent versions, with
    the coordinator last and deploy holds honoured.

## Options considered for the replicated kernel

| Option | Outcome |
|---|---|
| rqlite | Chosen for three or more voters: synchronous majority replication on macOS, Windows and Linux, and one HTTP client for both hosts. |
| dqlite | Rejected: Linux only. |
| LiteFS | Rejected: needs FUSE on Linux; asynchronous. |
| Litestream with a lease-based warm standby | Kept for the manual standby pair and for backups. Rejected as the cluster store: asynchronous, and the lease would still need a linearizable home. |
| etcd beside SQLite | Workable; weaker support on macOS and Windows and a second data model. |
| Raft built into both hosts | Rejected: two implementations that must interoperate. |
| Replicating all of `state.sqlite` | Rejected: write rate, size and privacy. |

## Consequences

**Good**

- A single device is unchanged and pays nothing.
- Moving agent work off the 16 GB machine needs only the first two phases and no
  replication.
- Losing any one device stops no work except the private sessions pinned to it.
- A new device is useful within minutes of one approval.

**Costs and risks**

- A sidecar per voter in the three-voter topology, which must be signed, shipped
  and upgraded with the app.
- Client work in two code bases for member lists and leader hints.
- Private work has no failover, by design.
- The secret audit log is cooperative, not enforced by a server; tampering is
  detectable, silent reads by a compromised device are not.
- Config changes that can run code, and new devices, each need an owner tap.
- The recommendation for the store rests on documentation until the phase 3
  spike measures it on real devices.

## Verification

Each phase adds obligations to `Verification/ledger.json` with negative
controls, and phase 3 adds model-checked specifications of the coordinator lease
and session ownership under `Specs/tla/`. The measurable conditions per phase
are in [section 16 of the design](../distributed-control-plane.md#16-phased-plan).

## Open decisions

Listed in [section 18 of the design](../distributed-control-plane.md#18-decisions-needed-before-phase-1).
