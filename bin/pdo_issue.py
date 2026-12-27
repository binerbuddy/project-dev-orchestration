"""pdo_issue — issues as a dashboard shows them: `pdo triage list`, `pdo issue show`, and `pdo issue repos`. This part only reads; what writes is in pdo_issue_write.

One GraphQL query per repo or issue. What GitHub can't tell for certain is an error of that repo or issue, never a guess: a short list must not
look complete, and an author whose rights can't be read isn't trusted. What holds an issue comes from bin/queue's own function.
"""
import argparse
import concurrent.futures
import contextlib
import datetime
import functools
import json
import os
import re
import sys
import threading
import time

sys.dont_write_bytecode = True  # keep the engine checkout free of __pycache__
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import pdo_card  # noqa: E402
import pdo_config  # noqa: E402
from pdo_card import FAILED, REF, USAGE, Stop, box, mod, sha  # noqa: E402

TRIAGE = "needs-triage"
BODY_CUT = 2000
PAGES = 20  # of 50 issues, or of 100 labels
NEWEST = 20
LEVELS = ("P1", "P2", "P3", "P4")

# ---------- GitHub ----------

WHO = "author{login __typename}"
BLOCKED = "blocking(first:50){totalCount nodes{number state repository{nameWithOwner} labels(first:100){totalCount nodes{name}}}}"
BLOCKED_BARE = "blocking(first:50){totalCount nodes{number state repository{nameWithOwner}}}"
CORE = f"""number title body url state stateReason createdAt {WHO} editor{{login __typename}} lastEditedAt issueType{{name}}
 fullDatabaseId assignees(first:20){{totalCount nodes{{login}}}} labels(first:100){{totalCount nodes{{name}}}}
 blockedBy(first:50){{totalCount nodes{{number state title fullDatabaseId repository{{nameWithOwner}}}}}}
 {BLOCKED}
 projectItems(first:50) @include(if:$b){{totalCount nodes{{project{{number owner{{... on Organization{{login}} ... on User{{login}}}}}} fieldValueByName(name:"Status"){{... on ProjectV2ItemFieldSingleSelectValue{{name}}}}}}}}
 timelineItems(last:1,itemTypes:[RENAMED_TITLE_EVENT]){{nodes{{... on RenamedTitleEvent{{createdAt actor{{login __typename}}}}}}}}"""
# A list leaves the labels of the blocked issues out: 50 issues of 50 blocked ones each cost 28 points instead of 3. blocked_labels() reads them where there are any
LIST_Q = f"""query($o:String!,$r:String!,$l:[String!],$c:String,$b:Boolean!){{repository(owner:$o,name:$r){{nameWithOwner visibility
 issues(first:50,after:$c,states:OPEN,labels:$l,orderBy:{{field:CREATED_AT,direction:ASC}}){{pageInfo{{hasNextPage endCursor}} nodes{{{CORE.replace(BLOCKED, BLOCKED_BARE)}}}}}}}}}"""
BLOCKED_Q = "query($o:String!,$r:String!){{repository(owner:$o,name:$r){{nameWithOwner {}}}}}"
COMMENT = f"fullDatabaseId createdAt body lastEditedAt editor{{login __typename}} {WHO}"
SHOW_Q = f"""query($o:String!,$r:String!,$n:Int!,$b:Boolean!){{repository(owner:$o,name:$r){{nameWithOwner visibility issue(number:$n){{{CORE}
 comments(last:{NEWEST}){{totalCount nodes{{{COMMENT}}}}}}}}}}}"""
COMMENTS_Q = f"""query($o:String!,$r:String!,$n:Int!,$c:String){{repository(owner:$o,name:$r){{nameWithOwner visibility issue(number:$n){{
 comments(first:100,after:$c){{totalCount pageInfo{{hasNextPage endCursor}} nodes{{{COMMENT}}}}}}}}}}}"""
