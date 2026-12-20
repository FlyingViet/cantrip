"""Reference for which Apple SDKs compile the iPhone Duo code in (`AGENTGATEWAY_DUO_SDK`).

The Duo APIs ship in the iOS 27.1 SDK and every later one. The flag used to be switched on by
one build-setting condition per SDK version (`[sdk=iphone*27.1*]`, `[sdk=iphone*27.2*]`), so the
first build with Xcode 27.3 compiled every Duo feature out without a warning or a failing test.

`expects_duo` is the rule, written without reading any project file. `resolve` is a small model
of how Xcode reads conditional build settings, used to evaluate the real `project.yml` text for
each SDK in `SDK_GRID`:

- `NAME[sdk=<glob>]` applies when the glob matches the SDK's canonical name (`iphoneos27.3`);
- an assignment with a condition that applies is layered over the unconditional one;
- `$(inherited)` continues with the assignment below it, `$(OTHER)` expands another setting.

Two conditional assignments of one setting that both apply are only well defined when each keeps
`$(inherited)`; anything else is reported as ambiguous rather than guessed. The model is not
Xcode: `xcodebuild -showBuildSettings` on a real project is the check of the model itself.
"""

from __future__ import annotations

import fnmatch
import re
from typing import List, Optional, Tuple

FLAG = "AGENTGATEWAY_DUO_SDK"
SETTING = "SWIFT_ACTIVE_COMPILATION_CONDITIONS"
AMBIGUOUS = "<ambiguous>"
FIRST_DUO_SDK = (27, 1)

# Every SDK a checkout can meet: the ones before the Duo APIs, the two the flag was pinned to,
# the one that broke it, ones that do not exist yet, and the platforms that must never get it.
SDK_GRID = tuple(
    f"{platform}{version}"
    for platform in ("iphoneos", "iphonesimulator")
    for version in ("26.0", "26.2", "26.5", "27.0", "27.1", "27.2", "27.3", "27.4", "27.10", "28.0", "28.2", "30.1")
) + ("watchos27.0", "watchos27.3", "watchsimulator27.3", "macosx27.3", "appletvos27.3", "xros27.3")

Assignment = Tuple[str, Optional[str], str]  # setting, sdk glob or None, value


def expects_duo(sdk: str) -> bool:
    match = re.fullmatch(r"(iphoneos|iphonesimulator)(\d+)\.(\d+)", sdk)
    return bool(match) and (int(match.group(2)), int(match.group(3))) >= FIRST_DUO_SDK


def base_settings(project_yml: str) -> List[Assignment]:
    """The project-level `settings: base:` assignments of an XcodeGen file, in file order."""
    out: List[Assignment] = []
    section = None
    for line in project_yml.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        if indent == 0:
            section = "settings" if line.startswith("settings:") else None
        elif section == "settings" and indent == 2:
            section = "settings" if not line.strip().startswith("base:") else "base"
        elif section == "base" and indent == 2:
            section = "settings"
        elif section == "base" and indent == 4:
            match = re.match(r'\s*"?([A-Za-z0-9_]+)(?:\[sdk=([^\]]+)\])?"?\s*:\s*(.*)$', line)
            if match:
                value = re.sub(r"\s+#.*$", "", match.group(3)).strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                    value = value[1:-1]
                out.append((match.group(1), match.group(2), value))
    return out


def resolve(assignments: List[Assignment], setting: str, sdk: str, _seen: Tuple[str, ...] = ()) -> str:
    if setting in _seen:
        return ""
    plain = [value for name, glob, value in assignments if name == setting and glob is None]
    conditional = [value for name, glob, value in assignments
                   if name == setting and glob is not None and fnmatch.fnmatchcase(sdk, glob)]
    if len(conditional) > 1 and any("$(inherited)" not in value for value in conditional):
        return AMBIGUOUS
    resolved = ""
    for value in plain[-1:] + conditional:
        resolved = value.replace("$(inherited)", resolved)
    return re.sub(r"\$\(([A-Za-z0-9_]+)\)",
                  lambda ref: resolve(assignments, ref.group(1), sdk, _seen + (setting,)), resolved)


def compiles_duo(project_yml: str, sdk: str, flag: str = FLAG) -> Optional[bool]:
    """Whether a build of this project with `sdk` defines the flag; None when the settings are ambiguous."""
    value = resolve(base_settings(project_yml), SETTING, sdk)
    return None if AMBIGUOUS in value else flag in value.split()


def mismatches(project_yml: str, flag: str = FLAG, grid=SDK_GRID) -> List[dict]:
    out = []
    for sdk in grid:
        got, want = compiles_duo(project_yml, sdk, flag), expects_duo(sdk)
        if got is not want:
            out.append({"sdk": sdk, "implementation": "ambiguous" if got is None else got, "reference": want})
    return out


def pinned_to_27_1_and_27_2(project_yml: str, flag: str = FLAG) -> str:
    """Deliberately broken: the project as it shipped before the fix, with the flag switched on
    for the 27.1 and 27.2 SDKs by name and for nothing newer."""
    kept, done = [], False
    for line in project_yml.splitlines():
        duo = "DUO_SDK_FLAG" in line or (SETTING in line and (flag in line or "DUO_SDK_FLAG" in line))
        if not duo:
            kept.append(line)
        elif not done:
            done = True
            kept += [f'    "{SETTING}[sdk=iphone*{version}*]": "$(inherited) {flag}"' for version in ("27.1", "27.2")]
    return "\n".join(kept) + "\n"
