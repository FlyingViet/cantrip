// The Windows Settings window's side of a cluster: the shared Devices page, the approval sheet's words and
// the requests the bridge lets through.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import type { SettingsSection } from "../src/gateway/api/types";
import { approvalCopy, codeDigits, codeHelp } from "../src/gateway/ui/settings/clusterApprovalLogic";
import { actionRequest, normalizeManifest, settingsValues } from "../src/gateway/ui/settings/macSettingsLogic";
import { groupLinkSections, linkGroupTitle, projectSettingsManifest } from "../src/gateway/ui/settings/settingsProjection";
import { settingsBridgeRequest } from "../src/main/settingsBridge";

const fixture = JSON.parse(readFileSync(join(__dirname, "../../../../Tests/Fixtures/cluster/devices-page.json"), "utf8")) as { cases: Array<{ sections: SettingsSection[] }>; adoption: Array<{ section: SettingsSection }> };
const manifests = fixture.cases.map((c) => normalizeManifest({ version: 1, revision: "r", mac: "Desk", pages: [{ id: "macs", title: "Devices", sections: c.sections }] })!);

describe("the Devices page in the Windows Settings window", () => {
  it("draws every section on Devices with the cluster's labels, and never offers this PC a key", () => {
    for (const [i, manifest] of manifests.entries()) {
      const drawn = projectSettingsManifest(manifest, settingsValues(manifest)).devices.primary;
      const kept = fixture.cases[i].sections.filter((s) => s.fields.some((f) => f.key !== "cluster.enroll"));
      expect(drawn.map((s) => s.wireSectionID)).toEqual(kept.map((s) => s.id));
      expect(drawn.every((s) => s.section.scopeLabel)).toBe(true);
      expect(drawn.flatMap((s) => s.section.fields).some((f) => f.key === "cluster.enroll")).toBe(false);
    }
  });

  it("lists each service under Services as a page of its own, with its buttons live", () => {
    const manifest = manifests.find((m) => m.pages[0].sections.some((s) => s.id.startsWith("service.")))!;
    const drawn = projectSettingsManifest(manifest, settingsValues(manifest)).devices.primary;
    const lists = groupLinkSections(drawn).filter((g) => g.links).map((g) => [linkGroupTitle(g.items[0].section.id), g.items.map((i) => i.section.title)]);
    expect(lists).toEqual([["Members", ["Desk A", "Desk B", "nas"]], ["Services", ["Builds", "Board", "Media", "Private", "Signs", "New"]], [undefined, ["Secret use"]]]);
    const page = (id: string) => drawn.find((s) => s.wireSectionID === id)!.section.fields;
    expect(page("service.builds").find((f) => f.key.endsWith(".runsOn"))!.value).toBe("Any device");
    expect(page("service.signs").find((f) => f.key.endsWith(".status"))!.value).toBe("No eligible host: Desk B has no signing");
    const buttons = page("service.builds").filter((f) => f.type === "action");
    expect(buttons.map((f) => f.label)).toEqual(["Move to Desk A", "Restart", "Stop"]);
    for (const f of buttons) {
      expect(f.readOnly ?? false).toBe(false);
      expect(settingsBridgeRequest({ method: "POST", body: actionRequest(f.key, undefined) }), f.key).toHaveProperty("method");
    }
  });

  it("pauses, resumes and stops an upgrade, says where each device is, and never starts one without an owner", () => {
    const live = new Set<string>(), said: string[] = [];
    let locked = 0;
    for (const manifest of manifests) {
      for (const f of projectSettingsManifest(manifest, settingsValues(manifest)).devices.primary.find((s) => s.wireSectionID === "upgrade")?.section.fields ?? []) {
        if (f.type === "info") said.push(String(f.value));
        else if (f.readOnly) locked += 1;
        else if (!f.signed) {
          live.add(f.label);
          expect(settingsBridgeRequest({ method: "POST", body: actionRequest(f.key, undefined) }), f.key).toHaveProperty("method");
        }
      }
    }
    expect([...live].sort()).toEqual(["Pause Upgrade", "Resume Upgrade", "Stop Upgrade"]);
    expect(locked).toBeGreaterThan(0);
    expect(said).toContain("Skipped while it is held · measuring");
  });

  it("never gets a new device's code, but can stop its offer", () => {
    let locked = 0, stops = 0;
    for (const { section } of fixture.adoption) {
      const manifest = normalizeManifest({ version: 1, revision: "r", mac: "Desk", pages: [{ id: "macs", title: "Devices", sections: [section] }] })!;
      const fields = projectSettingsManifest(manifest, settingsValues(manifest)).devices.primary.flatMap((s) => s.section.fields);
      for (const f of fields.filter((f) => f.signed?.kind === "code")) {
        locked += 1;
        expect([f.readOnly, f.readOnlyReason]).toEqual([true, expect.stringContaining("Use Cantrip on your iPhone")]);
      }
      for (const f of fields.filter((f) => f.key === "cluster.adoptable.stop")) {
        stops += 1;
        expect(f.readOnly ?? false).toBe(false);
        expect(settingsBridgeRequest({ method: "POST", body: actionRequest(f.key, undefined) })).toHaveProperty("method");
      }
    }
    expect(Math.min(locked, stops)).toBeGreaterThan(0);
  });

  it("says what an approval covers, and takes six digits", () => {
    const signed = manifests.flatMap((m) => m.pages[0].sections).flatMap((s) => s.fields).filter((f) => f.signed);
    expect(new Set(signed.map((f) => f.signed!.kind))).toEqual(new Set(["join", "remove", "revoke", "share", "standby", "standbyOff"]));
    const join = approvalCopy({ kind: "join", name: "nas", tier: "linux-member", roles: ["executor", "storage"], tailnetNode: "", also: [{ key: "k", label: "Agent policy" }] });
    expect(join.title).toBe("Let nas join?");
    expect(join.rows).toEqual([["Device", "nas"], ["Type", "Linux member"], ["Does", "Jobs, Storage"], ["Identity", "Not verified"], ["Also shared", "Agent policy"]]);
    const adopted = { kind: "join", name: "nas", tier: "member", roles: ["runner"], tailnetNode: "", adopt: true };
    expect([approvalCopy(adopted).title, approvalCopy(adopted).action]).toEqual(["Adopt nas?", "Adopt"]);
    expect(approvalCopy(adopted).rows).toContainEqual(["Identity", "Checked by the code"]);
    expect(codeHelp(adopted)).toContain("or in Cantrip on your iPhone");
    expect(codeHelp({ ...adopted, adopt: undefined })).toContain("didn't come over Tailscale");
    expect(approvalCopy({ kind: "remove", name: "nas", lost: true }).detail).toContain("list of secrets");
    expect(approvalCopy({ kind: "remove", name: "nas" }).destructive).toBe(true);
    expect(codeDigits("12 34-567")).toBe("123456");
  });

  it("lets a code and another device through the bridge, and nothing else", () => {
    const id = "cluster.approve.6F1C2B0E-2E55-4C59-9A7B-8E0D5C1F0A11";
    expect(settingsBridgeRequest({ method: "POST", body: actionRequest(id, "123456") })).toEqual({ method: "POST", body: JSON.stringify({ action: id, approval: { code: "123456" } }) });
    expect(settingsBridgeRequest({ method: "POST", body: { action: "cluster.trust.client:6f1c" } })).toHaveProperty("method");
    expect(settingsBridgeRequest({ method: "GET", device: "desk-b" })).toEqual({ method: "GET", device: "desk-b" });
    expect(settingsBridgeRequest({ method: "GET" })).toEqual({ method: "GET" });
    // A window can't claim a signature, name another action's approval, or steer the path.
    for (const bad of [
      { method: "POST", body: { action: id, approval: { code: "123456", signature: "x", signerId: "desk-a" } } },
      { method: "POST", body: { action: id, approval: { code: "12345a" } } },
      { method: "POST", body: { action: "rotatePairingToken", approval: { code: "" } } },
      { method: "POST", body: { action: "client:other" } },
      { method: "GET", device: "../policy?x=" },
    ]) expect(settingsBridgeRequest(bad), JSON.stringify(bad)).toHaveProperty("error");
  });
});