REPO_Q = """query($o:String!,$r:String!,$c:String){repository(owner:$o,name:$r){nameWithOwner visibility issueTypes(first:50){nodes{name isEnabled}}
 labels(first:100,after:$c){pageInfo{hasNextPage endCursor} nodes{name}}}}"""


class Unread(Exception):
    """This repo or issue can't be read now. The text is for the human and never holds GitHub's own text."""


@functools.cache
def trial():
    """pdo_card.trial(), decided once for the whole run: a trial that ends in the middle must never go on with the real GitHub."""
    return pdo_card.trial()


def gh(repo, *args):
    """The project's own GitHub login. In a trial (pdo_card.trial) a made-up GitHub in the trial's folder: never the real one."""
    if trial() is None:
        return box().gh(repo, *args)
    with _HUB_LOCK:  # several repos are asked at once
        if "hub" not in _HUB:
            import importlib.util
            spec = importlib.util.spec_from_file_location("issuehub", os.path.join(pdo_card.BIN, "..", "tests", "issuehub.py"))
            m = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(m)
            _HUB["hub"] = m
    return _HUB["hub"].Hub(os.path.join(pdo_card.folder(), "trial-issues.json")).gh(repo, *args)


_HUB, _HUB_LOCK = {}, threading.Lock()


def ask(repo, query, **var):
    o, r = repo.split("/")
    args = ["-f", f"query={query}", "-f", f"o={o}", "-f", f"r={r}"]
    for k, v in var.items():
        if v is not None:
            args += ["-F" if isinstance(v, int) else "-f", f"{k}={json.dumps(v) if isinstance(v, bool) else v}"]
    got = gh(repo, "api", "graphql", *args)
    try:
        d = json.loads(got.stdout)
    except ValueError:
        d = {}
    if "Could not resolve to an Issue" in (got.stderr or "") + json.dumps(d.get("errors") or []):
        raise Stop(USAGE, "there is no issue with this number (a pull request isn't one)")
    x = (d.get("data") or {}).get("repository")
    if got.returncode or d.get("errors") or not x:  # an answer with errors in it isn't whole
        raise Unread("no GitHub login works for it" if "no gh login" in (got.stderr or "") else "GitHub gave no complete answer")
    if x["nameWithOwner"].lower() != repo.lower():
        raise Unread(f"GitHub calls it {x['nameWithOwner']} now")
    return x


def blocked_labels(repo, issues):
    """Put the issues that these hold up, with their labels, in the place of the list's own answer, which has no labels. Nothing to ask for most lists."""
    todo = [x for x in issues if x["blocking"]["totalCount"]]
    for i in range(0, len(todo), 25):
        part = todo[i:i + 25]
        size = {x["number"]: min(50, x["blocking"]["totalCount"] + 5) for x in part}  # the size is what costs; a few more, because one may come in between
        got = ask(repo, BLOCKED_Q.format(" ".join(f"i{n}:issue(number:{n}){{{BLOCKED.replace('first:50', f'first:{k}', 1)}}}" for n, k in size.items())))
        for x in part:
            x["blocking"] = got[f"i{x['number']}"]["blocking"]


def visibility(x):
    return "private" if x.get("visibility") == "PRIVATE" else "public"  # an internal repo has other readers too


# ---------- who is trusted ----------

_TRUST, _TRUST_LOCK, UNSURE = {}, threading.Lock(), set()


