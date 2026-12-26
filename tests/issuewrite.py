"""Tests of `pdo issue change`, `new`, and `wrote`: issuewrite.py <engine> <new folder>. In a closed trial (issue-trial): no GitHub, no herdr. Prints ok or FAIL for each."""
import json, os, subprocess, sys, tempfile, uuid
ENG = os.path.realpath(sys.argv[1]); BIN = ENG + "/bin"; bad = 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
class T:
    """A new trial: its own folder, its own made-up GitHub."""
    def __init__(self, **issues):
        self.d = tempfile.mkdtemp(dir=sys.argv[2]); r = subprocess.run([sys.executable, "-B", ENG + "/tests/issue-trial", self.d], capture_output=True, text=True, check=True)
        env = subprocess.run(["bash", "-c", r.stdout + "\nenv -0"], capture_output=True, text=True, check=True).stdout; self.env = dict(l.split("=", 1) for l in env.split("\0") if "=" in l)
        self.hub = self.d + "/fleet/answers/trial-issues.json"
    def edit(self, f):
        h = json.load(open(self.hub)); f(h); json.dump(h, open(self.hub, "w"))
    def x(self, ref): r, n = ref.split("#"); return json.load(open(self.hub))["repos"]["acme/" + r]["issues"][n]
    def x_all(self): return json.load(open(self.hub))["repos"]["acme/widget"]["issues"]
    def writes(self): return json.load(open(self.hub)).get("writes", [])
    def run(self, *a, stdin=None):
        p = subprocess.run([sys.executable, "-B", BIN + "/issue", *a, "--json"], input=None if stdin is None else stdin if isinstance(stdin, str) else json.dumps(stdin), capture_output=True, text=True, env=self.env)
        try: return p.returncode, json.loads(p.stdout)
        except ValueError: return p.returncode, {"crash": p.stderr[-900:]}
    def show(self, ref): return self.run("show", "acme/" + ref)[1]
    def change(self, ref, rev=None, req=None, shown=None, more=(), **spec):
        return self.run("change", "acme/" + ref, "--if-revision", rev or self.show(ref)["revision"], "--shown", shown or ("public" if ref[0] == "g" else "private"), "--request", req or str(uuid.uuid4()), *more, stdin=spec)
    def new(self, repo="widget", req=None, shown=None, **spec): return self.run("new", "--repo", "acme/" + repo, "--shown", shown or ("public" if repo[0] == "g" else "private"), "--request", req or str(uuid.uuid4()), stdin=spec)
    def yes(self, ref, **spec):
        """As a page does it: try, then accept all that is asked."""
        c, d = self.change(ref, **spec); return (c, d) if c != 6 or not d.get("needs") else self.change(ref, confirm=[n["code"] for n in d["needs"]], **spec)
kinds = lambda d: sorted({":".join(n["code"].split(":")[:-1]) for n in d.get("needs") or []})
# a plain change
t = T(); c, d = t.change("widget#11", add_labels=["Bug"]); ok("a plain label: done at once, spelled as the repo has it", (0, "done", ["needs-triage", "bug"]), (c, d.get("result"), t.x("widget#11")["labels"])); ok("... and the answer has the issue as it is now", ["needs-triage", "bug"], d["issue"]["labels"])
c, d = t.change("widget#11", rev="0" * 64, title="x"); ok("another revision: nothing is written, and the issue comes along", (6, "revision", 1, "acme/widget#11"), (c, d["reason"], len(t.writes()), d["issue"]["ref"]))
c, d = t.change("widget#11", rev=t.show("widget#11")["revision"][:16], title="x"); ok("a cut revision isn't enough", (6, "revision"), (c, d["reason"]))
c, d = t.change("widget#11", shown="public", title="x"); ok("another visibility than shown", (6, "visibility"), (c, d["reason"]))
# usage
for n, s in (("unknown field", {"owner": "x"}), ("not JSON", "{"), ("a list", "[]"), ("nothing", {}), ("only confirm", {"confirm": ["a"]}), ("closing without a comment", {"state": "closed", "reason": "completed"}), ("closing without a reason", {"state": "closed", "comment": "x"}),
             ("a reason when opening", {"state": "open", "reason": "completed"}), ("two lines in a title", {"title": "a\nb"}), ("an empty title", {"title": " "}), ("a long comment", {"comment": "x" * 10001}), ("a number as label", {"add_labels": [1]}), ("a text as labels", {"add_labels": "bug"}),
             ("the same label twice", {"add_labels": ["bug", "Bug"]}), ("on and off", {"add_labels": ["bug"], "remove_labels": ["BUG"]}), ("P5", {"priority": "P5"}), ("a priority as label", {"add_labels": ["p1-urgent"]}), ("an unknown label", {"add_labels": ["nope"]}), ("a bad ref", {"blocked_by": ["#4"]}),
             ("a blocker outside", {"blocked_by": ["other/repo#4"]}), ("null as title", {"title": None}), ("null as state", {"state": None})):
    c, d = t.run("change", "acme/widget#11", "--if-revision", t.show("widget#11")["revision"], "--shown", "private", "--request", str(uuid.uuid4()), stdin=s); ok(f"usage: {n}", (2, "usage"), (c, d.get("result")))
