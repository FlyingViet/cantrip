import { describe, expect, it } from "vitest";
import { encodeQR, qrSvgPath } from "../src/gateway/ui/settings/qr";

describe("QR code encoder for pairing links", () => {
  it("encodes short and realistic cantripagent://pair links with valid finder patterns and SVG quiet zone", () => {
    const shortQR = encodeQR("hello");
    expect(shortQR.version).toBe(1);
    expect(shortQR.size).toBe(21);
    expect(shortQR.modules).toHaveLength(21 * 21);

    const link = `cantripagent://pair?v=1&name=Desktop+PC&token=${"A".repeat(43)}&url=https%3A%2F%2Fmy-pc.tailnet.ts.net&direct=203.0.113.50%3A8766`;
    const pairQR = encodeQR(link);
    expect(pairQR.version).toBeGreaterThanOrEqual(6);
    expect(pairQR.size).toBe(pairQR.version * 4 + 17);

    const at = (r: number, c: number) => pairQR.modules[r * pairQR.size + c];
    // Top-left 7x7 finder outer border and 3x3 dark core
    expect(at(0, 0)).toBe(true);
    expect(at(1, 1)).toBe(false);
    expect(at(3, 3)).toBe(true);
    expect(at(7, 7)).toBe(false);
    // Top-right and bottom-left finder centers
    expect(at(3, pairQR.size - 4)).toBe(true);
    expect(at(pairQR.size - 4, 3)).toBe(true);
    // Fixed dark module at (size - 8, 8)
    expect(at(pairQR.size - 8, 8)).toBe(true);

    const svg = qrSvgPath(pairQR, 4);
    expect(svg.viewBoxSize).toBe(pairQR.size + 8);
    expect(svg.path).toContain("M4,4h1v1h-1z");
  });
});
