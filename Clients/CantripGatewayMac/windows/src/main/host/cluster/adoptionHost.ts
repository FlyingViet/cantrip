// Local adoption on the Windows host (design sections 10.2 and 19.4): the *Ready to adopt* screen of a new
// device, and the main device's Find and Adopt. Nothing runs between two requests except an open screen.
// Mirrors AdoptionScreen.swift and ClusterAdoptionHost.swift.
import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { version } from "node:os";
import { ADOPTION_SERVICE, AdoptableDevice, AdoptionByMain, adoptionError, newOffer, type AdoptionOffer } from "./adoption";
import { AdoptionLink, bonjour, findDevices, isDirect, localAddresses, type Browse, type FoundDevice, type Interfaces } from "./adoptionNetwork";
import { addAdoption, adoptablePath, adoptionAllowed, adoptionSection, type AdoptionView } from "./adoptionPage";
import { BUNDLE_LABELS, MCP_KEY, POLICY_KEY, SKILLS_KEY } from "./bundles";
import { hashHex, sign, type DeviceKeyPair } from "./crypto";
import { SIGNED_REASON, type Json, type ShareItem } from "./devicesPage";
import { ClusterError } from "./errors";
import type { HostMember } from "./hostMember";
import type { ClusterKernel } from "./kernel";
import { sanitizeId, writePrivate } from "./member";
import { announce } from "./mdns";
import { approvalText, settingText, type JoinApproval, type Role } from "./protocol";
import { SCOPES } from "./scopes";
import { SettingsRefusal, SIGNED_LABELS, type Approval } from "./settings";

/** What the window shows. The code is only here and in the window: not in the log, the settings API or an announcement. */
export type ScreenState =
  | { kind: "off" | "joining" }
  | { kind: "ready"; code: string; expiresAt: number }
  | { kind: "joined"; name: string }
  | { kind: "failed"; reason: string };

export interface AdoptionDeps {
  dir: string;
  hostName(): string;
  member: HostMember;
  kernel(): ClusterKernel | null;
  deviceKey(): DeviceKeyPair;
  now(): number;
  refresh(): void;
  log?: (line: string) => void;
  /** Opens or updates the window with the code. Without one there's no screen to read it from, so nothing is offered. */
  showScreen?: (state: ScreenState) => void;
  interfaces?: Interfaces;
  announce?: typeof announce;
  /** Asks the owner at this PC; throws unless they said yes. */
  confirm(reason: string): Promise<void>;
}

const MAXIMUM_LINKS = 4;
const MESSAGE_SECONDS = 10;

/** This PC offering itself: while the window shows the code, it listens on its Wi-Fi and Ethernet addresses. */
export class AdoptionScreen {
  state: ScreenState = { kind: "off" };
  /** Where it listens. */
  places: Array<{ host: string; port: number }> = [];
  private device: AdoptableDevice | null = null;
  private servers: Server[] = [];
  private announced: Array<{ stop(): void }> = [];
  private links = new Set<AdoptionLink>();
  private timer: ReturnType<typeof setInterval> | null = null;
  private readonly interfaces: Interfaces;

  constructor(private readonly d: AdoptionDeps) {
    this.interfaces = d.interfaces ?? localAddresses;
  }

  get publicKey(): string | null {
    return this.device?.offer.publicKey ?? null;
  }

  /** Why this PC can't be adopted, or null. Checked again for every connection. */
  refusal(): string | null {
    const m = this.d.member.membership();
    if (m) return `This PC is already in ${m.cluster?.name ?? "a cluster"}.`;
    if (this.d.kernel()?.clusterId) return "This PC already coordinates your devices. Add the other one from here instead.";
    if (this.d.member.hasPendingJoin && this.state.kind !== "joining") return "This PC is already waiting to join.";
    if (!adoptionAllowed(this.d.dir)) return "Adopting is turned off for this PC. Allow it in Settings › Devices on this PC first.";
    return null;
  }

