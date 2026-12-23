// Services that follow health, on the Windows host: the registry's rules, where a service may run and what is said
// when nowhere is left, checked with the macOS host against one fixture. Regenerate it with CANTRIP_WRITE_CLUSTER_FIXTURES=1.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { mulberry32, type DeviceState, type PlacementDevice } from "../src/main/host/cluster/placement";
import { settingText, type Role } from "../src/main/host/cluster/protocol";
import { assignService, chooseServiceHost, noHost, parseServices, serviceRegistry, services, servicesProblem, syncServices, SERVICES_KEY, type ChoiceOptions, type ServiceChoice, type ServiceDefinition } from "../src/main/host/cluster/services";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "services.json");
const T0 = 1_766_300_000_000;
const CAPS = ["simulator", "signing", "xcode", "private:mail", "macos"];

const plain: ServiceDefinition = { title: "Builds", port: 8796, command: "/usr/bin/python3", args: [], env: {}, requires: [], health: "/", data: { kind: "none" } };

interface Case { devices: PlacementDevice[]; service: ServiceDefinition; offline: string[]; exclusive: string[]; not: Record<string, string>; only?: string; prefer?: string }

function scenario(rand: () => number): Case {
  const some = <T>(list: T[], p: number): T[] => list.filter(() => rand() < p);
  const pick = <T>(list: T[]): T => list[Math.floor(rand() * list.length)];
  const ids = Array.from({ length: 1 + Math.floor(rand() * 5) }, (_, i) => `d${i}`);
  const devices = ids.map((id): PlacementDevice => ({
    id, tier: rand() < 0.2 ? "linux-member" : "member", state: pick<DeviceState>(["ready", "ready", "ready", "ready", "draining", "drained", "cordoned"]),
    roles: some<Role>(["service", "service", "runner", "executor"], 0.85), capabilities: [...some(CAPS, 0.6), ...some(["service:builds"], 0.85)], signins: {},
    freeRamGB: Math.floor(rand() * 16), totalRamGB: 16, slotsFree: Math.floor(rand() * 3), slotsTotal: 2,
  }));
  const c: Case = {
    devices, offline: some(ids, 0.1), exclusive: some(ids, 0.1), not: Object.fromEntries(some(ids, 0.1).map((id) => [id, "is being emptied"])),
    service: { ...plain, requires: some(CAPS, 0.2), minFreeRamGB: Math.floor(rand() * 6), data: rand() < 0.2 ? { kind: "device", device: pick(ids) } : { kind: "none" } },
  };
  if (rand() < 0.1) c.only = pick(ids);
  if (rand() < 0.5) c.prefer = pick(ids);
  return c;
}

const options = (c: Case): ChoiceOptions => ({ offline: new Set(c.offline), exclusive: new Set(c.exclusive), not: c.not, only: c.only, prefer: c.prefer });
const choose = (c: Case): ServiceChoice => chooseServiceHost(c.devices, "builds", c.service, options(c));

/** Why this device must not run the service, said without the code under test. */
function misplaced(c: Case, id: string): string | null {
  const d = c.devices.find((x) => x.id === id);
  if (!d) return "unknown device";
  const lacks = c.service.requires.filter((r) => !d.capabilities.includes(r));
  if (lacks.length) return `lacks ${lacks.join()}`;
  if (c.service.data.kind === "device" && c.service.data.device !== id) return "private data would leave its device";
  if (d.tier !== "member" || d.state !== "ready" || !d.roles.includes("service")) return "takes no services";
  return c.offline.includes(id) || c.exclusive.includes(id) || c.not[id] ? "not now" : null;
}

const registries: Array<Record<string, unknown>> = [
  { builds: plain, board: { ...plain, port: 8797, data: { kind: "folder", path: "~/a/b" } } },
  { Builds: plain }, { "model-api": plain }, { builds: { ...plain, title: "" } }, { builds: { ...plain, port: 80 } }, { a: plain, b: plain },
  { builds: { ...plain, command: undefined } }, { builds: { ...plain, health: "status" } }, { builds: { ...plain, data: { kind: "shared" } } },
  { builds: { ...plain, data: { kind: "folder", path: "~" } } }, { builds: { ...plain, data: { kind: "device" } } },
];

