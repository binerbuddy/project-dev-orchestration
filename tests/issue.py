"""Tests of pdo_issue (triage list, issue show, issue repos): issue.py <engine> <new folder>. A made-up GitHub, no network and no herdr. Prints ok or FAIL for each."""
import contextlib, copy, io, json, os, re, subprocess, sys, tempfile, types
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.realpath(sys.argv[1]) + "/bin")
T = tempfile.mkdtemp(dir=sys.argv[2]); os.environ.update(PDO_FLEET_DIR=T + "/fleet", PDO_STATE_DIR=T + "/state")
for d in ("fleet", "state"): os.mkdir(f"{T}/{d}")
import pdo_card, pdo_config, pdo_issue as I
bad = 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
BASE = {"org": "acme", "state_dir": T + "/state", "p_labels": ["P1-urgent", "P2-high", "P3-medium", "P4-low"], "cwt_status": "Work This", "claim_label": "managed-by:lead-w", "label_qc_ready": "ready for QC",
        "label_needs_ux": "needs UX review", "label_merge_ready": "Ready for Merge", "queue_label": "queue:work"}
CFG = {"widget": dict(BASE, project="widget", repo_root={"widget": "/x", "lib": "/x"}, self_managed_repos=["lib"], project_number="7"),
       "lib": dict(BASE, project="lib", repo_root={"lib": "/x"}, project_number=None), "team": dict(BASE, project="team", repo_root={"notes": "/x"}, team_kind="special", label_needs_human="needs-boss"),
       "epic": dict(BASE, project="epic", repo_root={"plans": "/x"}, team_kind="epic")}
U = lambda l, k="User": l and {"login": l, "__typename": k}
def issue(n, **k):
    d = {"number": n, "title": f"t{n}", "body": "b", "url": f"u{n}", "state": "OPEN", "stateReason": None, "createdAt": f"2026-12-0{n % 9 + 1}T00:00:00Z", "author": U("own"), "editor": None, "lastEditedAt": None,
         "issueType": None, "assignees": [], "labels": ["needs-triage"], "blockedBy": [], "blocking": [], "projectItems": [], "timelineItems": [], "comments": []}
    d["fullDatabaseId"] = str(n); d.update(k)
    d["labels"] = [{"name": l} for l in d["labels"]]
    for f in ("assignees", "labels", "blockedBy", "blocking", "projectItems", "timelineItems", "comments"): d[f] = {"totalCount": len(d[f]), "nodes": d[f]}
    return d
def dep(ref, state="OPEN", labels=()): return {"number": int(ref.split("#")[1]), "state": state, "title": "x", "repository": {"nameWithOwner": ref.split("#")[0]}, "labels": {"totalCount": len(labels), "nodes": [{"name": l} for l in labels]}, "fullDatabaseId": "9"}
def status(name, num=7, org="acme"): return [{"project": {"number": num, "owner": {"login": org}}, "fieldValueByName": {"name": name}}]
class GH:
    def __init__(self):
        self.repos = {f"acme/{r}": {"gh_user": "own"} for r in ("widget", "lib", "notes", "plans")}; self.teams = [{"project": p, "gh_user": "own"} for p in CFG]; self.idx = {"errors": []}
        self.issues = {"acme/widget": [], "acme/lib": [], "acme/notes": []}; self.vis, self.fail, self.perm, self.calls, self.labels = {}, set(), {"writer": "write", "reader": "read", "boss": "admin"}, [], ["bug", "needs-triage"] + BASE["p_labels"]
    def gh(self, repo, *a):
        self.calls.append((repo, a)); R = lambda c, o="", e="": subprocess.CompletedProcess(a, c, o if isinstance(o, str) else json.dumps(o), e)
        if repo in self.fail: return R(1, {"data": {"repository": {"nameWithOwner": repo, "visibility": "PRIVATE", "issues": {"nodes": []}}}, "errors": [{"message": "secret text"}]}, "secret text")
        if a[1] != "graphql": return R(0, self.perm[a[1].split("/")[4]] + "\n") if a[1].split("/")[4] in self.perm else R(1, "", "HTTP 404")
        v = dict(x.split("=", 1) for x in a[2:] if "=" in x); x = {"nameWithOwner": repo, "visibility": self.vis.get(repo, "PRIVATE")}; at = int(v.get("c") or 0)
        rows = self.issues.get(repo, [])
        if ":issue(number:" in v["query"]:
            x.update({f"i{n}": copy.deepcopy(next(i for i in rows if i["number"] == int(n))) for n in re.findall(r"i(\d+):issue\(number:\1\)", v["query"])})
        elif "issue(number" in v["query"]:
            i = next((i for i in rows if i["number"] == int(v["n"])), None)
            if not i: return R(1, {"data": {"repository": {"issue": None}}, "errors": [{"message": "Could not resolve to an Issue with the number of 5."}]}, "gh: Could not resolve to an Issue")
            i = copy.deepcopy(i); i["comments"]["nodes"] = i["comments"]["nodes"][-20:]; x["issue"] = i
        elif "issues(" in v["query"]:
            x["issues"] = {"pageInfo": {"hasNextPage": len(rows) > at + 50, "endCursor": str(at + 50)}, "nodes": copy.deepcopy(rows[at:at + 50])}
            for b in (b for i in x["issues"]["nodes"] for b in i.get("blocking", {"nodes": []})["nodes"]): b.pop("labels")  # the list doesn't ask for them
        else: x.update(issueTypes={"nodes": [{"name": "Bug", "isEnabled": True}, {"name": "Old", "isEnabled": False}]}, labels={"pageInfo": {"hasNextPage": len(self.labels) > at + 100, "endCursor": str(at + 100)}, "nodes": [{"name": l} for l in self.labels[at:at + 100]]})
        return R(0, {"data": {"repository": x}})
