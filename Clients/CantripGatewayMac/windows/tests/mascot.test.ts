import { describe, expect, it } from "vitest";
import {
  DEFAULT_OUTFIT, MASCOT_NAME_KEY, MASCOT_NAME_MAX_LENGTH, MASCOT_OUTFIT_KEY, MOODS, OUTFITS, currentActivity, displayName,
  drawMascot, isBusy, isLookup, isOutfitID, moodAccessibilityStatus, moodTitle, openness, outfitFor, resolveMood, spriteFrameForMood,
  type MascotActivity, type TranscriptMessage,
} from "../src/gateway/ui/pip/mascot";
import { drawDynamicHostMascot, LUMA_PALETTE } from "../src/gateway/ui/pip/dynamicMascot";
import { drawPrivateMascot } from "../src/gateway/ui/pip/privateMascot";

// Mirrors Hermes/Tests/CantripMascotTests.swift.
describe("Pip mood", () => {
  const mood = ({ connected = true, working = false, listening = false, speaking = false, input = false } = {}) =>
    resolveMood({ isConnected: connected, isWorking: working, isListening: listening, isSpeaking: speaking, needsInput: input });

  it("prioritizes disconnected, then what needs the user", () => {
    expect(mood()).toBe("idle");
    expect(mood({ working: true })).toBe("thinking");
    expect(mood({ working: true, speaking: true })).toBe("speaking");
    expect(mood({ working: true, listening: true, speaking: true })).toBe("listening");
    expect(mood({ working: true, listening: true, input: true })).toBe("curious");
    expect(mood({ connected: false, working: true, input: true })).toBe("sleeping");
  });

  it("shows what a live run is doing, not a stale problem", () => {
    for (const activity of ["thinking", "searching", "working", "writing"] as MascotActivity[]) {
      const busy = resolveMood({
        isConnected: true, isWorking: true, activity, isListening: false, isSpeaking: false, needsInput: false, hasProblem: true,
      });
      expect(busy).toBe(activity);
      expect(isBusy(busy)).toBe(true);
    }
    expect(resolveMood({
      isConnected: true, isWorking: false, activity: "writing", isListening: false, isSpeaking: false, needsInput: false, hasProblem: true,
    })).toBe("concerned");
    expect(isBusy("concerned")).toBe(false);
  });

  it("announces only the states the composer does not", () => {
    expect(moodAccessibilityStatus("thinking")).toBeNull();
    expect(moodAccessibilityStatus("writing")).toBeNull();
    expect(moodAccessibilityStatus("curious")).toBe("Waiting for your answer");
    expect(moodAccessibilityStatus("concerned")).toBe("Something went wrong");
    expect(moodAccessibilityStatus("idle")).toBeNull();
    expect(moodAccessibilityStatus("listening")).toBe("Listening");
    expect(moodAccessibilityStatus("speaking")).toBe("Speaking");
  });

  it("gives every mood a distinct title", () => {
    expect(MOODS).toHaveLength(10);
    expect(new Set(MOODS.map(moodTitle)).size).toBe(MOODS.length);
    expect(moodTitle("idle")).toBe("Resting");
    expect(moodTitle("sleeping")).toBe("Asleep");
  });
});

describe("Pip activity", () => {
  const reply = ({ text = "", tools = [] as [string, string][], role = "assistant" } = {}): TranscriptMessage[] => [
    { role: "user", text: "Go", activities: [] },
    { role, text, activities: tools.map(([name, state]) => ({ title: name, toolName: name, state })) },
  ];

  it("follows the live run", () => {
    expect(currentActivity("Preparing context...", reply())).toBe("thinking");
    expect(currentActivity(null, reply())).toBe("thinking");
    expect(currentActivity(undefined, reply())).toBe("thinking");
    expect(currentActivity("Search", reply({ tools: [["grep", "running"]] }))).toBe("searching");
    expect(currentActivity("Fetch", reply({ tools: [["web_fetch", "running"]] }))).toBe("searching");
    expect(currentActivity("Read", reply({ tools: [["github-mcp-server-get_file_contents", "running"]] }))).toBe("searching");
    expect(currentActivity("Build", reply({ tools: [["grep", "succeeded"], ["bash", "running"]] }))).toBe("working");
    expect(currentActivity("Edit", reply({ text: "Fixing it.", tools: [["edit", "running"]] }))).toBe("working");
    expect(currentActivity(null, reply({ text: "Here's what changed", tools: [["bash", "succeeded"]] }))).toBe("writing");
    expect(currentActivity("Thinking…", reply({ text: "First pass done." }))).toBe("thinking");
    expect(currentActivity(null, reply({ text: "Hi", role: "user" }))).toBe("thinking");
  });

  it("treats whitespace status as quiet and skips handoff result cards", () => {
    expect(currentActivity("  \n", reply({ text: "Streaming" }))).toBe("writing");
    const transcript = [...reply({ text: "Streaming" }), { role: "handoff", text: "Done in tab", activities: [] }];
    expect(currentActivity(null, transcript)).toBe("writing");
    expect(currentActivity(null, [])).toBe("thinking");
  });

  it("counts live subagents as working", () => {
    const withAgents = (status: string): TranscriptMessage[] => [{ role: "assistant", text: "", activities: [], subagents: [{ status }] }];
    expect(currentActivity("Waiting", withAgents("running"))).toBe("working");
    expect(currentActivity("Waiting", withAgents("queued"))).toBe("working");
    expect(currentActivity("Waiting", withAgents("completed"))).toBe("thinking");
  });

  it("knows lookup tools", () => {
    expect(isLookup("WebSearch")).toBe(true);
    expect(isLookup("view")).toBe(true);
    expect(isLookup("create")).toBe(false);
    expect(isLookup("read_bash")).toBe(false);
  });
});

