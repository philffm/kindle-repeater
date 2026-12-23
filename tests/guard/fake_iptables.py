#!/usr/bin/env python3
"""Stateful fake `iptables` for tests. State + call log live in $FAKE_IPT_DIR.
Fails every call whose argument string matches the regex in $FAKE_IPT_DIR/fail (if that file exists)."""
import json, os, re, sys

d = os.environ.get("FAKE_IPT_DIR", "/tmp/fake_ipt")
os.makedirs(d, exist_ok=True)
sp, lp, fp = d + "/state.json", d + "/calls.log", d + "/fail"
BUILTIN = {"filter": ["INPUT", "FORWARD", "OUTPUT"], "nat": ["PREROUTING", "POSTROUTING", "OUTPUT"]}
st = json.load(open(sp)) if os.path.exists(sp) else {t: {c: [] for c in cs} for t, cs in BUILTIN.items()}
args = sys.argv[1:]
with open(lp, "a") as f:
    f.write(" ".join(args) + "\n")
if os.path.exists(fp):
    rx = open(fp).read().strip()
    if rx and re.search(rx, " ".join(args)):
        sys.exit(1)
table = "filter"
if args[:1] == ["-t"]:
    table, args = args[1], args[2:]
if table not in st:
    st[table] = {}
ch = st[table]
op = args[0] if args else ""
def save():
    json.dump(st, open(sp, "w"))
def fail(msg=""):
    sys.stderr.write("iptables: " + msg + "\n"); sys.exit(1)
if op == "-N":
    if args[1] in ch: fail("Chain already exists")
    ch[args[1]] = []
elif op in ("-F", "-X", "-S", "-L"):
    c = args[1] if len(args) > 1 else None
    if c and c not in ch: fail("No chain/target/match by that name")
    if op == "-F":
        for k in ([c] if c else list(ch)): ch[k] = []
    elif op == "-X":
        if c in BUILTIN.get(table, []): fail("builtin")
        if ch[c]: fail("Directory not empty")
        if any(r.endswith("-j " + c) for rules in ch.values() for r in rules): fail("Too many links")
        del ch[c]
    else:
        for k in ([c] if c else list(ch)):
            for r in ch[k]: print("-A %s %s" % (k, r))
elif op in ("-A", "-I", "-D", "-C"):
    c = args[1]
    if c not in ch: fail("No chain/target/match by that name")
    rest = args[2:]
    if op == "-I":
        pos = 1
        if rest and rest[0].isdigit(): pos, rest = int(rest[0]), rest[1:]
        r = " ".join(rest)
        if pos < 1 or pos > len(ch[c]) + 1: fail("Index of insertion too big")
        ch[c].insert(pos - 1, r)
    else:
        r = " ".join(rest)
        if op == "-A": ch[c].append(r)
        elif r in ch[c]:
            if op == "-D": ch[c].remove(r)
        else: fail("Bad rule (does a matching rule exist in that chain?)")
else:
    fail("unknown op " + op)
save()