  async open(): Promise<void> {
    if (this.device) return this.tell(this.state);
    const reason = this.refusal();
    if (reason) throw new SettingsRefusal(409, reason);
    if (!this.d.showScreen) throw new SettingsRefusal(409, "Open Cantrip on this PC to show its code.");
    // Whoever reads the code can take this PC into their cluster, and any program running as the owner could press the button.
    await this.d.confirm("Show a code that lets another device adopt this PC");
    if (this.device) return this.tell(this.state);
    const now = this.refusal();
    if (now) throw new SettingsRefusal(409, now);
    const name = this.d.hostName();
    const device = new AdoptableDevice(newOffer(sanitizeId(name), name.slice(0, 64), (process.platform === "win32" ? version() : "Windows").slice(0, 64), this.d.deviceKey().publicKey), this.d.now(), (text) => sign(text, this.d.deviceKey().secretKey));
    this.device = device;
    device.onChange = () => this.show(device);
    const own = (await this.interfaces()).filter((i) => i.family === 4);
    for (const { text } of own) {
      const server = createServer((socket) => void this.accept(socket, device));
      const port = await new Promise<number>((resolve) => {
        server.once("error", () => resolve(0));
        server.listen(0, text, () => resolve((server.address() as { port: number }).port));
      });
      // Closed, or opened again, while this was starting.
      if (this.device !== device) return void server.close();
      if (!port) continue;
      this.servers.push(server);
      const announced = await (this.d.announce ?? announce)(ADOPTION_SERVICE, randomUUID().slice(0, 8), text, port).catch(() => null);
      if (this.device !== device) return announced?.stop();
      if (announced) this.announced.push(announced);
      this.places.push({ host: text, port });
    }
    if (!this.announced.length) {
      this.stop({ kind: "failed", reason: "This PC couldn't announce itself on the network. Check Wi-Fi or Ethernet, then try again." });
      return;
    }
    this.timer = setInterval(() => device.refresh(this.d.now()), 1000);
    this.timer.unref();
    this.show(device);
    this.d.log?.("cluster: showing Ready to adopt");
  }

  private tell(state: ScreenState): void {
    this.state = state;
    this.d.showScreen?.(state);
  }

  private show(device: AdoptableDevice): void {
    if (this.device !== device) return;
    if (device.isOpen) this.tell({ kind: "ready", code: device.code, expiresAt: device.offer.expiresAt });
    else this.stop({ kind: "failed", reason: "Too many wrong codes, so this PC stopped offering itself. Someone else on your network may be trying." });
  }

  close(): void {
    if (this.state.kind !== "joining") this.stop({ kind: "off" });
  }

  private stop(next: ScreenState): void {
    if (this.timer) clearInterval(this.timer);
    for (const a of this.announced) a.stop();
    for (const s of this.servers) s.close();
    if (next.kind !== "joining") {
      for (const link of this.links) link.close();
      this.links.clear();
    }
    [this.timer, this.announced, this.servers, this.places, this.device] = [null, [], [], [], null];
    this.tell(next);
  }

  private async accept(socket: Socket, device: AdoptableDevice): Promise<void> {
    if (this.device !== device || this.links.size >= MAXIMUM_LINKS || this.refusal()) return void socket.destroy();
    const link = new AdoptionLink(socket);
    this.links.add(link);
    // Counted until it is really closed, so half-open ones can't pile up.
    socket.once("close", () => this.links.delete(link));
    try {
      if (await isDirect(socket, this.interfaces)) await this.serve(link, device);
    } finally {
      link.finish();
    }
  }

  private async serve(link: AdoptionLink, device: AdoptableDevice): Promise<void> {
    const attempt = device.attempt();
    let accepted = false;
    try {
      while (!attempt.isDone) {
        const { reply, close } = attempt.receive(await link.receive(MESSAGE_SECONDS), this.d.now());
        if (reply) await link.send(reply);
        if (close) break;
        if (!attempt.invitation || accepted) continue;
        try {
          if (this.refusal()) throw adoptionError("closed");
          await this.d.member.expectAdmission(attempt.invitation, device.offer.deviceId);
        } catch (e) {
          await link.send(attempt.refuse(e instanceof ClusterError ? e.code : "", this.d.now()));
          this.stop({ kind: "failed", reason: e instanceof ClusterError ? e.message : adoptionError("").message });
          break;
        }
        accepted = true;
        this.tell({ kind: "joining" });
        await link.send(attempt.accept());
      }
    } catch {
      /* the connection ended */
    } finally {
      attempt.end(this.d.now());
    }
    if (accepted) await this.complete();
  }

  /** Asks the main device over its encrypted address, as after `cantrip cluster join`. */
  private async complete(): Promise<void> {
    this.stop({ kind: "joining" });
    const member = this.d.member;
    for (let i = 0; i < 30; i++) {
      const answer = await member.pollJoin(true).catch(() => "pending" as const);
      const m = member.membership();
      if (answer === "admitted" && m) {
        this.d.log?.(`cluster: adopted by ${m.cluster?.coordinatorId}`);
        this.tell({ kind: "joined", name: m.cluster?.coordinatorName ?? "your other device" });
        this.d.refresh();
        return;
      }
      if (answer !== "pending") break;
      await new Promise((r) => setTimeout(r, 1000));
    }
    member.forgetPendingJoin();
    this.tell({ kind: "failed", reason: "The other device didn't finish adding this PC. Try again." });
  }
}

