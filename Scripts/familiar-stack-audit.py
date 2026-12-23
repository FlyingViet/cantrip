#!/usr/bin/env python3
"""Archives Familiar in Release and audits its arm64 view bodies' stack frames (`cantrip-verify run familiar-stack-audit`).

The audit is the one in Scripts/ios-release-launch-check.py. The archive is unsigned, goes nowhere
and is deleted afterwards. Its negative control is the same audit with no frame allowed any dynamic
stack: it must report view bodies, or the audit isn't reading any.
"""

from __future__ import annotations

import os
import runpy
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / "Clients/CantripFamiliar"


def main() -> int:
    check = runpy.run_path(str(ROOT / "Scripts/ios-release-launch-check.py"), run_name="launch_check")
    audit, refused = check["audit_archive_stack_frames"], check["LaunchCheckError"]
    env = dict(os.environ)
    subprocess.run(["xcodegen", "generate", "--quiet"], cwd=PROJECT, check=True)
    with tempfile.TemporaryDirectory(prefix="familiar-stack-audit-") as tmp:
        archive = Path(tmp) / "Familiar.xcarchive"
        built = subprocess.run(
            ["xcodebuild", "archive", "-quiet", "-project", "CantripFamiliar.xcodeproj", "-scheme", "CantripFamiliar",
             "-configuration", "Release", "-destination", "generic/platform=iOS", "-archivePath", str(archive),
             "-derivedDataPath", str(Path(tmp) / "DerivedData"), "CODE_SIGNING_ALLOWED=NO"], cwd=PROJECT)
        if built.returncode != 0:
            print(f"[stack-audit] the archive failed to build ({built.returncode})", file=sys.stderr)
            return 1
        try:
            audit(archive, env)
        except refused as error:
            print(f"[stack-audit] FAILED: {error}", file=sys.stderr)
            return 1
        try:
            audit(archive, env, max_allocas=-1)
        except refused:
            print("[stack-audit] negative control caught: release stack audit", flush=True)
            return 0
        print("[stack-audit] FAILED: an audit that allows nothing found nothing", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