def who(repo, actor):
    """{login, trusted, shared}. trusted: one of the project's own accounts, or it may write to the repo; not certain means not trusted. shared: the agents
    of some project write with this account too, so it says "from the team", never "from the human"."""
    login = (actor or {}).get("login")
    if not login:
        return {"login": None, "trusted": False, "shared": False}
    shared = login.lower() in {str(t.get("gh_user") or "").lower() for t in box().teams}
    key = (repo.lower(), login.lower())
    with _TRUST_LOCK:
        if key not in _TRUST:
            own = {repo.split("/")[0].lower(), str((box().repos.get(repo) or {}).get("gh_user") or "").lower()}
            if key[1] in own:
                _TRUST[key] = True
            elif actor.get("__typename") != "User" or not re.fullmatch(r"[A-Za-z0-9-]+", login):
                _TRUST[key] = False
            else:
                r = gh(repo, "api", f"repos/{repo}/collaborators/{login}/permission", "--jq", ".permission")
                if r.returncode and "HTTP 404" not in (r.stderr or ""):  # not known this time, which isn't the same as "no"
                    UNSURE.add(key)
                    return {"login": login, "trusted": False, "shared": shared}
                _TRUST[key] = r.returncode == 0 and r.stdout.strip() in ("admin", "write")
        return {"login": login, "trusted": _TRUST[key], "shared": shared}


# ---------- labels ----------

PLAIN = {"bug", "enhancement", "feature", "task", "chore", "documentation", "question", "duplicate", "invalid", "wontfix", "good first issue", "help wanted", "tech-debt",
         "small-win", "client-requested", "has-follow-ups"}
GATES = {"awaiting-ux-gate", "awaiting-decision", "decision-answered", "ux-answered"}
HOLDS = {TRIAGE: "without it, a builder may start on the issue", "on-hold": "without it, a builder may start on the issue", "likely-fixed": "without it, a builder may start on the issue",
         "epic-phase": "without it, a builder may start on this phase by itself", "orchestrator-system": "without it, a builder may start on the issue"}


def needs_human():
    """What the projects call the label for "the human has to act", in any of them: a repo may have another team's name for it."""
    return {str((pdo_config.cached_load(t["project"]) or {}).get("label_needs_human") or "").lower() for t in box().teams} - {""}


def kind_of(cfg, name):
    """(kind, what it lets through or None). The one list of what a label does; a name that isn't in it is "unknown", because it could lift a check."""
    low = name.lower()

    def named(*keys):
        return low in {str(cfg.get(k) or "").lower() for k in keys} - {""}
    if low in GATES:
        return "gate", "it belongs to a question for you, and is answered there"
    if low.startswith("managed-by:"):
        return "claim", "it says which manager works on the issue"
    if low in HOLDS:
        return "starts-work", HOLDS[low]
    if low == "needs-design":
        return "starts-work", "without it, a builder starts building without a design"
    if low == "needs-human" or low in needs_human():
        return "lifts-a-check", "without it, the issue leaves the human's waiting list"
    if low in {p.lower() for p in cfg.get("p_labels") or []}:
        return "starts-work", "a priority can start a builder; it is set as the priority, not as a label"
    if named("queue_label"):
        return "starts-work", "it puts the issue in the queue"
    if low.startswith("route:"):
        return "starts-work", "it says how a builder works on the issue, and lets an epic start"
    if low.startswith("base:"):
        return "starts-work", "a builder works on another branch with it"
    if named("label_qc_ready"):
        return "proof-of-a-step", "agent QC takes the PR"
    if named("label_qc_done"):
        return "proof-of-a-step", "it says that agent QC passed"
    if named("label_merge_ready"):
        return "proof-of-a-step", "it says that all QC passed and the PR may be merged"
    if named("label_ux_skipped"):
        return "proof-of-a-step", "it says that no UX review is needed"
    if named("label_needs_ux"):
        return "lifts-a-check", "without it, the UX review can be skipped"
    if named("label_qc_escalated"):
        return "lifts-a-check", "without it, QC goes on although it failed before"
    if low == "security":
        return "lifts-a-check", "without it, the rules for security issues don't apply"
    if low in PLAIN or low.startswith(("area:", "type:")) and "security" not in low:
        return "plain", None
    return "unknown", "the engine doesn't know this label: it could lift a check"


def label_rows(cfg, names, on=None):
    out = []
    for n in names:
        kind, lets = kind_of(cfg, n)
        out.append({"name": n, "kind": kind, "lets_through": lets, **({"on": n in on} if on is not None else {})})
    return out


