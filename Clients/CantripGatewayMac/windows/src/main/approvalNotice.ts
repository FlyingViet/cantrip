/** What the page may show for a card that waits for approval: the text, and the card a click opens. */
export interface ApprovalNotice { id: string; title: string; body: string }

/** Checks the page's request; anything else shows nothing. */
export function approvalNotice(input: unknown): ApprovalNotice | null {
  if (!input || typeof input !== "object") return null;
  const { id, title, body } = input as Record<string, unknown>;
  if (typeof id !== "string" || !/^[\w-]{1,80}$/.test(id) || typeof title !== "string" || !title.trim()) return null;
  return { id, title: title.slice(0, 100), body: typeof body === "string" ? body.slice(0, 240) : "" };
}
