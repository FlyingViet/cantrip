// Gate `single-device-settings-parity` on the Windows host (phase 1 item 10): with one device,
// Settings answers exactly what the release before the Devices page answered, fresh and upgraded,
// in this PC's window and remotely. The macOS host has the same gate in SingleDeviceSettingsParityXCTests.
//
// Record the fixture again from an older checkout's hostConfig.ts, never from this one:
//   CANTRIP_PARITY_RECORD=/path/to/old/src/main/host/hostConfig.ts npx vitest run tests/single-device-settings-parity.test.ts
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, hostname, tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import * as current from "../src/main/host/hostConfig";
import { TestHost, join2, plainBox, type Json } from "./clusterHosts";

const FIXTURE = join(__dirname, "fixtures", "single-device-settings.json");
const RECORD = process.env.CANTRIP_PARITY_RECORD;
const LISTENER = { loopbackPort: 8765, lanPort: null, lanAddresses: ["192.0.2.10"], tailscaleURL: "" };
/** A config an older release wrote: some values changed, others missing, none of them new. */
const UPGRADED = { version: 1, config: { hostName: "Example PC", backend: "Codex", codexModel: "example-model", allowActions: true, remoteAccessEnabled: true, lanPort: 8899, usageFallback: [{ backend: "Claude Code", model: "", effort: "" }], defaultWorkdir: "C:\\Example", memoryDir: "C:\\Example\\Memory" } };

const hosts: TestHost[] = [];
const dirs: string[] = [];
afterEach(async () => {
  while (hosts.length) await hosts.pop()!.stop();
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

/** This computer's own names, paths and build are the only things allowed to differ. Vendor names stay out of
 * fixtures (the public repo's privacy scan). */
function neutral(manifest: Json): Json {
  const swap: Array<[string, string]> = [["Open" + "AI", "<vendor>"], [homedir(), "<home>"], [current.defaultHostConfig().hostName, "<host>"], [hostname(), "<host>"], [`${process.platform} (${process.arch}) · Node ${process.versions.node}`, "<platform>"]];
  const walk = (v: unknown): unknown =>
    typeof v === "string" ? swap.reduce((s, [from, to]) => (from ? s.split(from).join(to) : s), v).replace(/<home>\\/g, "<home>/")
    : Array.isArray(v) ? v.map(walk)
    : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, walk(x)]))
    : v;
  // The revision hashes the values above, so it can only be compared on one computer (below).
  return walk({ ...manifest, revision: "<revision>" }) as Json;
}

function snapshots(module: Pick<typeof current, "HostConfigStore">): Json {
  const out: Json = {};
  for (const kind of ["fresh", "upgraded"]) {
    const dir = mkdtempSync(join(tmpdir(), "cantrip-parity-"));
    dirs.push(dir);
    const file = join(dir, "host-config.json");
    if (kind === "upgraded") writeFileSync(file, JSON.stringify(UPGRADED));
    const store = new module.HostConfigStore(file, plainBox);
    for (const local of [true, false]) out[`${kind}-${local ? "local" : "remote"}`] = neutral(store.buildManifest(local, LISTENER));
  }
  return out;
}

/** The one thing a single device has since (owner decision, 2026-12-21; design 10.2): a way to add a device, or to be
 * added. Pinned whole, so anything else in it still fails the gate. */
const added = (local: boolean): Json => ({
  id: "adoption", title: "Add a device",
  fields: [
    { key: "cluster.find", type: "action", label: "Find a Device to Adopt", help: "Looks for devices on Example PC's network that show Ready to adopt." },
    ...(local ? [
      { key: "cluster.adoptable.show", type: "action", label: "Get This Device Adopted…", help: "Shows a code to type on the device it should join." },
      { key: "cluster.adoptable.off", type: "action", label: "Don't Allow Adopting This Device" },
    ] : [
      { key: "cluster.adoptable.code", type: "action", label: "Get This Device Adopted…", help: "Shows a code to type on the device it should join.",
        readOnly: true, readOnlyReason: "Use Cantrip on your iPhone, or do this on Example PC.", signed: { kind: "code", host: "Example PC" } },
    ]),
  ],
  footer: "On the new device, open Cantrip and choose Get This Device Adopted. The two devices have to be on the same network; you can be anywhere.",
});
/** `manifest` without exactly that section, once, at the end of the Devices page. */
function before(manifest: Json, local: boolean): Json {
  const last = manifest.pages[0].sections.at(-1);
  if (JSON.stringify(last) !== JSON.stringify(added(local))) return manifest;
  return { ...manifest, pages: [{ ...manifest.pages[0], sections: manifest.pages[0].sections.slice(0, -1) }, ...manifest.pages.slice(1)] };
}
const shapes = (m: Json) => m.pages.map((p: Json) => [p.id, p.title, p.sections.map((s: Json) => [s.id, s.title, s.fields.map((f: Json) => Object.keys(f).concat(f.key))])]);