# ---------- whether a builder starts ----------

SOON = ("no orchestrator is running", "new work is paused", "a start failed in the last 24 hours", "the CEO's advice is to hold")  # they end by themselves: no promise that nothing starts


def in_words(reason):
    head, _, rest = reason.partition(":")
    fixed = {"workspace-open": "an agent's tab is open for it", "on-hold": "it is on hold", "likely-fixed": "it is marked as likely fixed", "epic-phase(run parent)": "it is a phase of an epic, whose agent does it",
             "spawn-failed<24h": SOON[2], "claimed": "this project's manager already works on it", "not-queued": "it isn't in the queue", "epic-without-route": "it is an epic without a route",
             "needs-triage": "it waits for triage"}
    if reason in fixed:
        return fixed[reason]
    return {"assigned": f"it is assigned to {rest.replace(',', ', ')}", "board": f"the board says {rest}", "managed-by": f"{rest} works on it", "blocked-by": f"it is blocked by {rest.replace(',', ', ')}"
            }.get(head, "the System Manager works on it" if head.startswith("orchestrator-system") else reason)


def board(cfg, x):
    """(the issue's column on the project's own board or None, whether that is certain)."""
    if not cfg.get("project_number"):
        return None, True
    mine = [i for i in (x.get("projectItems") or {}).get("nodes") or [] if str(i["project"]["number"]) == str(cfg["project_number"]) and i["project"]["owner"]["login"].lower() == cfg["org"].lower()]
    status = next((i["fieldValueByName"]["name"] for i in mine if i.get("fieldValueByName")), None)
    return status, status is not None or not mine and x.get("projectItems") is not None