ok("usage: a request that is no UUID", 2, t.change("widget#11", req="1", title="x")[0]); ok("a remote device never writes", (3, "not-allowed"), (lambda r: (r[0], r[1]["result"]))(t.change("widget#11", more=("--remote", "phone"), title="x"))); ok("... and none of these wrote", 1, len(t.writes()))
p = json.load(open(t.d + "/fleet/answers/trial.json")); p["allow_agents"] = False; json.dump(p, open(t.d + "/fleet/answers/trial.json", "w")); t.env["CLAUDECODE"] = "1"; ok("inside an agent's session: refused", 3, t.change("widget#11", title="x")[0]); ok("... also `new`", 3, t.new(title="x", body="")[0])
# a priority that starts work
t = T(); q = str(uuid.uuid4()); c, d = t.change("widget#11", req=q, priority="P2"); ok("P2 could start work: it needs a yes", (6, "needs-confirm", ["starts-work"], []), (c, d["reason"], kinds(d), t.writes()))
code = d["needs"][0]["code"]; ok("the code carries a whole checksum", 64, len(code.split(":")[-1])); ok("another change can't use the code", (4, "confirm"), (lambda r: (r[0], r[1]["reason"]))(t.change("widget#11", priority="P1", confirm=[code])))
ok("... nor the same one after the issue changed", (4, "confirm"), (t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"].update(body="other")), (lambda r: (r[0], r[1].get("reason")))(t.change("widget#11", priority="P2", confirm=[code])))[1])
c, d = t.yes("widget#11", priority="P2"); ok("with the yes: P2 is on, and needs-triage is off", (0, ["P2-high"]), (c, t.x("widget#11")["labels"])); c, d = t.change("widget#11", priority=None); ok("no priority any more: no question", (0, []), (c, t.x("widget#11")["labels"]))
ok("the floor holds P4: no question", (0, ["P4-low"]), (open(t.d + "/state/acme-floor", "w").write("P3"), t.change("widget#11", priority="P4")[0], t.x("widget#11")["labels"])[1:])
ok("a closed issue gets no priority", (4, "closed"), (lambda r: (r[0], r[1]["reason"]))(t.change("widget#16", priority="P1")))
# a stranger's text
t = T(); c, d = t.change("widget#12", priority="P2"); ok("a stranger's issue: each text needs its own yes", (6, "untrusted-author", ["starts-work", "untrusted-author:comment:501", "untrusted-author:issue"]), (c, d["reason"], kinds(d))); some = [n["code"] for n in d["needs"]][:1]
ok("one yes isn't enough", (6, 3, []), (lambda r: (r[0], len(r[1]["needs"]), t.writes()))(t.change("widget#12", priority="P2", confirm=some)))
al = [n["code"] for n in d["needs"]]; t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["12"]["comments"][0].update(body="Now something else.", edited="2026-12-05T00:00:00Z", editor="stranger")); c, d = t.change("widget#12", priority="P2", confirm=al)
ok("the comment was changed after the yes: refused, nothing written", (True, []), (c in (4, 6), t.writes()))
t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["12"].update(comments=[{"id": 600 + i, "author": "stranger" if i in (0, 130) else "own", "body": f"c{i}"} for i in range(140)])); c, d = t.change("widget#12", priority="P2")
ok("all 140 comments are read, and old ones named by a code come along", (["starts-work", "untrusted-author:comment:600", "untrusted-author:comment:730", "untrusted-author:issue"], [600] + list(range(720, 740))), (kinds(d), [k["id"] for k in d["issue"]["comments"]]))
c, d = t.change("widget#12", title="New", body="Own words", priority="P2"); ok("own title and text: only the comments are left to accept", ["starts-work", "untrusted-author:comment:600", "untrusted-author:comment:730"], kinds(d))
# labels
t = T(); ok("needs-design and on-hold are asked about, a plain label isn't", (["label:needs-design"], ["label:on-hold"], []), tuple(kinds(t.change("widget#11", add_labels=[l])[1]) for l in ("needs-design", "on-hold", "small-win")))
ok("a gate's label is never touched here", [(4, "gate")] * 2, [(lambda r: (r[0], r[1]["reason"]))(t.change("widget#14", **{k: ["awaiting-decision"]})) for k in ("add_labels", "remove_labels")])
c, d = t.change("widget#14", comment="Blue."); ok("a comment at an open gate says that it is no answer", (6, ["gate-open"]), (c, kinds(d))); c, d = t.change("widget#15", title="Mine"); ok("claimed by another manager", (6, ["claimed"]), (c, kinds(d)))
# closing, reopening, blockers
t = T(); c, d = t.change("widget#11", state="closed", reason="completed", comment="Done."); ok("closing a blocker could start the blocked one", (6, ["starts-work"], True), (c, kinds(d), "acme/widget#13" in d["needs"][0]["text"]))
c, d = t.yes("widget#11", state="closed", reason="completed", comment="Done."); ok("closed, with the comment first and the state last", (0, "CLOSED", "COMPLETED", ["POST issues/11/comments", "PATCH issues/11"]), (c, t.x("widget#11")["state"], t.x("widget#11")["reason"], t.writes()))
cid = t.x("widget#11")["comments"][0]["id"]; ok("`wrote`: this one is the human's", True, t.run("wrote", "acme/widget#11", "--comment", str(cid))[1]["by_human"]); ok("... a stranger's isn't", False, t.run("wrote", "acme/widget#12", "--comment", "501")[1]["by_human"])
ok("... and not on another issue", 1, t.run("wrote", "acme/widget#13", "--comment", str(cid))[0]); ok("show says so too", True, t.show("widget#11")["comments"][0]["by_human"])
t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"]["comments"][0].update(body=t.x("widget#11")["comments"][0]["body"] + " and more")); ok("... not after somebody changed it", False, t.run("wrote", "acme/widget#11", "--comment", str(cid))[1]["by_human"])
t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["12"]["comments"].append({"id": 503, "author": "stranger", "body": t.x("widget#11")["comments"][0]["body"]})); ok("... and a copy of its mark proves nothing", False, t.run("wrote", "acme/widget#12", "--comment", "503")[1]["by_human"])
c, d = t.change("widget#16", state="open"); ok("reopening a P2 could start work", (6, ["starts-work"]), (c, kinds(d)))
t = T(); c, d = t.change("widget#13", blocked_by=[]); ok("taking the last blocker away could start work", (6, ["starts-work"]), (c, kinds(d))); c, d = t.yes("widget#13", blocked_by=["acme/widget#14"]); ok("the list of blockers is replaced: the new one first", (0, ["acme/widget#14"], ["POST", "DELETE"]), (c, t.x("widget#13")["blocked_by"], [w.split()[0] for w in t.writes()][-3:]))
ok("a private blocker on a public issue", (4, "private"), (lambda r: (r[0], r[1]["reason"]))(t.change("gadget#21", blocked_by=["acme/widget#11"])))
t = T(); t.edit(lambda h: h["repos"]["acme/widget"]["issues"].update({"17": {"title": "m", "labels": [], "blocked_by": ["acme/widget#11"], "board": "Backlog"}, "13": {"title": "far", "labels": ["P1-urgent"], "blocked_by": ["acme/widget#17"], "board": "Claude Work This"}}))
c, d = t.change("widget#11", remove_labels=["needs-triage"]); ok("a P1 two steps along the chain still lifts it", (6, ["starts-work"]), (c, [k for k in kinds(d) if k == "starts-work"]))
# a paused agent
def paused(t, n, reason, **more):
    json.dump({"repo": "widget", "number": n, "name": f"widget-{n}", "session_id": "s", "spawned_at": 1, "hibernated_at": 1764547200, "paused": {"reason": reason, "since": 1764547200, **more}}, open(f"{t.d}/state/agents/widget-{n}.json", "w"))