beforeAll(async () => {
  await cryptoReady();
});

describe("services", () => {
  it("chooses, refuses and explains as the macOS host does (shared fixture)", () => {
    const rand = mulberry32(4);
    const choices = Array.from({ length: 200 }, () => {
      const c = scenario(rand);
      const choice = choose(c);
      return { ...c, choice, text: noHost(choice, { d0: "Desk A" }) };
    });
    const made = JSON.parse(JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-services.test.ts", choices, registries: registries.map((all) => ({ all, problem: servicesProblem(all as never) })) }));
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1" || !existsSync(FIXTURE)) writeFileSync(FIXTURE, `${JSON.stringify(made)}\n`);
    expect(made).toEqual(JSON.parse(readFileSync(FIXTURE, "utf8")));
    expect(made.registries.filter((r: { problem: string | null }) => r.problem === null)).toHaveLength(1);
  });

  it("never places simulator, signing or private work where it can't be (20,000 random clusters)", () => {
    const rand = mulberry32(16);
    let placed = 0;
    let nowhere = 0;
    let caught = 0;
    for (let i = 0; i < 20_000; i++) {
      const c = scenario(rand);
      const { device, reasons } = choose(c);
      if (device) {
        placed++;
        expect(misplaced(c, device)).toBeNull();
      } else {
        nowhere++;
        expect(Object.keys(reasons)).toHaveLength(c.devices.length);
      }
      // Control: a chooser that forgets what a service needs is caught.
      const careless = chooseServiceHost(c.devices, "builds", { ...c.service, requires: [], data: { kind: "none" } }, options(c)).device;
      if (careless && misplaced(c, careless)) caught++;
    }
    expect(placed).toBeGreaterThan(2000);
    expect(nowhere).toBeGreaterThan(2000);
    expect(caught).toBeGreaterThan(1000);
  });

  it("gives a service to one device at a time, empties a draining one first and reads only a signed registry", () => {
    const owner = generateDeviceKey(Buffer.alloc(32, 1));
    const k = ClusterKernel.open(":memory:");
    k.found({ clusterName: "Home", device: { id: "desk-a", name: "Desk A", publicKey: owner.publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, T0);
    const code = (f: () => unknown): string => {
      try {
        f();
        return "";
      } catch (e) {
        return (e as { code: string }).code;
      }
    };
    syncServices(k, new Set(["builds"]), T0);
    expect(services(k)[0]).toMatchObject({ deviceId: "", state: "waiting", epoch: 0, holder: "desk-a" });
    expect(assignService(k, "builds", 0, "desk-a", "running", T0)).toBe(1);
    expect(code(() => assignService(k, "builds", 0, "desk-a", "running", T0))).toBe("stale-service");
    expect(k.drain("desk-a", T0 + 1000, T0).state).toBe("draining");
    expect(code(() => assignService(k, "builds", 1, "desk-a", "running", T0))).toBe("not-placeable");
    k.tick(T0 + 1000);
    expect(k.device("desk-a")!.state).toBe("drained");
    expect(services(k)[0]).toMatchObject({ deviceId: "", state: "waiting", epoch: 2 });
    syncServices(k, new Set(), T0);
    syncServices(k, new Set(["builds"]), T0);
    expect(services(k)[0].epoch).toBe(3);

    const body = JSON.stringify({ builds: plain });
    const hash = k.putBlob(body);
    expect(code(() => k.setClusterSetting(SERVICES_KEY, hash, 0))).toBe("unsigned");
    k.setClusterSetting(SERVICES_KEY, hash, 0, { signerId: "desk-a", signature: sign(settingText(SERVICES_KEY, hash, 1, "desk-a"), owner.secretKey) });
    expect(serviceRegistry(k)).toEqual(parseServices(body));
    expect(Object.keys(serviceRegistry(k))).toEqual(["builds"]);
    k.db.prepare("UPDATE blobs SET body = ? WHERE hash = ?").run(body.replace("python3", "ruby"), hash);
    expect(serviceRegistry(k)).toEqual({});
  });
});