class World:
    """What decides about a start besides the issue itself, read once per command."""
    def __init__(self):
        self.q = mod("queue")
        try:
            self.names = {s["name"] for s in pdo_card.slots() if s.get("name")}
        except Exception:  # noqa: BLE001
            self.names = set()
        self.paused = bool(pdo_config.new_work_paused())
        try:
            self.wanted, self.rule = pdo_config.priority_issues()
            self.sure = True
        except (OSError, ValueError):
            self.wanted, self.rule, self.sure = set(), "ahead", False
        self.failed, self.outside = {}, {}

    def failures(self, cfg):
        d = cfg["state_dir"]
        if d not in self.failed:
            self.q.FAIL_LOG = os.path.join(d, "spawn-failures.jsonl")
            self.failed[d] = self.q.recent_failures()
        return self.failed[d]

    def floor(self, cfg):
        try:
            with open(os.path.join(cfg["state_dir"], f"{cfg['project']}-floor"), encoding="utf-8") as f:
                v = f.read().strip().upper()
        except FileNotFoundError:
            return 5
        return int(v[1]) if re.fullmatch(r"P[1-4]", v) else 5

    def look_ahead(self, cfg, repo, numbers):
        """outsider() for a whole list, with one call to GitHub instead of one per issue."""
        import pdo_p4
        if numbers and pdo_p4.mode(cfg["project"]) == pdo_p4.FLUSH:
            with contextlib.suppress(Unread):
                for n, by in pdo_p4.outsiders(repo, numbers).items():
                    self.outside[(repo, n)] = self.words(by)

    @staticmethod
    def words(by):
        return by and f"a P4 flush doesn't start it, because {by}, who isn't trusted, wrote in it"

    def outsider(self, repo, n):
        """Why a P4 flush doesn't start this issue because of who wrote in it, or None: the same look as right before a start, once per issue and command."""
        import pdo_p4
        key = (repo, n)
        if key not in self.outside:
            try:
                self.outside[key] = self.words(pdo_p4.outsiders(repo, [n])[n])
            except Unread:
                self.outside[key] = "a P4 flush doesn't start it, because it can't be read who wrote in it"
        return self.outside[key]

    def starts(self, cfg, repo, x, blockers, level):
        """{will, held_by} after the human set this priority, which also takes the triage label off."""
        name, n, org = repo.split("/")[1], x["number"], repo.split("/")[0]
        if cfg.get("team_kind") in ("special", "epic", "category"):
            return {"will": False, "held_by": ["this team has no orchestrator: its lead works on its issues"]}
        if name in (cfg.get("self_managed_repos") or []):
            return {"will": False, "held_by": ["no orchestrator covers this repo"]}
        if not cfg.get("project_number") and not cfg.get("queue_label"):
            return {"will": False, "held_by": ["this project has no queue"]}
        p = [l.lower() for l in cfg["p_labels"]]
        labels = [l for l in names(x) if l.lower() not in p and l.lower() != TRIAGE] + [cfg["p_labels"][level - 1]]
        status = board(cfg, x)[0]
        rest = {"assignees": x["assignees"]["nodes"], "labels": [{"name": l} for l in labels], "type": x["issueType"],
                "issue_dependencies_summary": {"blocked_by": sum(b["state"] == "open" for b in blockers)}}
        held = self.q.exclusions(cfg, rest, name, status, any(w.startswith(f"{name}-{n} ") for w in self.names), (name, n) in self.failures(cfg),
                                 [b["ref"] for b in blockers if b["state"] == "open"])
        # a blocker runs at the best level of what it holds up; a target that is itself held passes nothing on
        for t in x["blocking"]["nodes"]:
            tl = {l["name"].lower() for l in t["labels"]["nodes"]}
            if t["state"] == "OPEN" and not tl & set(HOLDS) and t["repository"]["nameWithOwner"].split("/")[0].lower() == org.lower():
                level = min([level] + [i + 1 for i, l in enumerate(p) if l in tl])
                if "not-queued" in held and str(cfg.get("queue_label") or "").lower() in tl:
                    held.remove("not-queued")
        out, floor = [in_words(r) for r in held], self.floor(cfg)
        advice = pdo_config.fleet_advice(cfg)
        ahead = self.rule == "ahead" and f"{repo}#{n}".lower() in self.wanted
        if level > floor:
            out.append(f"the floor is P{floor}")
        elif level > self.q.AUTO_MAX_P and status != cfg["cwt_status"] and not ahead:
            import pdo_p4  # it needs this module itself
            if pdo_p4.mode(cfg["project"]) != pdo_p4.FLUSH:
                out.append("P4 waits for a P4 flush")
            elif by := self.outsider(repo, n):
                out.append(by)
        if advice and advice.get("honoured") and advice.get("advice") == "hold" and not (level == 1 and status == cfg["cwt_status"]):
            out.append(SOON[3])
        if self.paused:
            out.append(SOON[1])
        if f"Orchestrator ({cfg['project']})" not in self.names:
            out.append(SOON[0])
        return {"will": not out, "held_by": out}


# ---------- one issue ----------

def names(x):
    return [l["name"] for l in x["labels"]["nodes"]]


def revision(x):
    """Of the title, the text, the state, the labels, and the blockers. A new comment doesn't change it.
    The whole checksum: a short one could be met on purpose by whoever writes the issue."""
    return sha([x["title"], x["body"] or "", x["state"], x["stateReason"], sorted(names(x)), sorted(f"{b['repository']['nameWithOwner']}#{b['number']} {b['state']}".lower() for b in x["blockedBy"]["nodes"])])


def when(t):
    return datetime.datetime.fromisoformat(t.replace("Z", "+00:00"))


def whole(x):
    lists = [x[k] for k in ("labels", "blockedBy", "blocking", "assignees")] + [t["labels"] for t in x["blocking"]["nodes"] if t] + ([x["projectItems"]] if x.get("projectItems") else [])
    if any(v["totalCount"] > len(v["nodes"]) or None in v["nodes"] for v in lists):
        raise Unread(f"#{x['number']} has more labels, blockers, or boards than can be read")