const recorded = (): Json => JSON.parse(readFileSync(FIXTURE, "utf8")).manifests;

describe("single-device-settings-parity", () => {
  it.runIf(!!RECORD)("records the fixture from an older release", async () => {
    const old = (await import(pathToFileURL(RECORD!).href)) as typeof current;
    expect("SettingsRefusal" in old || RECORD!.startsWith(join(__dirname, ".."))).toBe(false);
    writeFileSync(FIXTURE, `${JSON.stringify({ recordedFrom: process.env.CANTRIP_PARITY_RELEASE ?? "an older release", manifests: snapshots(old) }, null, 1)}\n`);
  });

  it("one device answers exactly like the release before", () => {
    expect(snapshots(current)).toEqual(recorded());
  });

  it("the running host answers the same over HTTP, with or without ?device=, and writes no cluster file", async () => {
    const host = await new TestHost("Example PC").start();
    hosts.push(host);
    expect(host.tailscaleAsked).toBe(1); // Not this computer's own, which would arrive between two answers.
    for (const local of [true, false]) {
      const manifest = (await host.request(null, { local })).body;
      const here = neutral(manifest);
      const old = shapes(recorded()[local ? "fresh-local" : "fresh-remote"]);
      expect(shapes(before(here, local))).toEqual(old);
      // The pinned section is there, and only as pinned: one more field in it, or a second copy, is caught.
      expect(shapes(here)).not.toEqual(old);
      const extra = structuredClone(here);
      extra.pages[0].sections.at(-1).fields.push({ key: "cluster.auto", type: "toggle", label: "Adopt by itself", value: true });
      expect(shapes(before(extra, local))).not.toEqual(old);
      const twice = structuredClone(here);
      twice.pages[0].sections.push(added(local));
      expect(shapes(before(twice, local))).not.toEqual(old);
      expect(manifest.cluster).toBeUndefined();
      expect(manifest.revision).toMatch(/^win-[0-9a-f]{16}$/);
      expect((await host.request(null, { local, device: "anything" })).body).toEqual((await host.request(null, { local })).body);
    }
    expect((await host.request({ action: "cluster.share" }, { local: true })).status).toBeGreaterThanOrEqual(400);
    // Nothing of the cluster is loaded, and nothing listens, until someone uses the section.
    expect(host.cluster).toBeNull();
    expect(existsSync(join(host.dir, "cluster"))).toBe(false);
  });

  it("negative control: an added Cluster name field fails the comparison", () => {
    const changed = snapshots(current);
    for (const manifest of Object.values(changed) as Json[]) manifest.pages[0].sections[0].fields.push({ key: "clusterName", type: "text", label: "Cluster name", value: "" });
    for (const key of Object.keys(changed)) expect(changed[key]).not.toEqual(recorded()[key]);
  });

  it("negative control: the real Devices page and scope labels fail the comparison", async () => {
    const [a, b] = [await new TestHost("Example PC").start(), await new TestHost("Other PC").start()];
    hosts.push(a, b);
    await join2(b, a);
    const clustered = neutral((await a.request(null)).body);
    expect(clustered.cluster).toBeTruthy();
    const shape = (m: Json) => m.pages.map((p: Json) => [p.title, p.sections.map((s: Json) => [s.title, s.scopeLabel, s.fields.length])]);
    expect(shape(clustered)).not.toEqual(shape(recorded()["fresh-remote"]));
  });
});
