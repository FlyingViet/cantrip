// The value text a signature covers and a member applies: the same on both hosts.

/** JSON with sorted keys, so both hosts sign and hash the same bytes. */
export function sortedJSON(value: unknown): string {
  return JSON.stringify(value, (_k, v) => (v && typeof v === "object" && !Array.isArray(v) ? Object.fromEntries(Object.entries(v as Record<string, unknown>).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))) : v));
}

export function valueText(value: unknown): string {
  if (typeof value === "boolean") return `b:${value}`;
  if (typeof value === "number") return Number.isInteger(value) ? `i:${value}` : `d:${value}`;
  if (typeof value === "string") return `s:${value}`;
  return `j:${sortedJSON(value)}`;
}

export function parseValue(text: string): unknown {
  const rest = text.slice(2);
  if (text[1] !== ":") return undefined;
  switch (text[0]) {
    case "b": return rest === "true" ? true : rest === "false" ? false : undefined;
    case "i": return /^-?\d+$/.test(rest) ? Number(rest) : undefined;
    case "d": return rest !== "" && Number.isFinite(Number(rest)) ? Number(rest) : undefined;
    case "s": return rest;
    case "j":
      try {
        return JSON.parse(rest);
      } catch {
        return undefined;
      }
    default: return undefined;
  }
}
