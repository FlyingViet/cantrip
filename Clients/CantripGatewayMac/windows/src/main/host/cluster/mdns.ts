// The little multicast DNS (RFC 6762, RFC 6763) that local adoption needs on Windows, which has no Bonjour:
// announce one service while its screen is open, and look for that service for a few seconds. IPv4, one socket
// per local address, nothing outside the .local names below. Checked against macOS's own Bonjour in mdns.test.ts.
import { createSocket, type RemoteInfo, type Socket } from "node:dgram";

const GROUP = "224.0.0.251";
const PORT = 5353;
const A = 1, PTR = 12, TXT = 16, SRV = 33, ANY = 255;
const TTL = 120;

export interface MdnsRecord { name: string; type: number; ttl: number; data: string | Buffer | { port: number; target: string } }
export interface MdnsPacket { id: number; response: boolean; questions: Array<{ name: string; type: number }>; records: MdnsRecord[] }

function encodeName(name: string): Buffer {
  return Buffer.concat([...name.split(".").filter(Boolean).map((label) => {
    const bytes = Buffer.from(label, "utf8").subarray(0, 63);
    return Buffer.concat([Buffer.from([bytes.length]), bytes]);
  }), Buffer.from([0])]);
}

const u16 = (...n: number[]): Buffer => Buffer.from(n.flatMap((x) => [(x >> 8) & 255, x & 255]));

export function encodePacket(p: MdnsPacket): Buffer {
  const out = [u16(p.id, p.response ? 0x8400 : 0, p.questions.length, p.records.length, 0, 0)];
  for (const q of p.questions) out.push(encodeName(q.name), u16(q.type, 1));
  for (const r of p.records) {
    const data = Buffer.isBuffer(r.data) ? r.data : typeof r.data === "string" ? (r.type === A ? Buffer.from(r.data.split(".").map(Number)) : encodeName(r.data)) : Buffer.concat([u16(0, 0, r.data.port), encodeName(r.data.target)]);
    out.push(encodeName(r.name), u16(r.type, 1, r.ttl >>> 16, r.ttl & 0xffff, data.length), data);
  }
  return Buffer.concat(out);
}

/** Null for anything malformed: every byte here comes from the network. */
export function decodePacket(b: Buffer): MdnsPacket | null {
  let at = 12;
  const name = (): string => {
    const labels: string[] = [];
    let pos = at, end = -1, size = 0;
    for (;;) {
      const n = b.readUInt8(pos);
      if (n >= 0xc0) {
        const to = b.readUInt16BE(pos) & 0x3fff;
        if (end < 0) end = pos + 2;
        if (to >= pos) throw new Error("pointer"); // Only backwards, so it always ends.
        pos = to;
      } else if (n > 63) throw new Error("label");
      else if (n === 0) {
        at = end < 0 ? pos + 1 : end;
        return labels.join(".");
      } else {
        if (pos + 1 + n > b.length || (size += n + 1) > 255) throw new Error("name");
        labels.push(b.toString("utf8", pos + 1, pos + 1 + n));
        pos += n + 1;
      }
    }
  };
  try {
    const packet: MdnsPacket = { id: b.readUInt16BE(0), response: (b.readUInt16BE(2) & 0x8000) !== 0, questions: [], records: [] };
    const questions = b.readUInt16BE(4), records = b.readUInt16BE(6) + b.readUInt16BE(8) + b.readUInt16BE(10);
    if (questions > 32 || records > 128) return null;
    for (let i = 0; i < questions; i++) {
      const n = name();
      packet.questions.push({ name: n, type: b.readUInt16BE(at) });
      at += 4;
    }
    for (let i = 0; i < records; i++) {
      const n = name(), type = b.readUInt16BE(at), ttl = b.readUInt32BE(at + 4), length = b.readUInt16BE(at + 8), from = at + 10, to = from + length;
      if (to > b.length) return null;
      at = from;
      const data = type === A && length === 4 ? [...b.subarray(from, to)].join(".") : type === PTR ? name() : type === SRV ? ((at = from + 6), { port: b.readUInt16BE(from + 4), target: name() }) : Buffer.from(b.subarray(from, to));
      at = to;
      packet.records.push({ name: n, type, ttl, data });
    }
    return packet;
  } catch {
    return null;
  }
}

const same = (a: string, b: string): boolean => a.toLowerCase() === b.toLowerCase();