t = T(); paused(t, 11, "question"); c, d = t.change("widget#11", comment="Go on."); ok("a comment wakes a paused agent", (6, ["wakes-agent"]), (c, kinds(d))); ok("... a new title doesn't", 0, t.change("widget#11", title="Other")[0])
t = T(); paused(t, 12, "question"); c, d = t.change("widget#12", comment="Go on."); ok("... on a stranger's issue: also what the stranger wrote", (6, "untrusted-author", True), (c, d["reason"], "wakes-agent" in kinds(d)))
t = T(); t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"].update(labels=["on-hold"])); paused(t, 11, "parked"); c, d = t.change("widget#11", remove_labels=["on-hold"]); ok("taking on-hold off wakes a parked agent", (6, True), (c, "wakes-agent" in kinds(d)))
t = T(); paused(t, 13, "blocked", blockers=["widget#11"]); c, d = t.change("widget#13", blocked_by=[]); ok("the last blocker goes: the agent goes on", (6, True), (c, "wakes-agent" in kinds(d)))
open(t.d + "/state/agents/widget-11.json", "w").write("{broken"); c, d = t.change("widget#11", comment="Hi"); ok("an agent's record that can't be read counts as paused", (6, ["wakes-agent"]), (c, kinds(d)))
# the text
key = "ghp" + "_" + "a1B2" * 9; t = T(); c, d = t.change("widget#11", comment=f"token {key}"); ok("a key is refused, not repeated, not in the log", (4, "key", False, False), (c, d["reason"], key in json.dumps(d), key in open(t.d + "/fleet/issue-log.jsonl").read()))
c, d = t.change("gadget#21", comment="It is like acme/widget."); ok("a private repo's name in a public comment", (4, "private"), (c, d["reason"])); c, d = t.change("gadget#21", comment="See /" + "home/someone/x"); ok("a home folder in a public comment", (4, "private"), (c, d["reason"]))
c, d = t.change("gadget#21", comment="This is a vulnerability."); ok("a security word in public: shown whole, then a yes", (6, True), (c, any(k.startswith("security-words") for k in kinds(d)) and "This is a vulnerability." in json.dumps(d)))
ok("a public security issue: no text, no closing", ["security", "security"], [t.change("gadget#22", comment="Hello")[1]["reason"], t.change("gadget#22", state="closed", reason="completed", comment="x")[1]["reason"]])
c, d = t.yes("widget#11", comment="Hi @someone <!-- pdo-comment x -->"); b = t.x("widget#11")["comments"][-1]["body"]; ok("nobody is notified, and a hidden mark becomes plain text", (0, True, 1), (c, "`@someone`" in b, b.count("<!--")))
# failures halfway, and the same request again
t = T(); q, rev = str(uuid.uuid4()), t.show("widget#11")["revision"]; s = dict(comment="Once.", add_labels=["bug"]); t.edit(lambda h: h.update(crash={"write": "POST issues/11/comments", "how": "lost"})); c, d = t.change("widget#11", rev, q, **s); ok("GitHub's answer to the comment got lost: not certain", (7, "unsure"), (c, d["result"]))
ok("... right after it: wait", 7, t.change("widget#11", rev, q, **s)[0]); f = f"{t.d}/fleet/issue-requests/{q}.json"
def older(f): r = json.load(open(f)); r["at"] -= 100; json.dump(r, open(f, "w"))
older(f); c, d = t.change("widget#11", rev, q, **s); ok("... later: it goes on, and the comment is there once", (0, "done", 1, ["needs-triage", "bug"]), (c, d.get("result"), len(t.x("widget#11")["comments"]), t.x("widget#11")["labels"]))
n = len(t.writes()); c, d = t.change("widget#11", rev, q, **s); ok("... and again: already, no write", (0, "already", n), (c, d["result"], len(t.writes()))); c, d = t.change("widget#11", rev, q, comment="Other."); ok("the same ID with another text", (4, "request"), (c, d["reason"]))
ok("the record has no text", False, "Once." in open(f).read())
t = T(); q, rev = str(uuid.uuid4()), t.show("widget#11")["revision"]; t.edit(lambda h: h.update(crash={"write": "POST issues/11/labels", "how": "denied"})); c, d = t.change("widget#11", rev, q, title="New", add_labels=["bug"]); ok("the second step is refused: the first is named as done", (7, [True, False]), (c, [x["ok"] for x in d["steps"]]))
t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"].update(body="somebody else")); older(f"{t.d}/fleet/issue-requests/{q}.json"); c, d = t.change("widget#11", rev, q, title="New", add_labels=["bug"]); ok("somebody else changed it in between: what is left isn't written", (6, "revision", ["needs-triage"]), (c, d.get("reason"), t.x("widget#11")["labels"]))
t = T(); t.edit(lambda h: h.update(crash={"write": "PATCH issues/11", "how": "denied"})); q = str(uuid.uuid4()); c, d = t.change("widget#11", req=q, title="New"); ok("the first step is refused: failed, and no record", (1, "failed", False), (c, d["result"], os.path.exists(f"{t.d}/fleet/issue-requests/{q}.json")))
# new
t = T(); c, d = t.new(title="A wish", body="Please.", type="Feature", labels=["bug"], blocked_by=["acme/widget#11"]); n = d["ref"].split("#")[1]; ok("a new issue without a priority waits for triage", (0, ["needs-triage", "bug"], "Feature", ["acme/widget#11"]), (c, t.x("widget#" + n)["labels"], t.x("widget#" + n)["type"], t.x("widget#" + n)["blocked_by"]))
ok("an unknown type", 2, t.new(title="A", body="", type="Dream")[0]); ok("a repo of no project", 2, t.run("new", "--repo", "other/repo", "--shown", "private", "--request", str(uuid.uuid4()), stdin={"title": "a", "body": ""})[0])
c, d = t.new(title="A", body="b", priority="P2"); ok("a new P2 could start work", (6, ["starts-work"]), (c, kinds(d))); c, d = t.new(title="A", body="b", priority="P2", confirm=[x["code"] for x in d["needs"]]); ok("... with the yes: made with needs-triage, and the priority comes last", (0, ["P2-high"], ["POST", "DELETE", "POST"]), (c, d["issue"]["labels"], [w.split()[0] for w in t.writes()][-3:]))
t = T(); q = str(uuid.uuid4()); t.edit(lambda h: h.update(crash={"write": "POST issues", "how": "lost"})); c, d = t.new(req=q, title="Once", body="b"); older(f"{t.d}/fleet/issue-requests/{q}.json"); c2, d2 = t.new(req=q, title="Once", body="b"); ok("the answer to a new issue got lost: found by its mark, not made twice", (7, 0, 1), (c, c2, sum(w == "POST issues" for w in t.writes())))
c, d = t.new(repo="gadget", title="A", body="like acme/widget"); ok("a private name in a new public issue", (4, "private"), (c, d["reason"])); ok("a public security issue isn't filed", "security", t.new(repo="gadget", title="A", body="b", labels=["security"])[1].get("reason"))
rows = [json.loads(l) for l in open(t.d + "/fleet/issue-log.jsonl")]; ok("each try is one line in the log, without the text", (4, False), (len(rows), "Once" in json.dumps(rows)))
# what a second agent found
def hub(t, n="11", repo="widget", **k): t.edit(lambda h: h["repos"]["acme/" + repo]["issues"].setdefault(n, {"title": "t" + n, "body": "", "labels": [], "board": "Backlog"}).update(k))
def crash(t, write, how): t.edit(lambda h: h.update(crash={"write": write, "how": how}))
def rec(t, q): return f"{t.d}/fleet/issue-requests/{q}.json"
def count(t, w): return sum(x.startswith(w) for x in t.writes())
codes = lambda d: [n["code"] for n in d.get("needs") or []]
# a request that goes on asks again
t = T(); hub(t, "13", labels=["needs-triage"], board="Backlog"); q, rev = str(uuid.uuid4()), t.show("widget#13")["revision"]; crash(t, "PATCH issues/13", "lost"); s = dict(title="New", priority="P2"); c, d = t.change("widget#13", rev, q, **s); ok("P2 on a blocked issue: no code needed, and the first answer got lost", 7, c)
hub(t, "11", state="CLOSED", reason="COMPLETED"); hub(t, "13", comments=[{"id": 901, "author": "stranger", "body": "And this."}]); older(rec(t, q)); c, d = t.change("widget#13", rev, q, **s)
ok("... then its blocker closed and a stranger wrote: going on needs a yes, and P2 isn't set", (6, ["starts-work", "untrusted-author:comment:901"], ["needs-triage"], True), (c, kinds(d), t.x("widget#13")["labels"], bool(d.get("steps"))))
t = T(); hub(t, labels=["P4-low"]); ok("a P4 that another one lifts already: nothing to ask", 0, t.new(title="A", body="b", priority="P1", blocked_by=["acme/widget#11"])[0]); t = T(); hub(t, labels=["P4-low"]); hub(t, "13", blocked_by=[]); c, d = t.new(title="A", body="b", priority="P1", blocked_by=["acme/widget#11"]); ok("... also a P4 without triage, which is named", (6, True), (c, "acme/widget#11" in d["needs"][0]["text"]))
t = T(); hub(t, "11", labels=["P4-low"]); hub(t, "17", labels=["P4-low"], blocked_by=["acme/widget#11"]); hub(t, "13", labels=["P4-low"], blocked_by=["acme/widget#17"], board="Backlog"); c, d = t.change("widget#13", priority="P1"); ok("P1 two steps along the chain lifts the first one", (6, True), (c, "acme/widget#11" in json.dumps(d.get("needs"))))
t = T(); hub(t, labels=["needs-triage"]); q = str(uuid.uuid4()); s = dict(title="A", body="b", priority="P2", blocked_by=["acme/widget#11"]); crash(t, "DELETE issues/23/labels", "lost"); c, d = t.new(req=q, **s); ok("a new P2, blocked by one in triage: no code; an answer gets lost", 7, c)
hub(t, state="CLOSED", reason="COMPLETED"); older(rec(t, q)); c, d = t.new(req=q, **s); n = max(t.x_all(), key=int); ok("... its blocker closed: going on needs a yes, and P2 isn't set", (6, ["starts-work"], False), (c, kinds(d), "P2-high" in t.x("widget#" + n)["labels"]))
# done is done
def halfway(**s):
    t = T(); q, rev = str(uuid.uuid4()), t.show("widget#11")["revision"]; crash(t, "POST issues/11/labels", "denied"); r = t.change("widget#11", rev, q, add_labels=["bug"], **s); ok("the label is refused after the first step", 7, r[0]); older(rec(t, q)); return t, lambda: t.change("widget#11", rev, q, add_labels=["bug"], **s)
