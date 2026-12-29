#!/usr/bin/env python3
"""Fast deterministic linter and cross-platform parity checker for Cantrip (`make check`).

Rules:
  1. mascot-parity    Cross-platform parity between Swift mascot moods/activities/styles/
                      outfits/contracts and Windows TypeScript (plus `npm run typecheck`
                      when Windows or mascot-parity files change).
  2. watch-network    No `NWConnection` / `Network` framework sockets in `Clients/CantripIOS/Watch/`
                      (blocked by Apple TN3135 on real watchOS hardware).
  3. siri-names       No Apple product/device names in Siri `AppIntent` / `AppShortcutsProvider`
                      titles, descriptions, parameter titles/dialogs, or phrases (ITMS-90626).
  4. watch-audio-init Watch duplex audio activates asynchronously (`activate(options:)`) before
                      any sync `setActive(true)` fallback and before opening the WebSocket.
  5. timer-guard      Prevents unannotated new `DispatchQueue.asyncAfter` / `Task.sleep`
                      workarounds in non-test Swift files beyond `Scripts/check-timer-baseline.json`
                      (or annotated with `// check:allow-timer: <reason>`).
  8. module-boundaries Keeps non-UI host/client domain layers free of SwiftUI/AppKit/MarkdownUI.
  9. file-size-guard  Enforces the 2,200-line ceiling on non-test Swift files via baseline.
  10. swiftui-stack-safety Prevents deep SwiftUI modifier/modal chains in iOS/Familiar views
                      that blow past iOS's 1 MB main-thread stack in Release builds (`___chkstk_darwin`).
  11. macos-fullsize-window-init Prevents mutating `NSWindow(contentViewController:)` to add
                      `.fullSizeContentView` later (which leaves `NSTitlebarContainerView`
                      behind `contentView` and hides top-bar buttons).
  12. turn-contract   The normalized turn-event contract (`Specs/turn-events/turn-events.v1.json`)
                      is well formed, and the Swift host (`TurnEvents.swift`) and the Windows
                      host (`turnEvents.ts`, `checkpointEngine.ts`) declare its events, decisions,
                      capability fields, version and policy; every backend row of
                      `capabilities.v1.json` is valid and names a proof test that exists; the
                      shared fixtures match the reference engine.
  13. swift-self-shadow Rejects `let (a, b) = f { (x, b) }`: the closure reads `b` while the same
                      statement declares it. Swift 6.4 accepts it; the older compiler on GitHub's
                      hosted Macs stops with "failed to produce diagnostic for expression".
  14. verification-lists Every file of the verification lists (`Verification/ledger/`,
                      `Verification/checks/`) reads as its entry, and no ID is used twice.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Iterable

sys.dont_write_bytecode = True


@dataclass
class Finding:
    rule: str
    path: str
    line: int | None
    message: str
    fix: str

    def format_text(self) -> str:
        loc = f"{self.path}:{self.line}" if self.line is not None else self.path
        return f"[{self.rule}] {loc}: {self.message}\n  Fix: {self.fix}"


# ---------------------------------------------------------------------------
# Comment & string stripping helpers
# ---------------------------------------------------------------------------

def strip_swift_comments_preserve_lines(source: str) -> str:
    """Replaces Swift // and /* ... */ comments with spaces while keeping line numbers intact."""
    out: list[str] = []
    i = 0
    n = len(source)
    in_string = False
    in_multiline_string = False
    block_depth = 0
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.extend((" ", " "))
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.extend((" ", " "))
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue
        if in_multiline_string:
            if source[i : i + 3] == '"""':
                in_multiline_string = False
                out.append('"""')
                i += 3
            elif ch == "\\" and i + 1 < n:
                out.append(source[i : i + 2])
                i += 2
            else:
                out.append(ch)
                i += 1
            continue
        if in_string:
            if ch == "\\" and i + 1 < n:
                out.append(source[i : i + 2])
                i += 2
            elif ch == '"':
                in_string = False
                out.append(ch)
                i += 1
            else:
                out.append(ch)
                i += 1
            continue
        if source[i : i + 3] == '"""':
            in_multiline_string = True
            out.append('"""')
            i += 3
        elif ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            block_depth = 1
            out.extend((" ", " "))
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def strip_swift_comments_and_strings(source: str) -> str:
    """Strips Swift comments AND string literal contents, preserving newlines."""
    no_comments = strip_swift_comments_preserve_lines(source)
    out: list[str] = []
    i = 0
    n = len(no_comments)
    in_string = False
    in_multiline = False
    while i < n:
        ch = no_comments[i]
        if in_multiline:
            if no_comments[i : i + 3] == '"""':
                in_multiline = False
                out.append("   ")
                i += 3
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
        elif in_string:
            if ch == "\\" and i + 1 < n:
                out.append("\n" if no_comments[i + 1] == "\n" else "  ")
                i += 2
            elif ch == '"':
                in_string = False
                out.append(" ")
                i += 1
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
        else:
            if no_comments[i : i + 3] == '"""':
                in_multiline = True
                out.append("   ")
                i += 3
            elif ch == '"':
                in_string = True
                out.append(" ")
                i += 1
            else:
                out.append(ch)
                i += 1
    return "".join(out)


def extract_brace_block(text: str, start_brace_index: int) -> str | None:
    """Returns the substring inside `{ ... }` starting at `start_brace_index`."""
    if start_brace_index < 0 or start_brace_index >= len(text) or text[start_brace_index] != "{":
        return None
    depth = 0
    for idx in range(start_brace_index, len(text)):
        ch = text[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start_brace_index + 1 : idx]
    return None


def line_number_at(text: str, offset: int) -> int:
    return text.count("\n", 0, max(0, offset)) + 1


# ---------------------------------------------------------------------------
# Rule 1: Swift <-> Windows mascot & contract parity (+ Windows typecheck)
# ---------------------------------------------------------------------------

def _extract_swift_enum_cases(text: str, enum_name: str) -> list[str] | None:
    clean = strip_swift_comments_preserve_lines(text)
    m = re.search(rf"\benum\s+{re.escape(enum_name)}\b[^{{]*\{{", clean)
    if not m:
        return None
    body = extract_brace_block(clean, m.end() - 1)
    if body is None:
        return None
    # Scan only top-level depth (ignore switch `case .foo:` inside nested methods/properties).
    cases: list[str] = []
    depth = 0
    for line in body.splitlines():
        if depth == 0:
            stripped = line.strip()
            if stripped.startswith("case ") and not stripped.startswith("case ."):
                payload = stripped[5:]
                for part in payload.split(","):
                    ident = re.match(r"([A-Za-z_][A-Za-z0-9_]*)", part.strip())
                    if ident:
                        cases.append(ident.group(1))
        depth += line.count("{") - line.count("}")
    return cases


def _extract_swift_struct_fields(text: str, struct_name: str) -> list[str] | None:
    clean = strip_swift_comments_preserve_lines(text)
    m = re.search(rf"\bstruct\s+{re.escape(struct_name)}\b[^{{]*\{{", clean)
    if not m:
        return None
    body = extract_brace_block(clean, m.end() - 1)
    if body is None:
        return None
    fields: list[str] = []
    depth = 0
    for line in body.splitlines():
        if depth == 0:
            fm = re.match(r"^\s*(?:public\s+|internal\s+)?(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:", line)
            if fm and not re.search(r"\bstatic\b", line):
                # Skip computed properties (`var foo: Bool { ... }`)
                if "{" not in line:
                    fields.append(fm.group(1))
        depth += line.count("{") - line.count("}")
    return fields


def _extract_ts_interface_fields(text: str, interface_name: str) -> list[str] | None:
    m = re.search(rf"\bexport\s+interface\s+{re.escape(interface_name)}\s*\{{", text)
    if not m:
        return None
    body = extract_brace_block(text, m.end() - 1)
    if body is None:
        return None
    fields: list[str] = []
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//") or stripped.startswith("*") or stripped.startswith("/*"):
            continue
        fm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\??\s*:", stripped)
        if fm:
            fields.append(fm.group(1))
    return fields


def _extract_ts_string_union(text: str, type_name: str) -> list[str] | None:
    m = re.search(rf"\bexport\s+type\s+{re.escape(type_name)}\s*=\s*([^;]+);", text, re.S)
    if not m:
        return None
    return re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1)) and [
        a or b for a, b in re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1))
    ]


def _extract_ts_string_array(text: str, const_name: str) -> list[str] | None:
    m = re.search(rf"\bexport\s+const\s+{re.escape(const_name)}\b[^=]*=\s*\[([^\]]+)\]", text, re.S)
    if not m:
        return None
    return [a or b for a, b in re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1))]


def _extract_ts_record_keys(text: str, const_name: str) -> list[str] | None:
    m = re.search(rf"\b(?:export\s+)?const\s+{re.escape(const_name)}\b[^=]*=\s*\{{", text)
    if not m:
        return None
    body = extract_brace_block(text, m.end() - 1)
    if body is None:
        return None
    keys: list[str] = []
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        km = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:", stripped)
        if km:
            keys.append(km.group(1))
    return keys


def _extract_swift_string_array(text: str, static_name: str) -> list[str] | None:
    clean = strip_swift_comments_preserve_lines(text)
    m = re.search(rf"\bstatic\s+let\s+{re.escape(static_name)}\b[^=]*=\s*\[([^\]]+)\]", clean, re.S)
    if not m:
        return None
    return re.findall(r'"([^"]+)"', m.group(1))


def _extract_swift_is_busy_moods(text: str) -> list[str] | None:
    clean = strip_swift_comments_preserve_lines(text)
    m = re.search(r"\bvar\s+isBusy\s*:\s*Bool\s*\{", clean)
    if not m:
        return None
    body = extract_brace_block(clean, m.end() - 1)
    if body is None:
        return None
    case_line = re.search(r"\bcase\s+([^:]+):\s*(?:return\s+)?true\b", body)
    if not case_line:
        return None
    return re.findall(r"\.([A-Za-z_][A-Za-z0-9_]*)", case_line.group(1))


def _extract_ts_is_busy_moods(text: str) -> list[str] | None:
    m = re.search(r"\bexport\s+function\s+isBusy\s*\([^)]*\)[^{]*\{", text)
    if not m:
        return None
    body = extract_brace_block(text, m.end() - 1)
    if body is None:
        return None
    return re.findall(r'mood\s*===\s*"([^"]+)"', body)