describe("Pip blink", () => {
  it("is brief, and the still pose has open eyes", () => {
    expect(openness(1)).toBe(1);
    expect(openness(4.3 - 1.1 + 0.08)).toBeLessThan(0.1);
    let closed = 0;
    let total = 0;
    for (let index = 0; index < 4300; index++) {
      total++;
      if (openness(index * 0.01) < 1) closed++;
    }
    expect(closed / total).toBeLessThan(0.06);
  });
});

describe("Pip outfits and name", () => {
  it("keeps stable stored values and defaults to Starry Plush", () => {
    expect(OUTFITS.map((outfit) => outfit.id)).toEqual(["starryPlush", "dinoHoodie", "pandaKitty"]);
    expect(MASCOT_OUTFIT_KEY).toBe("cantrip.mascot.outfit");
    expect(MASCOT_NAME_KEY).toBe("cantrip.mascot.name");
    expect(isOutfitID("unknownOutfit")).toBe(false);
    expect(outfitFor("unknownOutfit").id).toBe(DEFAULT_OUTFIT);
    expect(DEFAULT_OUTFIT).toBe("starryPlush");
    expect(outfitFor("dinoHoodie").title).toBe("Dino Hoodie");
    expect(outfitFor("pandaKitty").title).toBe("Panda Kitty");
    expect(OUTFITS.filter((outfit) => outfit.isCat).map((outfit) => outfit.id)).toEqual(["pandaKitty"]);
  });

  it("defaults to Pip and sanitizes the name", () => {
    expect(displayName("")).toBe("Pip");
    expect(displayName(null)).toBe("Pip");
    expect(displayName("   \n ")).toBe("Pip");
    expect(displayName("  Mochi \n")).toBe("Mochi");
    expect(displayName("Sir\nPip")).toBe("Sir Pip");
    expect(displayName("a".repeat(40))).toHaveLength(MASCOT_NAME_MAX_LENGTH);
    expect(displayName("👩‍👩‍👧".repeat(25))).toBe("👩‍👩‍👧".repeat(20));
  });
});

describe("Pip multi-state sprite selection", () => {
  it("maps every mood and blink window to the matching 6-state frame", () => {
    const mk = (tag: string) => ({ tag } as unknown as ImageBitmap);
    const frames = {
      idle: mk("idle"),
      blink: mk("blink"),
      listening: mk("listening"),
      thinking: mk("thinking"),
      speaking: mk("speaking"),
      sleeping: mk("sleeping"),
    };
    const fallback = mk("fallback");

    expect(spriteFrameForMood("idle", 1.0, frames, fallback)).toBe(frames.idle);
    expect(spriteFrameForMood("idle", 4.5, frames, fallback)).toBe(frames.blink);
    expect(spriteFrameForMood("listening", 4.5, frames, fallback)).toBe(frames.listening);
    expect(spriteFrameForMood("speaking", 4.5, frames, fallback)).toBe(frames.speaking);
    expect(spriteFrameForMood("sleeping", 1.0, frames, fallback)).toBe(frames.sleeping);
    for (const busy of ["thinking", "searching", "working", "writing"] as const) {
      expect(spriteFrameForMood(busy, 1.0, frames, fallback)).toBe(frames.thinking);
    }
    expect(spriteFrameForMood("sleeping", 1.0, { idle: frames.idle, blink: frames.blink }, fallback)).toBe(frames.blink);
    expect(spriteFrameForMood("idle", 1.0, null, fallback)).toBe(fallback);
  });
});

