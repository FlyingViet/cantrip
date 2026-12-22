// A throwaway cluster to look at and to drive from the clients' UI tests: desk-a coordinates, desk-b is a
// member, and GET /again has another device ask to join. Everything is real over loopback HTTP except the owner's own confirmation on
// desk-a. It writes {port, token, code, localKey, control} to the file named by its argument.
//   npx esbuild tests/clusterDemoHost.ts --bundle --platform=node --packages=external --outfile=dist-member/demo.cjs && node dist-member/demo.cjs /tmp/cluster-demo.json
// The control port answers GET /trust (desk-a confirms every phone waiting), /again (a new join request and
// its code), /adoptable (a new device shows Ready to adopt; its code), /devices, and for a phone that says it is one
// (-CantripUITestPhoneProof, which only these hosts take): /first (a main device with no cluster yet, and a new
// device it finds), /alone (a device nobody adopted yet) and /shown (what /alone offers now).
import { writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { cryptoReady } from "../src/main/host/cluster/crypto";
import { ask, join2, TestHost } from "./clusterHosts";

async function main(): Promise<void> {
  await cryptoReady();
  const a = new TestHost("desk-a"), b = new TestHost("desk-b"), asking: TestHost[] = [];
  let offering: TestHost | null = null, alone: TestHost | null = null;
  // Two adoptable hosts on one computer: what Bonjour would find is handed over, the rest is real.
  a.adoption = { browse: async () => offering?.cluster?.settings.adoption.screen.places ?? [], browseMs: 0, attest: () => {} };
  await Promise.all([a, b].map((h) => h.start()));
  a.config.update({ tailscaleURL: a.base });
  await join2(b, a);
  let code = "";
  setInterval(() => void b.cluster.member.beat().catch(() => undefined), 5000);
  const offer = async (): Promise<{ name: string; code: string }> => {
    const next = new TestHost(`desk-${asking.length + 3}`);
    next.adoption = { announce: async () => ({ stop() {} }) };
    asking.push(await next.start());
    const reply = await next.request({ action: "cluster.adoptable.show" }, { local: true });
    if (next.screen.kind !== "ready") throw new Error(JSON.stringify(reply.body));
    offering = next;
    return { name: next.name, code: next.screen.code };
  };
  const lone = async (name: string): Promise<TestHost> => {
    const next = new TestHost(name);
    next.adoption = { ...a.adoption, announce: async () => ({ stop() {} }) };
    asking.push(await next.start());
    next.config.update({ tailscaleURL: next.base });
    return next;
  };
  const routes: Record<string, () => Promise<unknown>> = {
    "/trust": async () => Promise.all(Object.keys(await a.fields(true)).filter((k) => k.startsWith("cluster.trust.")).map(async (action) => (await a.request({ action }, { local: true })).status)),
    "/again": async () => {
      const next = new TestHost(`nas-${asking.length + 1}`);
      asking.push(await next.start());
      ({ code } = await ask(next, a));
      save();
      return { name: next.name, code };
    },
    "/adoptable": offer,
    "/first": async () => {
      const main = await lone(`main-${asking.length + 1}`);
      return { ...(await offer()), url: main.base, token: main.server.token };
    },
    "/alone": async () => {
      alone = await lone(`new-${asking.length + 1}`);
      return { name: alone.name, code: "", url: alone.base, token: alone.server.token };
    },
    "/shown": async () => {
      const state = alone?.cluster?.settings.adoption.screen.state;
      return { kind: state?.kind ?? "off", code: state?.kind === "ready" ? state.code : "" };
    },
    "/devices": async () => ({ devices: a.kernel.devices().map((d) => d.id), approvers: a.kernel.approvers().map((p) => p.name), asked: a.asked }),
  };
  const control = createServer(async (q, s) => {
    const route = routes[q.url ?? ""];
    s.statusCode = route ? 200 : 404;
    s.end(JSON.stringify(route ? await route().catch((e) => String(e)) : null));
  });
  const save = () => writeFileSync(process.argv[2], JSON.stringify({ port: a.server.loopbackPort, token: a.server.token, code, localKey: a.server.localKey, control: (control.address() as AddressInfo).port }), { mode: 0o600 });
  control.listen(0, "127.0.0.1", save);
  const stop = () => void Promise.all([a, b, ...asking].map((h) => h.stop())).finally(() => process.exit(0));
  process.on("SIGTERM", stop).on("SIGINT", stop);
}
void main();
