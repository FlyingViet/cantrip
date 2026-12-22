// Local adoption on the Windows host (design sections 10.2 and 19.4): the *Ready to adopt* screen of a new
// device, the main device's Find and Adopt, and what an owner's iPhone may do from anywhere. Nothing runs between two requests except an open screen.
// Mirrors AdoptionScreen.swift and ClusterAdoptionHost.swift.
import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { version } from "node:os";
import { ADOPTION_SERVICE, AdoptableDevice, AdoptionByMain, adoptionError, newOffer, type AdoptionOffer } from "./adoption";
import { AdoptionLink, bonjour, findDevices, isDirect, localAddresses, type Browse, type FoundDevice, type Interfaces } from "./adoptionNetwork";
import { addAdoption, adoptablePath, adoptionAllowed, adoptionSection, type AdoptionView } from "./adoptionPage";
import { BUNDLE_LABELS, MCP_KEY, POLICY_KEY, SKILLS_KEY } from "./bundles";
import { checkAttestation, PhoneChallenges, phoneCodeText, phoneEnrollText, readAttestation, sealCode } from "./appAttest";
import { b64, hashHex, sign, verify, type DeviceKeyPair } from "./crypto";
import { SIGNED_REASON, type Json, type ShareItem } from "./devicesPage";
import { ClusterError } from "./errors";
import type { HostMember } from "./hostMember";
import { type ClusterKernel, plainName } from "./kernel";
import { sanitizeId, writePrivate } from "./member";
import { announce } from "./mdns";
import { approvalText, settingText, type JoinApproval, type Role } from "./protocol";
import { SCOPES } from "./scopes";
import { SettingsRefusal, SIGNED_LABELS, waitingMessage, type Approval } from "./settings";

/** What the window shows. The code is only here, in the window, and sealed for the owner's iPhone: not in the log, the settings API or an announcement. */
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
  /** Tests bring their own root. */
  attest?: typeof checkAttestation;
  notify?: (title: string, body: string) => void;
}

const MAXIMUM_LINKS = 4;
const MESSAGE_SECONDS = 10;
/** It never stays open unseen: this long after the owner last asked for it, it stops. */
export const OFFERS_FOR_MS = 15 * 60_000;

/** This PC offering itself: it listens on its Wi-Fi and Ethernet addresses until the window closes, the owner stops it or nobody came for 15 minutes. */
export class AdoptionScreen {
  state: ScreenState = { kind: "off" };
  /** Where it listens. */
  places: Array<{ host: string; port: number }> = [];
  /** The owner confirmed at this PC. A phone can start the offer, but doesn't put the code on this screen. */
  confirmedHere = false;
  /** The phone the code went to. */
  sentTo: string | null = null;
  private asked = 0;
  private stopped = 0;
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