def check_mascot_parity(root: Path) -> list[Finding]:
    findings: list[Finding] = []

    ios_mascot = root / "Clients/CantripIOS/Sources/CantripMascot.swift"
    ios_core = root / "Clients/CantripIOS/Shared/CantripMascotCore.swift"
    watch_mascot = root / "Clients/CantripIOS/Watch/WatchMascotView.swift"
    host_lib = root / "Sources/Cantrip/MascotLibrary.swift"
    host_gen = root / "Sources/Cantrip/MascotGenerator.swift"
    win_mascot = root / "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/mascot.ts"
    win_custom = root / "Clients/CantripGatewayMac/windows/src/gateway/ui/pip/MascotCustomization.tsx"
    win_types = root / "Clients/CantripGatewayMac/windows/src/gateway/api/types.ts"

    # Only run checks for files present in this repository layout.
    if ios_mascot.exists() and win_mascot.exists():
        swift_src = ios_mascot.read_text(encoding="utf-8")
        ts_src = win_mascot.read_text(encoding="utf-8")

        swift_moods = _extract_swift_enum_cases(swift_src, "CantripMascotMood")
        ts_mood_union = _extract_ts_string_union(ts_src, "MascotMood")
        ts_moods_arr = _extract_ts_string_array(ts_src, "MOODS")
        ts_mood_titles = _extract_ts_record_keys(ts_src, "MOOD_TITLES")

        if swift_moods is None:
            findings.append(Finding(
                "mascot-parity", str(ios_mascot.relative_to(root)), None,
                "Could not locate `enum CantripMascotMood` cases.",
                "Ensure `CantripMascotMood` declares its mood cases in `CantripMascot.swift`."
            ))
        else:
            if ts_mood_union != swift_moods:
                findings.append(Finding(
                    "mascot-parity", str(win_mascot.relative_to(root)), None,
                    f"`MascotMood` type ({ts_mood_union}) drifted from Swift `CantripMascotMood` ({swift_moods}).",
                    "Keep `MascotMood` in `mascot.ts` identical in members and order to `CantripMascotMood` in `CantripMascot.swift`."
                ))
            if ts_moods_arr != swift_moods:
                findings.append(Finding(
                    "mascot-parity", str(win_mascot.relative_to(root)), None,
                    f"`MOODS` array ({ts_moods_arr}) drifted from Swift `CantripMascotMood` ({swift_moods}).",
                    "Update `MOODS` in `mascot.ts` to match `CantripMascotMood.allCases`."
                ))
            if ts_mood_titles != swift_moods:
                findings.append(Finding(
                    "mascot-parity", str(win_mascot.relative_to(root)), None,
                    f"`MOOD_TITLES` keys ({ts_mood_titles}) drifted from Swift `CantripMascotMood` ({swift_moods}).",
                    "Update `MOOD_TITLES` in `mascot.ts` to cover every `CantripMascotMood` case."
                ))

        swift_busy = _extract_swift_is_busy_moods(swift_src)
        ts_busy = _extract_ts_is_busy_moods(ts_src)
        if swift_busy is not None and ts_busy != swift_busy:
            findings.append(Finding(
                "mascot-parity", str(win_mascot.relative_to(root)), None,
                f"`isBusy()` moods ({ts_busy}) drifted from Swift `CantripMascotMood.isBusy` ({swift_busy}).",
                "Keep `isBusy(mood)` in `mascot.ts` aligned with `CantripMascotMood.isBusy`."
            ))

        swift_activities = _extract_swift_enum_cases(swift_src, "CantripMascotActivity")
        ts_activities = _extract_ts_string_union(ts_src, "MascotActivity")
        if swift_activities is not None and ts_activities != swift_activities:
            findings.append(Finding(
                "mascot-parity", str(win_mascot.relative_to(root)), None,
                f"`MascotActivity` ({ts_activities}) drifted from Swift `CantripMascotActivity` ({swift_activities}).",
                "Update `MascotActivity` in `mascot.ts` to match `CantripMascotActivity`."
            ))

        if win_custom.exists() and swift_moods is not None:
            custom_src = win_custom.read_text(encoding="utf-8")
            ts_icons = _extract_ts_record_keys(custom_src, "MOOD_ICONS")
            if ts_icons != swift_moods:
                findings.append(Finding(
                    "mascot-parity", str(win_custom.relative_to(root)), None,
                    f"`MOOD_ICONS` keys ({ts_icons}) drifted from Swift `CantripMascotMood` ({swift_moods}).",
                    "Add matching Lucide icon entries to `MOOD_ICONS` in `MascotCustomization.tsx`."
                ))

        # Verify every mood comparison in Gateway Windows pip/*.ts(x) and hostMascot.ts uses a valid Swift mood.
        if swift_moods is not None:
            valid_moods = set(swift_moods)
            ts_mood_files = list((root / "Clients/CantripGatewayMac/windows/src/gateway/ui/pip").glob("*.ts*"))
            host_mascot_ts = root / "Clients/CantripGatewayMac/windows/src/gateway/state/hostMascot.ts"
            if host_mascot_ts.exists():
                ts_mood_files.append(host_mascot_ts)
            for ts_file in sorted(ts_mood_files):
                src = ts_file.read_text(encoding="utf-8")
                no_comments = strip_swift_comments_preserve_lines(src)
                for m in re.finditer(r"\bmood\s*[!=]==\s*[\"']([^\"']+)[\"']", no_comments):
                    val = m.group(1)
                    if val not in valid_moods:
                        findings.append(Finding(
                            "mascot-parity",
                            str(ts_file.relative_to(root)),
                            line_number_at(no_comments, m.start()),
                            f"Invalid mascot mood comparison `{m.group(0)}` (`{val}` is not in `CantripMascotMood`: {swift_moods}).",
                            "Use a valid `MascotMood` value or `isBusy(mood)` from `mascot.ts`."
                        ))
                for sw in re.finditer(r"\bswitch\s*\(\s*(?:this\.|props\.|state\.)?mood\s*\)\s*\{", no_comments):
                    body = extract_brace_block(no_comments, sw.end() - 1) or ""
                    for cm in re.finditer(r'\bcase\s+["\']([^"\']+)["\']\s*:', body):
                        val = cm.group(1)
                        if val not in valid_moods:
                            findings.append(Finding(
                                "mascot-parity",
                                str(ts_file.relative_to(root)),
                                line_number_at(no_comments, sw.end() + cm.start()),
                                f"Invalid mascot mood switch case `\"{val}\"` (not in `CantripMascotMood`: {swift_moods}).",
                                "Replace with a valid `MascotMood` value matching `CantripMascotMood` in `CantripMascot.swift`."
                            ))

        # Outfits parity across Swift iOS, Watch, Host library, and Windows Gateway.
        swift_outfits = _extract_swift_enum_cases(swift_src, "CantripMascotOutfit")
        ts_outfits = _extract_ts_string_union(ts_src, "OutfitID")
        if swift_outfits is not None:
            expected_ts_outfits = [o for o in swift_outfits if o != "luma"]
            if ts_outfits != expected_ts_outfits:
                findings.append(Finding(
                    "mascot-parity", str(win_mascot.relative_to(root)), None,
                    f"`OutfitID` ({ts_outfits}) drifted from Swift non-Luma outfits ({expected_ts_outfits}).",
                    "Keep `OutfitID` and `OUTFITS` in `mascot.ts` aligned with `CantripMascotOutfit`."
                ))
            if watch_mascot.exists():
                watch_outfits = _extract_swift_enum_cases(watch_mascot.read_text(encoding="utf-8"), "WatchMascotOutfit")
                if watch_outfits != swift_outfits:
                    findings.append(Finding(
                        "mascot-parity", str(watch_mascot.relative_to(root)), None,
                        f"`WatchMascotOutfit` ({watch_outfits}) drifted from `CantripMascotOutfit` ({swift_outfits}).",
                        "Keep `WatchMascotOutfit` in `WatchMascotView.swift` identical to `CantripMascotOutfit`."
                    ))
            if host_lib.exists():
                host_builtins = _extract_swift_string_array(host_lib.read_text(encoding="utf-8"), "builtInIDs")
                if host_builtins != swift_outfits:
                    findings.append(Finding(
                        "mascot-parity", str(host_lib.relative_to(root)), None,
                        f"`MascotLibrary.builtInIDs` ({host_builtins}) drifted from `CantripMascotOutfit` ({swift_outfits}).",
                        "Keep `MascotLibrary.builtInIDs` in sync with `CantripMascotOutfit`."
                    ))

    # Mascot generator styles parity: Host MascotStyle == iOS/Shared CantripHostMascotStyle == Windows <select>.
    if host_gen.exists() and ios_core.exists():
        host_styles = _extract_swift_enum_cases(host_gen.read_text(encoding="utf-8"), "MascotStyle")
        ios_styles = _extract_swift_enum_cases(ios_core.read_text(encoding="utf-8"), "CantripHostMascotStyle")
        if host_styles is not None and ios_styles != host_styles:
            findings.append(Finding(
                "mascot-parity", str(ios_core.relative_to(root)), None,
                f"`CantripHostMascotStyle` ({ios_styles}) drifted from host `MascotStyle` ({host_styles}).",
                "Keep `CantripHostMascotStyle` in `CantripMascotCore.swift` identical to `MascotStyle` in `MascotGenerator.swift`."
            ))
        if host_styles is not None and win_custom.exists():
            custom_src = win_custom.read_text(encoding="utf-8")
            sel = re.search(r'<select[^>]*aria-label="Mascot art style"[^>]*>(.*?)</select>', custom_src, re.S)
            win_styles = re.findall(r'<option\s+value="([^"]+)"', sel.group(1)) if sel else None
            if win_styles != host_styles:
                findings.append(Finding(
                    "mascot-parity", str(win_custom.relative_to(root)), None,
                    f"Windows mascot style picker ({win_styles}) drifted from host `MascotStyle` ({host_styles}).",
                    "Update `<select aria-label=\"Mascot art style\">` in `MascotCustomization.tsx` to match `MascotStyle`."
                ))

    # Frame states parity: MascotLibrary.validFrameStates == MascotSVGSanitizer.stateOrder.
    if host_lib.exists() and host_gen.exists():
        lib_states = _extract_swift_string_array(host_lib.read_text(encoding="utf-8"), "validFrameStates")
        gen_states = _extract_swift_string_array(host_gen.read_text(encoding="utf-8"), "stateOrder")
        if lib_states is not None and gen_states != lib_states:
            findings.append(Finding(
                "mascot-parity", str(host_gen.relative_to(root)), None,
                f"`MascotSVGSanitizer.stateOrder` ({gen_states}) drifted from `MascotLibrary.validFrameStates` ({lib_states}).",
                "Keep both 6-state sprite lists identical."
            ))

    # Host mascot wire contract parity: CantripMascotCore.swift <-> Gateway Windows types.ts.
    if ios_core.exists() and win_types.exists():
        core_src = ios_core.read_text(encoding="utf-8")
        types_src = win_types.read_text(encoding="utf-8")
        pairs = [
            ("CantripHostMascotProfile", "HostMascotProfile"),
            ("CantripHostMascotPalette", "HostMascotPalette"),
            ("CantripHostMascotVectorSpec", "HostMascotVectorSpec"),
            ("CantripHostMascotSummary", "HostMascotSummary"),
            ("CantripHostMascotCatalog", "HostMascotCatalog"),
        ]
        for swift_struct, ts_iface in pairs:
            s_fields = _extract_swift_struct_fields(core_src, swift_struct)
            t_fields = _extract_ts_interface_fields(types_src, ts_iface)
            if s_fields is not None and t_fields != s_fields:
                findings.append(Finding(
                    "mascot-parity", str(win_types.relative_to(root)), None,
                    f"Windows `{ts_iface}` fields ({t_fields}) drifted from Swift `{swift_struct}` ({s_fields}).",
                    f"Update `{ts_iface}` in `Clients/CantripGatewayMac/windows/src/gateway/api/types.ts` to match `{swift_struct}`."
                ))

    return findings