def item(world, cfg, repo, vis, x):
    """An issue in the form of `triage list`, with its whole text."""
    whole(x)
    renamed = next((e for e in x["timelineItems"]["nodes"] if e), None)
    edits = {"body": who(repo, x["editor"]) | {"at": x["lastEditedAt"]} if x["lastEditedAt"] else None,
             "title": who(repo, renamed["actor"]) | {"at": renamed["createdAt"]} if renamed else None}
    last = max((e for e in edits.values() if e), key=lambda e: when(e["at"]), default=None)
    blockers = [{"ref": f"{b['repository']['nameWithOwner']}#{b['number']}", "state": b["state"].lower(), "title": b["title"]} for b in x["blockedBy"]["nodes"]]
    p, labels = [l.lower() for l in cfg["p_labels"]], names(x)
    level = min((p.index(l.lower()) + 1 for l in labels if l.lower() in p), default=None)
    return {"ref": f"{repo}#{x['number']}", "project": cfg["project"], "visibility": vis, "title": x["title"], "body": x["body"] or "", "body_cut": False, "url": x["url"],
            "type": (x["issueType"] or {}).get("name"), "labels": labels, "priority": f"P{level}" if level else None, "created_at": x["createdAt"], "author": who(repo, x["author"]), "last_editor": last,
            "editors": edits, "claimed_by": next((l.split(":", 1)[1] for l in labels if l.lower().startswith("managed-by:")), None), "blocked_by": blockers, "revision": revision(x),
            "starts": {l: world.starts(cfg, repo, x, blockers, i + 1) for i, l in enumerate(LEVELS)}}


# ---------- which project a repo belongs to ----------

def owners():
    """{repo: the config of the project that works on it}: one that doesn't leave it to another manager comes first."""
    out = {}
    for t in box().teams:
        cfg = pdo_config.cached_load(t["project"])
        if not cfg:
            raise Stop(FAILED, f"the project {t['project']} can't be read")
        if cfg.get("team_kind") == "epic":  # its issues are in the other projects' repos
            continue
        for r in cfg.get("repo_root") or {}:
            own = (r not in (cfg.get("self_managed_repos") or []), cfg.get("team_kind") not in ("special", "epic", "category"))
            if f"{cfg['org']}/{r}" not in out or own > out[f"{cfg['org']}/{r}"][0]:
                out[f"{cfg['org']}/{r}"] = own, cfg
    return {r: cfg for r, (_, cfg) in out.items()}


def each(project, look):
    """look(repo, cfg) for every repo, or those of one project: (results in order, errors), a few at a time."""
    if project and project not in {t["project"] for t in box().teams} | set(box().idx["errors"]):
        raise Stop(USAGE, f"there is no project {project!r}")
    todo = [(r, c) for r, c in sorted(owners().items()) if project in (None, c["project"])]
    errors = [{"project": p, "repo": None, "error": "its settings can't be read"} for p in box().idx["errors"] if project in (None, p)]

    def one(t):
        try:
            return look(*t), None
        except (Unread, Stop) as e:
            return None, {"project": t[1]["project"], "repo": t[0], "error": str(e)}
        except (KeyError, TypeError, ValueError, AttributeError) as e:
            return None, {"project": t[1]["project"], "repo": t[0], "error": f"GitHub's answer has an unknown form ({type(e).__name__})"}
    with concurrent.futures.ThreadPoolExecutor(6) as ex:
        got = list(ex.map(one, todo))
    return [g for g, e in got if e is None], errors + [e for _, e in got if e]


# ---------- the commands ----------

def cache():
    return os.path.join(pdo_config.fleet_dir(), "triage.json")