def new(*rows, repo="acme/widget", tabs=("Orchestrator (widget)", "Orchestrator (lib)"), floor=None):
    global G
    G = GH(); G.issues[repo] = list(rows); I.box = lambda: G; I._TRUST.clear(); pdo_config.cached_load = lambda p: CFG[p]; pdo_card.slots = lambda: [{"name": t} for t in tabs]
    pdo_config.new_work_paused = lambda: None; pdo_config.fleet_advice = lambda c: None; pdo_config.priority_issues = lambda: (set(), "ahead")
    f = T + "/state/widget-floor"
    if floor: open(f, "w").write(floor)
    elif os.path.exists(f): os.remove(f)
    return G
def one(x, **k): new(x, **k); return I.triage()["issues"][0]
def stop(f):
    try: f()
    except I.Stop as e: return e.code
    return 0
will = lambda i: "".join(str(int(i["starts"][p]["will"])) for p in I.LEVELS)
# the list
g = new(*[issue(n) for n in range(1, 121)]); d = I.triage(); ok("more than one page: all of them, oldest first", (120, True), (len(d["issues"]), d["issues"] == sorted(d["issues"], key=lambda i: (i["created_at"], i["ref"]))))
ok("each repo once, and an epic's own repo isn't asked", ["acme/lib", "acme/notes", "acme/widget"], sorted({r for r, _ in g.calls}))
new(issue(1, body="x" * 2001), issue(2, body="x" * 2000), issue(3, body=None)); d = I.triage(); ok("a long body is cut and says so", [(2000, True), (2000, False), (0, False)], [(len(i["body"]), i["body_cut"]) for i in d["issues"]])
g = new(issue(1)); g.fail = {"acme/lib"}; d = I.triage(); ok("a repo with an incomplete answer is an error, the rest stays", (1, ["acme/lib"]), (len(d["issues"]), [e["repo"] for e in d["errors"]])); ok("... without GitHub's own text", False, "secret" in json.dumps(d))
g = new(issue(1)); g.idx = {"errors": ["broken"]}; ok("a project whose settings can't be read is an error", ["broken"], [e["project"] for e in I.triage()["errors"]])
x = issue(1); x["labels"]["totalCount"] = 101; new(x); ok("more labels than were read: an error, not a guess", (0, 1), (len(I.triage()["issues"]), len(I.triage()["errors"])))
x = issue(1); del x["url"]; new(x); ok("an unknown form of an answer: an error", 1, len(I.triage()["errors"]))
new(issue(1)); a = I.triage(); G.issues["acme/widget"] = []; ok("--cached: the last list, without GitHub", (a, 0), (I.triage(cached=True), len(G.calls) - 3)); ok("... for one project", [], I.triage("lib", True)["issues"])
ok("... readable for this user only", "0o600", oct(os.stat(I.cache()).st_mode & 0o777)); I.triage("widget"); ok("... a list of one project doesn't replace it", 1, len(I.triage(cached=True)["issues"])); ok("an unknown project", 2, stop(lambda: I.triage("nope")))
os.remove(I.cache()); ok("--cached without an earlier list", 1, stop(lambda: I.triage(cached=True)))
# visibility and trust
for v, w in (("PRIVATE", "private"), ("PUBLIC", "public"), ("INTERNAL", "public")): g = new(issue(1)); g.vis["acme/widget"] = v; ok(f"visibility {v}", w, I.triage()["issues"][0]["visibility"])
for a, w in ((U("own"), True), (U("OWN"), True), (U("writer"), True), (U("boss"), True), (U("reader"), False), (U("stranger"), False), (U("writer", "Bot"), False), (None, False)): ok(f"author {a and a['login']} {a and a['__typename']}: trusted", w, one(issue(1, author=a))["author"]["trusted"])
new(*[issue(n, author=U("writer")) for n in range(1, 9)]); I.triage(); ok("each login is asked once", 1, sum("collaborators" in a[1] for _, a in G.calls))
E1 = dict(editor=U("stranger"), lastEditedAt="2026-12-02T00:00:00Z", timelineItems=[{"createdAt": "2026-12-03T00:00:00Z", "actor": U("own")}])
x = one(issue(1, **E1)); ok("the last editor, and both editors", ("own", "stranger", False), (x["last_editor"]["login"], x["editors"]["body"]["login"], x["editors"]["body"]["trusted"])); ok("never edited", (None, {"body": None, "title": None}), (one(issue(1))["last_editor"], one(issue(1))["editors"]))
ok("an edit by a deleted account isn't trusted", False, one(issue(1, lastEditedAt="2026-12-02T00:00:00Z"))["last_editor"]["trusted"])
ok("shared: the account that agents write with, also a trusted one that isn't", [True, False, False], [one(issue(1, author=U(a)))["author"]["shared"] for a in ("Own", "writer", None)])
x = issue(1, projectItems=status("Work This")); x["projectItems"]["totalCount"] = 60; new(x); ok("more boards than were read: an error", 1, len(I.triage()["errors"]))
# would a builder start
S = lambda **k: one(issue(1, **k))
ok("P1 to P3 start, P4 waits for a flush", ("1110", ["P4 waits for a P4 flush"]), (will(S()), S()["starts"]["P4"]["held_by"]))
for n, k in (("on hold", dict(labels=["on-hold"])), ("claimed here", dict(labels=["managed-by:lead-w"])), ("claimed elsewhere", dict(labels=["managed-by:x"])), ("blocked", dict(blockedBy=[dep("acme/lib#4")])), ("assigned", dict(assignees=[{"login": "z"}])),
             ("in progress on the board", dict(projectItems=status("In Progress"))), ("an epic without a route", dict(issueType={"name": "Epic"})), ("an epic's phase", dict(labels=["epic-phase"]))): x = S(**k); ok(f"{n}: nothing starts, with a reason", ("0000", True), (will(x), all(s["held_by"] for s in x["starts"].values())))
