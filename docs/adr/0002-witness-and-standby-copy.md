# ADR 0002: A Go witness, and a standby copy built into Cantrip

| | |
|---|---|
| **Status** | Decided by the owner on 2026-12-23. |
| **Date** | 2026-12-23 |
| **Design** | [Distributed control plane](../distributed-control-plane.md), sections 5.1, 6.3 and 16 |
| **Changes** | [ADR 0001](0001-distributed-control-plane.md): its Litestream option for a two-device pair is dropped. Everything else in it stands. |

## Context

Phase 3's entry spike measured two parts of ADR 0001 that did not fit as written:

- A witness-only voter built on today's Node member needs 80 to 88 MB with the
  store. The budget is 64 MB.
- Litestream copies the kernel to a standby in 0.22 to 0.32 seconds, but as a
  second process of 45 MB. A two-device pair may run no sidecar.

## Decision

1. **`cantrip-witness` is a small Go program.** It measured 35 MB with the store.
   Go is a build tool only: users never install it, and it is accepted for this
   purpose alone.
2. **The standby copy is built into Cantrip.** The primary sends each commit's
   changes to the standby over the device-key channel the two already use.
   Litestream is dropped.

## Options considered

| Option | Outcome |
|---|---|
| Keep Node and raise the witness budget to about 100 MB | Rejected: the witness is for small spare hardware. |
| Litestream beside the pair's primary | Rejected: a second process in a setup that promises none. |

## Consequences

- One Mac builds the witness for all six platforms, and the store for macOS and
  Windows on ARM, which rqlite does not publish.
- The repository gains a third language. It stays in the witness's own folder.
- Both hosts carry the copy's code, so the shared fixtures cover it.
