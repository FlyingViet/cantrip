// "Add a device" on the Devices page (design section 19.4). Kept apart from the cluster code so a single
// device shows it without loading libsodium or node:sqlite. Mirrors adoptionSection in ClusterAdoption.swift.
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { AdoptionOffer } from "./adoption";
import { SIGNED_REASON, type Json, type ShareItem } from "./devicesPage";

export interface AdoptionView {
  /** This host's own window; otherwise a paired device. */
  local: boolean;
  /** This device is in no cluster, so it could be adopted itself. */
  alone: boolean;
  /** "Allow adopting this device". */
  allowed: boolean;
  /** The device showing the page can sign, or can be set up to. */
  clustered: boolean;
  host: string;
  /** What goes with the approval, by name. */
  also: ShareItem[];
  found: Array<{ id: string; offer: AdoptionOffer }>;
  /** "ready", "joining" or why it stopped, while this device offers itself or just did. */
  offering?: string | null;
  /** The phone its code went to. */
  sentTo?: string | null;
}

export function adoptionSection(v: AdoptionView): Json {
  const action = (key: string, label: string, help?: string): Json => ({ key, type: "action", label, ...(help ? { help } : {}) });
  const info = (value: string, tone?: string): Json => ({ key: "cluster.adoptable.state", type: "info", label: "This device", value, ...(tone ? { tone } : {}) });
  const fields: Json[] = v.found.map(({ id, offer: o }) => ({
    ...action(`cluster.adopt.${id}`, `Adopt ${o.name}…`, `${o.system} · shows Ready to adopt`),
    ...(v.local ? {} : { readOnly: true, readOnlyReason: v.clustered ? SIGNED_REASON : `Set up this device to approve first, or adopt it on ${v.host}.` }),
    signed: {
      kind: "join", adopt: true, requestId: id, name: o.name, publicKey: o.publicKey, tailnetNode: "", tier: o.tier, roles: [...o.roles].sort(),
      nonce: o.nonce, expiresAt: o.expiresAt, needsCode: true, also: v.also, ...(v.local ? { byHost: true } : {}),
    },
  }));
  // Right under what it unlocks, also in a cluster, where Who can approve is far down the page.
  if (!v.local && v.found.length) fields.push({ ...action("cluster.enroll", "Use This Device to Approve…"), ...(v.clustered ? { readOnly: true, readOnlyReason: SIGNED_REASON } : {}), signed: { kind: "enroll", host: v.host } });
  fields.push(action("cluster.find", "Find a Device to Adopt", `Looks for devices on ${v.host}'s network that show Ready to adopt.`));
  if (v.alone && v.offering === "ready") {
    fields.push(info(`Ready to adopt${v.sentTo ? ` · code sent to ${v.sentTo}` : ""} · stops by itself after 15 minutes`));
    fields.push(action("cluster.adoptable.stop", "Stop Offering This Device"));
  } else if (v.alone && v.offering) fields.push(v.offering === "joining" ? info("Joining…") : info(v.offering, "warning"));
  if (v.local && v.alone) {
    if (v.allowed) {
      fields.push(action("cluster.adoptable.show", "Get This Device Adopted…", "Shows a code to type on the device it should join."));
      fields.push(action("cluster.adoptable.off", "Don't Allow Adopting This Device"));
    } else fields.push(action("cluster.adoptable.on", "Allow Adopting This Device"));
  } else if (v.alone && v.allowed) {
    // Live only in Cantrip on an iPhone or iPad, which can prove what it is.
    fields.push({
      ...action("cluster.adoptable.code", "Get This Device Adopted…", "Shows a code to type on the device it should join."),
      readOnly: true, readOnlyReason: `Use Cantrip on your iPhone, or do this on ${v.host}.`, signed: { kind: "code", host: v.host },
    });
  }
  return { id: "adoption", title: "Add a device", fields, footer: "On the new device, open Cantrip and choose Get This Device Adopted. The two devices have to be on the same network; you can be anywhere." };
}

/** Adds the section to the Devices page of a device without a cluster: the only thing it changes there. */
export function addAdoption(manifest: Json, view: AdoptionView): Json {
  return { ...manifest, pages: (manifest.pages as Json[]).map((page) => (page.id === "macs" ? { ...page, sections: [...(page.sections as Json[]), adoptionSection(view)] } : page)) };
}

/** `adoption.json` next to the membership: it exists only once it says something, and anything unreadable allows nothing. */
export const adoptablePath = (clusterDir: string): string => join(clusterDir, "adoption.json");

export function adoptionAllowed(clusterDir: string): boolean {
  const file = adoptablePath(clusterDir);
  if (!existsSync(file)) return true;
  try {
    return (JSON.parse(readFileSync(file, "utf8")) as { allowed?: unknown }).allowed === true;
  } catch {
    return false;
  }
}