export interface MainAdoptionDeps extends AdoptionDeps {
  /** This PC's encrypted address, where a member reaches it. */
  address(): string;
  found(): ClusterKernel;
  clustered(): boolean;
  share(): ShareItem[];
  signatures(approval: Approval, local: boolean, reason: string, main: (signer: string) => string, also: ShareItem[]): Promise<void>;
  admit(k: ClusterKernel, join: JoinApproval, items: ShareItem[], approval: Approval): Json;
  browse?: Browse;
  browseMs?: number;
}

/** A device that stopped answering leaves the list. */
const KEEP_MS = 60_000;
const NO_ADDRESS = "Other devices can't reach this one yet. Turn on Tailscale Serve for Cantrip here first (Settings › Devices).";

export class ClusterAdoption {
  readonly screen: AdoptionScreen;
  private found: Array<FoundDevice & { id: string; seen: number }> = [];
  private finding: Promise<void> | null = null;
  private readonly adopting = new Set<string>();
  private readonly interfaces: Interfaces;

  constructor(private readonly d: MainAdoptionDeps) {
    this.screen = new AdoptionScreen(d);
    this.interfaces = d.interfaces ?? localAddresses;
  }

  private current(): typeof this.found {
    const at = this.d.now();
    this.found = this.found.filter((f) => at - f.seen <= KEEP_MS && at < f.offer.expiresAt);
    return this.found;
  }

  private get hasCluster(): boolean {
    return !!this.d.kernel()?.clusterId;
  }

  /** Null while there's nothing found, so a single device's revision stays what it was. */
  stamp(): string | null {
    const ids = this.current().map((f) => f.id);
    return ids.length ? hashHex(ids.join(",")) : null;
  }

  private view(local: boolean): AdoptionView {
    const devices = this.current();
    return {
      local, alone: !this.d.member.membership() && !this.hasCluster, allowed: adoptionAllowed(this.d.dir), clustered: this.d.clustered(), host: this.d.hostName(),
      // Before there's a cluster the approval still says what goes with it; the versions come with the cluster.
      also: !devices.length ? [] : this.hasCluster ? this.d.share() : [
        ...[POLICY_KEY, MCP_KEY, SKILLS_KEY].map((key) => ({ key, label: BUNDLE_LABELS[key], value: "", revision: 0 })),
        ...SCOPES.clusterSigned.map((key) => ({ key, label: SIGNED_LABELS[key] ?? key, value: "", revision: 0 })),
      ],
      found: devices,
    };
  }

  section(local: boolean): Json {
    return adoptionSection(this.view(local));
  }

  decorate(manifest: Json, local: boolean): Json {
    return addAdoption(manifest, this.view(local));
  }

  /** Null when it isn't an adoption action. `direct`: the paired device's connection never left the local network. */
  async perform(action: string, code: Approval, local: boolean, direct: () => Promise<boolean>): Promise<Json | null> {
    const isAdopt = action.startsWith("cluster.adopt.");
    const m = this.d.member.membership();
    const enrollsFirst = action === "cluster.enroll" && !this.hasCluster && !m;
    if (!isAdopt && !enrollsFirst && action !== "cluster.find" && action !== "cluster.look" && !action.startsWith("cluster.adoptable.")) return null;
    if (m) throw new SettingsRefusal(409, `Add devices on ${m.cluster?.coordinatorName ?? "the main device"}.`);
    if (action.startsWith("cluster.adoptable.")) {
      if (!local) throw new SettingsRefusal(403, `Do this on ${this.d.hostName()}.`);
      return this.offerSelf(action);
    }
    // Over Tailscale, a relay or the browser the other end isn't in this PC's subnet.
    if (!local && !(await direct())) throw adoptionError("not-local");
    if (enrollsFirst) {
      // The phone's request waits in the cluster this founds; the owner still confirms it on this PC.
      this.d.found();
      return null;
    }
    if (action === "cluster.find" || action === "cluster.look") {
      if (!this.d.address()) throw new SettingsRefusal(409, NO_ADDRESS);
      // An open Devices page looks by itself. It isn't kept waiting: what's found changes the revision.
      if (action === "cluster.look") {
        void this.find();
        return {};
      }
      await this.find();
      const n = this.current().length;
      return { message: n === 0 ? "No device on this network shows Ready to adopt." : n === 1 ? "Found 1 device." : `Found ${n} devices.` };
    }
    const id = action.slice("cluster.adopt.".length);
    if (this.adopting.has(id)) throw adoptionError("busy");
    this.adopting.add(id);
    try {
      return await this.adopt(id, code, local);
    } finally {
      this.adopting.delete(id);
    }
  }

