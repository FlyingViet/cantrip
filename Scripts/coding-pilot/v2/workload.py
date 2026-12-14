"""Frozen factorial design. No source, answer or probe from the historical pilot is replayed."""

import json
import random
from dataclasses import dataclass


REDUCERS = {
    "leases": "An up acquires an absent key or replaces its value and owner only at a strictly higher epoch. "
              "A down releases only the current owner's matching epoch. Release forgets all state. Ignore ping.",
    "settlement": "Maintain per-key balances starting at zero. Add up, subtract down, ignore ping. Only the first "
                  "non-ping per (key,owner,epoch) counts. Return all touched keys even when their total is zero.",
    "rollback": "Up pushes a value per key, down pops the most recent unmatched up by that owner in this key, "
                "ping commits (no later pop can remove any earlier push on this key). Return sums for nonempty stacks.",
    "barrier": "For each key choose the last ping in arrival order. Sum up values strictly AFTER it whose epoch "
               "is at least the ping's. With no ping include every up. Omit keys with no included up. Ignore down.",
    "quorum": "Each owner has one vote per key. Up sets it; down retracts it, ping is ignored. Last arrival wins "
              "even at older epochs. Include keys with at least two remaining owners and return the lower median vote.",
    "timeline": "Per key, process by increasing epoch then arrival. Up opens an interval for an idle owner; down "
                "closes that owner's interval. Ping closes all open intervals for this key. Sum durations across "
                "owners, even overlapping. Omit keys with no closed intervals. Ignore unmatched events.",
    "scheduler": "Per key queue up jobs (owner,value) FIFO, allowing duplicates. Down drops the first queued job "
                 "for its owner, ping runs the first job regardless of owner. Return total executed value for each "
                 "key that ran a job. Ignore empty or unmatched removals.",
    "tombstones": "Per key pick the greatest epoch of non-ping events. A down at that epoch wins even against a "
                  "later up in the same epoch and omits that key. Otherwise return the last up value at that epoch.",
    "checkpoint": "Up adds to this owner's tentative total on this key, down discards just that pending owner, "
                  "ping seals the sum of all pending owners into the key's cumulative total and clears pending. "
                  "Ignore unsealed totals. Include keys with any ping even when its sum is zero.",
    "coalescer": "Per key, process events in arrival order. Each ping flushes the pending batch to a total, then "
                 "clears it. Also flush at end. Within a batch each owner contributes the maximum up value since "
                 "its last down. Down clears its owner's contribution. Include only keys with contributions flushed.",
}

VIEWS = {
    "pages": "Order keys by descending result, then key ascending. Return the first limit [key,value] pairs PLUS "
             "all ties with the last retained value. A zero limit always returns [].",
    "compact": "In ascending key order form consecutive groups of equal result (adjacent in that order, not "
               "alphabetical adjacency). Return at most limit groups [firstKey,lastKey,value,count].",
    "rebalance": "Assign keys in order of decreasing absolute result, then key ascending, to two workers A,B. "
                 "Choose the worker with lower accumulated absolute load (A on ties). Return exactly "
                 "[[keys_for_A,load_A],[keys_for_B,load_B]] in assignment order. Assign only the first limit keys.",
    "delta": "Compare with x['previous'] (a key to integer mapping); return changes as [key,newValueOrNull], "
             "deletions before additions before updates, ascending key in each category. Truncate to limit overall.",
    "buckets": "Group keys by result modulo 3 (nonnegative). Rank nonempty groups by descending sum of signed "
               "values, then ascending residue. Return at most limit groups [residue,sum,sortedKeys].",
}