def triage(project=None, cached=False):
    if cached:
        try:
            with open(cache(), encoding="utf-8") as f:
                d = json.load(f)
        except (OSError, ValueError):
            raise Stop(FAILED, "there is no earlier list; ask without --cached") from None
        return {"at": d["at"], **{k: [x for x in d[k] if project in (None, x["project"])] for k in ("issues", "errors")}}
    world, at = World(), int(time.time())

    def look(repo, cfg):
        rows, cur = [], None
        for _ in range(PAGES):
            x = ask(repo, LIST_Q, l=TRIAGE, c=cur, b=bool(cfg.get("project_number")))  # a login without a board may not be allowed to read any
            blocked_labels(repo, x["issues"]["nodes"])
            world.look_ahead(cfg, repo, [i["number"] for i in x["issues"]["nodes"]])
            rows += [item(world, cfg, repo, visibility(x), i) for i in x["issues"]["nodes"]]
            if not x["issues"]["pageInfo"]["hasNextPage"]:
                return rows
            cur = x["issues"]["pageInfo"]["endCursor"]
        raise Unread("it has more issues than can be read")
    got, errors = each(project, look)
    issues = sorted((i for rows in got for i in rows), key=lambda i: (i["created_at"], i["ref"]))
    for i in issues:
        i["body_cut"], i["body"] = len(i["body"]) > BODY_CUT, i["body"][:BODY_CUT]
    out = {"at": at, "issues": issues, "errors": errors}
    if not project:
        os.makedirs(os.path.dirname(cache()), exist_ok=True)
        old = os.umask(0o077)  # it has the text of private issues
        try:
            pdo_config.write_atomic(cache(), out)
        finally:
            os.umask(old)
    return out


def home_of(ref):
    m = REF.fullmatch(ref)
    if not m:
        raise Stop(USAGE, f"{ref[:80]!r} isn't of the form org/repo#number")
    cfg = owners().get(m.group(1))
    if not cfg:
        raise Stop(USAGE, f"{m.group(1)} is in no project's settings")
    return m.group(1), int(m.group(2)), cfg


def repo_labels(repo):
    out, cur, first = [], None, None
    for _ in range(PAGES):
        x = ask(repo, REPO_Q, c=cur)
        first = first or x
        out += [l["name"] for l in x["labels"]["nodes"]]
        if not x["labels"]["pageInfo"]["hasNextPage"]:
            return first, out
        cur = x["labels"]["pageInfo"]["endCursor"]
    raise Unread("it has more labels than can be read")


def by_human(repo, c):
    """Only what the engine's own record of a posted comment proves: an answer to a card, or a comment written with `pdo issue`."""
    try:
        cid = int(c["fullDatabaseId"])
        return pdo_card.is_ours(repo, cid, c["body"]) is True or wrote(repo, cid, c["body"])
    except (OSError, ValueError, KeyError, TypeError):
        return False


def wrote_file():
    return os.path.join(pdo_config.fleet_dir(), "issue-comments.jsonl")


