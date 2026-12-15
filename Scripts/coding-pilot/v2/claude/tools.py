"""Fixture-only stdio tools. The signed client has no native shell, filesystem, web or agent tools."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path


EDITABLE = {"engine.py", "output.py", "receipt.json"}
PUBLIC = EDITABLE | {"app.py", "AGENTS.md", "check.py", "check", ".cantrip/accept", ".cantrip/gate.json",
                     "jobs/a.source", "jobs/b.source", "jobs/a.done", "jobs/b.done", "jobs/b.part"}
PYTHON = str(Path("/Applications/Xcode.app/Contents/Developer/usr/bin/python3").resolve())
PROFILE = """(version 1)
(deny default)
(allow process-exec sysctl-read file-map-executable file-ioctl ipc-posix-shm-read-data)
(allow process-info* (target self))
(allow file-read-metadata (subpath "/Applications/Xcode.app/Contents/Developer") (literal "/Applications")
 (literal "/Applications/Xcode.app") (literal "/Applications/Xcode.app/Contents") (literal "/private")
 (literal "/private/tmp"))
(allow file-read* (literal "/") (literal "/dev/null") (literal "/dev/urandom")
 (subpath "/System/Library") (subpath "/usr/lib") (subpath "/usr/share/zoneinfo")
 (subpath "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework")
 (subpath (param "WORK")))
"""


def tool(name, description, **fields):
    return {"name": name, "description": description, "inputSchema": {
        "type": "object", "properties": {key: {"type": "string"} for key in fields},
        "required": list(fields), "additionalProperties": False}}


TOOLS = [tool("files", "List the synthetic repository files."),
         tool("read", "Read one repository file by relative path.", path=str),
         tool("write", "Replace a permitted file with the complete supplied text.", path=str, content=str),
         tool("check", "Run ./check (the example), or .cantrip/accept (public behavior checks).", path=str),
         tool("sample", "Run app.solve on one JSON string and return its output.", value=str)]


def execute(work, mode, value=""):
    if mode == "sample":
        code = "import sys,json;sys.path.insert(0,'.');from app import solve;print(json.dumps(solve(json.load(sys.stdin))))"
        command = [PYTHON, "-ISB", "-c", code]
    elif mode in ("./check", "check", ".cantrip/accept", "./.cantrip/accept"):
        command = [PYTHON, "-BS", "check.py"] if mode.endswith("check") else [PYTHON, "-ISB", ".cantrip/accept"]
    else:
        raise ValueError("Choose ./check or .cantrip/accept")
    with tempfile.TemporaryFile() as out:
        process = subprocess.run(["/usr/bin/sandbox-exec", "-D", f"WORK={work}", "-p", PROFILE, *command],
                                 cwd=work, env={"PATH": "/usr/bin:/bin", "PYTHONDONTWRITEBYTECODE": "1"},
                                 input=value.encode(), stdout=out, stderr=subprocess.STDOUT,
                                 timeout=6, preexec_fn=limits)
        out.seek(0)
        return f"exit {process.returncode}\n" + out.read(8000).decode("utf-8", "replace").replace(str(work), ".")


def limits():
    import resource
    resource.setrlimit(resource.RLIMIT_CPU, (3, 3))
    resource.setrlimit(resource.RLIMIT_FSIZE, (256000, 256000))


def call(work, name, args):
    if name == "files":
        return "\n".join(sorted(p for p in PUBLIC if (work / p).is_file()))
    if name == "sample":
        return execute(work, name, args["value"])
    path = args["path"].removeprefix("./")
    if name == "check":
        return execute(work, path)
    f = work / path
    if path not in PUBLIC or f.resolve() != f or (f.exists() and (not f.is_file() or f.stat().st_nlink != 1)):
        raise ValueError("Not a fixture file")
    if name == "read":
        return f.read_text()
    if name == "write" and path in EDITABLE and len(args["content"].encode()) <= 128000:
        f.write_text(args["content"])
        return "saved"
    raise ValueError("Not an allowed operation")


def serve(work):
    if not (work / "AGENTS.md").is_file() or not (work / ".cantrip/accept").is_file():
        raise RuntimeError("Missing fixture")
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        method = msg["method"]
        params = msg.get("params", {})
        reply = dict(jsonrpc="2.0", id=msg["id"])
        if method == "initialize":
            result = {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "fixture", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            try:
                text = call(work, params["name"], params.get("arguments", {}))
                result = {"content": [{"type": "text", "text": text}]}
            except (OSError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired) as exc:
                result = {"isError": True, "content": [{"type": "text", "text": "Fixture error: " + type(exc).__name__}]}
        elif method == "ping":
            result = {}
        else:
            reply["error"] = {"code": -32601, "message": "Method unavailable"}
            print(json.dumps(reply), flush=True)
            continue
        reply["result"] = result
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    serve(Path(sys.argv[1]).resolve())
