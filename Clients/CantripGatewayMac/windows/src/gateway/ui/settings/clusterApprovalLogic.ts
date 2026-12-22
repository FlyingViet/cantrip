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