def _changed_files(root: Path, base_ref: str | None) -> set[str]:
    changed: set[str] = set()
    cmds = [
        ["git", "-C", str(root), "diff", "--name-only"],
        ["git", "-C", str(root), "diff", "--cached", "--name-only"],
        ["git", "-C", str(root), "ls-files", "--others", "--exclude-standard"],
    ]
    if base_ref:
        cmds.append(["git", "-C", str(root), "diff", "--name-only", f"{base_ref}...HEAD"])
    for cmd in cmds:
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                if line.strip():
                    changed.add(line.strip())
    return changed


def check_windows_typecheck(
    root: Path,
    changed: set[str],
    force: bool = False,
    require_deps: bool = False,
) -> tuple[list[Finding], list[str]]:
    findings: list[Finding] = []
    notes: list[str] = []

    mascot_swift_triggers = (
        "Clients/CantripIOS/Sources/CantripMascot.swift",
        "Clients/CantripIOS/Shared/CantripMascotCore.swift",
        "Sources/Cantrip/MascotLibrary.swift",
        "Sources/Cantrip/MascotGenerator.swift",
    )
    gateway_changed = force or any(
        p.startswith("Clients/CantripGatewayMac/windows/") or p in mascot_swift_triggers
        for p in changed
    )

    targets: list[tuple[str, Path]] = []
    if gateway_changed and (root / "Clients/CantripGatewayMac/windows/package.json").exists():
        targets.append(("Clients/CantripGatewayMac/windows", root / "Clients/CantripGatewayMac/windows"))

    for rel, pkg_dir in targets:
        if not (pkg_dir / "node_modules").is_dir():
            if require_deps:
                findings.append(Finding(
                    "windows-typecheck", rel, None,
                    f"`{rel}/node_modules` is missing; cannot run `npm run typecheck`.",
                    f"Run `npm ci` in `{rel}` before running `make check`."
                ))
            else:
                notes.append(f"skipped `{rel}` typecheck (no node_modules; run `npm ci` in `{rel}` to enable)")
            continue
        npm_env = os.environ.copy()
        extra_paths = [
            str(Path.home() / ".local" / "bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        cur_path = [p for p in npm_env.get("PATH", "").split(os.pathsep) if p]
        for extra in reversed(extra_paths):
            if extra not in cur_path and Path(extra).is_dir():
                cur_path.insert(0, extra)
        npm_env["PATH"] = os.pathsep.join(cur_path)
        npm_bin = shutil.which("npm", path=npm_env["PATH"])
        if not npm_bin:
            if require_deps:
                findings.append(Finding(
                    "windows-typecheck", rel, None,
                    "`npm` was not found on PATH; cannot run `npm run typecheck`.",
                    "Install Node.js/npm (e.g. via Homebrew) or add it to PATH before running `make check`."
                ))
            else:
                notes.append(f"skipped `{rel}` typecheck (`npm` not found on PATH)")
            continue
        proc = subprocess.run(
            [npm_bin, "run", "typecheck"],
            cwd=str(pkg_dir),
            env=npm_env,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            output = (proc.stdout + "\n" + proc.stderr).strip()
            snippet = "\n    ".join(output.splitlines()[:12])
            findings.append(Finding(
                "windows-typecheck", rel, None,
                f"`npm run typecheck` failed in `{rel}`:\n    {snippet}",
                f"Fix the TypeScript errors in `{rel}` and verify with `npm --prefix {rel} run typecheck`."
            ))
        else:
            notes.append(f"ran `{rel}` `npm run typecheck` (ok)")

    return findings, notes


# ---------------------------------------------------------------------------
# Rule 2: No NWConnection / Network framework in Clients/CantripIOS/Watch/
# ---------------------------------------------------------------------------

WATCH_FORBIDDEN_NETWORK_RX = re.compile(
    r"(?:^\s*import\s+Network\b|\bNW(?:Connection|Listener|Browser|PathMonitor|Endpoint|Parameters)\b)",
    re.M,
)


def check_watch_network(root: Path) -> list[Finding]:
    watch_dir = root / "Clients/CantripIOS/Watch"
    if not watch_dir.is_dir():
        return []
    findings: list[Finding] = []
    for swift_file in sorted(watch_dir.rglob("*.swift")):
        raw = swift_file.read_text(encoding="utf-8")
        if "NW" not in raw and "Network" not in raw:
            continue
        code = strip_swift_comments_and_strings(raw)
        for m in WATCH_FORBIDDEN_NETWORK_RX.finditer(code):
            line = line_number_at(code, m.start())
            symbol = m.group(0).strip()
            findings.append(Finding(
                "watch-network",
                str(swift_file.relative_to(root)),
                line,
                f"Forbidden watchOS low-level networking API `{symbol}` found in Watch target.",
                "Per Apple TN3135, watchOS blocks Network framework sockets (`NWConnection`, etc.) on real Watch hardware. Use `URLSession` / `URLSessionWebSocketTask` instead."
            ))
    return findings


# ---------------------------------------------------------------------------
# Rule 3: No Apple product/device names in Siri AppIntent metadata (ITMS-90626)
# ---------------------------------------------------------------------------

APPLE_PRODUCT_NAMES_RX = re.compile(
    r"\b("
    r"Apple\s+Watch|Apple\s+TV|Vision\s+Pro|HomePod|AirPods|AirTag|"
    r"iPhone|iPadOS|iPad|macOS|watchOS|tvOS|visionOS|iOS|"
    r"MacBook|iMac|Mac\s+Studio|Mac\s+mini|Mac|Siri|CarPlay|iCloud|iMessage|FaceTime|Watch"
    r")\b",
    re.IGNORECASE,
)

INTENT_METADATA_CONTEXT_RX = re.compile(
    r"(?:static\s+(?:let|var)\s+(?:title|description)\b|@Parameter\s*\(|shortTitle\s*:|phrases\s*:\s*\[)",
)


def _extract_quoted_strings_with_lines(text: str, base_line: int) -> list[tuple[int, str]]:
    results: list[tuple[int, str]] = []
    # Match Swift single-line string literals (handling escaped quotes and `\(...)` interpolations).
    i = 0
    n = len(text)
    while i < n:
        if text[i] == '"':
            start = i
            i += 1
            buf: list[str] = []
            while i < n:
                ch = text[i]
                if ch == "\\" and i + 1 < n:
                    if text[i + 1] == "(":
                        # Skip interpolation `\(...)`
                        depth = 1
                        i += 2
                        while i < n and depth > 0:
                            if text[i] == "(":
                                depth += 1
                            elif text[i] == ")":
                                depth -= 1
                            i += 1
                        buf.append(" ")
                        continue
                    buf.append(text[i + 1])
                    i += 2
                    continue
                if ch == '"':
                    results.append((base_line + text.count("\n", 0, start), "".join(buf)))
                    i += 1
                    break
                if ch == "\n":
                    break
                buf.append(ch)
                i += 1
        else:
            i += 1
    return results


def check_siri_intent_names(root: Path) -> list[Finding]:
    findings: list[Finding] = []
    search_roots = [
        root / "Clients/CantripIOS/Watch",
        root / "Clients/CantripIOS/Sources",
        root / "Clients/CantripFamiliar/Sources",
        root / "Sources/Cantrip",
    ]
    for base in search_roots:
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            raw = swift_file.read_text(encoding="utf-8")
            if "AppIntent" not in raw and "AppShortcutsProvider" not in raw:
                continue
            code = strip_swift_comments_preserve_lines(raw)
            if not re.search(r":\s*[^{]*\b(?:AppIntent|AppShortcutsProvider)\b", code):
                continue

            # Inspect each struct/class conforming to AppIntent or AppShortcutsProvider.
            for decl in re.finditer(
                r"\b(?:struct|class|enum)\s+\w+\s*:[^{]*\b(?:AppIntent|AppShortcutsProvider)\b[^{]*\{",
                code,
            ):
                body = extract_brace_block(code, decl.end() - 1)
                if body is None:
                    continue
                body_start_line = line_number_at(code, decl.end() - 1)
                lines = body.splitlines()
                idx = 0
                while idx < len(lines):
                    line_text = lines[idx]
                    if INTENT_METADATA_CONTEXT_RX.search(line_text):
                        # Collect full statement (handles multi-line `phrases: [...]` or `@Parameter(...)`).
                        chunk_lines = [line_text]
                        open_brackets = line_text.count("[") - line_text.count("]")
                        open_parens = line_text.count("(") - line_text.count(")")
                        j = idx + 1
                        while j < len(lines) and (open_brackets > 0 or open_parens > 0):
                            chunk_lines.append(lines[j])
                            open_brackets += lines[j].count("[") - lines[j].count("]")
                            open_parens += lines[j].count("(") - lines[j].count(")")
                            j += 1
                        chunk = "\n".join(chunk_lines)
                        for lit_line, literal in _extract_quoted_strings_with_lines(chunk, body_start_line + idx):
                            for match in APPLE_PRODUCT_NAMES_RX.finditer(literal):
                                term = match.group(0)
                                findings.append(Finding(
                                    "siri-names",
                                    str(swift_file.relative_to(root)),
                                    lit_line,
                                    f"Siri AppIntent/AppShortcut metadata contains Apple product name `{term}` in \"{literal}\".",
                                    "App Store Connect rejects AppIntent/AppShortcut titles, descriptions, and phrases naming Apple products (ITMS-90626). Replace with app-neutral phrasing (e.g. 'Cantrip Home')."
                                ))
                        idx = j
                    else:
                        idx += 1
    return findings


# ---------------------------------------------------------------------------
# Rule 4: Watch duplex audio async activation before sync setActive & WebSocket
# ---------------------------------------------------------------------------

def check_watch_audio_activation(root: Path) -> list[Finding]:
    findings: list[Finding] = []
    audio_path = root / "Clients/CantripIOS/Watch/WatchDuplexAudioEngine.swift"
    client_path = root / "Clients/CantripIOS/Watch/WatchDuplexClient.swift"

    if audio_path.exists():
        raw = audio_path.read_text(encoding="utf-8")
        code = strip_swift_comments_preserve_lines(raw)

        # 1. LiveWatchDuplexAudioBackend.activateSessionAsync must call AVAudioSession async activate(options:).
        m_act = re.search(r"\bfunc\s+activateSessionAsync\s*\(\s*\)\s*async\s+throws\s*\{", code)
        if not m_act:
            findings.append(Finding(
                "watch-audio-init", str(audio_path.relative_to(root)), None,
                "Missing `activateSessionAsync() async throws` in `WatchDuplexAudioEngine.swift`.",
                "Per Apple TN3135, watchOS duplex audio must call `AVAudioSession.sharedInstance().activate(options:completionHandler:)` asynchronously."
            ))
        else:
            body = extract_brace_block(code, m_act.end() - 1) or ""
            if not re.search(r"\.activate\s*\(\s*options\s*:", body):
                findings.append(Finding(
                    "watch-audio-init", str(audio_path.relative_to(root)), line_number_at(code, m_act.start()),
                    "`activateSessionAsync()` does not call `AVAudioSession.activate(options:completionHandler:)`.",
                    "Call `session.activate(options: []) { ... }` inside `activateSessionAsync()` so watchOS unlocks low-level WebSocket networking (TN3135)."
                ))

        # 2. configureAudioSessionAsync must call activateSessionAsync() BEFORE any setSessionActive(true ...).
        m_cfg = re.search(r"\bfunc\s+configureAudioSessionAsync\b[^{]*\{", code)
        if not m_cfg:
            findings.append(Finding(
                "watch-audio-init", str(audio_path.relative_to(root)), None,
                "Missing `configureAudioSessionAsync` in `WatchDuplexAudioEngine.swift`.",
                "Keep Watch duplex audio session activation in `configureAudioSessionAsync` calling `activateSessionAsync()` first."
            ))
        else:
            body = extract_brace_block(code, m_cfg.end() - 1) or ""
            async_pos = body.find("activateSessionAsync()")
            sync_true_m = re.search(r"\bsetSessionActive\s*\(\s*true\b|\bsetActive\s*\(\s*true\b", body)
            if async_pos == -1:
                findings.append(Finding(
                    "watch-audio-init", str(audio_path.relative_to(root)), line_number_at(code, m_cfg.start()),
                    "`configureAudioSessionAsync` does not call `activateSessionAsync()`.",
                    "Always activate `AVAudioSession` asynchronously before starting `AVAudioEngine` or opening a WebSocket on watchOS (TN3135)."
                ))
            elif sync_true_m is not None and sync_true_m.start() < async_pos:
                findings.append(Finding(
                    "watch-audio-init",
                    str(audio_path.relative_to(root)),
                    line_number_at(code, m_cfg.end() + sync_true_m.start()),
                    "Synchronous `setActive(true)` is called before async `activateSessionAsync()` in `configureAudioSessionAsync`.",
                    "Invoke `try await backend.activateSessionAsync()` first; only call `setSessionActive(true)` afterwards if `route.hasInputs` is empty."
                ))

        # 3. No direct AVAudioSession.sharedInstance().setActive(true) outside setSessionActive(_:options:).
        m_wrap = re.search(r"\bfunc\s+setSessionActive\s*\([^)]*\)[^{]*\{", code)
        wrap_span = (m_wrap.start(), m_wrap.end() + len(extract_brace_block(code, m_wrap.end() - 1) or "") + 1) if m_wrap else (-1, -1)
        for direct in re.finditer(r"AVAudioSession\.sharedInstance\(\)\.setActive\s*\(\s*true\b", code):
            if not (wrap_span[0] <= direct.start() <= wrap_span[1]):
                findings.append(Finding(
                    "watch-audio-init",
                    str(audio_path.relative_to(root)),
                    line_number_at(code, direct.start()),
                    "Direct synchronous `AVAudioSession.sharedInstance().setActive(true)` bypasses TN3135 async activation.",
                    "Route audio session activation through `activateSessionAsync()` in `configureAudioSessionAsync`."
                ))

    if client_path.exists():
        raw = client_path.read_text(encoding="utf-8")
        code = strip_swift_comments_preserve_lines(raw)
        # In WatchDuplexController.start(...), audioEngine.start() must precede openWebSocket(...) / webSocketTask(...).
        m_start = re.search(r"\bfunc\s+start\s*\(\s*client\s*:", code)
        if m_start:
            brace_idx = code.find("{", m_start.end())
            body = extract_brace_block(code, brace_idx) or ""
            audio_m = re.search(r"\baudioEngine\.start\s*\(\s*\)", body)
            ws_m = re.search(r"\b(?:openWebSocket|webSocketTask)\s*\(", body)
            if audio_m is None:
                findings.append(Finding(
                    "watch-audio-init",
                    str(client_path.relative_to(root)),
                    line_number_at(code, m_start.start()),
                    "`WatchDuplexController.start(client:)` does not start `audioEngine` before WebSocket setup.",
                    "Start `WatchDuplexAudioEngine` (which asynchronously activates `AVAudioSession`) before opening `URLSessionWebSocketTask` per TN3135."
                ))
            elif ws_m is not None and ws_m.start() < audio_m.start():
                findings.append(Finding(
                    "watch-audio-init",
                    str(client_path.relative_to(root)),
                    line_number_at(code, brace_idx + ws_m.start()),
                    "`WatchDuplexController.start(client:)` opens the WebSocket before `audioEngine.start()`.",
                    "Per Apple TN3135, `try await audioEngine.start()` must complete BEFORE opening `URLSessionWebSocketTask`, or watchOS blocks networking with ENETDOWN."
                ))

    return findings


# ---------------------------------------------------------------------------
# Rule 5: Guardrail against new asyncAfter / Task.sleep timer workarounds
# ---------------------------------------------------------------------------

TIMER_SCAN_ROOTS = (
    "Sources/Cantrip",
    "Clients/CantripIOS/Sources",
    "Clients/CantripIOS/Shared",
    "Clients/CantripIOS/Watch",
    "Clients/CantripFamiliar/Sources",
    "Clients/CantripGatewayMac/Sources",
)

TIMER_CALL_RX = re.compile(r"\b(asyncAfter|Task\.sleep)\s*\(")
TIMER_ALLOW_RX = re.compile(r"//\s*check:allow-timer\s*:\s*\S+")
TIMER_BASELINE_REL = "Scripts/check-timer-baseline.json"


def _scan_file_timers(raw: str) -> tuple[list[int], list[int]]:
    """Returns (asyncAfter line numbers, Task.sleep line numbers) excluding comments & allow-annotated lines."""
    if "asyncAfter" not in raw and "Task.sleep" not in raw:
        return [], []
    code = strip_swift_comments_and_strings(raw)
    raw_lines = raw.splitlines()
    code_lines = code.splitlines()
    async_after_lines: list[int] = []
    task_sleep_lines: list[int] = []
    for idx, code_line in enumerate(code_lines):
        raw_line = raw_lines[idx] if idx < len(raw_lines) else ""
        prev_raw = raw_lines[idx - 1] if idx > 0 else ""
        if TIMER_ALLOW_RX.search(raw_line) or TIMER_ALLOW_RX.search(prev_raw):
            continue
        for m in TIMER_CALL_RX.finditer(code_line):
            if m.group(1) == "asyncAfter":
                async_after_lines.append(idx + 1)
            else:
                task_sleep_lines.append(idx + 1)
    return async_after_lines, task_sleep_lines


def collect_timer_counts(root: Path) -> dict[str, dict[str, int]]:
    counts: dict[str, dict[str, int]] = {}
    for rel_dir in TIMER_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = str(swift_file.relative_to(root))
            a_lines, s_lines = _scan_file_timers(swift_file.read_text(encoding="utf-8"))
            if a_lines or s_lines:
                counts[rel] = {"asyncAfter": len(a_lines), "taskSleep": len(s_lines)}
    return dict(sorted(counts.items()))


def write_timer_baseline(root: Path) -> Path:
    baseline_path = root / TIMER_BASELINE_REL
    baseline_path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "comment": (
            "Per-file ceiling for pre-existing DispatchQueue.asyncAfter and Task.sleep calls "
            "in non-test Swift files. Prefer event-driven callbacks/continuations over sleep/delay "
            "timers; annotate genuinely required bounded protocol timers with `// check:allow-timer: <reason>`."
        ),
        "files": collect_timer_counts(root),
    }
    baseline_path.write_text(json.dumps(payload, indent=2, sort_keys=False) + "\n", encoding="utf-8")
    return baseline_path


def check_timers(root: Path) -> list[Finding]:
    baseline_path = root / TIMER_BASELINE_REL
    if not baseline_path.exists():
        return [Finding(
            "timer-guard",
            TIMER_BASELINE_REL,
            None,
            f"Missing timer baseline file `{TIMER_BASELINE_REL}`.",
            "Generate it with `python3 Scripts/check.py --update-timer-baseline` and commit it."
        )]
    try:
        data = json.loads(baseline_path.read_text(encoding="utf-8"))
        baseline_files: dict[str, dict[str, int]] = data.get("files", {})
    except Exception as exc:
        return [Finding(
            "timer-guard",
            TIMER_BASELINE_REL,
            None,
            f"Could not parse `{TIMER_BASELINE_REL}`: {exc}",
            "Regenerate with `python3 Scripts/check.py --update-timer-baseline`."
        )]

    findings: list[Finding] = []
    for rel_dir in TIMER_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = str(swift_file.relative_to(root))
            a_lines, s_lines = _scan_file_timers(swift_file.read_text(encoding="utf-8"))
            allowed = baseline_files.get(rel, {})
            max_a = int(allowed.get("asyncAfter", 0))
            max_s = int(allowed.get("taskSleep", 0))
            if len(a_lines) > max_a:
                findings.append(Finding(
                    "timer-guard",
                    rel,
                    a_lines[-1],
                    f"New `asyncAfter` timer introduced ({len(a_lines)} > baseline {max_a}; lines {a_lines}).",
                    "Avoid sleep/delay workarounds in audio/UI state machines; drive transitions from explicit callbacks/events. If a bounded retry/debounce timer is genuinely required, add `// check:allow-timer: <reason>` on the call line."
                ))
            if len(s_lines) > max_s:
                findings.append(Finding(
                    "timer-guard",
                    rel,
                    s_lines[-1],
                    f"New `Task.sleep` timer introduced ({len(s_lines)} > baseline {max_s}; lines {s_lines}).",
                    "Avoid sleep/delay workarounds in audio/UI state machines; await explicit signals/continuations instead. If a bounded retry/polling interval is genuinely required, add `// check:allow-timer: <reason>` on the call line."
                ))
    return findings


# ---------------------------------------------------------------------------
# Rule 6: Clean privacy scan hook (built-in diff hygiene + optional external scanner)
# ---------------------------------------------------------------------------

DIFF_HYGIENE_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"\b(?:gho|ghp|ghs|ghu)_[A-Za-z0-9]{20,}\b|\bgithub_pat_[A-Za-z0-9_]{20,}\b"), "GitHub token"),
    (re.compile(r"\bsk-ant-[A-Za-z0-9_-]{20,}\b"), "Anthropic API key"),
    (re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"), "private key block"),
    (re.compile(r"\b[a-z0-9-]+\.tail[0-9a-f]{5,}\.ts\.net\b", re.IGNORECASE), "personal Tailscale hostname"),
]

