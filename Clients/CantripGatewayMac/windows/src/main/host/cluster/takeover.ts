// A paired phone lets the standby take over (design section 4.3): the standby says that it could, the phone signs exactly
// that with its Face ID key, and the standby checks it like the owner's word at its console. Works for a client that this
// device otherwise tells nothing any more, because the coordinator is gone: what counts is the approver's signature.
import type { HostMember } from "./hostMember";
import { ClusterError } from "./kernel";
import { promotionText, type Promotion, type RevokedKey } from "./leader";

type Row = Record<string, unknown>;

export interface TakeoverDeps {
  member: Pick<HostMember, "membership" | "copy" | "isLost">;
  /** Voters choose by themselves. */
  votes(): boolean;
  hostName(): string;
  now(): number;
  /** With this device's key. */
  sign(text: string): string;
  /** Makes this device the coordinator. */
  promote(p: Promotion): Promise<void>;
  log?: (line: string) => void;
}

const text = (v: unknown): string => (typeof v === "string" ? v : "");

export class ClusterTakeover {
  private busy = false;
  constructor(private readonly d: TakeoverDeps) {}

  /** What a client hears as it signs in: whose place this device could take. Null while the coordinator answers. */
  offer(): { from: string; fromName: string } | null {
    const m = this.d.member.membership();
    return m?.cluster && !this.d.votes() && this.d.member.isLost && this.d.member.copy.position ? { from: m.cluster.coordinatorId, fromName: m.cluster.coordinatorName } : null;
  }

  /** The same for an app that signs in, with the grant that lets it believe this device. */
  forClient(): { takeover: Row; proof: unknown[] } | null {
    const offer = this.offer();
    return offer && { takeover: offer, proof: this.d.member.copy.proof() };
  }

  private need(): Row {
    const offer = this.offer();
    if (offer) return offer;
    const m = this.d.member.membership(), here = this.d.hostName();
    if (!m?.cluster) throw new ClusterError("coordinates", `${here} already coordinates its cluster.`, 409);
    if (this.d.votes()) throw new ClusterError("voters", "This cluster's voters choose the next main device by themselves, so there is nothing to promote.", 409);
    if (!this.d.member.copy.position) throw new ClusterError("no-copy", `${here} keeps no copy of the cluster, so it can't take over.`, 409);
    throw new ClusterError("reachable", `${here} still reaches ${m.cluster.coordinatorName}, so nothing has to take over.`, 409);
  }

  /** What the phone with `signerId` would sign, good for five minutes. */
  ask(json: Row): Row {
    const offer = this.need(), signerId = text(json.signerId);
    const copy = this.d.member.copy;
    if (!signerId || !copy.canApprove(signerId)) {
      throw new ClusterError("bad-approver", `This device isn't set up to approve for your cluster. On ${this.d.hostName()}, run: cantrip cluster promote`, 403);
    }
    const { signature: _unsigned, ...promotion } = copy.promotion(signerId, this.d.now());
    return { ...offer, name: this.d.hostName(), promotion };
  }

  /** The owner is at this device, and `confirm` proves it. */
  async atConsole(confirm: (from: string) => Promise<void>): Promise<Row> {
    const { fromName } = this.need();
    await confirm(text(fromName));
    return this.take(() => {
      const m = this.d.member.membership()!, p = this.d.member.copy.promotion(m.deviceId, this.d.now(), { epoch: m.epoch, revoked: [] });
      return { ...p, signature: this.d.sign(promotionText(p)) };
    });
  }

  /** The phone's answer. Everything in it is checked against the copy; what the phone knows beyond that comes along. */
  async approve(json: Row): Promise<Row> {
    return this.take(() => {
      const p = readPromotion(json.promotion);
      // Never the device's own signature here: that one is for its console.
      if (p.signerId === this.d.member.membership()?.deviceId) throw new ClusterError("bad-approver", "The approval is not from a paired device.", 403);
      return p;
    });
  }

  private async take(approved: () => Promotion): Promise<Row> {
    const offer = this.need();
    if (this.busy) throw new ClusterError("busy", `${this.d.hostName()} is already taking over.`, 409);
    this.busy = true;
    try {
      const p = approved();
      await this.d.promote(p);
      this.d.log?.(`cluster-standby: ${p.signerId} approved that this device takes over from ${p.fromHolder}, epoch ${p.toEpoch}`);
      return { message: `${this.d.hostName()} coordinates now. ${text(offer.fromName)} joins again as the standby when it is back.` };
    } finally {
      this.busy = false;
    }
  }
}

function readPromotion(value: unknown): Promotion {
  const v = (value && typeof value === "object" ? value : {}) as Row, bad = () => new ClusterError("bad-request", "That approval can't be read.", 400);
  const s = (key: string) => { if (typeof v[key] !== "string") throw bad(); return v[key] as string; };
  const n = (key: string) => { if (!Number.isSafeInteger(v[key]) || (v[key] as number) < 0) throw bad(); return v[key] as number; };
  if (!Array.isArray(v.revoked) || v.revoked.length > 1_000) throw bad();
  const revoked = (v.revoked as Row[]).map((r): RevokedKey => {
    if (typeof r?.deviceId !== "string" || typeof r.publicKey !== "string") throw bad();
    return { deviceId: r.deviceId, publicKey: r.publicKey };
  });
  return {
    clusterId: s("clusterId"), deviceId: s("deviceId"), publicKey: s("publicKey"), fromHolder: s("fromHolder"), fromEpoch: n("fromEpoch"), toEpoch: n("toEpoch"),
    membershipEpoch: n("membershipEpoch"), revoked, nonce: s("nonce"), expiresAt: n("expiresAt"), signerId: s("signerId"), signature: s("signature"),
  };
}
