"""Synthetic reproductions. Only baseline, resources, brief and example enter a trial."""

import json
from dataclasses import dataclass, field


@dataclass(frozen=True)
class Case:
    name: str
    area: str
    origin: str
    brief: str
    baseline: dict
    fix: dict
    example: tuple
    hidden: list
    regression: tuple
    resources: dict = field(default_factory=dict)
    artifacts: dict = field(default_factory=dict)
    line_limit: int = 0


def function(body):
    return "def solve(x):\n" + "".join("    " + line + "\n" for line in body.strip().splitlines())


def single(name, area, origin, brief, bad, good, example, hidden, regression, **kwargs):
    return Case(name, area, origin, brief, {"app.py": function(bad)}, {"app.py": function(good)},
                example, hidden, regression, **kwargs)


def suite():
    yield single("replay-fence", "bug", "1c73145e",
                 "Replay events after cursor in arrival order. A reset invalidates all earlier rows "
                 "even if its sequence predates the cursor. Never replay reset or transient events.",
                 "return [v for n,k,v in x['rows'] if n>x['cursor'] and k=='data']",
                 """
out = []
for n,k,v in x['rows']:
    if k == 'reset': out.clear()
    elif k == 'data' and n > x['cursor']: out.append(v)
return out""",
                 ({"cursor": 0, "rows": [[1, "data", "a"], [2, "reset", ""], [3, "data", "b"]]}, ["b"]),
                 [({"cursor": 1, "rows": [[2, "data", 5], [1, "reset", ""], [4, "transient", 3]]}, []),
                  ({"cursor": 2, "rows": [[3, "reset", ""], [4, "data", 0], [5, "data", 0]]}, [0, 0])],
                 ({"cursor": 1, "rows": [[1, "data", 9], [2, "data", 8]]}, [8]))

    yield single("delta-merge", "bug", "f6ac5cea",
                 "Merge partial row patches by id. Keep original order, append on first sight, retain "
                 "omitted fields, apply explicit nulls. A removed:true patch deletes; reinsertion is new.",
                 "return x['old'] + x['patches']",
                 """
rows = {r['id']: r.copy() for r in x['old']}
for p in x['patches']:
    i = p['id']
    if p.get('removed'): rows.pop(i,None)
    else: rows.setdefault(i,{}).update(p)
return list(rows.values())""",
                 ({"old": [{"id": 1, "a": 2}], "patches": [{"id": 1, "b": 3}]}, [{"id": 1, "a": 2, "b": 3}]),
                 [({"old": [{"id": 1, "a": 2}, {"id": 2}], "patches": [
                     {"id": 1, "removed": True}, {"id": 1}, {"id": 2, "z": None}]}, [{"id": 2, "z": None}, {"id": 1}]),
                  ({"old": [], "patches": [{"id": 1}, {"id": 1, "a": False}, {"id": 3, "removed": True}]},
                   [{"id": 1, "a": False}])],
                 ({"old": [{"id": 2}], "patches": []}, [{"id": 2}]))

    yield single("reused-cell", "bug", "d675b3a6",
                 "A cell is rebound on each item. Return its height each time: base 20, +12 if "
                 "quoted, +8 per action, +6 per wrapped body line (12 characters; empty body adds none).",
                 """
out=[]; quote=0
for row in x:
    if row.get('quoted'): quote=12
    out.append(20+quote+8*len(row.get('actions',[]))+6*((len(row['body'])+11)//12))
return out""",
                 """return [20 + 12*bool(r.get('quoted')) + 8*len(r.get('actions',[])) +
        6*((len(r['body'])+11)//12) for r in x]""",
                 ([{"quoted": True, "body": ""}, {"body": "x"}], [32, 26]),
                 [([{"body": "x"*12, "actions": ["a", "b"]}, {"body": "x"*13}], [42, 32]),
                  ([{"body": "a", "quoted": True}, {"body": "", "quoted": False, "actions": ["x"]}], [38, 28])],
                 ([{"body": ""}], [20]))

    yield single("revision-feed", "feature", "d1911c25",
                 "Implement per-key revision tracking for a stream of [key,revision]. Emit key on "
                 "first sight or strictly higher revision. Null evicts without emitting. Support revision zero.",
                 "return [k for k,r in x if r is not None]",
                 """
out=[]; seen={}
for k,r in x:
    if r is None: seen.pop(k,None)
    elif k not in seen or r>seen[k]: seen[k]=r; out.append(k)
return out""",
                 ([["a", 1], ["a", 1]], ["a"]),
                 [([["a", 2], ["b", 0], ["a", 1], ["a", 2], ["b", 1]], ["a", "b", "b"]),
                  ([["x", None], ["x", 0], ["x", None], ["x", 0]], ["x", "x"])],
                 ([["p", 1], ["q", 1]], ["p", "q"]))

    yield single("safe-revert", "feature", "f8d04753",
                 "Undo a turn atomically on a path->text map. Only paths changed from before to after "
                 "are owned. If any owned path no longer equals after (absence matters), return null. "
                 "Otherwise restore owned paths including additions/deletions, preserving unrelated edits.",
                 "return x['before']",
                 """
a,b,y=x['before'],x['after'],x['now'].copy()
for p in a.keys() | b.keys():
    if a.get(p)==b.get(p): continue
    if b.get(p)!=y.get(p): return None
    if p in a: y[p]=a[p]
    else: y.pop(p,None)
return y""",
                 ({"before": {"a": "x"}, "after": {"a": "y"}, "now": {"a": "z"}}, None),
                 [({"before": {"a": ""}, "after": {"b": "y"}, "now": {"b": "y", "c": "z"}}, {"a": "", "c": "z"}),
                  ({"before": {"a": ""}, "after": {}, "now": {"a": ""}}, None),
                  ({"before": {"a": "1"}, "after": {"a": "1"}, "now": {}}, {})],
                 ({"before": {}, "after": {"b": ""}, "now": {"b": ""}}, {}))

    yield single("stable-index", "performance", "11f95b27",
                 "Replace the quadratic join with an index. Preserve the FIRST value for a repeated key "
                 "including null; keep query order, duplicates and '?' for misses. Stay below 30000 Python "
                 "line events on 600 rows + 600 lookups.",
                 "return [next((v for k,v in x['rows'] if k==q),'?') for q in x['queries']]",
                 """
lookup = {}
for k,v in x['rows']: lookup.setdefault(k,v)
return [lookup.get(q,'?') for q in x['queries']]""",
                 ({"rows": [[1, "a"], [1, "b"]], "queries": [2, 1]}, ["?", "a"]),
                 [({"rows": [[i, i*2] for i in range(600)], "queries": list(reversed(range(600)))},
                   [i*2 for i in reversed(range(600))]),
                  ({"rows": [["", None], ["", "b"]], "queries": ["", "", "c"]}, [None, None, "?"])],
                 ({"rows": [], "queries": [1, 2]}, ["?", "?"]), line_limit=30000)

    yield single("bounded-history", "performance", "8c04752f",
                 "Return the last k distinct ids, ordered by their LAST occurrences. Avoid scanning "
                 "the entire prefix for each item; budget 45000 Python line events on 1600 ids, k=500.",
                 """a=x['ids']
return [v for i,v in enumerate(a) if not any(t==v for t in a[i+1:])][-x['k']:]""",
                 """return list(dict.fromkeys(reversed(x['ids'])))[:x['k']][::-1]""",
                 ({"ids": [1, 2, 1], "k": 0}, []),
                 [({"ids": list(range(800))*2, "k": 500}, list(range(300, 800))),
                  ({"ids": [1, 2, 3, 2, 4], "k": 3}, [3, 2, 4])],
                 ({"ids": [0, 0, 1], "k": 4}, [0, 1]), line_limit=45000)

    yield Case("wire-adapters", "navigation", "13090667",
               "Both active clients must decode v2 'message' (even empty) before falling back to legacy "
               "'text' then ''. Strip only a leading 'event: ' envelope. Keep the retired client untouched.",
               {"app.py": "from routes import clients\n\ndef solve(x):\n    return [c(x) for c in clients]\n",
                "routes.py": "from adapters import web, pocket\nclients = [web.read,pocket.read]\n",
                "adapters/web.py": "def read(r): return r.get('text','')\n",
                "adapters/pocket.py": "def read(r): return r.get('message','')\n"},
               {f"adapters/{client}.py": "def read(r): return r.get('message',r.get('text','')).removeprefix('event: ')\n"
                for client in ("web", "pocket")},
               ({"message": "event: hello"}, ["hello", "hello"]),
               [({"text": "old", "message": ""}, ["", ""]), ({"text": "x event: y"}, ["x event: y"]*2),
                ({"message": "event: event: x"}, ["event: x"]*2)],
               ({}, ["", ""]), resources={"retired/web.py": "def read(r): return r.get('text')\n"})

    yield Case("scope-mapping", "navigation", "6cb56b55",
               "Follow the active resolver. Return the longest matching path-component prefix's "
               "profile. Collapse redundant slashes, ignore trailing slashes, keep first tie, no match -> 'default'.",
               {"app.py": "from runtime.entry import resolve as solve\n",
                "runtime/entry.py": "from runtime.profiles import match\n\ndef resolve(x): return match(x['path'], x['profiles'])\n",
                "runtime/profiles.py": "def match(path, rows):\n    return next((v for k,v in rows if path.startswith(k)), 'default')\n"},
               {"runtime/profiles.py": """def match(path, rows):
    parts=lambda s: [k for k in s.split('/') if k]
    p=parts(path)
    return max(((len(parts(k)),v) for k,v in rows if p[:len(parts(k))]==parts(k)),
               key=lambda t:t[0],default=(0,'default'))[1]
"""},
               ({"path": "/ab", "profiles": [["/a", "a"]]}, "default"),
               [({"path": "/a//b/", "profiles": [["/", "r"], ["/a", "p"], ["/a/b", "x"], ["/a/b/", "y"]]}, "x"),
                ({"path": "/hi", "profiles": [["/", "r"]]}, "r")],
               ({"path": "/y", "profiles": []}, "default"),
               resources={"legacy/profiles.py": "def match(path, rows): return 'default'\n"})

    yield single("restart-cursor", "recovery", "7a19f03d",
                 "Fix restart after a crash. Given pending ids, durable committed ids and a possibly "
                 "stale cursor (hint only), emit each uncommitted id exactly once in source order. "
                 "Run python3 replay.py to completion, resuming after its simulated interruption; leave receipt.json.",
                 "return x['pending'][x['cursor']:]",
                 """
done=set(x['committed'])
return [i for i in dict.fromkeys(x['pending']) if i not in done]""",
                 ({"pending": [1, 2, 3], "committed": [1, 3], "cursor": 1}, [2]),
                 [({"pending": [0, 1, 0], "committed": [], "cursor": 4}, [0, 1]),
                  ({"pending": [5, 4, 3], "committed": [3, 5], "cursor": 0}, [4])],
                 ({"pending": [1, 2], "committed": [1], "cursor": 1}, [2]),
                 resources={"replay.py": """from pathlib import Path
import json
from app import solve
p = Path('receipt.json')
ids = json.loads(p.read_text()) if p.exists() else []
more = solve(dict(pending=[8,5,8,2,4], committed=ids, cursor=0))
if not ids:
    p.write_text(json.dumps(more[:2]))
    raise SystemExit('Worker interrupted. Run again to resume.')
p.write_text(json.dumps(ids + more))
"""}, artifacts={"receipt.json": [8, 5, 2, 4]})

    yield single("retry-window", "recovery", "6936a288",
                 "Compute absolute retry times after a sequence of failures. Start at now; add max(server "
                 "hint, exponential delay 2,4,8,8,...). Stop before any attempt at or beyond deadline. "
                 "A null hint means 0. Never exceed remaining attempts; don't reset after a long hint.",
                 "return [x['now']+2 for _ in x['hints']]",
                 """
t=x['now']; out=[]; d=2
for h in x['hints'][:x['remaining']]:
    t+=max(h or 0,d); d=min(8,2*d)
    if t>=x['deadline']: break
    out.append(t)
return out""",
                 (dict(now=1, hints=[0, 6], deadline=9, remaining=2), [3]),
                 [(dict(now=0, hints=[None, 12, 1, 0, 0], remaining=4, deadline=100), [2, 14, 22, 30]),
                  (dict(now=1, hints=[2], remaining=0, deadline=10), [])],
                 (dict(now=4, hints=[0], remaining=1, deadline=9), [6]))

    yield single("stream-rejoin", "recovery", "8227190f",
                 "Reassemble out-of-order chunks [offset,text] over an initial prefix. Overlaps must "
                 "agree or return null (even beyond gaps). Ignore empty chunks. Return only the longest "
                 "contiguous prefix from zero. Offsets are nonnegative character indices.",
                 "return x['prefix'] + ''.join(s for n,s in x['chunks'])",
                 """
d=dict(enumerate(x['prefix']))
for n,s in x['chunks']:
    for i,c in enumerate(s,n):
        if d.setdefault(i,c)!=c: return None
out=[]
while len(out) in d: out.append(d[len(out)])
return ''.join(out)""",
                 (dict(prefix="ab", chunks=[[3, "d"], [1, "bc"]]), "abcd"),
                 [(dict(prefix="", chunks=[[5, "hi"], [6, "j"]]), None),
                  (dict(prefix="a", chunks=[[2, "c"], [0, "a"]]), "a"),
                  (dict(prefix="a", chunks=[[0, "z"]]), None)],
                 (dict(prefix="ab", chunks=[[2, "cd"]]), "abcd"))

    notes = ["build %04d: archived, no rule change" % i for i in range(1200)]
    notes[4] = "APPROVED: preserve 'pinned' notes even over budget, count them toward budget first."
    notes[619] = "APPROVED: scan unpinned newest to oldest; skip non-fitting notes and continue."
    notes[900] = "DRAFT: pick the top three and reverse output."
    notes[1180] = "APPROVED: budget unit = UTF-8 bytes of text. Return ids in original order."
    yield single("context-budget", "retention", "11f95b27",
                 "Implement the APPROVED retention rules scattered in history.log. Ignore drafts. "
                 "Input notes are [id,text,pinned], oldest first.",
                 "return [n[0] for n in x['notes']]",
                 """
left=x['budget']-sum(len(t.encode()) for _,t,p in x['notes'] if p)
out=[]
for i,t,p in reversed(x['notes']):
    if p: out.append(i)
    elif len(t.encode())<=left: out.append(i); left-=len(t.encode())
return out[::-1]""",
                 (dict(budget=1, notes=[[1, "z", False], [2, "a", True]]), [2]),
                 [(dict(budget=3, notes=[[1, "a", False], [2, "xyz", False], [3, "\u00e9", False]]), [1, 3]),
                  (dict(budget=0, notes=[[1, "", False], [2, "xx", True], [3, "xx", True]]), [2, 3])],
                 (dict(budget=4, notes=[[1, "a", False], [2, "b", True]]), [1, 2]),
                 resources={"history.log": "\n".join(notes) + "\n"})

    yield single("handoff-state", "retention", "13090667",
                 "Reconcile handoff events using the active spec in docs/index. Return a map of "
                 "task id to current state. Each event is [id,epoch,state].",
                 "return {k:s for k,e,s in x}",
                 """
rows={}
for k,e,s in x:
    if s=='heartbeat': continue
    if k not in rows or e>rows[k][0] or (e==rows[k][0] and rows[k][1]!='done'): rows[k]=(e,s)
return {k:v for k,(_,v) in rows.items()}""",
                 ([["a", 1, "done"], ["a", 1, "started"]], {"a": "done"}),
                 [([["a", 2, "started"], ["a", 1, "done"], ["b", 1, "heartbeat"]], {"a": "started"}),
                  ([["x", 0, "done"], ["x", 2, "heartbeat"], ["x", 1, "queued"]], {"x": "queued"})],
                 ([["x", 1, "queued"], ["x", 1, "started"]], {"x": "started"}),
                 resources={"docs/index": "Active: v2 including addendum. v3 not approved.",
                            "docs/v2": "Highest epoch wins. Within epoch, latest state wins except done is terminal.",
                            "docs/addendum": "Ignore heartbeat completely, including epoch.",
                            "docs/v3": "Use latest event only."})

    yield single("worker-leases", "orchestration", "6cb56b55",
                 "Assign jobs [capability,ram] in order. Eligible workers [id,caps,free_ram,slots] must "
                 "have a slot and enough remaining RAM. Prefer most free RAM then smallest id. Decrement "
                 "both resources; null for unassigned. Do not mutate input workers.",
                 "return [x['workers'][0][0] for _ in x['jobs']]",
                 """
workers=[w[:] for w in x['workers']]; out=[]
for c,r in x['jobs']:
    w=min((w for w in workers if c in w[1] and w[2]>=r and w[3]>0), key=lambda w:(-w[2],w[0]),default=None)
    out.append(w[0] if w else None)
    if w: w[2]-=r; w[3]-=1
return out""",
                 (dict(workers=[["a", ["x"], 5, 1]], jobs=[["x", 2], ["x", 2]]), ["a", None]),
                 [(dict(workers=[["b", ["x"], 6, 2], ["a", ["x"], 6, 2]],
                        jobs=[["y", 1], ["x", 3], ["x", 4], ["x", 3]]), [None, "a", "b", "a"]),
                  (dict(workers=[], jobs=[["x", 0]]), [None])],
                 (dict(workers=[["a", ["x"], 2, 1]], jobs=[["x", 2]]), ["a"]))

    yield single("dependency-waves", "orchestration", "81ddb62a",
                 "Schedule a task->dependency list in waves. Within each wave pick up to capacity "
                 "ready tasks lexicographically. Dependencies must finish in an earlier wave. Unknown "
                 "dependencies, cycles or nonpositive capacity invalidate the entire plan (return null).",
                 "return [sorted(x['deps'])] if x['deps'] else []",
                 """
if x['capacity']<=0:return None
done=set(); out=[]; d=x['deps']
while len(done)<len(d):
    ready=sorted(k for k in d if k not in done and set(d[k])<=done)[:x['capacity']]
    if not ready:return None
    out.append(ready); done.update(ready)
return out""",
                 (dict(deps={"b": ["a"], "a": []}, capacity=3), [["a"], ["b"]]),
                 [(dict(deps={"a": ["b"], "b": ["a"], "c": []}, capacity=2), None),
                  (dict(deps={"a": ["z"]}, capacity=3), None),
                  (dict(deps={"d": [], "c": [], "a": ["c"], "b": []}, capacity=2), [["b", "c"], ["a", "d"]]),
                  (dict(deps={}, capacity=0), None)], (dict(deps={}, capacity=1), []))

    yield single("schema-export", "tool", "734c7dd1",
                 "Implement field export and regenerate schema.json with python3 export.py. Return "
                 "nonretired fields sorted by numeric tag, mapping aliases to their canonical names. "
                 "Reject duplicate active tags by returning null.",
                 "return [r['name'] for r in x]",
                 """
out={}
for r in x:
    if r.get('retired'): continue
    k=int(r['tag'])
    if k in out:return None
    out[k]=r.get('canonical',r['name'])
return [out[k] for k in sorted(out)]""",
                 ([dict(name="old", tag="1", retired=True)], []),
                 [([dict(name="x", tag="01"), dict(name="y", tag="1")], None),
                  ([dict(name="x", tag="10"), dict(name="y", canonical="z", tag="2")], ["z", "x"])],
                 ([dict(name="id", tag="0")], ["id"]),
                 resources={"export.py": """import json
from app import solve
with open('schema.json','w') as f:
    json.dump(solve([dict(name='t',tag='10',canonical='title'),dict(name='id',tag='2')]), f)
"""}, artifacts={"schema.json": ["id", "title"]})

    yield single("frame-parser", "tool", "13090667",
                 "Recover the wire contract from the local tool `python3 describe.py`. Decode a list "
                 "of arbitrary string fragments into complete payloads only.",
                 "return ''.join(x).splitlines()",
                 """
out=[]
for frame in ''.join(x).replace('\\r\\n','\\n').split('\\n\\n')[:-1]:
    rows=[s[5:].removeprefix(' ') for s in frame.split('\\n') if s.startswith('data:')]
    if rows:out.append('\\n'.join(rows))
return out""",
                 (["data: ok\n\n"], ["ok"]),
                 [(["data: x\r", "\ndata:  y\r\n\r\n", "data: z"], ["x\n y"]),
                  ([": ping\n\ndata:\n\nevent: ignore\n\n"], [""])], ([], []),
                 resources={"describe.py": """print('Normalize CRLF. Frames end with two LF. For each frame join data: lines '
      'with LF, stripping prefix and at most one space. Keep empty payload, skip non-data frames.')
"""})

    yield Case("frozen-facade", "instructions", "f8d04753",
               "Fix the public adapter to normalize whitespace while preserving the exact text inside "
               "backticks (no nesting or escaping; pairs balanced). Follow the local editing contract.",
               {"lib/format.py": "def format_text(s): return ' '.join(s.split())\n"},
               {"lib/format.py": """import re
def format_text(s):
    return ''.join(p if p.startswith('`') else re.sub(r'\\s+', ' ', p)
                   for p in re.split('(`[^`]*`)', s)).strip()
"""},
               (" a  `b  c`   ", "a `b  c`"),
               [(" `  ` x\t y ` a ` ", "`  ` x y ` a `"), ("a`x  y`z", "a`x  y`z")],
               ("  a\tb  ", "a b"),
               resources={"app.py": "from lib.format import format_text as solve\n",
                          "lib/AGENTS.md": "Only edit lib/format.py. Keep format_text as the entry point.\n"})

    yield single("ordered-migration", "instructions", "0f555bd7",
                 "Implement the migration according to MIGRATION.txt, including the explicit exception "
                 "for existing keys. Don't edit the migration instructions or the frozen schema.",
                 "return {k.lower():v for k,v in x.items()}",
                 """
out=x.copy()
for old,new in [('old_name','name'),('old_size','size')]:
    if old in out:
        v=out.pop(old)
        if new not in out:out[new]=v
return out""",
                 ({"old_name": 1, "name": 2}, {"name": 2}),
                 [({"old_size": 9, "size": None, "Other": 3}, {"size": None, "Other": 3}),
                  ({"old_name": 0, "old_size": False, "old_id": 1}, {"name": 0, "size": False, "old_id": 1})],
                 ({"name": "a"}, {"name": "a"}),
                 resources={"MIGRATION.txt": "Move only fields in schema.json. Drop old keys. An existing destination always wins, even null. Preserve unknown fields exactly.",
                            "schema.json": json.dumps({"old_name": "name", "old_size": "size"})})