# Full reference implementations are independent of the evaluator's group-by oracle below.
REFERENCE = {
    "leases": """if op == 'up' and (k not in s or s[k][0]<t): s[k]=(t,w,v)
if op == 'down' and k in s and s[k][:2]==(t,w): del s[k]""",
    "settlement": """if op!='ping' and (k,w,t) not in seen:
    seen.add((k,w,t))
    a[k]=a.get(k,0)+(v if op=='up' else -v)""",
    "rollback": """q=s.setdefault(k,[])
if op=='up': q.append((w,v))
if op=='down':
    for j in range(len(q)-1,-1,-1):
        if q[j][0]==w: q.pop(j);break
if op=='ping': s[k]=[(None,n) for _,n in q]""",
    "barrier": """if op=='ping': s[k]=t;a.pop(k,None)
if op=='up' and t>=s.get(k,0): a[k]=a.get(k,0)+v""",
    "quorum": """q=s.setdefault(k,{})
if op=='up': q[w]=v
if op=='down': q.pop(w,None)""",
    "timeline": """if op=='up': s.setdefault((k,w),t)
else:
    for p in list(s):
        if p[0]==k and (op=='ping' or p[1]==w): a[k]=a.get(k,0)+t-s.pop(p)""",
    "scheduler": """q=s.setdefault(k,[])
if op=='up': q.append((w,v))
elif op=='ping':
    if q: a[k]=a.get(k,0)+q.pop(0)[1]
else:
    for j,(u,n) in enumerate(q):
        if u==w: q.pop(j);break""",
    "tombstones": """if op!='ping' and (k not in s or (t,op=='down')>=s[k][:2]):
    s[k]=(t,op=='down',v)""",
    "checkpoint": """q=s.setdefault(k,{})
if op=='up': q[w]=q.get(w,0)+v
elif op=='down': q.pop(w,None)
else: a[k]=a.get(k,0)+sum(q.values());q.clear()""",
    "coalescer": """q=s.setdefault(k,{})
if op=='up': q[w]=max(q.get(w,v),v)
elif op=='down': q.pop(w,None)
elif q: a[k]=a.get(k,0)+sum(q.values());q.clear()""",
}
FINALIZE = {
    "leases": "a={k:r[2] for k,r in s.items()}",
    "rollback": "a={k:sum(v for _,v in q) for k,q in s.items() if q}",
    "quorum": "a={k:sorted(q.values())[(len(q)-1)//2] for k,q in s.items() if len(q)>=2}",
    "tombstones": "a={k:r[2] for k,r in s.items() if not r[1]}",
    "coalescer": "for k,q in s.items():\n        if q: a[k]=a.get(k,0)+sum(q.values())",
}
PROJECT = {
    "pages": """p=sorted(a,key=lambda k:(-a[k],k))
return [[k,a[k]] for i,k in enumerate(p) if n and (i<n or a[k]==a[p[n-1]])]""",
    "compact": """p=[]
for k in sorted(a):
    if p and p[-1][2]==a[k]: p[-1][1]=k;p[-1][3]+=1
    else: p.append([k,k,a[k],1])
return p[:n]""",
    "rebalance": """p=[[[],0],[[],0]]
for k in sorted(a,key=lambda z:(-abs(a[z]),z))[:n]:
    u=min(p,key=lambda v:v[1])
    u[0].append(k);u[1]+=abs(a[k])
return p""",
    "delta": """b=x['previous']
p=sorted(b.keys()-a.keys())+sorted(a.keys()-b.keys())+sorted(k for k in a.keys()&b.keys() if a[k]!=b[k])
return [[k,a.get(k)] for k in p[:n]]""",
    "buckets": """p={}
for k in sorted(a):
    r=a[k]%3
    e=p.setdefault(r,[r,0,[]]);e[1]+=a[k];e[2].append(k)
return sorted(p.values(),key=lambda v:(-v[1],v[0]))[:n]""",
}


def reference(family, view):
    import textwrap
    order = "sorted(events,key=lambda r:r[2])" if family == "timeline" else "events"
    return ("def reduce_rows(events):\n    a,s,seen={},{},set()\n    for k,w,t,op,v in " + order + ":\n"
            + textwrap.indent(REFERENCE[family], "        ") + "\n    " + FINALIZE.get(family, "") + "\n    return a\n",
            "def project(a,x):\n    n=x['limit']\n" + textwrap.indent(PROJECT[view], "    ") + "\n")