def wrote(repo, cid, body):
    """Did `pdo issue` post exactly this comment for the human? An edited one no longer counts."""
    try:
        with open(wrote_file(), encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return False
    rows = []
    for line in lines:
        with contextlib.suppress(ValueError):  # one that a crash cut off proves nothing
            rows.append(json.loads(line))
    return any(isinstance(r, dict) and [str(r.get("repo")).lower(), r.get("id"), r.get("sha")] == [repo.lower(), cid, sha(body)] for r in rows)


def comment_row(repo, c):
    return {"id": int(c["fullDatabaseId"]), "author": who(repo, c["author"]), "at": c["createdAt"], "body": c["body"], "by_human": by_human(repo, c),
            "editor": who(repo, c["editor"]) | {"at": c["lastEditedAt"]} if c.get("lastEditedAt") else None}


def view(cfg, repo, vis, x, comments, total, all_labels, world=None):
    """The form of `issue show`."""
    out = item(world or World(), cfg, repo, vis, x)
    why, secret = {}, vis == "public" and "security" in {l.lower() for l in out["labels"]}
    if x["state"] != "OPEN":
        why = {"priority": "the issue is closed", "close": "the issue is closed"}
    elif secret:
        why = {"close": "a public security issue is closed on GitHub, not here"}
    missing = [l for l in cfg["p_labels"] if l not in all_labels]
    if "priority" not in why and missing:
        why["priority"] = "the repo has no label " + ", ".join(missing)
    return {**out, "comments": [comment_row(repo, c) for c in comments], "state": x["state"].lower(), "state_reason": (x["stateReason"] or "").lower() or None, "comments_total": total,
            "repo_labels": label_rows(cfg, all_labels, set(out["labels"])), "allowed": {"priority": "priority" not in why, "close": "close" not in why, "why_not": why}}


def show(ref):
    repo, n, cfg = home_of(ref)
    try:
        x, (_, all_labels) = ask(repo, SHOW_Q, n=n, b=bool(cfg.get("project_number"))), repo_labels(repo)
        c = x["issue"]["comments"]
        return view(cfg, repo, visibility(x), x["issue"], c["nodes"], c["totalCount"], all_labels)
    except Unread as e:
        raise Stop(FAILED, f"{ref} can't be read: {e}") from None


def said(ref, cid):
    """`issue wrote`: did the human write this comment through the engine? Direction only; it approves nothing."""
    repo, _, _ = home_of(ref)
    r = gh(repo, "api", f"repos/{repo}/issues/comments/{cid}")
    try:
        c = json.loads(r.stdout) if r.returncode == 0 else {}
    except ValueError:
        c = {}
    if not c.get("id") or not str(c.get("issue_url") or "").lower().endswith(f"/{repo}/issues/{ref.split('#')[1]}".lower()):
        raise Stop(FAILED, "this comment can't be read, or it is on another issue")
    return {"by_human": by_human(repo, {"fullDatabaseId": c["id"], "body": c["body"]}), "covers": "It is direction, and nothing more: no gate, merge, release, permission, or final go."}


def repos(project=None):
    def look(repo, cfg):
        x, labels = repo_labels(repo)
        return {"repo": repo, "project": cfg["project"], "visibility": visibility(x), "types": [t["name"] for t in (x["issueTypes"] or {}).get("nodes") or [] if t["isEnabled"]],
                "labels": label_rows(cfg, labels)}
    got, errors = each(project, look)
    # a repo that can't be read stays in the list, without a visibility: nothing can be written to it
    got += [{"repo": e["repo"], "project": e["project"], "visibility": None, "types": [], "labels": []} for e in errors if e["repo"]]
    return {"repos": sorted(got, key=lambda r: r["repo"].lower()), "errors": errors}


def safe_output():
    for f in (sys.stdout, sys.stderr):  # half a character in an argument is shown as its code, which is JSON too
        if hasattr(f, "reconfigure"):
            f.reconfigure(errors="backslashreplace")


class Parser(argparse.ArgumentParser):
    """A wrong call is JSON too."""
    def error(self, message):
        safe_output()
        print(json.dumps({"result": "usage", "error": message}, ensure_ascii=False))
        print(f"{self.prog}: {message}", file=sys.stderr)
        sys.exit(USAGE)


def run(name, do):
    """Print what do() gives as one JSON object, also for an error; return the exit code."""
    try:
        out, code = do(), 0
    except Stop as e:
        out, code = {"result": {USAGE: "usage", FAILED: "failed", 3: "not-allowed", 4: "refused", 5: "busy", 6: "changed", 7: "unsure"}[e.code], "error": e.why, **{k: v for k, v in e.out.items() if k != "recorded"}}, e.code
    except Exception as e:  # noqa: BLE001 - never a traceback in place of the JSON, and never GitHub's text
        out, code = {"result": "failed", "error": f"{type(e).__name__}"}, FAILED
    safe_output()
    print(json.dumps(out, ensure_ascii=False))
    if code:
        print(f"{name}: {out['error']}", file=sys.stderr)
    return code
