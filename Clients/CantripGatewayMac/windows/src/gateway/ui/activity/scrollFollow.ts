// Pure "follow the newest step" decisions for the Activity inspector's scroll area (no DOM, unit-tested).
// The view opens at the bottom, stays pinned while a turn streams, stops following once the user scrolls
// more than FOLLOW_THRESHOLD_PX away from the bottom, and re-pins on "Jump to latest" or a scroll back down.

export const FOLLOW_THRESHOLD_PX = 48;

export type FollowState = { following: boolean };

export function initialFollowState(): FollowState {
  return { following: true };
}

/** The user scrolled; following resumes only within FOLLOW_THRESHOLD_PX of the bottom. */
export function onUserScroll(_state: FollowState, distanceFromBottom: number): FollowState {
  return { following: distanceFromBottom <= FOLLOW_THRESHOLD_PX };
}

/** New steps or text arrived: scroll to the bottom only while following. */
export function onContentGrew(state: FollowState): { state: FollowState; scrollToBottom: boolean } {
  return { state, scrollToBottom: state.following };
}

/** "Jump to latest": scroll to the bottom and follow again. */
export function onJumpToLatest(_state: FollowState): { state: FollowState; scrollToBottom: true } {
  return { state: { following: true }, scrollToBottom: true };
}

export function showsJumpButton(state: FollowState): boolean {
  return !state.following;
}

/** Pixels between the bottom of the visible area and the bottom of the content (never negative). */
export function distanceFromBottom(metrics: { scrollHeight: number; scrollTop: number; clientHeight: number }): number {
  return Math.max(0, metrics.scrollHeight - metrics.scrollTop - metrics.clientHeight);
}