describe("Transparent thinking mascot mode (background: false)", () => {
  const makeMockCtx = () => {
    const ops: string[] = [];
    const gradient = { addColorStop: () => {} };
    const ctx = {
      canvas: { width: 44, height: 44 },
      save: () => ops.push("save"),
      restore: () => ops.push("restore"),
      beginPath: () => ops.push("beginPath"),
      closePath: () => ops.push("closePath"),
      arc: (...args: number[]) => ops.push(`arc:${args.slice(0, 3).map((v) => v.toFixed(2)).join(",")}`),
      clip: () => ops.push("clip"),
      fill: () => ops.push("fill"),
      stroke: () => ops.push("stroke"),
      translate: () => {},
      rotate: () => {},
      scale: () => {},
      moveTo: () => {},
      lineTo: () => {},
      quadraticCurveTo: () => {},
      bezierCurveTo: () => {},
      ellipse: () => ops.push("ellipse"),
      drawImage: () => ops.push("drawImage"),
      createRadialGradient: () => gradient,
      createLinearGradient: () => gradient,
      getTransform: () => ({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0 }),
      setTransform: () => {},
      measureText: () => ({ actualBoundingBoxAscent: 50, actualBoundingBoxDescent: 10, actualBoundingBoxLeft: 20, actualBoundingBoxRight: 20 }),
      fillText: () => {},
    } as unknown as CanvasRenderingContext2D;
    return { ctx, ops };
  };

  it("omits circular background clip and backdrop fill for dynamic host mascots when background is false", () => {
    const withBg = makeMockCtx();
    const withoutBg = makeMockCtx();
    const pack = {
      id: "luma", title: "Luma", summary: "Luma", kind: "vector", builtIn: true, revision: "r1",
      aspectMode: "fullscreen", sparkX: 0.5, sparkY: 0.25, palette: LUMA_PALETTE,
      vectorSpec: { archetype: "spiritFox", earStyle: "tallFox", eyeStyle: "luminous", tailStyle: "waveFox", markStyle: "diamondRune", accessory: "none" },
      availableStates: ["idle", "thinking"],
    };
    drawDynamicHostMascot(withBg.ctx, pack, { mood: "thinking", size: 44, time: 1, reduceMotion: true, celebration: null, background: true });
    drawDynamicHostMascot(withoutBg.ctx, pack, { mood: "thinking", size: 44, time: 1, reduceMotion: true, celebration: null, background: false });
    expect(withBg.ops).toContain("clip");
    expect(withBg.ops).toContain("arc:22.00,22.00,22.00");
    expect(withoutBg.ops).not.toContain("clip");
    expect(withoutBg.ops).not.toContain("arc:22.00,22.00,22.00");
    expect(withoutBg.ops).toContain("fill");
  });

  it("omits circular background fill and clip for private mascots when background is false", () => {
    const withBg = makeMockCtx();
    const withoutBg = makeMockCtx();
    const fakeImg = {} as CanvasImageSource;
    const pack = { revision: "a".repeat(64), sparkX: 0.8, sparkY: 0.2, portrait: fakeImg, blink: fakeImg, dispose: () => {} };
    drawPrivateMascot(withBg.ctx, pack, { mood: "thinking", size: 44, time: 1, reduceMotion: true, celebration: null, dark: true, background: true });
    drawPrivateMascot(withoutBg.ctx, pack, { mood: "thinking", size: 44, time: 1, reduceMotion: true, celebration: null, dark: true, background: false });
    expect(withBg.ops).toContain("clip");
    expect(withBg.ops).toContain("arc:0.50,0.50,0.50");
    expect(withoutBg.ops).not.toContain("clip");
    expect(withoutBg.ops).not.toContain("arc:0.50,0.50,0.50");
    expect(withoutBg.ops).toContain("drawImage");
  });

  it("omits circular clip and white hairline rim for plush outfits when background is false", () => {
    const origPath2D = globalThis.Path2D;
    const origDocument = globalThis.document;
    class StubPath2D {
      moveTo() {}
      lineTo() {}
      closePath() {}
      ellipse() {}
    }
    (globalThis as unknown as { Path2D: unknown }).Path2D = StubPath2D;
    (globalThis as unknown as { document: unknown }).document = {
      createElement: () => ({
        width: 44,
        height: 44,
        getContext: () => ({
          ...makeMockCtx().ctx,
          reset: () => {},
        }),
      }),
    };
    try {
      const withBg = makeMockCtx();
      const withoutBg = makeMockCtx();
      drawMascot(withBg.ctx, { mood: "thinking", outfit: "starryPlush", size: 44, time: 1, reduceMotion: true, background: true });
      drawMascot(withoutBg.ctx, { mood: "thinking", outfit: "starryPlush", size: 44, time: 1, reduceMotion: true, background: false });
      expect(withBg.ops).toContain("arc:22.00,22.00,22.00");
      expect(withBg.ops).toContain("arc:22.00,22.00,21.50");
      expect(withoutBg.ops).not.toContain("arc:22.00,22.00,22.00");
      expect(withoutBg.ops).not.toContain("arc:22.00,22.00,21.50");
    } finally {
      (globalThis as unknown as { Path2D: unknown }).Path2D = origPath2D;
      (globalThis as unknown as { document: unknown }).document = origDocument;
    }
  });
});

