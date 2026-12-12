import { describe, expect, it } from "vitest";
import {
  formatEfficiencyDuration,
  formatEfficiencyPercent,
  formatEfficiencyTokens,
} from "../src/gateway/state/efficiencyFormat";

describe("EfficiencySheet formatting helpers", () => {
  it("never fabricates zeros for missing telemetry values", () => {
    expect(formatEfficiencyPercent(null)).toBeNull();
    expect(formatEfficiencyPercent(undefined)).toBeNull();
    expect(formatEfficiencyDuration(null)).toBeNull();
    expect(formatEfficiencyTokens(null, null)).toBe("Not recorded");
  });

  it("formats real percentages, durations, and compact token counts accurately", () => {
    expect(formatEfficiencyPercent(0.824)).toBe("82.4%");
    expect(formatEfficiencyDuration(450)).toBe("450ms");
    expect(formatEfficiencyDuration(4_200)).toBe("4.2s");
    expect(formatEfficiencyDuration(90_000)).toBe("1.5m");
    expect(formatEfficiencyTokens(15_400, 2_100)).toBe("15.4k in / 2.1k out");
    expect(formatEfficiencyTokens(1_500_000, 120_000)).toBe("1.50M in / 120.0k out");
  });
});
