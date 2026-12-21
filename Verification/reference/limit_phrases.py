"""Reference for backend limit-phrase classification (`UsageLimit`, `BackendFailoverClassifier`).

Written from the documented rules, not translated from the Swift: plain string scans and a
hand-rolled duration reader instead of regular expressions. The gate runs the real classifier
over Verification/fixtures/corpus/limit_phrases.json and requires both to agree on every row.

`classify` answers at the granularity the failover spec uses, for an agent turn that failed
while the Mac is online (`failClosed: true`):
  "nonFailover"  an explicit stay-put error (context full, user cancel, Cantrip's own refusal)
  "usageLimit"   the plan is used up for now
  "failover"     anything else: an outage, an unavailable model, or an unrecognised failure
"""

from __future__ import annotations

from typing import Optional

LIMIT_PHRASES = (
    "usage limit", "hit your limit", "session limit", "weekly limit", "5-hour limit",
    "five-hour limit", "monthly limit", "out of extra usage", "premium request",
    "hit a rate limit", "weekly rate limit", "user_weekly_rate_limited",
    "quota exceeded", "exceeded your quota", "exceeded your current quota", "insufficient_quota",
    "no quota", "resource_exhausted", "exhausted your capacity", "usage_limit_reached",
    "credit balance is too low",
)

# The phrase list as it stood before the "Individual quota reached" fix (db1a0ecf): no rule for
# quota wording that is not one fixed phrase. Used as the deliberately broken implementation.
FOREIGN_QUOTAS = ("disk quota", "storage quota", "file quota", "inode quota", "mailbox quota",
                  "memory quota", "edquot")
UPGRADE_OFFERS = ("upgrade your subscription", "upgrade your plan", "upgrade to increase")

STAY_PUT_PHRASES = (
    "context limit", "context_limit", "context length exceeded", "maximum context length",
    "prompt is too long", "input is too long", "too many tokens", "request too large",
    "cancelled by user", "stopped by user", "the request was cancelled", "the task was cancelled",
    "act on my behalf", "cantrip didn't check", "stop hook held", "private local",
    "no cloud fallback", "set to local only", "already has a running turn",
    "run history could not be saved", "could not prepare secure", "could not deliver",
    "tried to use a tool, which these calls don't allow",
    "tool loop exceeded", "token budget for the model's window",
    "messages must be", "unsupported message role", "this endpoint is tool-free",
)

UNITS = (("day", 86_400), ("hour", 3_600), ("minute", 60), ("second", 1))
COMPACT = (("d", 86_400), ("h", 3_600), ("m", 60), ("s", 1))


def _words(text: str):
    word = ""
    for ch in text:
        if ch.isalnum():
            word += ch
        else:
            if word:
                yield word
            word = ""
    if word:
        yield word


def _spelled(rest: str) -> float:
    words = list(_words(rest))
    total, i = 0.0, 0
    while i + 1 < len(words):
        try:
            value = float(words[i])
        except ValueError:
            break
        scale = next((s for name, s in UNITS if words[i + 1].startswith(name)), None)
        if scale is None:
            break
        total += value * scale
        i += 2
        if i < len(words) and words[i] == "and":
            i += 1
    return total


def _compact(rest: str) -> float:
    """"4h44m53s", "45m", "1d 2h": parts in day-hour-minute-second order, each optional."""
    total, i, n = 0.0, 0, len(rest)
    for letter, scale in COMPACT:
        j = i
        while j < n and rest[j].isspace():
            j += 1
        k = j
        while k < n and rest[k].isdigit():
            k += 1
        if letter == "s" and k < n and rest[k] == "." and k > j:
            f = k + 1
            while f < n and rest[f].isdigit():
                f += 1
            if f > k + 1:
                k = f
        if k == j:
            continue
        number = rest[j:k]
        m = k
        while m < n and rest[m].isspace():
            m += 1
        if m < n and rest[m] == letter and not (m + 1 < n and "a" <= rest[m + 1] <= "z"):
            total += float(number) * scale
            i = m + 1
    return total


def duration_after(anchors, lowered: str) -> Optional[float]:
    for anchor in anchors:
        at = lowered.find(anchor)
        if at < 0:
            continue
        rest = lowered[at + len(anchor):]
        seconds = _spelled(rest) or _compact(rest)
        if seconds > 0:
            return seconds
    return None