HYGIENE_SKIP_PATH_RX = re.compile(r"(^|/)(Tests?|tests?|UITests|fixtures?)(/|$)|Tests?\.swift$|\.test\.tsx?$")


def check_privacy_hook(
    root: Path,
    base_ref: str | None = None,
    privacy_script: Path | None = None,
) -> tuple[list[Finding], list[str]]:
    findings: list[Finding] = []
    notes: list[str] = []

    # 1. Built-in fast hygiene scan over uncommitted (staged + unstaged) diff added lines.
    if (root / ".git").exists():
        for diff_cmd in (
            ["git", "-C", str(root), "diff", "--no-color", "--unified=0", "--no-ext-diff"],
            ["git", "-C", str(root), "diff", "--cached", "--no-color", "--unified=0", "--no-ext-diff"],
        ):
            proc = subprocess.run(diff_cmd, capture_output=True, text=True, errors="ignore")
            if proc.returncode != 0:
                continue
            cur_path = ""
            cur_line = 0
            for raw_line in proc.stdout.splitlines():
                if raw_line.startswith("+++ b/"):
                    cur_path = raw_line[6:]
                elif raw_line.startswith("@@ "):
                    hm = re.search(r"\+(\d+)", raw_line)
                    cur_line = int(hm.group(1)) if hm else 0
                elif raw_line.startswith("+") and not raw_line.startswith("+++"):
                    added = raw_line[1:]
                    if cur_path and not HYGIENE_SKIP_PATH_RX.search(cur_path):
                        for rx, label in DIFF_HYGIENE_PATTERNS:
                            if rx.search(added):
                                findings.append(Finding(
                                    "privacy-scan",
                                    cur_path,
                                    cur_line or None,
                                    f"Added line appears to contain a {label}.",
                                    "Remove personal hostnames, tokens, or private keys before committing to a public repository."
                                ))
                    cur_line += 1

    # 2. Optional external pre-push privacy scanner on unpushed commits (if installed locally).
    scanner = privacy_script
    if scanner is None:
        env_path = os.environ.get("CANTRIP_PRIVACY_SCAN", "").strip()
        if env_path:
            scanner = Path(env_path).expanduser()
        else:
            default_scanner = Path("~/.cache/Cantrip/scrub/privacy_scan.py").expanduser()
            if default_scanner.exists() and (root / ".git").exists():
                remote_proc = subprocess.run(
                    ["git", "-C", str(root), "remote", "get-url", "origin"],
                    capture_output=True,
                    text=True,
                )
                if remote_proc.returncode == 0 and "flyingviet/cantrip" in remote_proc.stdout.lower():
                    scanner = default_scanner

    if scanner is not None and scanner.exists() and (root / ".git").exists():
        rng_base = base_ref or "origin/main"
        rev_check = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--verify", "--quiet", rng_base],
            capture_output=True,
            text=True,
        )
        if rev_check.returncode == 0:
            rng = f"{rng_base}..HEAD"
            count_proc = subprocess.run(
                ["git", "-C", str(root), "rev-list", "--count", rng],
                capture_output=True,
                text=True,
            )
            commit_count = int(count_proc.stdout.strip() or "0") if count_proc.returncode == 0 else 0
            if commit_count > 0:
                proc = subprocess.run(
                    [sys.executable, str(scanner), str(root), rng],
                    capture_output=True,
                    text=True,
                )
                if proc.returncode != 0:
                    detail = (proc.stdout + "\n" + proc.stderr).strip()
                    snippet = "\n    ".join(detail.splitlines()[:10])
                    findings.append(Finding(
                        "privacy-scan",
                        rng,
                        None,
                        f"Privacy scanner reported findings on `{rng}`:\n    {snippet}",
                        "Scrub private names, addresses, or hostnames from the listed commits before pushing to a public repo."
                    ))
                else:
                    notes.append(f"privacy scan clean on `{rng}` ({commit_count} commit(s))")

    return findings, notes


