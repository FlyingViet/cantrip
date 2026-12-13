export function formatEfficiencyPercent(value?: number | null): string | null {
  if (value === null || value === undefined) return null;
  return `${(value * 100).toFixed(1)}%`;
}

export function formatEfficiencyDuration(ms?: number | null): string | null {
  if (ms === null || ms === undefined) return null;
  if (ms >= 60_000) return `${(ms / 60_000).toFixed(1)}m`;
  if (ms >= 1_000) return `${(ms / 1_000).toFixed(1)}s`;
  return `${ms}ms`;
}

export function formatEfficiencyUSD(value?: number | null): string | null {
  if (value === null || value === undefined) return null;
  return value < 0.1 ? `$${value.toFixed(3)}` : `$${value.toFixed(2)}`;
}

export function formatEfficiencyTokens(input?: number | null, output?: number | null): string {
  if ((input === null || input === undefined) && (output === null || output === undefined)) {
    return "Not recorded";
  }
  const compact = (n: number) =>
    n >= 1_000_000 ? `${(n / 1_000_000).toFixed(2)}M` : n >= 1_000 ? `${(n / 1_000).toFixed(1)}k` : String(n);
  return `${compact(input ?? 0)} in / ${compact(output ?? 0)} out`;
}
