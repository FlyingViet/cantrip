// Quote-reply helpers (CantripMessageReply.swift): excerpt formatting, selection capture, and wire payload.
import type { RemoteMessage, SendMessageReplyRef } from "../api/types";
import { plainMentions } from "./tabMentions";

export interface ReplyDraft {
  messageID: string;
  excerpt: string;
  author?: string;
  sourceSessionID?: string;
  quote?: string;
}

export const REPLY_EXCERPT_LIMIT = 200;
export const REPLY_QUOTE_LIMIT = 1200;

export function replyExcerpt(text: string, maxChars = REPLY_EXCERPT_LIMIT): string {
  const cleaned = plainMentions(text)
    .replace(/!\[([^\]\r\n]*)\]\([^)\r\n]+\)/g, "[Image: $1]")
    .replace(/```/g, "")
    .replace(/\s+/g, " ")
    .trim();
  if (cleaned.length <= maxChars) return cleaned;
  return `${cleaned.slice(0, Math.max(1, maxChars - 1)).trim()}…`;
}

export function sanitizeQuote(raw: string | null | undefined): string | undefined {
  if (!raw) return undefined;
  const trimmed = raw.replace(/\r\n/g, "\n").trim();
  if (!trimmed) return undefined;
  if (trimmed.length <= REPLY_QUOTE_LIMIT) return trimmed;
  return `${trimmed.slice(0, REPLY_QUOTE_LIMIT - 1).trim()}…`;
}

/** Captures the user's highlighted text inside `container`, when non-empty. */
export function selectedQuoteInElement(container: HTMLElement | null): string | undefined {
  if (!container || typeof window === "undefined") return undefined;
  const selection = window.getSelection();
  if (!selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
  const range = selection.getRangeAt(0);
  if (!container.contains(range.commonAncestorContainer)) return undefined;
  return sanitizeQuote(selection.toString());
}

export function makeReplyDraft(
  message: Pick<RemoteMessage, "id" | "text" | "displayText" | "author">,
  options: { defaultAuthor?: string; sourceSessionID?: string; quote?: string } = {},
): ReplyDraft {
  const quote = sanitizeQuote(options.quote);
  const raw = quote ?? message.displayText ?? message.text ?? "";
  const excerpt = replyExcerpt(raw) || "Previous response";
  const author = (message.author?.trim() || options.defaultAuthor?.trim()) || undefined;
  return {
    messageID: message.id,
    excerpt,
    author,
    sourceSessionID: options.sourceSessionID,
    quote,
  };
}

export function toReplyWirePayload(draft: ReplyDraft): SendMessageReplyRef {
  const payload: SendMessageReplyRef = { messageID: draft.messageID };
  if (draft.quote) payload.quote = draft.quote;
  if (draft.sourceSessionID) payload.sourceSessionID = draft.sourceSessionID;
  return payload;
}