ok("a closed blocker holds nothing", "1110", will(S(blockedBy=[dep("acme/lib#4", "CLOSED")]))); ok("the board's own column starts P4 too", "1111", will(S(projectItems=status("Work This")))); ok("... another board's doesn't", "1110", will(S(projectItems=status("Work This", 8))))
ok("a blocker of a P2 runs as P2", "1111", will(S(blocking=[dep("acme/widget#9", labels=["P2-high"])]))); ok("... not of one that is on hold itself", "1110", will(S(blocking=[dep("acme/widget#9", labels=["P2-high", "on-hold"])])))
asked = lambda: [x for r, a in G.calls for x in a if x.startswith("query=") and ":issue(number:" in x]
new(issue(1, blocking=[dep("acme/widget#9", labels=["P2-high"])]), issue(2)); d = I.triage()["issues"]; ok("a list reads the labels of blocked issues in a second query, only for an issue that blocks some", (["1111", "1110"], 1, True, False), ([will(i) for i in d], len(asked()), "i1:issue(number:1)" in asked()[0], "i2:" in asked()[0]))
new(issue(1), issue(2)); I.triage(); ok("... and not at all where nothing is blocked", 0, len(asked()))
new(*[issue(n, blocking=[dep("acme/widget#900", labels=["P2-high"])]) for n in range(1, 61)]); d = I.triage(); ok("... for a long list in parts, on each page", (60, {"1111"}, 3), (len(d["issues"]), {will(i) for i in d["issues"]}, len(asked())))
x = issue(1, blocking=[dep("acme/widget#9")]); x["blocking"]["totalCount"] = 60; new(x); ok("... more of them than can be read: an error, not a guess", (0, 1), (len(I.triage()["issues"]), len(I.triage()["errors"])))
x = issue(1, blocking=[dep("acme/widget#9")]); x["blocking"]["nodes"][0]["labels"]["totalCount"] = 101; new(x); ok("... more labels than can be read: an error, too", 1, len(I.triage()["errors"]))

