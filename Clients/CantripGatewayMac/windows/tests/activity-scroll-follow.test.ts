import { describe, expect, it } from "vitest";
import {
  distanceFromBottom,
  FOLLOW_THRESHOLD_PX,
  initialFollowState,
  onContentGrew,
  onJumpToLatest,
  onUserScroll,
  showsJumpButton,
} from "../src/gateway/ui/activity/scrollFollow";

describe("Activity scroll follow (open at the newest step)", () => {
  it("opens following the bottom with no Jump to latest button", () => {
    const state = initialFollowState();
    expect(state).toEqual({ following: true });
    expect(showsJumpButton(state)).toBe(false);
  });

  it("keeps scrolling to the bottom as steps stream in while following", () => {
    let state = initialFollowState();
    for (let i = 0; i < 3; i++) {
      const grew = onContentGrew(state);
      expect(grew.scrollToBottom).toBe(true);
      state = grew.state;
    }
    // Small jitter near the bottom (within the threshold) keeps following.
    state = onUserScroll(state, FOLLOW_THRESHOLD_PX);
    expect(state.following).toBe(true);
    expect(onContentGrew(state).scrollToBottom).toBe(true);
  });

  it("stops following when the user scrolls up past the threshold and shows Jump to latest", () => {
    const state = onUserScroll(initialFollowState(), FOLLOW_THRESHOLD_PX + 1);
    expect(state.following).toBe(false);
    expect(showsJumpButton(state)).toBe(true);
    const grew = onContentGrew(state);
    expect(grew.scrollToBottom).toBe(false);
    expect(grew.state.following).toBe(false);
  });

  it("Jump to latest scrolls to the bottom and re-pins", () => {
    const scrolledUp = onUserScroll(initialFollowState(), 400);
    const jumped = onJumpToLatest(scrolledUp);
    expect(jumped.scrollToBottom).toBe(true);
    expect(jumped.state.following).toBe(true);
    expect(showsJumpButton(jumped.state)).toBe(false);
    expect(onContentGrew(jumped.state).scrollToBottom).toBe(true);
  });

  it("scrolling back near the bottom re-pins", () => {
    const scrolledUp = onUserScroll(initialFollowState(), 300);
    expect(scrolledUp.following).toBe(false);
    const back = onUserScroll(scrolledUp, 12);
    expect(back.following).toBe(true);
    expect(showsJumpButton(back)).toBe(false);
    expect(onContentGrew(back).scrollToBottom).toBe(true);
  });

  it("measures the distance from the bottom of a scroll area", () => {
    expect(distanceFromBottom({ scrollHeight: 1000, scrollTop: 600, clientHeight: 400 })).toBe(0);
    expect(distanceFromBottom({ scrollHeight: 1000, scrollTop: 500, clientHeight: 400 })).toBe(100);
    expect(distanceFromBottom({ scrollHeight: 300, scrollTop: 0, clientHeight: 400 })).toBe(0);
  });
});
