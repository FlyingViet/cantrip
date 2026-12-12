import { describe, expect, it } from "vitest";
import { automatedNoticePreview, parseAutomatedNotice } from "../src/gateway/ui/transcript/automatedNoticeLogic";
import { queueItemSummary } from "../src/gateway/ui/activity/activityLogic";

const WAIT_PROMPT = `(Automated: your wait “Waits for nightly build to finish” ended: process 77469 exited with status 0 after 23 min.)

Its last output (/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log):
\`\`\`
1390.83 real   4544.44 user   1168.60 sys
     17215143936 maximum resident set size
\`\`\`

Do the step it was waiting for now, or say why not.`;

describe("automatedNoticeLogic", () => {
  it("parses wait wake-up exit 0 with duration, logPath, and intact rawText", () => {
    const parsed = parseAutomatedNotice(WAIT_PROMPT);
    expect(parsed).not.toBeNull();
    expect(parsed?.kind).toBe("wait");
    expect(parsed?.title).toBe("Waits for nightly build to finish");
    expect(parsed?.summary).toBe("Automated follow-up ran after wait: Waits for nightly build to finish");
    expect(parsed?.statusChip).toBe("exit 0");
    expect(parsed?.durationChip).toBe("23 min");
    expect(parsed?.tone).toBe("success");
    expect(parsed?.logPath).toBe("/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log");
    expect(parsed?.rawText).toBe(WAIT_PROMPT);
    expect(automatedNoticePreview(WAIT_PROMPT)).toBe(
      "Automated follow-up after wait: Waits for nightly build to finish (exit 0, 23 min)",
    );
  });

  it("parses non-zero exit, nested-paren deadline timeout, killed wait, scheduled step, and generic automated", () => {
    const failed = parseAutomatedNotice(
      '(Automated: your wait "Build archive" ended: process 42 exited with status 1 after 45 s.)\n\n(This notice replaces 2 earlier ones from waits with the same title that ended while you worked: a; b.)',
    );
    expect(failed?.tone).toBe("warning");
    expect(failed?.statusChip).toBe("Failed · exit 1");
    expect(failed?.durationChip).toBe("45 s");
    expect(failed?.earlierChip).toBe("+2 earlier");

    const timeout = parseAutomatedNotice(
      "(Automated: your wait “CI deploy (prod)” ended: it was still waiting at its deadline (14:30), so Cantrip stopped it.)",
    );
    expect(timeout?.title).toBe("CI deploy (prod)");
    expect(timeout?.tone).toBe("warning");
    expect(timeout?.statusChip).toBe("Timed out");

    const stopped = parseAutomatedNotice(
      "(Automated: your wait “Benchmark” ended: process 14125 ended without an exit status (it was stopped or killed) after about 8 min.)",
    );
    expect(stopped?.tone).toBe("warning");
    expect(stopped?.statusChip).toBe("Stopped");
    expect(stopped?.durationChip).toBe("8 min");

    const lateStep = parseAutomatedNotice(
      "(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\n(Delivered late: Cantrip wasn't running at 19:00.)",
    );
    expect(lateStep?.kind).toBe("scheduledStep");
    expect(lateStep?.tone).toBe("warning");
    expect(lateStep?.statusChip).toBe("Late · 19:00");

    const generic = parseAutomatedNotice("(Automated: Cantrip v2 is live.) Run the proofs.");
    expect(generic?.kind).toBe("automated");
    expect(generic?.summary).toBe("Automated follow-up: Cantrip v2 is live");
  });

  it("ignores normal user messages and prefers structured additive metadata when provided", () => {
    expect(parseAutomatedNotice("Can we shrink (Automated: your wait “x” ended: process 1 exited with status 0)?")).toBeNull();
    expect(parseAutomatedNotice("(Automated: missing close")).toBeNull();

    const fromMeta = parseAutomatedNotice(WAIT_PROMPT, {
      kind: "wait",
      title: "Custom Wait Title",
      exitCode: 0,
      duration: "23 min",
    });
    expect(fromMeta?.title).toBe("Custom Wait Title");
    expect(fromMeta?.rawText).toBe(WAIT_PROMPT);
  });

  it("keeps queueItemSummary clean for wait prompts without waitNoticeTitle", () => {
    const summary = queueItemSummary({ id: "q-wait", text: WAIT_PROMPT });
    expect(summary.isWaitNotice).toBe(true);
    expect(summary.title).toBe("Waits for nightly build to finish");
    expect(summary.excerpt).toContain("exited with status 0");
    expect(summary.excerpt).not.toContain("Its last output");
  });
});