def cost(q):
    """GitHub's points for a query, by its published rule: each list is asked for once per item of the list around it; that sum, divided by 100."""
    total, sizes, last = 0, [1], 1
    for m in re.finditer(r"\((?:[^()]*\b(?:first|last):(\d+))?[^()]*\)|[{}]", q[q.index("{"):]):
        if m[0] == "{": sizes.append(sizes[-1] * last); last = 1
        elif m[0] == "}": sizes.pop(); last = 1
        elif m[1]: total += sizes[-1]; last = int(m[1])
    return max(1, round(total / 100))
OLD = I.LIST_Q.replace(I.BLOCKED_BARE, I.BLOCKED)
ok("the rule gives what GitHub itself said on December 26, 2026 (a dry run): 28 with all labels, 8 with ten blocked issues", (28, 8), (cost(OLD), cost(OLD.replace("blocking(first:50)", "blocking(first:10)"))))
ok("a page of the list costs 3 points", 3, cost(I.LIST_Q))
new(*[issue(n, blocking=[dep("acme/widget#900")]) for n in range(1, 26)]); I.triage(); ok("... and the labels for 25 issues that block one each 2 more", [2], [cost(x) for x in asked()])
ok("one issue costs 1", 1, cost(I.SHOW_Q))
x = one(issue(1), floor="P2"); ok("the floor", ("1100", ["the floor is P2"]), (will(x), x["starts"]["P3"]["held_by"])); x = one(issue(1), tabs=()); ok("no orchestrator", ("0000", ["no orchestrator is running"]), (will(x), x["starts"]["P1"]["held_by"]))
ok("an agent's tab is open", "0000", will(one(issue(1), tabs=("Orchestrator (widget)", "widget-1 a fix")))); ok("a tab of issue 12 isn't one of issue 1", "1110", will(one(issue(1), tabs=("Orchestrator (widget)", "widget-12 a fix"))))
new(issue(1)); pdo_config.new_work_paused = lambda: {"at": 1}; ok("new work is paused", "0000", will(I.triage()["issues"][0])); new(issue(1)); pdo_config.priority_issues = lambda: ({"acme/widget#1"}, "ahead"); ok("a team priority starts P4 too", "1111", will(I.triage()["issues"][0]))
ok("no board: only what is in the queue", ("0000", "1110"), (will(one(issue(1), repo="acme/lib")), will(one(issue(1, labels=["queue:work"]), repo="acme/lib")))); ok("a repo that a project leaves to another belongs to the other", "lib", one(issue(1), repo="acme/lib")["project"]); ok("a special team has no orchestrator", "0000", will(one(issue(1), repo="acme/notes")))
new(issue(1), repo="acme/lib"); I.triage(); ok("the board is asked for only where there is one", {"acme/widget": "true", "acme/lib": "false", "acme/notes": "false"}, {r: next(x[2:] for x in a if x.startswith("b=")) for r, a in G.calls})
# the revision
base = S()["revision"]; ok("the revision is a whole SHA-256", 64, len(base)); ok("the same issue: the same revision", base, S()["revision"])
for n, k in (("title", dict(title="z")), ("body", dict(body="z")), ("label", dict(labels=["needs-triage", "bug"])), ("blocker", dict(blockedBy=[dep("acme/lib#4")])), ("a blocker's state", dict(blockedBy=[dep("acme/lib#4", "CLOSED")]))): ok(f"another {n}: another revision", True, S(**k)["revision"] != base)
ok("the order of labels doesn't matter", S(labels=["a", "needs-triage"])["revision"], S(labels=["needs-triage", "a"])["revision"])
# show
C = lambda n, a="own": {"fullDatabaseId": str(5000000000 + n), "createdAt": "2026-12-09T00:00:00Z", "body": f"c{n}", "author": U(a), "editor": None, "lastEditedAt": None}
new(issue(1, body="x" * 5000, comments=[C(n, "stranger" if n == 24 else "own") for n in range(25)])); d = I.show("acme/widget#1")
ok("show: the whole body, the newest 20 comments, and how many there are", (5000, 20, 25, "c5", "c24"), (len(d["body"]), len(d["comments"]), d["comments_total"], d["comments"][0]["body"], d["comments"][-1]["body"]))
ok("... trust per comment, and nothing is the human's without a record", ([True, False], False), ([c["trusted"] for c in (d["comments"][0]["author"], d["comments"][-1]["author"])], any(c["by_human"] for c in d["comments"]))); ok("... same revision as in the list", I.triage()["issues"][0]["revision"], d["revision"])
pdo_card.is_ours = lambda r, i, b: None if b == "c24" else b == "c23"; ok("... by_human only when the record says so for certain", ["c23"], [c["body"] for c in I.show("acme/widget#1")["comments"] if c["by_human"]])
ok("... allowed", {"priority": True, "close": True, "why_not": {}}, d["allowed"]); new(issue(1, labels=["Security"])).vis["acme/widget"] = "PUBLIC"; ok("a public security issue isn't closed here", (True, False), (lambda a: (a["priority"], a["close"]))(I.show("acme/widget#1")["allowed"]))
new(issue(1, state="CLOSED", stateReason="NOT_PLANNED")); d = I.show("acme/widget#1"); ok("a closed one", ("closed", "not_planned", False), (d["state"], d["state_reason"], d["allowed"]["priority"])); new(issue(1)).labels = ["bug"]; ok("a repo without the priority labels", False, I.show("acme/widget#1")["allowed"]["priority"])
new(issue(1)).labels = [f"l{n}" for n in range(150)] + BASE["p_labels"]; ok("a repo with more than 100 labels", 154, len(I.show("acme/widget#1")["repo_labels"]))
for n, r, c in (("a pull request or an unknown number", "acme/widget#5", 2), ("a repo of no project", "other/repo#1", 2), ("a wrong form", "acme/widget", 2), ("an option in place of a number", "acme/widget#1 --x", 2)): ok(n, c, stop(lambda: I.show(r)))
g = new(issue(1)); g.fail = {"acme/widget"}; ok("a repo that can't be read", 1, stop(lambda: I.show("acme/widget#1")))
# labels
K = lambda n: I.kind_of(CFG["widget"], n)[0]
ok("the kinds of labels", ["plain", "plain", "starts-work", "starts-work", "starts-work", "starts-work", "starts-work", "proof-of-a-step", "proof-of-a-step", "lifts-a-check", "lifts-a-check", "claim", "gate", "unknown", "unknown", "unknown"],
   [K(n) for n in ("bug", "area:map", "needs-triage", "On-Hold", "P1-urgent", "queue:work", "route:small", "ready for QC", "Ready for Merge", "needs UX review", "Security", "managed-by:x", "awaiting-decision", "skip changeset", "", "type:security")])
