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

### At home: adopt it

1. On the new device open Cantrip and choose **Get This Device Adopted…** (first run, or
   Settings › Devices) and confirm with Touch ID, your password or Windows Hello. It shows
   *Ready to adopt* and a six-digit code.
2. On your main device, or a paired iPhone, iPad or Mac on the same network, open
   Settings › Devices. The new device appears under **Add a device** within about 20 seconds;
   **Find a Device to Adopt** looks right away.
3. Tap **Adopt**, type the code and confirm with Face ID, Touch ID, your password or Windows
   Hello. The new device then says it joined.

Both devices need Tailscale, because that is how they talk afterwards; the main one needs
Tailscale Serve on.

- The new device offers itself only while that window is open, and only on Wi-Fi and Ethernet.
  A request over Tailscale, a relay or the browser is refused.
- The code changes every five minutes and after three wrong tries; ten wrong tries close the
  window. It is never sent, logged or shown in Settings.
- A device already in a cluster can't be adopted. One that left can be again only after you
  choose **Allow Adopting This Device** on that device. **Don't Allow Adopting This Device**
  turns it off for good.
- Agents can't open the window, read the code or adopt.
- A phone that has never approved anything has to be set up once
  ([below](#let-a-phone-approve)).

### Away from home, or a Linux box: ask to join

1. On the new device, ask to join. It shows a six-digit code and waits for the answer.
   - A Mac or PC running Cantrip: `cantrip cluster join https://<coordinator>`.
   - A Linux box or NAS: run `cantrip-member` (below).
2. Approve it once, in any of these places:
   - **A paired iPhone, iPad or Mac:** Settings › Devices shows the request at the top. Tap
     **Approve**, type the code and confirm with Face ID, Touch ID or your password.
   - **Cantrip on the coordinator itself:** the same button; the Mac asks for Touch ID or your
     password, a PC for Windows Hello.
   - **A terminal you are sitting at on the coordinator:** `cantrip cluster approve REQUEST_ID`.

Agents, hooks, `cantrip secret run`, remote sessions and the browser can't approve or remove a
device, adopt one or make a recovery key. The new device is refused if the approval is expired, replayed,
signed by a removed or revoked key, widens the roles it asked for, or carries the wrong code
(three tries).

### Let a phone approve

On the phone: Settings › Devices › **Use This Device to Approve…**. It makes a P-256 key in the
Secure Enclave, used only after Face ID or Touch ID, and sends the public half. Then confirm
that phone once in Cantrip on the coordinator. Until then its approval buttons stay locked and
say why. The coordinator can stop a phone from approving at any time. The Home window inside
Cantrip.app has no key of its own: it approves for its own Mac, through that Mac's check.

## Devices page

With a cluster, Settings › Macs becomes **Devices** on the Mac, iPhone, iPad, Windows and the
web, drawn from the same manifest: members with roles, state, system, capabilities and backend
sign-ins (each with a **Check**), join requests, cordon, drain, remove, secret names and scopes
with their audit, leases and holds, and what still needs you on each device. The browser shows
it all but never approves.

## Settings scopes

Each setting says where it applies:

| Label | Meaning |
|---|---|
| All devices | Shared: default backends, models, efforts, tiers, smart routing, fallback order. Changed on the coordinator |
| All devices, signed | Allow actions, the agent policy, tool servers and skills. They can make code run, so each change carries your signature and every member checks it before using it |
| One device | Paths, ports, startup, build queue: kept on that device. Open them from its page (`?device=ID` on `/api/v1/settings`) |
| Pinned | The memory folder and personal context: they stay on their device |

A change made against an older revision gets `409` with the current values; a status line that
merely moved on (memory, last seen) doesn't count as a change.

Approving the first device also brings over what this one already uses, including gate offload
exactly as it was (off stays off). `workers.json` stays. Before anything is shared, credentials
in a tool server are taken out and listed as a "Needs you" step on the other device; servers
the Privacy Gate keeps from cloud runs, connectors and skills that look like they hold a secret
stay home. AI logins are never shared: sign in on each device. A Mac and a PC keep separate agent
policies, because their rules can't express each other; each says so in a "Needs you" step.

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
| `cantrip cluster join ADDRESS` / `leave` | Ask another device's cluster to take this one / erase this device's membership and key |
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

CI ([cantrip-member.yml](../.github/workflows/cantrip-member.yml)) builds it for amd64 and arm64,
starts each one and keeps both as one OCI artifact. Nothing is published.

Run it with a volume for its key:

```
docker run -d --name cantrip-member -v cantrip-member-data:/data -p 7787:7787 \
  -e CANTRIP_JOIN_ADDRESS=https://<coordinator> -e CANTRIP_MEMBER_STORAGE=1 cantrip-member
docker exec cantrip-member node /opt/cantrip/cantrip-member.cjs probe
```

A container usually can't look up tailnet names, or finds the public address of one. Give it the
coordinator's: `--add-host <coordinator name>.<tailnet>.ts.net:<its tailnet address>` (the NAS must be on
the tailnet). Check the route before joining: `/health` over that `https://` address answers with the
protocol. After a removal, delete `/data/removed` in the volume to let it ask again.

The container does not mount the host's Docker socket, so the probe reports Docker as not
mounted by design. When removed it erases its key and does not rejoin on its own.

## One device stays the same

`SingleDeviceSettingsParityXCTests` (Mac) and `tests/single-device-settings-parity.test.ts`
(Windows) compare the Settings of a host without a cluster with a recording from v1.1.39. The one
addition they allow is the **Add a device** section, whose fields they pin. An added
"Cluster name" field, or another field in that section, fails both. Record again only when a setting changes on purpose; for Windows,
from a checkout of the release:
`CANTRIP_PARITY_RELEASE=vX.Y.Z CANTRIP_PARITY_RECORD=<that checkout>/src/main/host/hostConfig.ts npx vitest run tests/single-device-settings-parity.test.ts`.

## Try it without touching a live host

`Clients/CantripGatewayMac/windows/tests/clusterDemoHost.ts` starts a throwaway cluster on this computer: two
devices, a third asking to join and one showing *Ready to adopt*. `CantripClusterDevicesUITests` (iPhone, iPad and Duo simulators) and
`ClusterDevicesMacRenderTests` enrol, get a wrong code refused, approve and take screenshots against it.

## Limits in phase 1

- The Mac host doesn't check a joining device's Tailscale identity yet, so every join needs the code.
- Adopting on a Windows PC works through physical network adapters only. If its network runs through a
  Hyper-V virtual switch, or the PC has no Windows Hello, use `cantrip cluster join`.
- A Tailscale subnet router or a VPN that rewrites addresses can make a distant device look local. The code
  and your approval still protect the new device.
- A Windows host lists a shared tool server that runs over a URL but doesn't install it.
- The device key is in the Keychain on a Mac, in Windows Credential Manager on a PC and in a
  user-only file on a Linux member.
