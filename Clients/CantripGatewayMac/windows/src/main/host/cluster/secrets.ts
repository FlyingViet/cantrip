// Secret envelopes: the signed, sealed form every host and member reads (design 11.2).
// Kept apart from the kernel so a Linux member opens envelopes without loading SQLite.
import { hashHex, openSealed, secretboxDecrypt, verify, wipe, type DeviceKeyPair } from "./crypto";
import { scopeText, secretEnvelopeText, type SecretScope } from "./protocol";
import { ClusterError } from "./errors";

export interface SecretEnvelope {
  name: string;
  version: number;
  scope: SecretScope;
  nonce: string;
  cipher: string;
  sealed: Record<string, string>; // deviceId -> sealed data key
  signerId: string;
  signature: string;
}

export function envelopeText(e: Omit<SecretEnvelope, "signature">): string {
  const recipients = Object.keys(e.sealed)
    .sort()
    .map((id) => `${id}:${hashHex(e.sealed[id])}`)
    .join(",");
  return secretEnvelopeText({ name: e.name, version: e.version, scope: scopeText(e.scope), cipherHash: hashHex(`${e.nonce}.${e.cipher}`), recipients, signerId: e.signerId });
}

/**
 * Verifies and opens one envelope on `reader`. Refuses a version older than one the
 * reader has seen (rollback), a signature that fails or a signer that is not a member
 * (swap), and a reader outside the scope (no sealed copy of the data key).
 */
export function openEnvelope(env: SecretEnvelope, reader: { id: string; key: DeviceKeyPair }, signerKey: string | null, seenVersion: number): Uint8Array {
  if (env.version < seenVersion) throw new ClusterError("rollback", `Secret ${env.name} was rolled back from version ${seenVersion} to ${env.version}.`, 409);
  if (!signerKey) throw new ClusterError("bad-signer", `Secret ${env.name} was written by a device that is not a member.`, 409);
  const { signature, ...unsigned } = env;
  if (!verify(envelopeText(unsigned), signature, signerKey)) throw new ClusterError("tampered", `Secret ${env.name} failed its signature check.`, 409);
  const sealedKey = env.sealed[reader.id];
  if (!sealedKey) throw new ClusterError("out-of-scope", `This device is outside the scope of ${env.name}.`, 403);
  const dataKey = openSealed(sealedKey, reader.key);
  if (!dataKey) throw new ClusterError("out-of-scope", `This device cannot open ${env.name}.`, 403);
  try {
    const plain = secretboxDecrypt(env.cipher, env.nonce, dataKey);
    if (!plain) throw new ClusterError("tampered", `Secret ${env.name} failed to decrypt.`, 409);
    return plain;
  } finally {
    wipe(dataKey);
  }
}

