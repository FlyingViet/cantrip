// Cluster cryptography: libsodium only (design section 11.2, owner decision 5).
// Device identity is one Ed25519 key pair; its X25519 form receives sealed boxes.
// Nothing here implements a cipher: every primitive is a libsodium call.
import { createHash, createPublicKey, verify as nodeVerify } from "node:crypto";
import sodium from "libsodium-wrappers";

let readyPromise: Promise<void> | null = null;

export async function cryptoReady(): Promise<void> {
  if (!readyPromise) readyPromise = sodium.ready;
  await readyPromise;
}

function s(): typeof sodium {
  return sodium;
}

export interface DeviceKeyPair {
  publicKey: string; // base64 (original variant), 32 bytes Ed25519
  secretKey: string; // base64, 64 bytes Ed25519
}

export const b64 = {
  enc(bytes: Uint8Array): string {
    return Buffer.from(bytes).toString("base64");
  },
  dec(text: string): Uint8Array {
    return new Uint8Array(Buffer.from(text, "base64"));
  },
};

export function generateDeviceKey(seed?: Uint8Array): DeviceKeyPair {
  const pair = seed ? s().crypto_sign_seed_keypair(seed) : s().crypto_sign_keypair();
  return { publicKey: b64.enc(pair.publicKey), secretKey: b64.enc(pair.privateKey) };
}

export function sign(message: string, secretKey: string): string {
  return b64.enc(s().crypto_sign_detached(Buffer.from(message, "utf8"), b64.dec(secretKey)));
}

/**
 * Ed25519 for device keys. A 65-byte key is a paired client's P-256 key (Secure Enclave), which
 * signs approvals only: ECDSA over SHA-256, raw r||s.
 */
export function verify(message: string, signature: string, publicKey: string): boolean {
  try {
    const sig = b64.dec(signature);
    const pk = b64.dec(publicKey);
    if (pk.length === 65) {
      if (sig.length !== 64 || pk[0] !== 4) return false;
      const part = (from: number) => Buffer.from(pk.slice(from, from + 32)).toString("base64url");
      const key = createPublicKey({ key: { kty: "EC", crv: "P-256", x: part(1), y: part(33) }, format: "jwk" });
      return nodeVerify("sha256", Buffer.from(message, "utf8"), { key, dsaEncoding: "ieee-p1363" }, sig);
    }
    if (sig.length !== 64 || pk.length !== 32) return false;
    return s().crypto_sign_verify_detached(sig, Buffer.from(message, "utf8"), pk);
  } catch {
    return false;
  }
}

/** Seal `plain` to the device whose Ed25519 public key is given (crypto_box_seal). */
export function sealTo(plain: Uint8Array, devicePublicKey: string): string {
  const x = s().crypto_sign_ed25519_pk_to_curve25519(b64.dec(devicePublicKey));
  return b64.enc(s().crypto_box_seal(plain, x));
}

export function openSealed(sealed: string, device: DeviceKeyPair): Uint8Array | null {
  try {
    const xpk = s().crypto_sign_ed25519_pk_to_curve25519(b64.dec(device.publicKey));
    const xsk = s().crypto_sign_ed25519_sk_to_curve25519(b64.dec(device.secretKey));
    return s().crypto_box_seal_open(b64.dec(sealed), xpk, xsk);
  } catch {
    return null;
  }
}

export function randomKey(): Uint8Array {
  return s().crypto_secretbox_keygen();
}

export function randomNonceText(): string {
  return b64.enc(s().randombytes_buf(16));
}

export function secretboxEncrypt(plain: Uint8Array, key: Uint8Array): { nonce: string; cipher: string } {
  const nonce = s().randombytes_buf(s().crypto_secretbox_NONCEBYTES);
  return { nonce: b64.enc(nonce), cipher: b64.enc(s().crypto_secretbox_easy(plain, nonce, key)) };
}

export function secretboxDecrypt(cipher: string, nonce: string, key: Uint8Array): Uint8Array | null {
  try {
    return s().crypto_secretbox_open_easy(b64.dec(cipher), b64.dec(nonce), key);
  } catch {
    return null;
  }
}

/** BLAKE2b-256, hex. Used for the audit chain and content digests on both hosts. */
export function hashHex(text: string): string {
  return Buffer.from(s().crypto_generichash(32, Buffer.from(text, "utf8"), null)).toString("hex");
}

/** What people compare on two screens: the first 16 hex digits of the key's SHA-256, in fours (SHA-256 so a phone or browser can show its own without libsodium). */
export function fingerprint(publicKey: string): string {
  return createHash("sha256").update(publicKey, "utf8").digest("hex").slice(0, 16).replace(/(.{4})(?=.)/g, "$1 ");
}

export function wipe(bytes: Uint8Array): void {
  s().memzero(bytes);
}