  /** For the Devices page: "ready", "joining", or why it stopped a moment ago. */
  get offering(): string | null {
    if (this.state.kind === "failed") return this.d.now() - this.stopped < OFFERS_FOR_MS ? this.state.reason : null;
    if (this.state.kind === "joining") return "joining";
    return this.device ? "ready" : null;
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

  private check(): void {
    if (this.state.kind === "joining") throw adoptionError("busy");
    const reason = this.refusal();
    if (reason) throw new SettingsRefusal(409, reason);
  }

  async open(): Promise<void> {
    if (!this.device || !this.confirmedHere) {
      this.check();
      if (!this.d.showScreen) throw new SettingsRefusal(409, "Open Cantrip on this PC to show its code.");
      // Whoever reads the code can take this PC into their cluster, and any program running as the owner could press the button.
      await this.d.confirm("Show a code that lets another device adopt this PC");
    }
    await this.start(true);
  }

  /** The code for an iPhone that proved itself (`sendCode`), good for long enough to type it elsewhere. */
  async openForPhone(name: string): Promise<{ code: string; expiresAt: number }> {
    await this.start(false);
    if (!this.device) throw new SettingsRefusal(409, this.state.kind === "failed" ? this.state.reason : "This PC stopped offering itself. Try again.");
    this.device.renewIfUnder(120_000, this.d.now());
    this.sentTo = name;
    return { code: this.device.code, expiresAt: this.device.offer.expiresAt };
  }

  private async start(here: boolean): Promise<void> {
    this.check();
    this.asked = this.d.now();
    if (this.device) {
      if (here) this.confirmedHere = true;
      return this.show(this.device);
    }
    this.confirmedHere = here;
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
    this.timer = setInterval(() => this.tick(), 1000);
    this.timer.unref();
    this.show(device);
    this.d.log?.("cluster: showing Ready to adopt");
  }

  /** Every second while it offers itself. */
  tick(): void {
    const { device } = this;
    if (!device) return;
    if (!device.current && this.state.kind === "ready" && this.d.now() - this.asked >= OFFERS_FOR_MS) {
      this.d.log?.("cluster: stopped showing Ready to adopt after 15 minutes");
      this.stop({ kind: "off" });
      this.d.refresh();
    } else device.refresh(this.d.now());
  }

  private tell(state: ScreenState): void {
    this.state = state;
    if (this.confirmedHere) this.d.showScreen?.(state);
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
    [this.sentTo, this.stopped] = [null, this.d.now()];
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
  private readonly challenges = new PhoneChallenges();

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

  /** Null while there's nothing found or offered, so a single device's revision stays what it was. */
  stamp(): string | null {
    const parts = this.current().map((f) => f.id);
    const { offering, sentTo } = this.screen;
    if (offering) parts.push(`${offering}|${sentTo ?? ""}`);
    return parts.length ? hashHex(parts.join(",")) : null;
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
      found: devices, offering: this.screen.offering, sentTo: this.screen.sentTo,
    };
  }

  section(local: boolean): Json {
    return adoptionSection(this.view(local));
  }

  decorate(manifest: Json, local: boolean): Json {
    return addAdoption(manifest, this.view(local));
  }

  /** Null when it isn't an adoption action. */
  async perform(action: string, json: Json, code: Approval, local: boolean): Promise<Json | null> {
    const isAdopt = action.startsWith("cluster.adopt.");
    const m = this.d.member.membership();
    const enrollsFirst = action === "cluster.enroll" && !this.hasCluster && !m;
    const attests = action === "cluster.enroll" && json.attestation != null;
    if (!isAdopt && !enrollsFirst && !attests && action !== "cluster.challenge" && action !== "cluster.find" && action !== "cluster.look" && !action.startsWith("cluster.adoptable.")) return null;
    if (m) throw new SettingsRefusal(409, `Add devices on ${m.cluster?.coordinatorName ?? "the main device"}.`);
    // The next four are for a phone on any network: what it proves about itself counts, not where it is.
    if (action === "cluster.challenge") return { nonce: this.challenges.issue(this.d.now()), host: this.d.deviceKey().publicKey };
    if (action === "cluster.adoptable.stop") {
      if (this.screen.state.kind === "joining") throw adoptionError("busy");
      this.screen.close();
      this.d.log?.("cluster: stopped showing Ready to adopt");
      return { message: "This device no longer offers itself." };
    }
    if (action === "cluster.adoptable.code") return this.sendCode(json);
    if (attests) return this.enroll(json);
    if (action.startsWith("cluster.adoptable.")) {
      if (!local) throw new SettingsRefusal(403, `Do this on ${this.d.hostName()}.`);
      return this.offerSelf(action);
    }
    if (enrollsFirst) {
      this.notOffering();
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

  // ---- a phone that proves itself (design section 10.2, "Approving from anywhere") ----

  /** Founding a cluster would end an offer the owner is in the middle of. */
  private notOffering(): void {
    if (this.hasCluster || !["ready", "joining"].includes(this.screen.offering ?? "")) return;
    throw new SettingsRefusal(409, "This device is ready to be adopted by another one. Stop that first, then set up approving here.");
  }

  /** The challenge is used up first, whatever follows. A failed proof is refused, never treated as no proof. */
  private proven(json: Json, text: (host: string, nonce: string) => string): string {
    const given = readAttestation(json.attestation);
    if (!given) throw new SettingsRefusal(403, `Use Cantrip on your iPhone, or do this on ${this.d.hostName()}.`);
    const now = this.d.now();
    try {
      this.challenges.take(given.nonce, now);
      const statement = text(this.d.deviceKey().publicKey, given.nonce);
      (this.d.attest ?? checkAttestation)(given, statement, now);
      return statement;
    } catch (e) {
      this.d.log?.(`cluster: refused a phone (${e instanceof ClusterError ? e.code : "error"})`);
      throw e;
    }
  }

  private enroll(json: Json): Json {
    const who = json.approver as Record<string, unknown> | undefined;
    const { id, name, publicKey, signature } = who ?? {};
    if (typeof id !== "string" || typeof name !== "string" || typeof publicKey !== "string" || typeof signature !== "string") throw new SettingsRefusal(422, "Update Cantrip on this device to approve with it.");
    const text = this.proven(json, (host, nonce) => phoneEnrollText(host, nonce, { id, name, publicKey }));
    if (b64.dec(publicKey).length !== 65 || !verify(text, signature, publicKey)) throw new SettingsRefusal(403, "That request does not verify, so nothing changed.");
    this.notOffering();
    const { request, approves } = this.d.found().enrollAttested({ id, name, publicKey }, this.d.now(), (t) => sign(t, this.d.deviceKey().secretKey));
    if (!approves) return { message: waitingMessage(this.d.hostName(), request) };
    this.d.log?.(`cluster: ${request.id} may approve, the first phone here, confirmed by Apple`);
    this.d.notify?.(`${request.name} can approve now`, "It approves for your devices from anywhere. If that wasn't you, stop it in Settings › Devices.");
    return { message: `${request.name} can approve now.`, approves: true };
  }

  private async sendCode(json: Json): Promise<Json> {
    const name = typeof json.name === "string" ? json.name : "", key = typeof json.key === "string" ? json.key : "";
    const text = this.proven(json, (host, nonce) => phoneCodeText(host, nonce, name, key));
    if (b64.dec(key).length !== 65) throw new ClusterError("bad-key", "Malformed key.");
    const phone = plainName(name) || "an iPhone";
    const { code, expiresAt } = await this.screen.openForPhone(phone);
    const sealed = sealCode(code, expiresAt, text, key, (t) => sign(t, this.d.deviceKey().secretKey));
    this.d.log?.(`cluster: sent the adoption code to ${phone}`);
    this.d.notify?.(`Code sent to ${phone}`, "It lets another device on this network adopt this one. If that wasn't you, choose Stop Offering This Device in Settings › Devices.");
    return { sealed };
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
