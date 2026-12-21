# Cluster (phase 1)

Cantrip runs on one device by default, and nothing on this page changes that. A single device
has no cluster file, no extra process and no extra port; `/health` only gains `"protocol": 1`.
The design is [distributed-control-plane.md](distributed-control-plane.md); this page is what
phase 1 ships.

## See where you are

```
cantrip cluster status          # one device: "One device · <name> holds every role · protocol 1"
cantrip cluster status --json
```

With a cluster it lists each device with its roles, state, protocol, load, capabilities, probe
and sign-ins, then pending join requests, secret names (never values), leases and deploy holds.

## Add a device

1. On the new device, ask to join. It shows a six-digit code.
   - A Cantrip host: open the coordinator's address from Settings.
   - A Linux box or NAS: run `cantrip-member` (below).
2. On the coordinator, in a terminal you are sitting at:
   `cantrip cluster approve REQUEST_ID` (asks for the code when the device is off the tailnet).
   On the Mac this needs Touch ID or your password. Agents, hooks, `cantrip secret run` and
   remote sessions cannot approve, remove or make a recovery key.

The approval is signed by your device key. The new device is refused if the approval is
expired, replayed, signed by a removed device, widens the roles it asked for, or carries the
wrong code (three tries).

## Manage devices

| Command | What it does |
|---|---|
| `cantrip cluster cordon ID` / `uncordon ID` | Stop or resume new work on a device |
| `cantrip cluster drain ID` | Cordon and wait for its work to finish |
| `cantrip cluster remove ID [--lost]` | Revoke its key, raise the membership epoch, reseal secrets without it |
| `cantrip cluster recovery-key --out FILE` | Make the offline recovery key (store it off the machine) |
| `cantrip cluster hold add --scope ... --reason R` / `hold lift ID` | Deploy holds for the cluster, one device or the coordinator role |
| `cantrip cluster lease list` | Leases and their generations |
| `cantrip cluster secret` | Secret names, scopes and recipients; values are never printed (`secret put` is on the Windows host's CLI so far) |
| `cantrip cluster migrate --dry-run` | What approving a second device would bring over from `workers.json` (gate offload copied exactly; `workers.json` stays) |

## Linux member (NAS)

`cantrip-member` is a small Node program in a container for a Linux box or a NAS running
Docker. It is optional: no layout needs one. It holds its own device key, joins with the same
signed approval, reports a probe (OS, architecture, CPU, RAM, disk, Docker) and its protocol in
`/health`, follows cordon, drain and remove, and receives only secrets scoped to it.

It is a **linux-member**: executor and storage roles only. Private data, signing, notarization,
TestFlight, the simulator, Xcode, GUI sessions and AI sessions never go to it; the registry
strips those capabilities and placement refuses them.

Build it from `Clients/CantripGatewayMac/windows`:

```
npm run build:member                      # dist-member/cantrip-member.cjs
docker build -f member/Dockerfile -t cantrip-member .
```

Run it with a volume for its key:

```
docker run -d --name cantrip-member -v cantrip-member-data:/data -p 7787:7787 \
  -e CANTRIP_JOIN_ADDRESS=https://<coordinator> -e CANTRIP_MEMBER_STORAGE=1 cantrip-member
docker exec cantrip-member node /opt/cantrip/cantrip-member.cjs probe
```

The container does not mount the host's Docker socket, so the probe reports Docker as not
mounted by design. When removed it erases its key and does not rejoin on its own.

## Not in phase 1 yet

Approving from a paired phone or the Devices page, Settings scopes (This device / Cluster) and
per-device Settings links are still to come; for now approve in a terminal on the coordinator. The Windows host keeps its
device key in a user-only file rather than the Windows credential store, and asks you to type the device name instead of Windows Hello.