# ---------------------------------------------------------------------------
# Rule 7: Feature Map integrity (`docs/feature-map.json`)
# ---------------------------------------------------------------------------

def check_feature_map(root: Path) -> list[Finding]:
    map_path = root / "docs/feature-map.json"
    cli_path = root / "Scripts/cantrip-verify"
    if not map_path.exists() or not cli_path.exists():
        return []
    import importlib.machinery
    import importlib.util

    loader = importlib.machinery.SourceFileLoader("cantrip_verify_check", str(cli_path))
    spec = importlib.util.spec_from_loader("cantrip_verify_check", loader)
    if spec is None:
        return []
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cantrip_verify_check"] = mod
    loader.exec_module(mod)
    errors = mod.validate_feature_map(root, map_path)
    return [
        Finding(
            "feature-map",
            "docs/feature-map.json",
            None,
            err,
            "Update `docs/feature-map.json` to keep ownerPaths, schemes, and simulator targets valid."
        )
        for err in errors
    ]


# ---------------------------------------------------------------------------
# Rule 8: Domain module boundary enforcement (`module-boundaries`)
# ---------------------------------------------------------------------------

MODULE_BOUNDARY_RULES: list[tuple[str, tuple[str, ...], str]] = [
    (
        "Sources/Cantrip/RemoteControl/*.swift",
        ("SwiftUI", "AppKit"),
        "Host HTTP/WebSocket route modules must stay UI-free (no SwiftUI/AppKit imports).",
    ),
    (
        "Sources/Cantrip/ChatSession.swift",
        ("SwiftUI", "AppKit"),
        "Host ChatSession core must stay UI-free (move views to Sources/Cantrip/Launcher/).",
    ),
    (
        "Sources/Cantrip/Session/ChatMessage.swift",
        ("SwiftUI", "AppKit", "Combine"),
        "ChatMessage data model must stay pure Foundation.",
    ),
    (
        "Sources/Cantrip/Session/*.swift",
        ("SwiftUI", "AppKit"),
        "Host Session domain modules must stay UI-free (move views to Sources/Cantrip/Launcher/).",
    ),
    (
        "Clients/CantripIOS/Sources/Remote/CantripRemoteModels.swift",
        ("SwiftUI", "UIKit", "AppKit", "MarkdownUI", "Network"),
        "Client Remote DTO models must stay pure Foundation with zero UI/Network dependencies.",
    ),
    (
        "Clients/CantripIOS/Sources/Remote/CantripRemoteTransport.swift",
        ("SwiftUI", "UIKit", "AppKit", "MarkdownUI"),
        "Client Remote transport layer must stay UI-free.",
    ),
    (
        "Clients/CantripIOS/Sources/Remote/CantripRemoteAPI*.swift",
        ("SwiftUI", "MarkdownUI"),
        "Client Remote HTTP API layer must not import SwiftUI or MarkdownUI.",
    ),
    (
        "Clients/CantripIOS/Sources/CantripRemote.swift",
        ("SwiftUI", "MarkdownUI"),
        "CantripRemoteModel state layer must not import SwiftUI or MarkdownUI (keep views in Remote/CantripRemoteViews.swift).",
    ),
    (
        "Clients/CantripIOS/Sources/Remote/CantripRemoteModel+*.swift",
        ("SwiftUI", "MarkdownUI"),
        "CantripRemoteModel extensions must stay view-free (keep SwiftUI views in Remote/CantripRemoteViews.swift).",
    ),
    (
        "Clients/CantripIOS/Sources/Chat/ChatViewModel.swift",
        ("MarkdownUI",),
        "ChatViewModel must not depend on MarkdownUI rendering components.",
    ),
]


def check_module_boundaries(root: Path) -> list[Finding]:
    findings: list[Finding] = []
    for glob_pattern, forbidden_imports, reason in MODULE_BOUNDARY_RULES:
        for swift_file in sorted(root.glob(glob_pattern)):
            if not swift_file.is_file():
                continue
            rel = str(swift_file.relative_to(root))
            code = strip_swift_comments_preserve_lines(swift_file.read_text(encoding="utf-8"))
            for idx, ln in enumerate(code.splitlines(), 1):
                m = re.match(r"^\s*import\s+([A-Za-z0-9_]+)\b", ln)
                if m and m.group(1) in forbidden_imports:
                    findings.append(Finding(
                        "module-boundaries",
                        rel,
                        idx,
                        f"Forbidden `import {m.group(1)}` violates module boundary `{glob_pattern}`.",
                        reason,
                    ))
    return findings


# ---------------------------------------------------------------------------
# Rule 9: Max Swift file-size ceiling (`file-size-guard`)
# ---------------------------------------------------------------------------

SIZE_BASELINE_REL = "Scripts/check-size-baseline.json"
DEFAULT_MAX_SWIFT_LINES = 2200


def collect_oversized_files(root: Path, max_lines: int = DEFAULT_MAX_SWIFT_LINES) -> dict[str, int]:
    oversized: dict[str, int] = {}
    for rel_dir in TIMER_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = str(swift_file.relative_to(root))
            count = len(swift_file.read_text(encoding="utf-8").splitlines())
            if count > max_lines:
                oversized[rel] = count
    return dict(sorted(oversized.items()))


def write_size_baseline(root: Path, max_lines: int = DEFAULT_MAX_SWIFT_LINES) -> Path:
    baseline_path = root / SIZE_BASELINE_REL
    payload = {
        "comment": (
            f"Per-file ceiling for pre-existing non-test Swift files exceeding the {max_lines}-line "
            "modularization limit. Ceilings may only shrink; split any file before growing it past "
            f"{max_lines} lines."
        ),
        "maxLines": max_lines,
        "files": collect_oversized_files(root, max_lines=max_lines),
    }
    baseline_path.write_text(json.dumps(payload, indent=2, sort_keys=False) + "\n", encoding="utf-8")
    return baseline_path


def check_file_sizes(root: Path) -> list[Finding]:
    baseline_path = root / SIZE_BASELINE_REL
    if not baseline_path.exists():
        return []
    try:
        data = json.loads(baseline_path.read_text(encoding="utf-8"))
        max_lines = int(data.get("maxLines", DEFAULT_MAX_SWIFT_LINES))
        exempt: dict[str, int] = {k: int(v) for k, v in data.get("files", {}).items()}
    except Exception as exc:
        return [Finding(
            "file-size-guard",
            SIZE_BASELINE_REL,
            None,
            f"Could not parse `{SIZE_BASELINE_REL}`: {exc}",
            "Regenerate with `python3 Scripts/check.py --update-size-baseline`.",
        )]

    findings: list[Finding] = []
    for rel_dir in TIMER_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = str(swift_file.relative_to(root))
            count = len(swift_file.read_text(encoding="utf-8").splitlines())
            ceiling = exempt.get(rel, max_lines)
            if count > ceiling:
                findings.append(Finding(
                    "file-size-guard",
                    rel,
                    None,
                    f"Swift file has {count} lines (limit {ceiling}).",
                    "Extract a focused domain extension/module into the feature directory instead of growing a hub file.",
                ))
    return findings


# ---------------------------------------------------------------------------
# Rule 10: SwiftUI Release stack-safety guard (`swiftui-stack-safety`)
# ---------------------------------------------------------------------------

IOS_SWIFTUI_SCAN_ROOTS = (
    "Clients/CantripIOS/Sources",
    "Clients/CantripFamiliar/Sources",
)

