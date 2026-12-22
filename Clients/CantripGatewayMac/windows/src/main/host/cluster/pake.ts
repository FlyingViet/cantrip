// The six-digit code of local adoption (design section 10.2, "Adopting on the local network").
// CPace (draft-irtf-cfrg-cpace-21) over X25519 with SHA-512, the draft's main variant: both sides
// prove the code and get one shared key. A recording of the exchange can't be tested against
// guesses, and a side that guesses learns only whether that one guess was right. Mirrors
// ClusterPAKE.swift; both run the draft's vectors.
import { createHash, timingSafeEqual } from "node:crypto";
import sodium from "libsodium-wrappers";
import { ClusterError } from "./errors.js";

export type PakeSide = "main" | "device";

const utf8 = (text: string): Uint8Array => new Uint8Array(Buffer.from(text, "utf8"));
const failed = (): ClusterError => new ClusterError("wrong-code", "The two devices couldn't agree. Check the code and try again.", 403);
const DSI = utf8("CPace255");

/** Each part with its length in front (LEB128), so no two lists of parts read the same. */
export function lengths(parts: Uint8Array[]): Uint8Array {
  const out: Uint8Array[] = [];
  for (const part of parts) {
    const head: number[] = [];
    let n = part.length;
    while (n >= 128) {
      head.push((n & 127) | 128);
      n >>= 7;
    }
    head.push(n);
    out.push(Uint8Array.from(head), part);
  }
  return join(out);
}

const join = (parts: Uint8Array[]): Uint8Array => new Uint8Array(Buffer.concat(parts));
const sha512 = (bytes: Uint8Array): Uint8Array => new Uint8Array(createHash("sha512").update(bytes).digest());

export const pakeContext = (parts: string[]): Uint8Array => lengths(parts.map(utf8));

// Elligator 2 (RFC 9380; the draft's appendix A.5): a hash to a point's u coordinate on Curve25519.
const P = 2n ** 255n - 19n;
const A = 486662n;
const mod = (x: bigint): bigint => ((x % P) + P) % P;

function power(base: bigint, exponent: bigint): bigint {
  let result = 1n;
  for (let bit = 254n; bit >= 0n; bit--) {
    result = (result * result) % P;
    if ((exponent >> bit) & 1n) result = (result * base) % P;
  }
  return result;
}

function mapToU(hash: Uint8Array): Uint8Array {
  const r = BigInt(`0x${Buffer.from(hash).reverse().toString("hex")}`) & (2n ** 255n - 1n);
  const v = mod(-A * power(mod(1n + 2n * r * r), P - 2n));
  const e = power(mod(v * v * v + A * v * v + v), (P - 1n) / 2n);
  const u = mod(e * v - (1n - e) * (A / 2n));
  return new Uint8Array(Buffer.from(u.toString(16).padStart(64, "0"), "hex").reverse());
}

export function generator(password: Uint8Array, context: Uint8Array, sid: Uint8Array): Uint8Array {
  const pad = Math.max(0, 128 - 1 - lengths([password]).length - lengths([DSI]).length);
  return mapToU(sha512(lengths([DSI, password, new Uint8Array(pad), context, sid])).slice(0, 32));
}

/** Refuses a point of small order, as the draft's scalar_mult_vfy demands. */
function multiply(scalar: Uint8Array, point: Uint8Array): Uint8Array {
  if (point.length !== 32 || scalar.length !== 32) throw failed();
  let q: Uint8Array;
  try {
    q = sodium.crypto_scalarmult(scalar, point);
  } catch {
    throw failed();
  }
  if (q.every((b) => b === 0)) throw failed();
  return q;
}

/** One side's run of CPace. Use it once. `context` is what both sides must agree on. */
export class ClusterPake {
  readonly message: Uint8Array;
  private readonly scalar: Uint8Array;

  constructor(readonly side: PakeSide, code: string, context: Uint8Array, private readonly sid: Uint8Array, fixedScalar?: Uint8Array) {
    this.scalar = fixedScalar ?? sodium.randombytes_buf(32);
    this.message = multiply(this.scalar, generator(utf8(code), context, sid));
  }

  rawKey(peer: Uint8Array, mainLabel: string, deviceLabel: string): Uint8Array {
    const secret = multiply(this.scalar, peer);
    const [ya, yb] = this.side === "main" ? [this.message, peer] : [peer, this.message];
    return sha512(join([lengths([utf8("CPace255_ISK"), this.sid, secret]), lengths([ya, utf8(mainLabel)]), lengths([yb, utf8(deviceLabel)])]));
  }

  /** The key both sides hold if, and only if, they used the same code and context. */
  finish(peer: Uint8Array): PakeSession {
    return new PakeSession(this.side, this.rawKey(peer, "cantrip-main", "cantrip-device"), this.sid);
  }
}

/** What follows the exchange: each side's proof, then sealed messages in order. */
export class PakeSession {
  readonly proof: Uint8Array;
  private readonly expected: Uint8Array;
  private readonly sendKey: Uint8Array;
  private readonly receiveKey: Uint8Array;
  private sent = 0;
  private received = 0;
  private proven = false;

  constructor(side: PakeSide, key: Uint8Array, sid: Uint8Array) {
    const derive = (label: string): Uint8Array => sha512(lengths([utf8("cantrip-adopt-v1"), utf8(label), sid, key])).slice(0, 32);
    const main = side === "main";
    this.proof = derive(main ? "proof-main" : "proof-device");
    this.expected = derive(main ? "proof-device" : "proof-main");
    this.sendKey = derive(main ? "from-main" : "from-device");
    this.receiveKey = derive(main ? "from-device" : "from-main");
  }

  /** Nothing is sealed or opened before the other side proved the code. */
  check(peerProof: Uint8Array): void {
    if (peerProof.length !== this.expected.length || !timingSafeEqual(peerProof, this.expected)) throw new ClusterError("wrong-code", "Wrong code.", 403);
    this.proven = true;
  }

  private static nonce(n: number): Uint8Array {
    const out = new Uint8Array(sodium.crypto_secretbox_NONCEBYTES);
    new DataView(out.buffer).setBigUint64(0, BigInt(n), true);
    return out;
  }

  seal(plain: Uint8Array): Uint8Array {
    if (!this.proven) throw failed();
    return sodium.crypto_secretbox_easy(plain, PakeSession.nonce(this.sent++), this.sendKey);
  }

  /** Refuses an edited, replayed, reordered or reflected message. */
  open(sealed: Uint8Array): Uint8Array {
    if (!this.proven) throw failed();
    try {
      const plain = sodium.crypto_secretbox_open_easy(sealed, PakeSession.nonce(this.received), this.receiveKey);
      this.received++;
      return plain;
    } catch {
      throw new ClusterError("bad-message", "A message in the adoption was changed on the way.", 403);
    }
  }
}
