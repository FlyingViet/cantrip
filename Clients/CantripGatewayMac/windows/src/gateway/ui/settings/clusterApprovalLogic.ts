// What an approval sheet says for each kind of change to the cluster, the same words as Cantrip Agent's
// (ClusterApprovalCopy in ClusterApprovalViews.swift). No DOM.
import type { SettingsSigned } from "../../api/types";

const ROLES: Record<string, string> = { coordinator: "Coordinator", runner: "AI sessions", executor: "Jobs", service: "Services", storage: "Storage" };

export interface ApprovalCopy {
  title: string;
  detail: string;
  action: string;
  destructive: boolean;
  rows: Array<[string, string]>;
}

export function approvalCopy(signed: SettingsSigned): ApprovalCopy {
  const name = signed.name ?? "this device";
  switch (signed.kind) {
    case "join":
      return {
        title: signed.adopt ? `Adopt ${name}?` : `Let ${name} join?`, detail: "It can then do the work listed here for your other devices. You can remove it at any time.", action: signed.adopt ? "Adopt" : "Approve", destructive: false,
        rows: [["Device", name], ["Type", signed.tier === "linux-member" ? "Linux member" : "Full member"],
          ["Does", (signed.roles ?? []).map((role) => ROLES[role] ?? role).join(", ")],
          ["Identity", signed.tailnetNode ? "Verified by Tailscale" : signed.adopt ? "Checked by the code" : "Not verified"],
          ...((signed.also ?? []).length ? [["Also shared", signed.also!.map((item) => item.label).join(", ")] as [string, string]] : [])],
      };
    case "remove":
      return {
        title: `Remove ${name}?`, action: "Remove", destructive: true, rows: [],
        detail: signed.lost ? "Its key stops working within seconds. You then get the list of secrets it could read, to change where they were issued."
          : "Its key stops working within seconds, and it can't come back without a new approval.",
      };
    case "revoke":
      return { title: `Stop ${name} from approving?`, detail: "Its key can't approve anything from now on. What it approved before stays.", action: "Stop", destructive: true, rows: [] };
    case "takeOver":
      return {
        title: `Let ${signed.host ?? "this device"} take over from ${name}?`, action: "Take Over", destructive: false, rows: [],
        detail: `First make sure that ${name} is off or can't be reached. If it still runs somewhere, what it changes from now on won't count: it keeps that as a snapshot for you when it is back.`,
      };
    case "standby":
      return { title: `Make ${name} the standby?`, action: "Make Standby", destructive: false, rows: [], detail: `It keeps a copy of the cluster's records, and it may coordinate your devices when you let it take over from ${signed.host ?? "the main device"}. Nothing changes until then.` };
    case "standbyOff":
      return { title: `Stop keeping a copy on ${name}?`, action: "Stop", destructive: true, rows: [], detail: `If ${signed.host ?? "the main device"} is lost, the cluster then waits for it.` };
    default:
      return {
        title: "Share these with all your devices?", detail: "Sign-ins, credentials and private names stay where they are.", action: "Share", destructive: false,
        rows: (signed.also ?? []).map((item): [string, string] => [item.label, "Changed"]),
      };
  }
}

/** Why the sheet asks for a code. */
export function codeHelp(signed: SettingsSigned): string {
  return signed.adopt ? "The code is on that device's screen, or in Cantrip on your iPhone when that device is selected, under Get This Device Adopted. It proves each device to the other."
    : "This request didn't come over Tailscale, so the code proves it's your device.";
}

/** The digits of a typed code, at most six. */
export function codeDigits(text: string): string {
  return text.replace(/\D/g, "").slice(0, 6);
}