ALL_SWIFTUI_SCAN_ROOTS = (
    "Sources/Cantrip",
    "Clients/CantripIOS/Sources",
    "Clients/CantripFamiliar/Sources",
    "Clients/CantripGatewayMac/Sources",
    "Clients/CantripGatewayMac/Embedded",
)

SWIFTUI_VIEW_BODY_DECL_RX = re.compile(
    r"(?:\bvar\s+\w+\s*:\s*some\s+View|\bfunc\s+\w+[^{]*->\s*some\s+View)\s*\{",
)

SWIFTUI_STACK_MODIFIER_RX = re.compile(
    r"^\s*\.(sheet|fullScreenCover|alert|confirmationDialog|onChange|onReceive|"
    r"onAppear|task|overlay|background|toolbar|safeAreaInset|modifier|"
    r"environment|animation|transition|popover)\b",
)

SWIFTUI_MODAL_MODIFIER_RX = re.compile(
    r"^\s*\.(sheet|fullScreenCover|alert|confirmationDialog)\b",
)

SWIFTUI_ALLOW_STACK_RX = re.compile(r"//\s*check:allow-swiftui-chain\s*:\s*\S+")
MAX_IOS_MODIFIER_CHAIN = 24
MAX_MODAL_MODIFIER_CHAIN = 14


def check_swiftui_stack_safety(root: Path) -> list[Finding]:
    """Prevents monolithic SwiftUI modifier/modal chains that overflow iOS's 1 MB Release stack."""
    findings: list[Finding] = []
    for rel_dir in ALL_SWIFTUI_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        is_ios_target = rel_dir in IOS_SWIFTUI_SCAN_ROOTS
        for swift_file in sorted(base.rglob("*.swift")):
            raw = swift_file.read_text(encoding="utf-8")
            if "SwiftUI" not in raw:
                continue
            code = strip_swift_comments_and_strings(raw)
            raw_lines = raw.splitlines()
            rel = str(swift_file.relative_to(root))

            for decl in SWIFTUI_VIEW_BODY_DECL_RX.finditer(code):
                decl_line = line_number_at(code, decl.start())
                prev_raw = raw_lines[decl_line - 2] if decl_line >= 2 else ""
                cur_raw = raw_lines[decl_line - 1] if decl_line >= 1 else ""
                if SWIFTUI_ALLOW_STACK_RX.search(prev_raw) or SWIFTUI_ALLOW_STACK_RX.search(cur_raw):
                    continue
                body = extract_brace_block(code, decl.end() - 1)
                if not body:
                    continue

                by_indent: dict[int, int] = {}
                modals_by_indent: dict[int, int] = {}
                for ln in body.splitlines():
                    if SWIFTUI_STACK_MODIFIER_RX.match(ln):
                        ind = len(ln) - len(ln.lstrip(" "))
                        by_indent[ind] = by_indent.get(ind, 0) + 1
                        if SWIFTUI_MODAL_MODIFIER_RX.match(ln):
                            modals_by_indent[ind] = modals_by_indent.get(ind, 0) + 1

                max_modals = max(modals_by_indent.values(), default=0)
                if max_modals > MAX_MODAL_MODIFIER_CHAIN:
                    findings.append(Finding(
                        "swiftui-stack-safety",
                        rel,
                        decl_line,
                        f"SwiftUI view body chains {max_modals} modal modifiers (limit {MAX_MODAL_MODIFIER_CHAIN}) on a single expression.",
                        "Extract groups of `.sheet`/`.fullScreenCover`/`.alert` modifiers into shallow `ViewModifier` structs so Release arm64 builds stay well under iOS's 1 MB main-thread stack.",
                    ))
                    continue

                max_chain = max(by_indent.values(), default=0)
                if is_ios_target and max_chain > MAX_IOS_MODIFIER_CHAIN:
                    findings.append(Finding(
                        "swiftui-stack-safety",
                        rel,
                        decl_line,
                        f"iOS SwiftUI view body chains {max_chain} state/layout modifiers (limit {MAX_IOS_MODIFIER_CHAIN}) on a single expression.",
                        "Extract modifier/observer groups into separate `ViewModifier` structs or child views to prevent Release `___chkstk_darwin` stack overflow on physical iOS devices.",
                    ))
    return findings


# ---------------------------------------------------------------------------
# Rule 11: macOS `.fullSizeContentView` window construction z-order guard
# ---------------------------------------------------------------------------

MACOS_WINDOW_SCAN_ROOTS = (
    "Sources/Cantrip",
    "Clients/CantripGatewayMac/Sources",
    "Clients/CantripGatewayMac/Embedded",
)

NSWINDOW_CVC_RX = re.compile(r"\b(\w+)\s*=\s*NSWindow\s*\(\s*contentViewController\s*:")


def check_macos_fullsize_window_init(root: Path) -> list[Finding]:
    """Flags `NSWindow(contentViewController:)` followed by adding `.fullSizeContentView`.

    AppKit can order `contentView` above `NSTitlebarContainerView` when `.fullSizeContentView`
    is added after `NSWindow(contentViewController:)`, covering traffic lights and toolbar controls.
    """
    findings: list[Finding] = []
    for rel_dir in MACOS_WINDOW_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            raw = swift_file.read_text(encoding="utf-8")
            if "NSWindow(contentViewController:" not in raw or "fullSizeContentView" not in raw:
                continue
            code = strip_swift_comments_preserve_lines(raw)
            lines = code.splitlines()
            rel = str(swift_file.relative_to(root))
            for idx, ln in enumerate(lines):
                m = NSWINDOW_CVC_RX.search(ln)
                if not m:
                    continue
                var_name = m.group(1)
                window_slice = "\n".join(lines[idx : min(len(lines), idx + 20)])
                mutates_fullsize = re.search(
                    rf"\b{re.escape(var_name)}\.styleMask\b[^\n]*\.fullSizeContentView\b",
                    window_slice,
                )
                if mutates_fullsize and "ensureTitlebarAboveContentView" not in window_slice:
                    findings.append(Finding(
                        "macos-fullsize-window-init",
                        rel,
                        idx + 1,
                        f"`{var_name}` uses `NSWindow(contentViewController:)` and then mutates `styleMask` to include `.fullSizeContentView`.",
                        "Construct `NSWindow(contentRect:styleMask:backing:defer:)` with `.fullSizeContentView` BEFORE attaching `contentViewController` (or call `ensureTitlebarAboveContentView`) so `NSTitlebarContainerView` stays above `contentView`.",
                    ))
    return findings


# ---------------------------------------------------------------------------
# Rule 12: Preflight-first microphone/speech authorization guard
# ---------------------------------------------------------------------------

VOICE_AUTH_SCAN_ROOTS = (
    "Clients/CantripGatewayMac/Sources",
    "Clients/CantripGatewayMac/Embedded",
    "Clients/CantripIOS/Sources",
    "Clients/CantripFamiliar/Sources",
)

VOICE_AUTH_ALLOWED_FILES = {
    "Clients/CantripIOS/Sources/VoiceController.swift",
}

VOICE_PROMPT_API_RX = re.compile(
    r"\b(?:AVCaptureDevice\.requestAccess\s*\(\s*for\s*:\s*\.audio"
    r"|AVAudioApplication\.requestRecordPermission\b"
    r"|SFSpeechRecognizer\.requestAuthorization\b)"
)

VOICE_LEGACY_STARTUP_AUTH_RX = re.compile(r"\.requestAuth\s*\(")


def check_voice_mic_startup_auth(root: Path) -> list[Finding]:
    """Prevents unpreflighted or startup microphone/speech TCC prompts in client code.

    All interactive mic/speech prompts in shared client apps must go through
    `VoiceAuthorizationClient` in `VoiceController.swift`, which preflights status,
    suppresses prompts under automated/QA/UI-test launches, and prevents retry loops.
    """
    findings: list[Finding] = []
    for rel_dir in VOICE_AUTH_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = str(swift_file.relative_to(root))
            raw = swift_file.read_text(encoding="utf-8")
            code = strip_swift_comments_and_strings(raw)
            if rel not in VOICE_AUTH_ALLOWED_FILES:
                for m in VOICE_PROMPT_API_RX.finditer(code):
                    findings.append(Finding(
                        "voice-mic-startup-auth",
                        rel,
                        line_number_at(code, m.start()),
                        f"Direct voice/microphone authorization prompt `{m.group(0).strip()}` outside `VoiceAuthorizationClient`.",
                        "Route microphone and speech authorization through `VoiceAuthorizationClient` in `Clients/CantripIOS/Sources/VoiceController.swift` so preflight, automated-launch suppression, and single-prompt guards always apply.",
                    ))
            for m in VOICE_LEGACY_STARTUP_AUTH_RX.finditer(code):
                findings.append(Finding(
                    "voice-mic-startup-auth",
                    rel,
                    line_number_at(code, m.start()),
                    "Legacy eager `.requestAuth()` call risks automatic startup/QA microphone TCC prompts.",
                    "Remove eager startup/view-appear auth calls; request microphone access lazily on explicit user mic action via `VoiceController.startListening`.",
                ))

    controller_path = root / "Clients/CantripIOS/Sources/VoiceController.swift"
    if controller_path.exists():
        ctrl_code = strip_swift_comments_preserve_lines(controller_path.read_text(encoding="utf-8"))
        for required_symbol in (
            "isAutomatedLaunch",
            "LiveVoicePromptGate",
            "AVCaptureDevice.authorizationStatus(for: .audio)",
        ):
            if required_symbol not in ctrl_code:
                findings.append(Finding(
                    "voice-mic-startup-auth",
                    "Clients/CantripIOS/Sources/VoiceController.swift",
                    None,
                    f"`VoiceController.swift` is missing required preflight/single-prompt guard `{required_symbol}`.",
                    "Keep `VoiceAuthorizationClient.live` preflighting microphone status, suppressing prompts under automated/QA launches, and gating prompts through `LiveVoicePromptGate`.",
                ))
    return findings


# ---------------------------------------------------------------------------
# Runner / CLI
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Rule 12: Normalized turn-event contract (`turn-contract`)
# ---------------------------------------------------------------------------

TURN_CONTRACT = "Specs/turn-events/turn-events.v1.json"
TURN_CAPABILITIES = "Specs/turn-events/capabilities.v1.json"
TURN_FIXTURE_SCRIPT = "Specs/turn-events/make_fixtures.py"
TURN_REFERENCE = "Verification/reference/turn_contract.py"
TURN_SWIFT = "Sources/Cantrip/TurnEvents.swift"
TURN_SWIFT_POLICY = "Sources/Cantrip/ContextCheckpoint.swift"
TURN_WINDOWS_DIR = "Clients/CantripGatewayMac/windows"
TURN_TS = f"{TURN_WINDOWS_DIR}/src/main/host/turnEvents.ts"
TURN_TS_ENGINE = f"{TURN_WINDOWS_DIR}/src/main/host/checkpointEngine.ts"
TURN_CONTRACT_FIX = (
    "Change `Specs/turn-events/turn-events.v1.json` and both hosts together (Swift `TurnEvents.swift`, "
    "Windows `turnEvents.ts` / `checkpointEngine.ts`), then run `python3 Specs/turn-events/make_fixtures.py`."
)


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _quoted(text: str) -> list[str]:
    return re.findall(r'"([^"\\]*)"', text)