  private async offerSelf(action: string): Promise<Json> {
    if (action === "cluster.adoptable.show") {
      await this.screen.open();
      return { message: "The code is on this device's screen." };
    }
    const on = action === "cluster.adoptable.on";
    if (!on && action !== "cluster.adoptable.off") throw new SettingsRefusal(422, `There's no action ${action}.`);
    if (on) await this.d.confirm("Let another device adopt this PC");
    allowAdoption(this.d.dir, on);
    if (!on) this.screen.close();
    return { message: on ? "This device can be adopted from its own screen." : "This device can't be adopted." };
  }

  /** Two pages asking at once share one look around. */
  private find(): Promise<void> {
    this.finding ??= (async () => {
      const results = await findDevices(this.d.browse ?? bonjour(this.interfaces), this.interfaces, this.d.browseMs ?? 3000);
      const own = this.screen.publicKey;
      for (const r of results.filter((x) => x.offer.publicKey !== own)) {
        // The same code keeps its ID, so an open approval stays valid across another look.
        const id = this.found.find((f) => f.offer.publicKey === r.offer.publicKey && sameOffer(f.offer, r.offer))?.id ?? randomUUID();
        this.found = [...this.found.filter((f) => f.offer.publicKey !== r.offer.publicKey), { ...r, id, seen: this.d.now() }];
      }
    })().finally(() => { this.finding = null; });
    return this.finding;
  }

  private async adopt(id: string, approval: Approval, local: boolean): Promise<Json> {
    const device = this.current().find((f) => f.id === id);
    if (!device) throw adoptionError("stale");
    const { offer } = device;
    if (approval.code.length !== 6) throw new SettingsRefusal(422, `Type the 6-digit code shown on ${offer.name}.`);
    const address = this.d.address();
    if (!address) throw new SettingsRefusal(409, NO_ADDRESS);
    const founding = !this.hasCluster;
    const existing = this.d.kernel()?.device(offer.deviceId);
    if (founding ? offer.deviceId === sanitizeId(this.d.hostName()) : existing && existing.state !== "removed") {
      throw new SettingsRefusal(409, `Another device here is already called ${offer.name}. Rename the new one, then try again.`);
    }
    const key = this.d.deviceKey();
    const unsigned = (signerId: string) => ({ requestId: id, publicKey: offer.publicKey, tailnetNode: "", tier: "member" as const, roles: [...offer.roles].sort() as Role[], nonce: offer.nonce, expiresAt: offer.expiresAt, code: approval.code, signerId });
    const reason = `Adopt ${offer.name} into your cluster`;
    let items = founding ? [] : this.d.share();
    if (founding) {
      // No cluster yet: this PC will be its first owner, so only its own owner can approve here.
      if (!local) throw new SettingsRefusal(403, SIGNED_REASON);
      await this.d.confirm(reason);
    } else {
      await this.d.signatures(approval, local, reason, (me) => approvalText(unsigned(me)), items);
      // Before the new device hears anything: without an owner's signature nobody can use up a guess.
      this.d.kernel()!.checkSigned({ ...unsigned(approval.signerId), signature: approval.signature });
    }

    const link = await AdoptionLink.open(device.host, device.port, this.interfaces);
    try {
      const main = new AdoptionByMain(offer, approval.code, key.publicKey);
      const invite = main.invite(await link.ask(main.start()), address, id);
      main.accepted(await link.ask(invite));

      // Both sides proved the code. From here it's an ordinary join with an ordinary approval.
      const k = this.d.found();
      if (founding) {
        const me = k.coordinatorId!;
        items = this.d.share();
        approval.signerId = me;
        approval.signature = sign(approvalText(unsigned(me)), key.secretKey);
        for (const item of items) approval.also[item.key] = sign(settingText(item.key, item.value, item.revision, me), key.secretKey);
      }
      k.requestJoin({ deviceId: offer.deviceId, name: offer.name, publicKey: offer.publicKey, tier: "member", requestedRoles: unsigned("").roles, nonce: offer.nonce, protocol: offer.protocol }, this.d.now(),
        { id, code: approval.code, expiresAt: offer.expiresAt });
      const result = this.d.admit(k, { ...unsigned(approval.signerId), signature: approval.signature }, items, approval);
      this.found = this.found.filter((f) => f.id !== id);
      // The device also asks by itself when this last message gets lost.
      await link.send(main.done()).catch(() => undefined);
      return result;
    } finally {
      link.finish();
    }
  }
}

const sameOffer = (a: AdoptionOffer, b: AdoptionOffer): boolean => (Object.keys(a) as Array<keyof AdoptionOffer>).every((k) => JSON.stringify(a[k]) === JSON.stringify(b[k]));

/** "Allow adopting this device", and the mark a device keeps after it left a cluster. */
export function allowAdoption(clusterDir: string, allowed: boolean): void {
  mkdirSync(clusterDir, { recursive: true, mode: 0o700 });
  writePrivate(adoptablePath(clusterDir), JSON.stringify({ allowed }));
}