def _quota_said_reached(lowered: str) -> bool:
    at = 0
    while True:
        at = lowered.find("quota", at)
        if at < 0:
            return False
        before_ok = at == 0 or not (lowered[at - 1].isalnum() or lowered[at - 1] == "_")
        rest = lowered[at + 5:]
        stripped = rest.lstrip()
        if before_ok and stripped != rest:
            for filler in ("has been ", "was ", "is ", ""):
                if stripped.startswith(filler):
                    tail = stripped[len(filler):].lstrip() if filler else stripped
                    if filler and stripped[len(filler) - 1:len(filler)] != " ":
                        continue
                    if tail.startswith("reached") and not (
                            len(tail) > 7 and (tail[7].isalnum() or tail[7] == "_")):
                        return True
        at += 5


def says_quota_reached(lowered: str) -> bool:
    if "quota" not in lowered and "limit" not in lowered:
        return False
    if any(word in lowered for word in FOREIGN_QUOTAS):
        return False
    if "individual quota" in lowered or _quota_said_reached(lowered):
        return True
    if any(offer in lowered for offer in UPGRADE_OFFERS):
        return True
    return duration_after(("resets in ", "reset in "), lowered) is not None


MODEL_WORDS = ("fable", "mythos", "opus", "sonnet", "haiku", "gemini", "argon", "claude", "gpt", "codex", "o3", "o4")
LIMIT_QUALIFIERS = ("usage ", "weekly ", "session ", "rate ", "5-hour ", "daily ")
NAME_CHARS = set("abcdefghijklmnopqrstuvwxyz0123456789 .-")


def _word_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def _limit_follows(tail: str) -> bool:
    """`tail` is " [qualifier ]limit" with "limit" ending at a word boundary."""
    if not tail.startswith(" "):
        return False
    tail = tail[1:]
    for qualifier in LIMIT_QUALIFIERS + ("",):
        if tail.startswith(qualifier + "limit"):
            end = len(qualifier) + 5
            if end == len(tail) or not _word_char(tail[end]):
                return True
    return False


def named_model(text: str) -> Optional[str]:
    """The model a refusal names: "Fable" in "You've hit your Fable limit". Only the first
    "hit your|the <name> limit" in the text counts, and its name must contain a model family."""
    lowered = text.lower()
    for at in range(len(lowered)):
        if at > 0 and _word_char(lowered[at - 1]):
            continue
        for anchor in ("hit your ", "hit the "):
            if not lowered.startswith(anchor, at):
                continue
            rest = lowered[at + len(anchor):]
            if not rest or not (rest[0].isascii() and rest[0].isalnum()):
                continue
            for k in range(1, min(len(rest), 41) + 1):
                if rest[k - 1] not in NAME_CHARS:
                    break
                if _limit_follows(rest[k:]):
                    name = rest[:k]
                    words = list(_words(name))
                    if any(w.startswith(m) for w in words for m in MODEL_WORDS):
                        return text[at + len(anchor):at + len(anchor) + k].strip()
                    return None
    return None


def is_limit_error(text: str) -> bool:
    lowered = text.lower()
    return any(p in lowered for p in LIMIT_PHRASES) or says_quota_reached(lowered) or named_model(text) is not None


def is_limit_error_before_quota_fix(text: str) -> bool:
    """Deliberately broken: the fixed-phrase list alone (what shipped before db1a0ecf)."""
    lowered = text.lower()
    return any(p in lowered for p in LIMIT_PHRASES)


def reset_seconds(text: str) -> Optional[float]:
    """Seconds until the limit lifts, when the message says so in words (no epoch forms)."""
    return duration_after(("try again in ", "resets in ", "reset in "), text.lower())


def classify(text: str, limit_rule=is_limit_error) -> str:
    lowered = text.strip().lower()
    if any(p in lowered for p in STAY_PUT_PHRASES):
        return "nonFailover"
    if limit_rule(text.strip()):
        return "usageLimit"
    return "failover"


def expected_row(text: str, limit_rule=is_limit_error) -> dict:
    seconds = reset_seconds(text)
    return {"text": text, "class": classify(text, limit_rule), "isLimit": limit_rule(text),
            "resetSeconds": None if seconds is None else round(seconds)}