def _block_after(source: str, anchor: str, opener: str, closer: str) -> str | None:
    """The text between `opener` and its matching `closer`, starting at the first one after `anchor`."""
    start = source.find(anchor)
    if start < 0:
        return None
    begin = source.find(opener, start + len(anchor))
    if begin < 0:
        return None
    depth = 0
    for index in range(begin, len(source)):
        if source[index] == opener:
            depth += 1
        elif source[index] == closer:
            depth -= 1
            if depth == 0:
                return source[begin + 1:index]
    return None


def _number(text: str) -> int | None:
    """An integer literal, or a product of them (`60 * 60`, `180_000`)."""
    parts = [part.strip().replace("_", "") for part in text.split("*")]
    if not parts or not all(part.isdigit() for part in parts):
        return None
    value = 1
    for part in parts:
        value *= int(part)
    return value


def _swift_turn_declarations(events: str, policy: str) -> dict:
    out: dict = {}
    version = re.search(r"enum TurnEventContract\s*\{\s*static let version = (\d+)", events)
    out["version"] = int(version.group(1)) if version else None
    for key, anchor in (("events", "enum TurnEvent:"), ("decisions", "enum CheckpointDecision:")):
        scope = events[events.find(anchor):] if anchor in events else ""
        names = _block_after(scope, "static let typeNames =", "[", "]")
        out[key] = _quoted(names) if names is not None else None
    capabilities = events[events.find("struct BackendTurnCapabilities"):] if "struct BackendTurnCapabilities" in events else ""
    fields = _block_after(capabilities, "static let fieldNames =", "[", "]")
    out["fields"] = _quoted(fields) if fields is not None else None
    out["values"] = {}
    for field, enum in (("noteDelivery", "NoteDelivery"), ("contextUsage", "ContextUsage"),
                        ("sessionReset", "SessionReset"), ("backgroundWork", "BackgroundWork")):
        body = _block_after(capabilities, f"enum {enum}:", "{", "}")
        cases: list[str] = []
        for line in strip_swift_comments_preserve_lines(body or "").splitlines():
            found = re.match(r"\s*case\s+(.+)", line)
            if found:
                cases += [name.strip().strip("`") for name in found.group(1).split(",") if name.strip()]
        out["values"][field] = cases
    out["policy"] = {}
    body = _block_after(policy, "struct ContextCheckpointPolicy", "{", "}") or ""
    depth = 0
    for line in strip_swift_comments_preserve_lines(body).splitlines():
        if depth == 0:
            found = re.match(r"^\s*var (\w+)(?::\s*\w+)?\s*=\s*(.+)$", line)
            if found:
                name, value = found.group(1), found.group(2).strip()
                out["policy"][name] = {"true": True, "false": False}.get(value, _number(value))
        depth += line.count("{") - line.count("}")
    return out


def _typescript_turn_declarations(events: str, engine: str) -> dict:
    out: dict = {}
    version = re.search(r"TURN_EVENT_CONTRACT_VERSION\s*=\s*(\d+)", events)
    out["version"] = int(version.group(1)) if version else None
    for key, constant in (("events", "TURN_EVENT_TYPES"), ("decisions", "CHECKPOINT_DECISION_TYPES")):
        names = _block_after(events, f"export const {constant} =", "[", "]")
        out[key] = _quoted(names) if names is not None else None
    interface = _block_after(events, "export interface BackendTurnCapabilities", "{", "}") or ""
    out["fields"] = []
    out["values"] = {}
    for name, values in re.findall(r"^\s*(\w+):\s*([^;]+);", interface, re.MULTILINE):
        out["fields"].append(name)
        out["values"][name] = _quoted(values)
    out["rows"] = {}
    rows = _block_after(events, "export const WINDOWS_TURN_CAPABILITIES", "{", "}")
    for backend, body in re.findall(r'"([^"]+)":\s*\{([^}]*)\}', "{" + (rows or "") + "}"):
        out["rows"][backend] = dict(re.findall(r'(\w+):\s*"([^"]*)"', body))
    out["policy"] = {}
    body = _block_after(engine, "export const DEFAULT_CHECKPOINT_POLICY", "{", "}") or ""
    for name, value in re.findall(r"^\s*(\w+):\s*([^,\n]+),", body, re.MULTILINE):
        value = value.strip()
        out["policy"][name] = {"true": True, "false": False}.get(value, _number(value))
    return out


def _proof_exists(root: Path, host: str, proof: str) -> bool:
    if host == "macOS":
        name, _, test = proof.partition("/")
        path = root / "Tests/DuplexVoiceTests" / f"{name}.swift"
        return bool(test) and path.exists() and re.search(rf"\bfunc {re.escape(test)}\(", read_text(path)) is not None
    file, _, title = proof.partition(": ")
    path = root / TURN_WINDOWS_DIR / file
    return bool(title) and path.exists() and f'it("{title}"' in read_text(path)


def check_turn_contract(root: Path) -> list[Finding]:
    contract_path = root / TURN_CONTRACT
    if not contract_path.exists():
        return []
    findings: list[Finding] = []

    def fail(path: str, message: str, fix: str = TURN_CONTRACT_FIX) -> None:
        findings.append(Finding("turn-contract", path, None, message, fix))

    try:
        contract = json.loads(read_text(contract_path))
    except ValueError as error:
        fail(TURN_CONTRACT, f"The contract is not valid JSON: {error}")
        return findings

    import importlib.util

    spec = importlib.util.spec_from_file_location("cantrip_turn_contract_check", root / TURN_REFERENCE)
    if spec is None or spec.loader is None or not (root / TURN_REFERENCE).exists():
        fail(TURN_REFERENCE, "The reference implementation of the turn-event contract is missing.")
        return findings
    reference = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(reference)

    problems = reference.contract_problems(contract)
    for problem in problems:
        fail(TURN_CONTRACT, problem)
    if problems:
        # The declarations below can't be compared against a contract that is not well formed.
        return findings

    wanted = {
        "version": contract["version"],
        "events": list(contract["events"]),
        "decisions": list(contract["decisions"]),
        "fields": list(contract["capabilities"]["fields"]),
        "values": {name: list(field["values"]) for name, field in contract["capabilities"]["fields"].items()},
        "policy": contract["policy"],
    }
    swift_events, swift_policy = root / TURN_SWIFT, root / TURN_SWIFT_POLICY
    ts_events, ts_engine = root / TURN_TS, root / TURN_TS_ENGINE
    declared = []
    if swift_events.exists() and swift_policy.exists():
        declared.append(("Swift", TURN_SWIFT, TURN_SWIFT_POLICY,
                         _swift_turn_declarations(read_text(swift_events), read_text(swift_policy))))
    else:
        fail(TURN_SWIFT, "The macOS host's turn-event declarations are missing.")
    if ts_events.exists() and ts_engine.exists():
        declared.append(("TypeScript", TURN_TS, TURN_TS_ENGINE,
                         _typescript_turn_declarations(read_text(ts_events), read_text(ts_engine))))
    else:
        fail(TURN_TS, "The Windows host's turn-event declarations are missing.")

    for language, path, policy_path, found in declared:
        if found["version"] != wanted["version"]:
            fail(path, f"{language} declares contract version {found['version']!r}; the contract is version {wanted['version']!r}.")
        for key, what in (("events", "turn events"), ("decisions", "checkpoint decisions"), ("fields", "capability fields")):
            if found[key] != wanted[key]:
                fail(path, f"{language} {what} are {found[key]!r}; the contract names {wanted[key]!r}.")
        for name, values in wanted["values"].items():
            if found["values"].get(name) != values:
                fail(path, f"{language} capability `{name}` takes {found['values'].get(name)!r}; the contract says {values!r}.")
        for name, value in wanted["policy"].items():
            if found["policy"].get(name) != value:
                fail(policy_path, f"{language} policy default `{name}` is {found['policy'].get(name)!r}; the contract says {value!r}.")

    table_path = root / TURN_CAPABILITIES
    try:
        table = json.loads(read_text(table_path))
    except (OSError, ValueError) as error:
        fail(TURN_CAPABILITIES, f"The capability table is missing or not valid JSON: {error}")
        return findings
    for problem in reference.table_problems(contract, table):
        fail(TURN_CAPABILITIES, problem)
    for host, rows in (table.get("hosts") or {}).items():
        for backend, row in (rows if isinstance(rows, dict) else {}).items():
            if not isinstance(row, dict) or row.get("hosted") is False:
                continue
            proof = row.get("proof")
            if proof and not _proof_exists(root, host, proof):
                fail(TURN_CAPABILITIES, f"{host}/{backend} names a proof test that does not exist: {proof}",
                     "Name the conformance test that proves the row (`Class/testName` in Tests/DuplexVoiceTests, or "
                     "`tests/file.test.ts: title` in the Windows host), or declare the row unsupported with a `gap`.")
            if host == "Windows":
                for language, path, _, found in declared:
                    if language != "TypeScript":
                        continue
                    ts_row = found["rows"].get(backend)
                    table_row = {name: row.get(name) for name in wanted["fields"]}
                    if ts_row != table_row:
                        fail(path, f"`WINDOWS_TURN_CAPABILITIES[{backend!r}]` is {ts_row!r}; `capabilities.v1.json` says {table_row!r}.")

    script = root / TURN_FIXTURE_SCRIPT
    if script.exists():
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([sys.executable, str(script), "--check"], cwd=root, env=env, capture_output=True, text=True)
        if result.returncode != 0:
            detail = (result.stdout + result.stderr).strip().splitlines()
            fail("Specs/turn-events/fixtures/turns.json",
                 "The shared fixtures do not match the contract's reference engine: " + (detail[-1] if detail else "no output"),
                 "Run `python3 Specs/turn-events/make_fixtures.py`, then the Swift and Windows conformance tests.")
    else:
        fail(TURN_FIXTURE_SCRIPT, "The fixture generator is missing.")
    return findings


# ---------------------------------------------------------------------------
# Rule 12b: One contract for every agent backend (`backend-contract`)
# ---------------------------------------------------------------------------
BACKEND_CONTRACT_FIX = (
    "Fix the adapter, or record the backend's new wire in Specs/turn-events/fixtures/backends/. Declare an item unsupported in "
    "`capabilities.v1.json` only if the backend truly lacks it (BACKEND-ONBOARDING.md, section 7)."
)


