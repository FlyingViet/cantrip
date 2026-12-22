// The sockets of local adoption on Windows (design section 10.2): which adapters count as the local
// network, one adoption connection, and the main device's look around. Mirrors AdoptionNetwork.swift.
import { execFile } from "node:child_process";
import { connect, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { addressBytes, ADOPTION_SERVICE, adoptionError, frame, frameLength, isLocal, isPlausible, isRefusedAddress, readMessage, type AdoptionMessage, type AdoptionOffer, type LocalInterface } from "./adoption";
import { encodedCommand, powershellPath } from "./keyStore";
import { browse } from "./mdns";

export interface LocalAddress extends LocalInterface {
  text: string;
  family: 4 | 6;
}

/** Real network cards that are up. Tailscale, other VPNs and virtual switches are software adapters, so they're
 *  never in the list, whatever they're called. */
const ADAPTERS = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object { $_.Name }";
let adapters: { at: number; names: Promise<Set<string>> } | null = null;

function physicalAdapters(): Promise<Set<string>> {
  if (!adapters || Date.now() - adapters.at > 30_000) {
    adapters = {
      at: Date.now(),
      names: new Promise((resolve) => {
        execFile(powershellPath(), ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedCommand(ADAPTERS)], { windowsHide: true, timeout: 20_000, encoding: "utf8" },
          (error, stdout) => resolve(new Set(error ? [] : stdout.split(/\r?\n/).map((l) => l.trim()).filter(Boolean))));
      }),
    };
  }
  return adapters.names;
}

export async function localAddresses(): Promise<LocalAddress[]> {
  const names = process.platform === "win32" ? await physicalAdapters() : null;
  return Object.entries(networkInterfaces()).flatMap(([name, list]) => (names ? names.has(name) : /^(en|eth|wl)/.test(name)) ? (list ?? []) : []).flatMap((i) => {
    const address = addressBytes(i.address);
    return !address || i.internal || !i.cidr || isRefusedAddress(address) ? [] : [{ address, prefix: Number(i.cidr.split("/")[1]), text: i.address, family: i.family === "IPv4" ? 4 as const : 6 as const }];
  });
}

export type Interfaces = () => Promise<LocalAddress[]>;

/** Whether both ends of an open connection are on one local network. */
export async function isDirect(socket: Pick<Socket, "localAddress" | "remoteAddress">, interfaces: Interfaces): Promise<boolean> {
  const own = socket.localAddress ?? "", peer = socket.remoteAddress ?? "";
  // Over loopback, as Tailscale Serve and this PC's own window arrive, there's nothing to look up.
  const at = addressBytes(own);
  return !!at && !isRefusedAddress(at) && isLocal(own, peer, await interfaces());
}

/** One adoption connection: whole messages, and a time limit on all of it. */
export class AdoptionLink {
  private buffer = Buffer.alloc(0);
  private waiting: { count: number; resolve(b: Buffer): void; reject(e: Error): void } | null = null;
  private ended = false;
  private limit: ReturnType<typeof setTimeout>;

  constructor(private readonly socket: Socket, seconds = 30) {
    this.limit = setTimeout(() => this.close(), seconds * 1000);
    socket.on("error", () => undefined);
    socket.on("close", () => {
      clearTimeout(this.limit);
      this.ended = true;
      this.settle();
    });
    socket.on("end", () => { this.ended = true; this.settle(); });
    socket.on("data", (chunk: Buffer) => {
      this.buffer = Buffer.concat([this.buffer, chunk]);
      // One message at a time: more than one frame ahead is nothing we speak.
      if (this.buffer.length > 40_000) return this.close();
      this.settle();
    });
  }

  /** Opens one, and refuses anything that isn't on the local network before a byte is read or sent. */
  static async open(host: string, port: number, interfaces: Interfaces, seconds?: number): Promise<AdoptionLink> {
    const local = await interfaces();
    const from = local.find((i) => isLocal(i.text, host, [i]));
    if (!from) throw adoptionError("not-local");
    const socket = connect({ host, port, localAddress: from.text });
    const link = new AdoptionLink(socket, seconds);
    await new Promise<void>((resolve, reject) => {
      socket.once("connect", resolve);
      socket.once("close", () => reject(adoptionError("closed")));
    });
    if (await isDirect(socket, interfaces)) return link;
    link.close();
    throw adoptionError("not-local");
  }

  close(): void {
    clearTimeout(this.limit);
    this.socket.destroy();
  }

  /** Lets the last message leave first. A peer that keeps its half open is cut off. */
  finish(): void {
    clearTimeout(this.limit);
    this.limit = setTimeout(() => this.close(), 2000);
    this.socket.end();
  }

  send(m: AdoptionMessage): Promise<void> {
    return new Promise((resolve, reject) => this.socket.write(frame(m), (e) => (e ? reject(adoptionError("closed")) : resolve())));
  }

  private settle(): void {
    const w = this.waiting;
    if (!w) return;
    if (this.buffer.length >= w.count) {
      this.waiting = null;
      const out = this.buffer.subarray(0, w.count);
      this.buffer = this.buffer.subarray(w.count);
      w.resolve(out);
    } else if (this.ended) {
      this.waiting = null;
      w.reject(adoptionError("closed"));
    }
  }

  private read(count: number): Promise<Buffer> {
    return new Promise((resolve, reject) => {
      this.waiting = { count, resolve, reject };
      this.settle();
    });
  }

  /** `seconds`: how long a silent peer may hold the connection. Without it, the limit on all of it applies. */
  async receive(seconds?: number): Promise<AdoptionMessage> {
    const silence = seconds === undefined ? undefined : setTimeout(() => this.close(), seconds * 1000);
    try {
      const count = frameLength(await this.read(4));
      if (count === null) throw adoptionError("");
      return readMessage(await this.read(count));
    } finally {
      clearTimeout(silence);
    }
  }

  async ask(m: AdoptionMessage): Promise<AdoptionMessage> {
    await this.send(m);
    return this.receive();
  }
}

export interface FoundDevice { offer: AdoptionOffer; host: string; port: number }
export type Browse = (ms: number) => Promise<Array<{ host: string; port: number }>>;

export const bonjour = (interfaces: Interfaces): Browse => async (ms) => {
  const own = (await interfaces()).filter((i) => i.family === 4);
  return (await Promise.all(own.map((i) => browse(ADOPTION_SERVICE, i.text, ms).catch(() => [])))).flat();
};

/** A few seconds of Bonjour, then a hello to each device that answers. */
export async function findDevices(look: Browse, interfaces: Interfaces, ms: number): Promise<FoundDevice[]> {
  const places = (await look(ms)).slice(0, 16);
  const found = await Promise.all(places.map(async ({ host, port }): Promise<FoundDevice[]> => {
    let link: AdoptionLink | null = null;
    try {
      // One that takes the connection and says nothing doesn't hold up the others for long.
      link = await AdoptionLink.open(host, port, interfaces, 5);
      const { offer } = await link.ask({ type: "hello" });
      return isPlausible(offer) ? [{ offer, host, port }] : [];
    } catch {
      return [];
    } finally {
      link?.close();
    }
  }));
  return found.flat().sort((a, b) => (a.offer.name + a.offer.publicKey < b.offer.name + b.offer.publicKey ? -1 : 1));
}