t, go = halfway(comment="Once."); t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"]["comments"][0].update(body="changed")); c, d = go(); ok("somebody changed the comment: not posted again", (0, 1, 1), (c, count(t, "POST issues/11/comments"), len(t.x("widget#11")["comments"])))
t, go = halfway(comment="Once."); hub(t, comments=[]); c, d = go(); ok("somebody deleted the comment: not posted again", (0, 1), (c, count(t, "POST issues/11/comments")))
t, go = halfway(title="New"); hub(t, title="Sort by name"); c, d = go(); ok("somebody put the old title back: it stays", (6, "Sort by name"), (c, t.x("widget#11")["title"]))
t = T(); q, rev = str(uuid.uuid4()), t.show("widget#11")["revision"]; crash(t, "POST issues/11/comments", "lost"); s = dict(comment="Once.", add_labels=["bug"]); t.change("widget#11", rev, q, **s); older(rec(t, q)); crash(t, "POST issues/11/labels", "denied"); c, d = t.change("widget#11", rev, q, **s)
ok("a lost comment is found, then the label is refused: never 'nothing was written'", (7, True, True), (c, d["steps"][0]["ok"], os.path.exists(rec(t, q))))
t = T(); q, rev = str(uuid.uuid4()), t.show("gadget#21")["revision"]; t.edit(lambda h: h["repos"]["acme/gadget"].update(visibility="PRIVATE")); crash(t, "POST issues/21/labels", "denied"); s = dict(title="New", add_labels=["bug"]); t.change("gadget#21", rev, q, shown="private", **s); older(rec(t, q)); t.edit(lambda h: h["repos"]["acme/gadget"].update(visibility="PUBLIC")); c, d = t.change("gadget#21", rev, q, shown="private", **s)
ok("the repo became public halfway: the steps are named", (6, "visibility", True, False), (c, d["reason"], bool(d.get("steps")), "nothing was written" in d["error"]))
# the record of comments
t = T(); open(t.d + "/fleet/issue-comments.jsonl", "w").write('{"at": 17'); c, d = t.change("widget#11", comment="Hi."); cid = t.x("widget#11")["comments"][0]["id"]; ok("a cut line in the record of comments: it still works", (0, 1, True), (c, len(t.x("widget#11")["comments"]), t.run("wrote", "acme/widget#11", "--comment", str(cid))[1].get("by_human")))
t = T(); os.mkdir(t.d + "/fleet/issue-comments.jsonl"); c, d = t.change("widget#11", comment="Hi."); ok("a record that can't be written after the comment: not certain, never 'failed'", (7, "unsure"), (c, d["result"]))
# one yes for what was shown
s = dict(state="closed", reason="completed", comment="Done."); t = T(); c, d = t.change("widget#11", **s); al = codes(d); hub(t, "17", labels=["P1-urgent"], author="stranger", blocked_by=["acme/widget#11"]); c, d = t.change("widget#11", confirm=al, **s)
ok("another issue came to the list: the old yes doesn't count", (4, "confirm", "OPEN"), (c, d["reason"], t.x("widget#11").get("state", "OPEN"))); c, d = t.change("widget#11", **s); ok("... and the new text names it, with the stranger", True, "acme/widget#17 (with text by stranger" in json.dumps(d))
t = T(); hub(t, "13", editor="stranger", edited="2026-12-05T00:00:00Z", comments=[{"id": 77, "author": "stranger", "body": "x"}]); c, d = t.change("widget#11", **s); ok("a freed issue with a stranger's edit and comment: it says so", True, "with text by stranger" in json.dumps(d["needs"]))
al = codes(d); hub(t, "13", comments=[{"id": 77, "author": "stranger", "body": "y"}]); c, d = t.change("widget#11", confirm=al, **s); ok("... changed after the yes: refused", (4, "confirm"), (c, d["reason"]))
t = T(); hub(t, "16", board="Done"); c, d = t.change("widget#16", state="open"); ok("reopening a P2 that the board has as Done", (6, ["starts-work"]), (c, kinds(d)))
# form
def raw(t, data, *a): p = subprocess.run([sys.executable, "-B", BIN + "/issue", *(a or ("change", "acme/widget#11", "--if-revision", "0" * 64, "--shown", "private", "--request", str(uuid.uuid4()))), "--json"], input=data, capture_output=True, env=t.env); return p.returncode, json.loads(p.stdout)["result"]
t = T(); ok("not UTF-8, half a character, and very deep brackets", [(2, "usage")] * 3, [raw(t, x) for x in (b'{"title": "\xff"}', b'{"title": "\\ud800"}', b"[" * 200000)]); ok("a strange argument", [(2, "usage")] * 2, [raw(t, b"{}", "show", b"\xff"), raw(t, b"{}", "new", "--repo", b"\xff/x", "--shown", "private", "--request", str(uuid.uuid4()))])
ok("60,000 emoji as JSON escapes fit", 0, t.change("widget#11", body="\U0001F600" * 60000)[0]); c, d = t.change("widget#11", add_labels=[key]); ok("a key as a label isn't repeated", (2, False), (c, key in json.dumps(d))); ok("... nor in the log", False, any(key in open(f).read() for f in [t.d + "/fleet/issue-log.jsonl"]))
t.change("widget#11", more=("--remote", "phone"), title="x"); ok("a refused remote call is a line in the log", "not-allowed", json.loads(open(t.d + "/fleet/issue-log.jsonl").read().splitlines()[-1])["what"])
c, d = t.change("gadget#21", comment=key[:12] + "**" + key[12:] + "**"); ok("a key split by emphasis", (4, "key"), (c, d["reason"]))
t = T(); q = str(uuid.uuid4()); crash(t, "POST issues", "gone"); t.new(req=q, title="A", body="b"); older(rec(t, q)); crash(t, "POST issues", "gone"); t.new(req=q, title="A", body="b"); c, d = t.new(req=q, title="A", body="b"); ok("after a second lost answer it waits again", (7, 2), (c, count(t, "POST issues")))
ok("no text is left in a file", [], [f for f in os.listdir(t.d + "/fleet/issue-requests") if f.startswith("tmp")])
# the second round
def half(req=None, **s):
    """A new issue that stops at the denied removal of needs-triage."""
    t = T(); q = str(uuid.uuid4()); crash(t, "DELETE issues/23/labels", "denied"); c, d = t.new(req=q, **s)
    if c == 6: s = {**s, "confirm": codes(d)}; c, d = t.new(req=q, **s)
    ok("a new issue stops halfway", 7, c); older(rec(t, q)); return t, lambda **more: t.new(req=q, **{**s, **more})
