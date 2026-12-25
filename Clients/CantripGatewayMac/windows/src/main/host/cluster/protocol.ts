// Cluster wire protocol: versions, tiers, roles and the canonical text every
// signature covers. The macOS host (Sources/CantripCluster) mirrors this file
// and both are checked against Tests/Fixtures/cluster (design section 16, item 9).

/** Bumped on any incompatible change. A peer one version away works; two away is refused. */
export const CLUSTER_PROTOCOL_VERSION = 1;
export const CLUSTER_ROUTE_PREFIX = "/cluster/v1/";
export const JOIN_REQUEST_TTL_MS = 5 * 60_000;
/** Signer IDs of paired clients (a phone, a tablet, a PC) whose own key an owner device enrolled. */
export const CLIENT_PREFIX = "client:";

/** A `witness` votes in the cluster's store and does nothing else (`cantrip-witness`). */
export type DeviceTier = "member" | "linux-member" | "witness";
export type Role = "coordinator" | "runner" | "executor" | "service" | "storage" | "voter";
export const ALL_ROLES: Role[] = ["coordinator", "runner", "executor", "service", "storage", "voter"];

/** Roles a tier may ever hold, whatever an approval says (design section 5). */
export const TIER_ROLES: Record<DeviceTier, Role[]> = {
  member: ["coordinator", "runner", "executor", "service", "storage"],
  "linux-member": ["executor", "storage"],
  witness: ["voter"],
};

/** Capabilities a Linux member never advertises, whatever its probe or request claims. */
export const LINUX_MEMBER_FORBIDDEN_CAPABILITIES = [
  "signing",
  "notarization",
  "testflight",
  "simulator",
  "xcode",
  "gui-session",
];
export const LINUX_MEMBER_FORBIDDEN_PREFIXES = ["backend:", "private:"];

export function isForbiddenForTier(tier: DeviceTier, capability: string): boolean {
  if (tier === "witness") return capability !== "voter";
  if (tier !== "linux-member") return false;
  return (
    LINUX_MEMBER_FORBIDDEN_CAPABILITIES.includes(capability) ||
    LINUX_MEMBER_FORBIDDEN_PREFIXES.some((prefix) => capability.startsWith(prefix))
  );
}

export function sanitizeCapabilities(tier: DeviceTier, capabilities: string[]): string[] {
  return [...new Set(capabilities.map((c) => c.trim()).filter((c) => c && !isForbiddenForTier(tier, c)))].sort();
}

export type Compatibility = { ok: true } | { ok: false; message: string };

/** A member one protocol version behind (or ahead) works; two or more is refused with the fix. */
export function checkProtocol(local: number, remote: number, remoteName: string): Compatibility {
  if (!Number.isInteger(remote) || remote < 1) {
    return { ok: false, message: `${remoteName} sent no protocol version. Update Cantrip on ${remoteName}, then run the join again.` };
  }
  if (remote < local - 1) {
    return {
      ok: false,
      message: `${remoteName} speaks cluster protocol ${remote}, but this cluster needs ${local - 1} or newer. Update Cantrip on ${remoteName}, then run the join again.`,
    };
  }
  if (remote > local + 1) {
    return {
      ok: false,
      message: `${remoteName} speaks cluster protocol ${remote}, newer than this cluster supports (${local + 1} at most). Update Cantrip on the coordinator first.`,
    };
  }
  return { ok: true };
}

/**
 * Canonical signing text: a domain tag, then one `key=value` line per field in
 * the given order. Values may not contain a newline, so the text is unambiguous
 * and byte-identical on both hosts without a JSON canonicaliser.
 */
export function canonical(domain: string, fields: Array<[string, string | number]>): string {
  const lines = [`cantrip-cluster/${domain}/v1`];
  for (const [key, raw] of fields) {
    const value = String(raw);
    if (/[\n\r]/.test(value) || /[\n\r=]/.test(key)) throw new Error(`field ${key} cannot be signed: contains a line break`);
    lines.push(`${key}=${value}`);
  }
  return lines.join("\n");
}

export function sortedList(values: string[]): string {
  return [...values].sort().join(",");
}

export interface JoinApproval {
  requestId: string;
  publicKey: string;
  tailnetNode: string;
  tier: DeviceTier;
  roles: Role[];
  nonce: string;
  expiresAt: number;
  code: string;
  signerId: string;
  signature: string;
}

export function approvalText(a: Omit<JoinApproval, "signature">): string {
  return canonical("join-approval", [
    ["request", a.requestId],
    ["key", a.publicKey],
    ["tailnet", a.tailnetNode],
    ["tier", a.tier],
    ["roles", sortedList(a.roles)],
    ["nonce", a.nonce],
    ["expires", a.expiresAt],
    ["code", a.code],
    ["signer", a.signerId],
  ]);
}

export function removalText(deviceId: string, publicKey: string, epoch: number, signerId: string, lost: boolean): string {
  return canonical("remove", [
    ["device", deviceId],
    ["key", publicKey],
    ["epoch", epoch],
    ["lost", lost ? 1 : 0],
    ["signer", signerId],
  ]);
}

export function requestAuthText(deviceId: string, method: string, path: string, timestamp: number, nonce: string, bodyHash: string): string {
  return canonical("request", [
    ["device", deviceId],
    ["method", method.toUpperCase()],
    ["path", path],
    ["ts", timestamp],
    ["nonce", nonce],
    ["body", bodyHash],
  ]);
}

export function secretEnvelopeText(e: {
  name: string;
  version: number;
  scope: string;
  cipherHash: string;
  recipients: string;
  signerId: string;
}): string {
  return canonical("secret", [
    ["name", e.name],
    ["version", e.version],
    ["scope", e.scope],
    ["cipher", e.cipherHash],
    ["recipients", e.recipients],
    ["signer", e.signerId],
  ]);
}

export function auditText(e: {
  seq: number;
  prev: string;
  secret: string;
  version: number;
  device: string;
  job: string;
  at: number;
}): string {
  return canonical("audit", [
    ["seq", e.seq],
    ["prev", e.prev],
    ["secret", e.secret],
    ["version", e.version],
    ["device", e.device],
    ["job", e.job],
    ["at", e.at],
  ]);
}

export function settingText(key: string, value: string, revision: number, signerId: string): string {
  return canonical("setting", [
    ["key", key],
    ["value", value],
    ["revision", revision],
    ["signer", signerId],
  ]);
}

/** Lets a paired client's own key sign approvals. Signed by an owner device. */
export function approverText(a: { id: string; name: string; publicKey: string; nonce: string; signerId: string }): string {
  return canonical("approver", [
    ["id", a.id],
    ["name", a.name],
    ["key", a.publicKey],
    ["nonce", a.nonce],
    ["signer", a.signerId],
  ]);
}

export function approverRevokeText(id: string, publicKey: string, epoch: number, signerId: string): string {
  return canonical("approver-revoke", [
    ["id", id],
    ["key", publicKey],
    ["epoch", epoch],
    ["signer", signerId],
  ]);
}

export function scopeText(scope: SecretScope): string {
  return `devices:${sortedList(scope.devices ?? [])};roles:${sortedList(scope.roles ?? [])};all:${scope.allMembers ? 1 : 0}`;
}

export interface SecretScope {
  /** Explicit device IDs. The only way a Linux member is ever in a scope. */
  devices?: string[];
  /** Role or capability names (`signing`, `linux-member`, ...), resolved when sealed. */
  roles?: string[];
  /** Every full member. Never includes a Linux member. */
  allMembers?: boolean;
}