ok("needs-design: without it, a builder starts building at once", "starts-work", K("needs-design"))
ok("the label for the human, by its usual name and by the name in any project's settings", ["lifts-a-check"] * 3, [K("needs-human"), K("Needs-Boss"), I.kind_of(CFG["team"], "needs-boss")[0]])
ok("any other needs- label is unknown", ["unknown", "unknown"], [K("needs-info"), K("needs-")])
ok("only a plain label has nothing to warn about", True, all((I.kind_of(CFG["widget"], n)[1] is None) == (K(n) == "plain") for n in ("bug", "on-hold", "Security", "zzz", "ready for QC", "awaiting-decision", "managed-by:x", "base:x")))
# repos, and errors as JSON
g = new(); g.fail = {"acme/lib"}; d = I.repos(); ok("repos: one that can't be read stays, without a visibility", ([("acme/lib", None), ("acme/notes", "private"), ("acme/widget", "private")], 1), ([(r["repo"], r["visibility"]) for r in d["repos"]], len(d["errors"]))); ok("... only types in use", ["Bug"], d["repos"][1]["types"])
def boom(): raise RuntimeError("secret text")
o, e = io.StringIO(), io.StringIO()
with contextlib.redirect_stdout(o), contextlib.redirect_stderr(e): c = I.run("x", boom)
ok("an unexpected error is JSON too, without its text", (1, "failed", False), (c, json.loads(o.getvalue())["result"], "secret" in o.getvalue() + e.getvalue()))
sys.exit(bad)
