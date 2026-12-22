// The Windows host's small multicast DNS (mdns.ts): its packets, what it refuses, and on a Mac the
// system's own Bonjour as the other side.
import { execFile, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { networkInterfaces } from "node:os";
import { describe, expect, it } from "vitest";
import { announce, browse, decodePacket, encodePacket, onPacket } from "../src/main/host/cluster/mdns";

const own = Object.entries(networkInterfaces()).flatMap(([name, list]) => (/^en/.test(name) ? list ?? [] : [])).find((i) => i.family === "IPv4" && !i.internal)?.address;
const mac = process.platform === "darwin" && !process.env.CI && !!own;
// Its own name, so two runs at once don't find each other.
const service = `_cantrip-t${process.pid % 100_000}._tcp`;

describe("mdns", () => {
  it("reads back what it writes", () => {
    const packet = { id: 7, response: true, questions: [{ name: "a.local", type: 12 }], records: [
      { name: "a.local", type: 12, ttl: 120, data: "x.a.local" }, { name: "x.a.local", type: 33, ttl: 120, data: { port: 4711, target: "h.local" } },
      { name: "x.a.local", type: 16, ttl: 120, data: Buffer.from([0]) }, { name: "h.local", type: 1, ttl: 120, data: "192.0.2.10" }] };
    expect(decodePacket(encodePacket(packet))).toEqual(packet);
  });

  it("follows a compressed name, and refuses one that loops or leaves the packet", () => {
    const head = Buffer.from([0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 0]);
    const record = (data: number[]) => Buffer.concat([head, Buffer.from([1, 97, 0, 0, 12, 0, 1, 0, 0, 0, 9, 0, data.length, ...data])]);
    expect(decodePacket(record([1, 98, 0xc0, 12]))?.records[0].data).toBe("b.a");
    expect(decodePacket(record([0xc0, 25]))).toBeNull(); // itself
    expect(decodePacket(record([0xff, 0xff]))).toBeNull();
    expect(decodePacket(record([60, 98]))).toBeNull();
    const whole = record([1, 98, 0xc0, 12]);
    for (let n = 0; n < whole.length; n++) expect(decodePacket(whole.subarray(0, n))).toBeNull();
  });

  it("survives a packet that can't be answered", () => {
    const socket = new EventEmitter(), handled: number[] = [];
    onPacket(socket as never, (_bytes, from) => {
      handled.push(from.port);
      if (from.port === 1) throw new RangeError("bad port");
    });
    const send = (port: number) => socket.emit("message", Buffer.alloc(0), { address: "192.0.2.77", port, family: "IPv4", size: 0 });
    for (const port of [0, 1, 5353]) expect(() => send(port)).not.toThrow();
    expect(handled).toEqual([1, 5353]);
  });

  it.runIf(mac)("macOS finds what it announces, until it stops", async () => {
    const a = await announce(service, "from-ts", own!, 4711);
    const seen = await new Promise<string>((resolve) => execFile("/usr/bin/dns-sd", ["-t", "3", "-L", "from-ts", service, "local."], { timeout: 4000 }, (_e, out) => resolve(out)));
    a.stop();
    expect(seen).toMatch(/cantrip-from-ts\.local\.:4711/);
  }, 15_000);

  it.runIf(mac)("finds what macOS announces, and nothing of another service", async () => {
    const child = spawn("/usr/bin/dns-sd", ["-R", "from-mac", service, "local.", "4712"], { stdio: "ignore" });
    try {
      const [found, other] = await Promise.all([browse(service, own!, 3000), browse("_cantrip-none._tcp", own!, 3000)]);
      expect(found.map((f) => f.port)).toEqual([4712]);
      expect(other).toEqual([]);
    } finally {
      child.kill();
    }
  }, 15_000);
});