A = dict(title="A", body="b", priority="P2"); lab = lambda t, n="23": t.x("widget#" + n)["labels"]
t, go = half(**A, blocked_by=["acme/widget#11"]); hub(t, "23", blocked_by=[]); c, d = go(); ok("... somebody took its blocker off: it stops, and names the issue", (6, "revision", "acme/widget#23", False), (c, d["reason"], d.get("ref"), "P2-high" in lab(t)))
t, go = half(**A, labels=["on-hold"]); hub(t, "23", labels=["needs-triage"]); c, d = go(); ok("... somebody took on-hold off: it stops", (6, "revision", False), (c, d["reason"], "P2-high" in lab(t)))
t, go = half(**A); hub(t, "23", comments=[{"id": 903, "author": "stranger", "body": "x"}]); c, d = go(); ok("... a stranger wrote in it: a yes is needed", (6, True, False), (c, "untrusted-author:comment:903" in kinds(d), "P2-high" in lab(t))); n = len(t.x_all()); c, d = go(confirm=codes(d)); ok("... and with it the same request goes on, with one issue", (0, True, n), (c, "P2-high" in lab(t), len(t.x_all())))
t, go = half(**A, blocked_by=["acme/widget#11"]); hub(t, state="CLOSED", reason="COMPLETED"); c, d = go(); ok("... its blocker closed: the answer names the issue", (6, "acme/widget#23", True), (c, d.get("ref"), bool(d.get("steps")))); c, d = go(confirm=codes(d)); ok("... and the same request goes on with the code", 0, c)
def halfway2(n="11", req=None, **s):
    t = T(); hub(t, "12", author="stranger"); q, rev = str(uuid.uuid4()), t.show("widget#" + n)["revision"]; crash(t, f"POST issues/{n}/labels", "denied"); c, d = t.change("widget#" + n, rev, q, **s)
    if c == 6: s["confirm"] = codes(d); c, d = t.change("widget#" + n, rev, q, **s)
    ok("a change stops halfway", 7, c); older(rec(t, q)); return t, lambda **more: t.change("widget#" + n, rev, q, **{**s, **more})
