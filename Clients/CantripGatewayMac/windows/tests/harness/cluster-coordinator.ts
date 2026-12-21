// A throwaway coordinator for live member checks (the NAS container). It mounts the same
// ClusterService the hosts mount, on its own port, with a kernel in a temporary directory.
// `approve` signs with the harness owner key: the stand-in for the one tap on a paired device.
import { createServer } from "node:http";
import { randomBytes } from "node:crypto";
import { hostname } from "node:os";
import { ClusterKernel } from "../../src/main/host/cluster/kernel";
import { ClusterService } from "../../src/main/host/cluster/service";
import { clusterPaths, loadOrCreateKey } from "../../src/main/host/cluster/clusterCli";
import { clusterStatus, renderStatus } from "../../src/main/host/cluster/status";
import { cryptoReady, sign } from "../../src/main/host/cluster/crypto";
import { approvalText, removalText, type Role } from "../../src/main/host/cluster/protocol";
import { place, type WorkUnit } from "../../src/main/host/cluster/placement";

async function main(): Promise<void> {
  await cryptoReady();
  const [cmd, dir, ...rest] = process.argv.slice(2);
  const paths = clusterPaths(dir, "");
  const key = loadOrCreateKey(paths.key);
  const open = () => {
    const k = ClusterKernel.open(paths.kernel);
    if (!k.clusterId) k.found({ clusterName: "harness", device: { id: "mac-mini", name: "mac-mini", publicKey: key.publicKey, tier: "member", capabilities: ["macos", "xcode", "simulator", "signing"], probe: {}, signins: { claude: "verified" } } }, Date.now());
    return k;
  };
  if (cmd === "serve") {
    const k = open();
    const svc = new ClusterService({ kernel: () => k });
    const server = createServer((req, res) => {
      let body = "";
      req.on("data", (c) => (body += c));
      req.on("end", () => {
        const url = new URL(req.url ?? "/", "http://x");
        const h = (n: string) => req.headers[n] as string | undefined;
        if (url.pathname === "/health") {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify({ status: "ok", host: "harness", ...svc.healthFields() }));
          return;
        }
        const reply = svc.handle(req.method ?? "GET", url.pathname, { device: h("x-cantrip-device"), ts: h("x-cantrip-ts"), nonce: h("x-cantrip-nonce"), signature: h("x-cantrip-signature") }, body, req.socket.remoteAddress ?? "");
        console.log(`${new Date().toISOString()} ${req.method} ${url.pathname} -> ${reply.status}`);
        res.writeHead(reply.status, { "content-type": "application/json" });
        res.end(JSON.stringify(reply.body));
      });
    });
    server.listen(Number(rest[0]), "0.0.0.0", () => console.log(`harness coordinator on :${rest[0]}`));
    return;
  }
  const k = open();
  const owner = k.devices().find((d) => d.owner)!;
  if (cmd === "approve") {
    const r = k.pendingRequests(Date.now()).find((x) => x.id.startsWith(rest[0]))!;
    const unsigned = k.approvalFor(r, owner.id, r.requestedRoles as Role[], Date.now(), rest[1] ?? "");
    const d = k.admit({ ...unsigned, signature: sign(approvalText(unsigned), key.secretKey) }, Date.now());
    console.log(`admitted ${d.id} as ${d.roles.join(" ")}`);
  } else if (cmd === "status") {
    console.log(rest.includes("--json") ? JSON.stringify(clusterStatus(k, Date.now()), null, 2) : renderStatus(clusterStatus(k, Date.now())));
  } else if (cmd === "secrets") {
    // Values are random and never printed.
    k.putSecret("nas-backup-target", randomBytes(24), { devices: [rest[0]] }, { id: owner.id, key });
    k.putSecret("all-members-token", randomBytes(24), { allMembers: true }, { id: owner.id, key });
    console.log(JSON.stringify(k.secretList().map((s) => ({ name: s.name, recipients: s.recipients }))));
  } else if (cmd === "place") {
    const view = k.placementView();
    const cases: Array<[string, WorkUnit]> = [
      ["private mail", { kind: "job", requires: ["private:mail"] }],
      ["signing", { kind: "job", requires: ["signing"] }],
      ["simulator", { kind: "job", requires: ["simulator"] }],
      ["AI session (claude)", { kind: "session", requires: [], backend: "claude" }],
      ["linux job", { kind: "job", requires: ["linux"] }],
    ];
    for (const [label, work] of cases) console.log(`${label}: ${JSON.stringify(place(view, work))}`);
  } else if (cmd === "drain") {
    console.log(JSON.stringify(k.drain(rest[0], Date.now() + 60_000, Date.now()).state));
  } else if (cmd === "remove") {
    const d = k.device(rest[0])!;
    k.remove(d.id, { signerId: owner.id, lost: false, signature: sign(removalText(d.id, d.publicKey, k.epoch, owner.id, false), key.secretKey) }, Date.now());
    console.log(`removed ${d.id}; epoch ${k.epoch}`);
  }
  k.close();
  void hostname;
}
void main();