function bound(address: string, port: number): Promise<Socket> {
  return new Promise((resolve, reject) => {
    const socket = createSocket({ type: "udp4", reuseAddr: true });
    socket.once("error", (e) => { socket.close(); reject(e); });
    // Port 5353 is shared with the system's own resolver, and only the wildcard address receives multicast everywhere.
    socket.bind(port, port ? "0.0.0.0" : address, () => {
      try {
        socket.setMulticastInterface(address);
        socket.setMulticastTTL(255);
        if (port) socket.addMembership(GROUP, address);
        socket.removeAllListeners("error");
        socket.on("error", () => undefined);
        resolve(socket);
      } catch (e) {
        socket.close();
        reject(e as Error);
      }
    });
  });
}

/** Anyone on the network can send these, so nothing in one may throw into the app: Node refuses to answer
 *  port 0, for one, by throwing. */
export function onPacket(socket: Pick<Socket, "on">, handle: (bytes: Buffer, from: RemoteInfo) => void): void {
  socket.on("message", (bytes: Buffer, from: RemoteInfo) => {
    if (from.port === 0) return;
    try {
      handle(bytes, from);
    } catch {
      /* not for us */
    }
  });
}

/** Answers for one service on one address until `stop`, which also tells the network it's gone. */
export async function announce(service: string, instance: string, address: string, port: number): Promise<{ stop(): void }> {
  const type = `${service}.local`, full = `${instance}.${type}`, host = `cantrip-${instance}.local`;
  const socket = await bound(address, PORT);
  const records = (ttl: number): MdnsRecord[] => [
    { name: type, type: PTR, ttl, data: full }, { name: full, type: SRV, ttl, data: { port, target: host } },
    { name: full, type: TXT, ttl, data: Buffer.from([0]) }, { name: host, type: A, ttl, data: address },
  ];
  const tell = (ttl = TTL) => socket.send(encodePacket({ id: 0, response: true, questions: [], records: records(ttl) }), PORT, GROUP, () => undefined);
  onPacket(socket, (bytes, from) => {
    const p = decodePacket(bytes);
    if (!p || p.response) return;
    const asked = p.questions.filter((q) => (same(q.name, type) && [PTR, ANY].includes(q.type)) || (same(q.name, full) && [SRV, TXT, ANY].includes(q.type)) || (same(q.name, host) && [A, ANY].includes(q.type)));
    if (!asked.length) return;
    // A one-shot question from another port gets its own answer (RFC 6762 section 6.7).
    if (from.port !== PORT) socket.send(encodePacket({ id: p.id, response: true, questions: asked, records: records(10) }), from.port, from.address, () => undefined);
    else tell();
  });
  tell();
  const again = setTimeout(tell, 1000);
  return {
    stop: () => {
      clearTimeout(again);
      socket.send(encodePacket({ id: 0, response: true, questions: [], records: records(0) }), PORT, GROUP, () => { try { socket.close(); } catch { /* closed */ } });
    },
  };
}

/** Where `service` answers on the network of one local address, after `ms`. */
export async function browse(service: string, address: string, ms: number): Promise<Array<{ host: string; port: number }>> {
  const type = `${service}.local`;
  const names = new Set<string>(), places = new Map<string, { port: number; target: string }>(), hosts = new Map<string, string>();
  const socket = await bound(address, 0);
  const ask = (name: string, kind: number) => socket.send(encodePacket({ id: 1, response: false, questions: [{ name, type: kind }], records: [] }), PORT, GROUP, () => undefined);
  const missing = () => {
    for (const n of names) {
      const place = places.get(n);
      if (!place) ask(n, SRV);
      else if (!hosts.has(place.target.toLowerCase())) ask(place.target, A);
    }
  };
  onPacket(socket, (bytes) => {
    const p = decodePacket(bytes);
    if (!p?.response) return;
    let news = false;
    for (const r of p.records) {
      const key = r.name.toLowerCase();
      if (r.type === PTR && same(r.name, type) && typeof r.data === "string" && names.size < 16 && !names.has(r.data.toLowerCase())) news = !!names.add(r.data.toLowerCase());
      else if (r.type === SRV && typeof r.data === "object" && "port" in r.data && places.size < 64 && !places.has(key)) news = !!places.set(key, r.data);
      else if (r.type === A && typeof r.data === "string" && hosts.size < 64) hosts.set(key, r.data);
    }
    if (news) missing();
  });
  ask(type, PTR);
  const timer = setInterval(() => { ask(type, PTR); missing(); }, 1000);
  await new Promise((r) => setTimeout(r, ms));
  clearInterval(timer);
  socket.close();
  return [...names].flatMap((n) => {
    const place = places.get(n), host = place && hosts.get(place.target.toLowerCase());
    return host ? [{ host, port: place!.port }] : [];
  });
}
