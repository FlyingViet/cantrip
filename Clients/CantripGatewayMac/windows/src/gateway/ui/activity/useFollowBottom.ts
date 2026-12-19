// Keeps a scroll area pinned to its newest content (decisions live in ./scrollFollow).
import type { RefObject } from "preact";
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import {
  distanceFromBottom,
  initialFollowState,
  onContentGrew,
  onJumpToLatest,
  onUserScroll,
  showsJumpButton,
  type FollowState,
} from "./scrollFollow";

export interface FollowBottom {
  /** Attach to the scroll container's onScroll. */
  onScroll: () => void;
  /** Show the "Jump to latest" button. */
  showJump: boolean;
  /** Scroll to the newest content and follow it again. */
  jumpToLatest: () => void;
}

/**
 * `contentKey` changes when new content arrives (step count, last step's revision): the area scrolls to the
 * bottom if it is following. `resetKey` changes when a different list is shown (another turn): it reopens at
 * the bottom and follows again, as on mount.
 */
export function useFollowBottom(ref: RefObject<HTMLElement | null>, contentKey: string, resetKey: string): FollowBottom {
  const state = useRef<FollowState>(initialFollowState());
  const ignoreNextScroll = useRef(false);
  const [showJump, setShowJump] = useState(false);

  function apply(next: FollowState): void {
    state.current = next;
    setShowJump(showsJumpButton(next));
  }

  function scrollToBottom(): void {
    const el = ref.current;
    if (!el) return;
    const before = el.scrollTop;
    el.scrollTop = el.scrollHeight;
    // Our own assignment fires one scroll event; it must not read as the user scrolling.
    if (el.scrollTop !== before) ignoreNextScroll.current = true;
  }

  useLayoutEffect(() => {
    apply(initialFollowState());
    scrollToBottom();
  }, [resetKey]);

  useLayoutEffect(() => {
    const result = onContentGrew(state.current);
    apply(result.state);
    if (result.scrollToBottom) scrollToBottom();
  }, [contentKey]);

  return {
    showJump,
    onScroll() {
      const el = ref.current;
      if (!el) return;
      if (ignoreNextScroll.current) {
        ignoreNextScroll.current = false;
        return;
      }
      const next = onUserScroll(state.current, distanceFromBottom(el));
      if (next.following !== state.current.following) apply(next);
    },
    jumpToLatest() {
      const result = onJumpToLatest(state.current);
      apply(result.state);
      scrollToBottom();
    },
  };
}