def _backend_contract(root: Path):
    import importlib.util

    path = root / "Scripts/backend_contract.py"
    spec = importlib.util.spec_from_file_location("cantrip_backend_contract", path)
    if not path.exists() or spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def check_backend_contract(root: Path, run_swift: bool = False) -> tuple[list[Finding], list[str]]:
    """The contract's files everywhere, and the replay through the real adapters where Swift runs."""
    if not (root / TURN_CONTRACT).exists():
        return [], []
    contract = _backend_contract(root)
    if contract is None:
        return [Finding("backend-contract", "Scripts/backend_contract.py", None, "The backend contract check is missing.", BACKEND_CONTRACT_FIX)], []
    findings = [Finding("backend-contract", path, None, problem, BACKEND_CONTRACT_FIX) for path, problem in contract.static_problems(root)]
    if findings or not run_swift:
        return findings, []
    if not contract.can_run(root):
        return [], ["backend contract: files checked; the replay needs macOS"]
    if os.environ.get("CANTRIP_BACKEND_CONTRACT_IN_GATE") == "1":
        return [], ["backend contract: replayed by the gate's own suite-backend-contract"]
    passed, _, summary, failures = contract.run_suite(root)
    if passed:
        return [], [summary]
    return [Finding("backend-contract", contract.SUITE, None, line, BACKEND_CONTRACT_FIX) for line in failures + ([summary] if summary else [])], []


# ---------------------------------------------------------------------------
# Rule 13: A tuple binding whose closure reads a name the binding declares
# ---------------------------------------------------------------------------

# Everything the hosted Macs compile with SwiftPM.
SELF_SHADOW_SCAN_ROOTS = ("Sources", "Tests")
# A plain statement only: after `if let` or `guard let`, the brace opens a block, not a closure.
TUPLE_BINDING_RX = re.compile(r"^[ \t]*(?:let|var)\s*\(([\w\s,]+)\)\s*=[^\n={}]*\{", re.MULTILINE)


def check_swift_self_shadow(root: Path) -> list[Finding]:
    """Flags `let (tabs, notes) = lock.withLock { (away, notes) }`, which older Swift can't compile."""
    findings: list[Finding] = []
    for rel_dir in SELF_SHADOW_SCAN_ROOTS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            raw = swift_file.read_text(encoding="utf-8")
            if not TUPLE_BINDING_RX.search(raw):
                continue
            code = strip_swift_comments_and_strings(raw)
            for m in TUPLE_BINDING_RX.finditer(code):
                body = (extract_brace_block(code, m.end() - 1) or "").strip()
                # With statements of its own the closure is checked apart from the binding, and compiles.
                if ";" in body or re.search(r"\b(?:let|var|return|if|guard|for|switch)\b", body):
                    continue
                for name in (n.strip() for n in m.group(1).split(",")):
                    # `x.name` and the label `name:` don't read the variable.
                    if name in ("", "_") or not re.search(rf"(?<![\w.]){re.escape(name)}\b(?!\s*:)", body):
                        continue
                    findings.append(Finding(
                        "swift-self-shadow",
                        str(swift_file.relative_to(root)),
                        line_number_at(code, m.start()),
                        f"`{name}` is declared by this binding and read inside its closure; GitHub's older Swift compiler rejects that.",
                        f"Give the new value another name, or write `Self.{name}` / `self.{name}` in the closure.",
                    ))
    return findings


RETIRED_MAC_APP = "gateway" + " mac"
RETIREMENT_WORDS = re.compile(r"standalone|retired|retiring|decommissioned|formerly", re.IGNORECASE)


def check_retired_mac_app(root: Path) -> list[Finding]:
    """The standalone Mac client is retired: only lines that say so may name it."""
    listing = subprocess.run(["git", "grep", "-n", "-I", "-i", "--untracked", RETIRED_MAC_APP],
                             cwd=root, capture_output=True, text=True)
    if listing.returncode not in (0, 1):
        return [Finding("retired-mac-app", ".", 0, f"git grep failed: {listing.stderr.strip()}",
                        "Run make check inside a git checkout.")]
    findings: list[Finding] = []
    for row in listing.stdout.splitlines():
        path, line, text = row.split(":", 2)
        if not RETIREMENT_WORDS.search(text):
            findings.append(Finding(
                "retired-mac-app", path, int(line), "Names the retired standalone Mac client.",
                "Say Cantrip's Home window (embedded in Cantrip.app), or say on that line that the app is retired."))
    return findings


TEMP_HOME = re.compile(r"HOME=[\"']?\$\$?\(mktemp|mkdtemp\(.*cantrip-verify-home")
TEMP_FOLDER = re.compile(r"\bmktemp\s+(-\w+\s+)*-\w*d")
TEMP_HOME_TESTS = ("Tests/TempHomeTests/", "Tests/CheckLinterTests/")


def check_temp_home(root: Path) -> list[Finding]:
    """Temporary folders of tests and scripts are removed on every way out (Scripts/with-temp-home)."""
    listing = subprocess.run(["git", "grep", "-l", "-I", "--untracked", "-E", "mktemp|mkdtemp"],
                             cwd=root, capture_output=True, text=True)
    if listing.returncode not in (0, 1):
        return [Finding("temp-home", ".", 0, f"git grep failed: {listing.stderr.strip()}",
                        "Run make check inside a git checkout.")]
    findings: list[Finding] = []
    for path in listing.stdout.splitlines():
        if path.startswith(TEMP_HOME_TESTS) or path.endswith((".md", ".json", ".jsonl")) or path in ("Scripts/check.py", "Scripts/with-temp-home"):
            continue
        text = (root / path).read_text(errors="replace")
        makefile = Path(path).name == "Makefile"
        shell = path.endswith(".sh") or re.match(r"#!.*\b(ba|z)?sh\b", text) is not None
        trapped = re.search(r"^\s*trap\s.*\bEXIT\b", text, re.M) is not None
        for number, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            if TEMP_HOME.search(line) or (TEMP_FOLDER.search(line) and (makefile or (shell and not trapped))):
                findings.append(Finding(
                    "temp-home", path, number, "A temporary folder that stays behind after a failure, an interruption or a kill.",
                    "Run the command through Scripts/with-temp-home (a recipe: add its target to WITH_TEST_HOME and use "
                    "$$TEST_HOME). A script's scratch folder needs at least a trap on EXIT."))
    return findings


def check_verification_lists(root: Path) -> list[Finding]:
    """What two branches' entries can break after a clean merge: an ID used twice, a damaged file."""
    folder = root / "Verification"
    if not (folder / "gate" / "lists.py").is_file():
        return []
    sys.path.insert(0, str(folder))
    try:
        from gate import lists
    finally:
        sys.path.remove(str(folder))
    return [Finding("verification-lists", *problem.split(": ", 1)[:1], None, problem.split(": ", 1)[1],
                    "One file per entry, named <id>.json, with an ID nothing else has (Verification/README.md).")
            for problem in lists.problems(root)]


def run_all_checks(
    root: Path,
    base_ref: str | None = None,
    run_typecheck: bool = True,
    force_typecheck: bool = False,
    require_typecheck_deps: bool = False,
    run_privacy: bool = True,
    privacy_script: Path | None = None,
    run_swift: bool = False,
) -> tuple[list[Finding], list[str]]:
    findings: list[Finding] = []
    notes: list[str] = []

    findings.extend(check_mascot_parity(root))
    findings.extend(check_watch_network(root))
    findings.extend(check_siri_intent_names(root))
    findings.extend(check_watch_audio_activation(root))
    findings.extend(check_timers(root))
    findings.extend(check_feature_map(root))
    findings.extend(check_module_boundaries(root))
    findings.extend(check_file_sizes(root))
    findings.extend(check_swiftui_stack_safety(root))
    findings.extend(check_macos_fullsize_window_init(root))
    findings.extend(check_voice_mic_startup_auth(root))
    findings.extend(check_turn_contract(root))
    bc_findings, bc_notes = check_backend_contract(root, run_swift=run_swift)
    findings.extend(bc_findings)
    notes.extend(bc_notes)
    findings.extend(check_swift_self_shadow(root))
    findings.extend(check_retired_mac_app(root))
    findings.extend(check_temp_home(root))
    findings.extend(check_verification_lists(root))

    if run_typecheck:
        changed = _changed_files(root, base_ref) if not force_typecheck else set()
        tc_findings, tc_notes = check_windows_typecheck(
            root,
            changed=changed,
            force=force_typecheck,
            require_deps=require_typecheck_deps,
        )
        findings.extend(tc_findings)
        notes.extend(tc_notes)

    if run_privacy:
        p_findings, p_notes = check_privacy_hook(root, base_ref=base_ref, privacy_script=privacy_script)
        findings.extend(p_findings)
        notes.extend(p_notes)

    return findings, notes


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Cantrip fast deterministic linter (`make check`).")
    parser.add_argument("--root", default=".", help="Repository root directory (default: cwd).")
    parser.add_argument("--base", default=None, help="Git base ref for changed-file / privacy checks (e.g. origin/main).")
    parser.add_argument("--typecheck", action="store_true", help="Always run Windows `npm run typecheck` even if unchanged.")
    parser.add_argument("--no-typecheck", action="store_true", help="Skip Windows `npm run typecheck`.")
    parser.add_argument("--require-typecheck", action="store_true", help="Fail if Windows node_modules is missing when triggered.")
    parser.add_argument("--no-privacy", action="store_true", help="Skip privacy scan hook.")
    parser.add_argument("--update-timer-baseline", action="store_true", help="Regenerate Scripts/check-timer-baseline.json.")
    parser.add_argument("--update-size-baseline", action="store_true", help="Regenerate Scripts/check-size-baseline.json.")
    parser.add_argument("--json", action="store_true", dest="json_output", help="Emit machine-readable JSON output.")
    args = parser.parse_args(list(argv) if argv is not None else None)

    root = Path(args.root).resolve()
    if args.update_timer_baseline:
        out = write_timer_baseline(root)
        print(f"Wrote {out.relative_to(root)}")
        return 0
    if args.update_size_baseline:
        out = write_size_baseline(root)
        print(f"Wrote {out.relative_to(root)}")
        return 0

    base_ref = args.base or os.environ.get("CANTRIP_CHECK_BASE", "").strip() or None

    t0 = time.monotonic()
    findings, notes = run_all_checks(
        root=root,
        base_ref=base_ref,
        run_typecheck=not args.no_typecheck,
        force_typecheck=args.typecheck or os.environ.get("CANTRIP_CHECK_TYPECHECK") == "1",
        require_typecheck_deps=args.require_typecheck,
        run_privacy=not args.no_privacy,
        run_swift=True,
    )
    elapsed_ms = int((time.monotonic() - t0) * 1000)

    if args.json_output:
        print(json.dumps({
            "ok": len(findings) == 0,
            "elapsedMs": elapsed_ms,
            "notes": notes,
            "findings": [asdict(f) for f in findings],
        }, indent=2))
    else:
        if findings:
            print(f"make check FAILED ({len(findings)} issue(s) in {elapsed_ms} ms):")
            for finding in findings:
                print(finding.format_text())
        else:
            extra = f" ({'; '.join(notes)})" if notes else ""
            print(f"make check passed (0 issues in {elapsed_ms} ms){extra}")

    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main())