t, go = halfway2("11", comment="Once.", priority="P2"); t.edit(lambda h: h["repos"]["acme/widget"]["issues"]["11"]["comments"].append({"id": 904, "author": "stranger", "body": "x"})); c, d = go(); ok("... a stranger wrote: a yes is needed", 6, c); c, d = go(confirm=codes(d)); ok("... the same request goes on, and the comment is there once", (0, 1), (c, count(t, "POST issues/11/comments")))
t, go = halfway2("12", title="New", priority="P2"); c, d = go(); ok("a stranger's issue, whose title the request itself changed: the old yes still counts", (0, "New"), (c, t.x("widget#12")["title"]))
t, go = halfway2("11", title="New", add_labels=["bug"]); t.edit(lambda h: h["repos"]["acme/widget"]["labels"].remove("bug")); c, d = go(); ok("the label is gone from the repo halfway: the steps are named", (2, True, False), (c, bool(d.get("steps")), "nothing was written" in d["error"]))
t = T(); t.edit(lambda h: h["repos"]["acme/widget"]["labels"].append("reset-password")); c, d = t.change("widget#11", add_labels=["reset-password"]); al = codes(d); c2, d = t.change("widget#11", add_labels=["reset-password"], confirm=al); ok("a label that looks like a password can be set with its code", ([], 0) if c == 0 else (True, 0), (al, c) if c == 0 else (bool(al), c2))
ok("a code of an unknown form", 2, t.change("widget#11", title="x", confirm=["starts-work:abc"])[0])
# only what changes something asks
def chain(**k): t = T(); hub(t, "11", labels=["P4-low"]); hub(t, "13", **{"labels": ["P1-urgent"], "blocked_by": ["acme/widget#11"], "board": "Backlog", **k}); return t
t = chain(); ok("lifted already: a plain label, and a lower priority, ask nothing", [0, 0], [t.change("widget#13", add_labels=["bug"])[0], t.change("widget#13", priority="P3")[0]])
t = chain(labels=["P3-medium"]); ok("... from P3 to P1 lifts nothing that didn't start before", 0, t.change("widget#13", priority="P1")[0]); t = chain(labels=["P1-urgent", "on-hold"]); c, d = t.change("widget#13", remove_labels=["on-hold"]); ok("a hold that comes off passes the priority on: it asks", (6, True), (c, "acme/widget#11" in json.dumps(d["needs"])))
t = chain(labels=["P1-urgent"], blocked_by=["acme/widget#17"]); hub(t, "17", labels=["P4-low", "on-hold"], blocked_by=["acme/widget#11"]); ok("an issue on hold in between passes nothing on", 0, t.change("widget#13", priority="P2")[0])
t = chain(labels=["P1-urgent"], blocked_by=[]); c, d = t.change("widget#13", blocked_by=["acme/widget#11"], ); ok("a new blocker gets lifted: it asks", (6, True), (c, "acme/widget#11" in json.dumps(d.get("needs"))))
t = chain(); t.edit(lambda h: h["repos"]["acme/widget"]["issues"].update({str(k): {"title": "x", "body": "", "labels": ["on-hold"], "board": "Backlog"} for k in range(100, 131)})); hub(t, "13", blocked_by=[f"acme/widget#{k}" for k in range(100, 131)]); ok("31 blockers on hold: a plain label asks nothing", 0, t.change("widget#13", add_labels=["bug"])[0])
t = T(); os.mkdir(t.d + "/fleet/issue-log.jsonl"); c, d = t.change("widget#11", comment="Hi."); ok("the log can't be written: done, with a note", (0, "done", True), (c, d["result"], "log" in d.get("note", "")))
t, go = halfway2("11", title="New", add_labels=["bug"]); q = os.listdir(t.d + "/fleet/issue-requests"); edit = json.load(open(t.d + "/fleet/issue-requests/" + next(f for f in q if f.endswith(".json")))); ok("the record has no text", False, "New" in json.dumps(edit))
# the third round: the queue's own rule decides
def net(**k): t = T(); [hub(t, n[1:], **{"board": "Backlog", **v}) for n, v in k.items()]; return t
floor = lambda t: open(t.d + "/state/acme-floor", "w").write("P4")
t = net(i30=dict(labels=[]), i31=dict(labels=[], blocked_by=["acme/widget#30"], board="Claude Work This"), i33=dict(labels=["P3-medium", "needs-triage"], blocked_by=["acme/widget#30"])); floor(t); c, d = t.change("widget#30", priority="P4")
ok("one that is held passes nothing on, so a P4 is new work here: it asks", (6, ["starts-work"]), (c, kinds(d)))
t = net(i30=dict(labels=["P4-low"]), i31=dict(labels=["P4-low"], blocked_by=["acme/widget#30"]), i34=dict(state="CLOSED", reason="COMPLETED", labels=["P1-urgent"], blocked_by=["acme/widget#31"])); c, d = t.change("widget#34", state="open"); ok("reopening passes the priority on through the one in between", (6, True), (c, "acme/widget#30" in json.dumps(d.get("needs"))))
t, go = half(title="A", body="b", priority="P4"); hub(t, "24", labels=["P1-urgent"], blocked_by=["acme/widget#23"], board="Backlog"); c, d = go(); ok("a P1 waits for the half-made issue since: it needs a yes", (6, ["starts-work"]), (c, kinds(d)))
t = T(); hub(t, "11", comments=[{"id": 1000 + k, "author": "stranger", "body": f"c{k}"} for k in range(55)]); c, d = t.change("widget#11", priority="P2"); al = codes(d); ok("more than 50 codes are asked for, and can be given", (6, True, 0), (c, len(al) > 50, t.change("widget#11", priority="P2", confirm=al)[0]))
ok("a key inside a code isn't logged", (2, False), (t.change("widget#11", title="x", confirm=[f"x:{key}:" + "0" * 64])[0], key in open(t.d + "/fleet/issue-log.jsonl").read()))
# Security's reading: a text that is only sent along stays the stranger's
def strange(**s): t = T(); hub(t, "12", comments=[]); x = t.x("widget#12"); c, d = t.change("widget#12", priority="P2", **{k: v(x) for k, v in s.items()}); return c, kinds(d)
same, full = {"title": lambda x: x["title"], "body": lambda x: x["body"]}, (6, ["starts-work", "untrusted-author:issue"])
ok("title and body sent along unchanged: the stranger's text still needs its yes", full, strange(**same)); ok("... also with one line break more", full, strange(title=same["title"], body=lambda x: x["body"] + "\r\n"))
ok("... one of them new: the other one still needs it", full, strange(title=lambda x: "New", body=same["body"])); ok("... both new: only the start", (6, ["starts-work"]), strange(title=lambda x: "New", body=lambda x: "New"))
t, go = halfway2("12", title="New", body="New too", priority="P2"); c, d = go(); ok("... and its own change still counts when the request goes on", 0, c)
for n, k, v in (("a hidden character", "body", "a\u200bb"), ("one that turns the text", "title", "a\u202eb"), ("one in a comment", "comment", "a\u2066b")): c, d = T().change("widget#11", **{k: v}); ok(f"{n} is refused in a private repo too", (4, "hidden"), (c, d["reason"]))
ok("an emoji and CRLF are fine", 0, T().change("widget#11", body="a\r\n\U0001F468\u200d\U0001F469\u200d\U0001F467 \u2764\ufe0f")[0])
sys.exit(bad)