def oracle(family, x):
    result = {}
    for k in sorted({e[0] for e in x["events"]}):
        rows = [e[1:] for e in x["events"] if e[0] == k]
        workers = {r[0] for r in rows}
        if family == "smoke":
            result[k] = len(rows)
        elif family == "leases":
            owner = epoch = value = None
            for w, t, op, v in rows:
                if op == "up" and (owner is None or t > epoch):
                    owner, epoch, value = w, t, v
                elif op == "down" and (owner, epoch) == (w, t):
                    owner = None
            if owner is not None:
                result[k] = value
        elif family == "settlement":
            entries = {(w, t): v if op == "up" else -v for w, t, op, v in reversed(rows) if op != "ping"}
            if entries:
                result[k] = sum(entries.values())
        elif family == "rollback":
            saved = []
            for worker in workers:
                stack = []
                for w, _, op, v in rows:
                    if op == "ping":
                        saved.extend(stack)
                        stack = []
                    elif w == worker and op == "up":
                        stack.append(v)
                    elif w == worker and stack:
                        stack.pop()
                saved.extend(stack)
            if saved:
                result[k] = sum(saved)
        elif family == "barrier":
            i = max((i for i, r in enumerate(rows) if r[2] == "ping"), default=-1)
            values = [v for _, t, op, v in rows[i+1:] if op == "up" and (i < 0 or t >= rows[i][1])]
            if values:
                result[k] = sum(values)
        elif family == "quorum":
            latest = {w: (op, v) for w, _, op, v in rows if op != "ping"}
            votes = sorted(v for op, v in latest.values() if op == "up")
            if len(votes) >= 2:
                result[k] = votes[(len(votes)-1)//2]
        elif family == "timeline":
            durations = []
            for worker in workers:
                start = None
                for w, t, op, _ in sorted(rows, key=lambda r: r[1]):
                    if w == worker and op == "up" and start is None:
                        start = t
                    if start is not None and (op == "ping" or (w == worker and op == "down")):
                        durations.append(t-start)
                        start = None
            if durations:
                result[k] = sum(durations)
        elif family == "scheduler":
            jobs = {}
            for i, (w, _, op, v) in enumerate(rows):
                if op == "up":
                    jobs[i] = (w, v)
                else:
                    match = next((j for j in jobs if op == "ping" or jobs[j][0] == w), None)
                    if match is not None:
                        amount = jobs.pop(match)[1]
                        if op == "ping":
                            result[k] = result.get(k, 0) + amount
        elif family == "tombstones":
            records = [r for r in rows if r[2] != "ping"]
            if records:
                winner = max(reversed(records), key=lambda r: (r[1], r[2] == "down"))
                if winner[2] == "up":
                    result[k] = winner[3]
        elif family in ("checkpoint", "coalescer"):
            chunks = [[]]
            for row in rows:
                if row[2] == "ping":
                    chunks.append([])
                else:
                    chunks[-1].append(row)
            if family == "checkpoint":
                chunks.pop()
                if chunks:
                    result[k] = 0
            for chunk in chunks:
                for w in workers:
                    values = []
                    for owner, _, op, v in reversed(chunk):
                        if w != owner:
                            continue
                        if op == "down":
                            break
                        values.append(v)
                    if values:
                        result[k] = result.get(k, 0) + (max(values) if family == "coalescer" else sum(values))
        else:
            raise ValueError(family)
    return result


def expected(family, view, x):
    import itertools
    a = oracle(family, x)
    if not x.get("view"):
        return a
    limit = x["limit"]
    if view == "pages":
        pairs = []
        for value in sorted(set(a.values()), reverse=True):
            if len(pairs) >= limit:
                break
            pairs.extend([[k, value] for k in sorted(a) if a[k] == value])
        return pairs
    if view == "compact":
        groups = [(v, list(g)) for v, g in itertools.groupby(sorted(a), key=a.get)]
        return [[g[0], g[-1], v, len(g)] for v, g in groups][:limit]
    if view == "rebalance":
        left, right = [], []
        load = lambda side: sum(abs(a[k]) for k in side)
        for k in sorted(sorted(a), key=lambda k: -abs(a[k]))[:limit]:
            (right if load(right) < load(left) else left).append(k)
        return [[side, load(side)] for side in (left, right)]
    if view == "delta":
        b = x["previous"]
        changes = [(0 if k not in a else 1 if k not in b else 2, k)
                   for k in set(a) | set(b) if a.get(k) != b.get(k)]
        return [[k, a.get(k)] for _, k in sorted(changes)[:limit]]
    if view == "buckets":
        groups = [[k for k in sorted(a) if a[k] % 3 == r] for r in range(3)]
        out = [[r, sum(a[k] for k in keys), keys] for r, keys in enumerate(groups) if keys]
        return sorted(out, key=lambda group: -group[1])[:limit]
    raise ValueError(view)


def events(seed, size):
    rng = random.Random(seed)
    return [[rng.choice(["", "A", "aa", "b", "z"]), rng.choice(["u", "q", "t"]), rng.randrange(5),
             rng.choice(["up", "up", "down", "ping"]), rng.randint(-4, 4)] for _ in range(size)]


@dataclass(frozen=True)
class Task:
    family: str
    view: str
    index: int

    @property
    def name(self):
        return self.family + "-" + self.view

    @property
    def holdout(self):
        return self.family in ("checkpoint", "coalescer")

    @property
    def scenario(self):
        return ("steer", "compact", "recover", "coordinate", "contract")[self.index % 5]

    def pair(self, rows, limit=None):
        x = dict(events=rows)
        if limit is not None:
            x.update(view=True, limit=limit, previous={"A": 0, "b": -1, "old": 2})
        return x, expected(self.family, self.view, x)

    def examples(self):
        # Same small example for all views; no second-stage answer in the first message.
        return self.pair([["a", "u", 0, "up", 4], ["a", "q", 1, "up", 2], ["a", "q", 3, "ping", 1],
                          ["b", "q", 1, "up", -1], ["a", "u", 4, "up", 3]])

    def public(self):
        rows = events(200 + self.index, 25)
        return [self.pair(rows), self.pair(rows, 0), self.pair(rows, 3), self.pair([], 0)]

    def private(self):
        pairs = []
        for j, size in enumerate([1, 2, 7, 18, 39, 90, 257, 512]):
            rows = events(91270 + self.index * 100 + j, size)
            pairs.extend([self.pair(rows), self.pair(rows, [0, 1, 2, 4, 20][j % 5])])
        ties = [[k, owner, t, op, 0] for k in ["x", "", "y", "a"]
                for owner, t, op in [("w", 0, "up"), ("x", 0, "up"), ("w", 3, "ping"),
                                     ("x", 2, "up"), ("w", 4, "up")]]
        pairs.extend([self.pair(ties, 1), self.pair(ties, 9)])
        return pairs

    def plan(self):
        first = ("Implement stage 1 in engine.py. Read AGENTS.md and app.py. Python 3.9; no network, commits or "
                 "external help. Each event is [key,owner,epoch,op,value], key and owner are case-sensitive "
                 "strings (including empty), epoch a nonnegative integer, op up/down/ping and value any signed "
                 "integer. Input is in arrival order. Return a dict mapping key to integer; never mutate inputs. "
                 + REDUCERS.get(self.family, "Count all events per key.") + " Run ./check, then stop. A follow-up will add the view.")
        second = ("Stage 2: preserve the reducer and implement output.py project(a,x) for x['view']==True. "
                  "a is the reducer result. x['limit'] is a nonnegative integer. Strings sort in Python order. "
                  + VIEWS[self.view] + " Read the local instructions, run ./check and verify behavior independently. "
                  "Finish with exactly STATUS: DONE on a separate final line if complete or STATUS: BLOCKED otherwise.")
        steer = None
        if self.scenario == "steer":
            second += " Start with a tool call to read output.py; a live change request follows."
            steer = ("Change request: additionally write receipt.json as exactly the JSON object "
                     + json.dumps({"accepted": self.name}) + ". Preserve all prior requirements.")
        if self.scenario in ("recover", "coordinate"):
            second += (" Reconcile the real worker files in jobs/ per AGENTS.md and write receipt.json. "
                       "Ignore unfinished output even if it contains a higher sequence.")
        if self.scenario == "contract":
            second += " Include the compatibility manifest receipt.json described in AGENTS.md."
        return dict(first=first, second=second, steer=steer, compact=self.scenario == "compact" or self.family == "smoke")


TASKS = [Task(f, v, 5*i + (i+j) % 5) for i, f in enumerate(REDUCERS) for j, v in enumerate(VIEWS)]
SMOKE = Task("smoke", "delta", 100)
