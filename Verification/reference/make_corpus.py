#!/usr/bin/env python3
"""Regenerates Verification/fixtures/corpus/limit_phrases.json (deterministic, seed 20261219).

Every row is synthetic wording modelled on backend CLI error messages: no account names,
request IDs, tokens or user text. Run after adding a phrase family, then commit the result.
"""

from __future__ import annotations

import json
import random
from pathlib import Path

CORE = [
    # Plan-quota wording that is not one fixed phrase.
    "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s.",
    "Individual quota reached. Resets in 45m.",
    "Individual quota reached",
    "Quota has been reached for this model.",
    "Your quota was reached. Reset in 30s.",
    "The plan quota is reached; resets in 1d 2h.",
    "Model quota reached",
    "Please upgrade your plan to raise the limit.",
    "You can upgrade to increase your limit.",
    "The rate limit resets in 2 minutes.",
    "Limit resets in 3 hours and 10 minutes.",
    "This limit resets in 2 hours 5 minutes",
    # A refusal that names its model (Claude Code, 2026-12-20/21): only that model is used up.
    "You've hit your Fable limit · resets 8pm (America/Los_Angeles). Switch to another model to continue.",
    "You've hit your Opus limit",
    "You hit the Gemini 4 Argon limit. Resets in 2h.",
    "You've hit your Sonnet 5.5 weekly limit",
    "hit your gpt-6 limit",
    "You've hit the recursion limit",
    "You've hit your Fable",
    # Quotas that belong to the machine or a tool, not the plan.
    "Disk quota reached",
    "write failed: storage quota has been reached",
    "mailbox quota reached; resets in 2h",
    "EDQUOT: file quota is reached",
    # Wording that must not count as a plan limit.
    "limit reached",
    "Rate limiter initialised",
    "try again in 2 hours 5 minutes",
    "The quota page could not be loaded",
    "quotas reached nothing",
    "Resets in a while",
    # Explicit stay-put errors.
    "Context limit reached",
    "context_limit exceeded for this conversation",
    "The prompt is too long for this model",
    "Cancelled by user",
    "The request was cancelled",
    "No cloud fallback: this tab is set to local only",
    "Context limit reached while the usage limit was close",
    "Stopped by user after quota exceeded",
    # Outages, unavailable models and failures nothing recognises.
    "HTTP 503 Service Unavailable",
    "upstream connect error or disconnect/reset before headers",
    "The backend exited with status 1",
    "Sample Backend finished without an answer: no text, no tool calls and 0 output tokens.",
    "overloaded_error",
    "model_not_found",
    "Model \"sample-large\" is not available",
    "something odd happened",
    "zzz",
    "",
    "   ",
]

FIXED = [
    "usage limit", "hit your limit", "session limit", "weekly limit", "5-hour limit",
    "five-hour limit", "monthly limit", "out of extra usage", "premium request",
    "hit a rate limit", "weekly rate limit", "user_weekly_rate_limited",
    "quota exceeded", "exceeded your quota", "exceeded your current quota", "insufficient_quota",
    "no quota", "resource_exhausted", "exhausted your capacity", "usage_limit_reached",
    "credit balance is too low",
]

PREFIXES = ["", "Error: ", "backend: ", "[agent] ", "Request failed. "]
SUFFIXES = ["", " Please retry later.", " (sample request)", " Try again in 2 hours 5 minutes.",
            " Resets in 4h44m53s.", " resets in 15m", " Reset in 1d."]
RESETS = ["", " Try again in 90 seconds.", " Try again in 1 hour and 30 minutes.", " Resets in 2h5m."]


def build() -> list:
    rng = random.Random(20261219)
    rows = list(CORE)
    for phrase in FIXED:
        rows.append(f"You have reached the {phrase}.")
        rows.append(f"{rng.choice(PREFIXES)}{phrase.upper()}{rng.choice(RESETS)}")
    for _ in range(160):
        base = rng.choice(CORE[:-2] + [f"Notice: {p}." for p in FIXED])
        text = f"{rng.choice(PREFIXES)}{base}{rng.choice(SUFFIXES)}"
        style = rng.randrange(4)
        if style == 1:
            text = text.upper()
        elif style == 2:
            text = text.lower()
        rows.append(text)
    seen, unique = set(), []
    for row in rows:
        if row not in seen:
            seen.add(row)
            unique.append(row)
    return unique


if __name__ == "__main__":
    out = Path(__file__).resolve().parent.parent / "fixtures" / "corpus" / "limit_phrases.json"
    out.write_text(json.dumps({"seed": 20261219, "phrases": build()}, indent=1) + "\n")
    print(f"{out}: {len(build())} phrases")
