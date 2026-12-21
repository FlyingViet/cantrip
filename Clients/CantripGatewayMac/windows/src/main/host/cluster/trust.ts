// Whose signatures a member accepts on settings that can make code run (design 10.3): the founding
// device's key, pinned when this device joined, and approval keys that key enrolled. The coordinator
// only carries these; it can't add one. Mirrors ClusterTrust.swift.
import { verify } from "./crypto";
import { CLIENT_PREFIX, isSignedSetting, type Approver, type SettingRow } from "./kernel";
import { approverText, settingText } from "./protocol";

export class ClusterTrust {
  private keys = new Map<string, string>();

  constructor(founderId: string, founderKey: string, approvers: Approver[], revoked: string[]) {
    if (!founderId || revoked.includes(founderKey)) return;
    this.keys.set(founderId, founderKey);
    for (const a of approvers) {
      if (a.signerId !== founderId || !a.id.startsWith(CLIENT_PREFIX) || revoked.includes(a.publicKey)) continue;
      try {
        if (verify(approverText(a), a.signature, founderKey)) this.keys.set(a.id, a.publicKey);
      } catch {
        /* malformed text is never trusted */
      }
    }
  }

  /** Why a synced row must not be applied; null when it may. `applied` stops an old signed value being replayed. */
  refusal(row: SettingRow, applied: number): string | null {
    if (!isSignedSetting(row.key)) return null;
    if (!row.signerId || !row.signature) return "not signed";
    const key = this.keys.get(row.signerId);
    if (!key) return "signed by a device that may not approve";
    let good = false;
    try {
      good = verify(settingText(row.key, row.value, row.revision, row.signerId), row.signature, key);
    } catch {
      good = false;
    }
    if (!good) return "its signature does not verify";
    return row.revision < applied ? "older than the version already applied" : null;
  }
}
