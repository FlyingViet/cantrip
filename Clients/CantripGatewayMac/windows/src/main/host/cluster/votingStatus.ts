// What people read about the voters. Loaded on a single device too, so it needs nothing of the cluster's code.

/** How the voters are, for the app and for `cantrip cluster`, which runs in a process of its own. */
export interface VotingStatus {
  voters: string[];
  ready: string[];
  replicated: boolean;
  leads: boolean;
  problem: string;
}
/** Everything is there: losing one more voter does no harm. */
export const isWhole = (s: VotingStatus): boolean => s.replicated && s.leads && s.ready.length === s.voters.length;
export function votingLine(s: VotingStatus): string {
  if (!s.replicated) return s.problem || "getting ready";
  const count = `${s.ready.length} of ${s.voters.length} voters`;
  if (!s.leads) return `${count} · nothing can change until a majority is back`;
  return isWhole(s) ? count : `degraded, ${count} · missing ${s.voters.filter((v) => !s.ready.includes(v)).join(", ")}`;
}
