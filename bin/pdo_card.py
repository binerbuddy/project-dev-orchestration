"""pdo_card — the cards that a human can answer from a dashboard, and the record of each answer.

One place for `answer-card`, `answered`, `questions`, `fleet`, and `waits`: which questions a card has, its revision, who gets
an answer, and what an answer doesn't cover. The record of the click counts, never the comment that is posted with it.

Records: <fleet dir>/answers/<id>.json, one per answer, and log.jsonl there (never the text). A trial: a trial.json in that folder
({"repos": {"acme/widget": "public"}, "prs": {"acme/widget#5": {"head": "<sha>"}}, "labels": {"acme/widget#7": ["Security"]},
"slots": [], "allow_agents": true, "crash": "after-record" | "post-lost" | "post-refused"}) keeps it away from GitHub and from every tab;
it is refused unless the
whole trial is a folder of its own (tests/card-trial makes one). "slots" are made-up tabs ({"name", "status", "blocked"}); what they would get goes to trial-sent.json, and
comments to trial-comments.json.
"""
import concurrent.futures
import contextlib
import fcntl
import glob
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import pwd
import re
import subprocess
import sys
import time
import uuid

sys.dont_write_bytecode = True
BIN = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, BIN)
import pdo_config  # noqa: E402
import pdo_herdr  # noqa: E402

FAILED, USAGE, NOT_ALLOWED, REFUSED, CHANGED, UNSURE = 1, 2, 3, 4, 6, 7
KINDS = ("question", "decision", "ux", "review", "entry")
WHOLE = 4000  # a dashboard shows a longer text cut, so a card with one can't be answered there
MAX_TEXT = 10000
LATE = 1800
POSTING = 180  # a comment that is being posted for longer than this was interrupted
TRIES = 10
REF = re.compile(r"([A-Za-z0-9][\w-]*/[\w.-]+)#([1-9]\d{0,8})")
GATE_LABELS = {"ux": "awaiting-ux-gate", "decision": "awaiting-decision"}
MARK = re.compile(r"<!-- pdo-answer ([0-9a-f]{12}) -->")
COVERS = "An answer covers this question as it is worded, and nothing more."
NOT_COVERED = "It approves no merge, release, deletion, spending, or live change, unless the question names it in plain words."
OWN_STEP = "A GitHub approval, a label, and a permission prompt always need their own step."


class Stop(Exception):
    """Ends the command: an exit code, what to print as JSON, and what to say on stderr. Never the human's text."""
    def __init__(self, code, why, **out):
        super().__init__(why)
        self.code, self.why, self.out = code, why, out


def sha(x):
    return hashlib.sha256((x if isinstance(x, str) else json.dumps(x, sort_keys=True, ensure_ascii=False)).encode()).hexdigest()


_MODS = {}


def mod(name):
    """Another command of the engine as a module (inbox for the text checks, waits and merge-plan for their lists)."""
    if name not in _MODS:
        loader = importlib.machinery.SourceFileLoader("pdo_" + name.replace("-", "_"), os.path.join(BIN, name))
        _MODS[name] = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
        loader.exec_module(_MODS[name])
    return _MODS[name]


# ---------- the folder ----------

def folder():
    return os.path.join(pdo_config.fleet_dir(), "answers")


def read(path, default=None):
    """A file's content, or the default when there is none. One that can't be read is an error, never "none"."""
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        return default


_CLOSED = set()


def inside(a, b):
    return a == b or a.startswith(b.rstrip("/") + "/")


def closed(fleet):
    """Why this trial isn't a world of its own, or None. Its settings switch off who may answer, so nothing that it reaches may be real: the folder
    has exactly fleet, state, and cfg side by side, every project's records are in that state, and none of the real folders is in there."""
    root = os.path.dirname(fleet)
    dirs = [os.path.realpath(d) for d in (os.environ.get("PDO_CONFIG_DIRS") or "").split(":") if d]
    if fleet != os.path.join(root, "fleet") or dirs != [os.path.join(root, "cfg")] or os.path.realpath(os.environ.get("PDO_STATE_DIR") or "/") != os.path.join(root, "state"):
        return "its fleet, state, and cfg folders must be side by side in one trial folder, and set as tests/card-trial says"

    def states(env):
        run = lambda *a: subprocess.run([os.path.join(BIN, "pdo-config"), *a], capture_output=True, text=True, env=env, cwd="/")  # noqa: E731
        names = run("--list")
        if names.returncode:
            raise ValueError("the projects can't be listed")
        names = [x.split(" ", 1)[0] for x in names.stdout.splitlines() if x.strip()]
        with concurrent.futures.ThreadPoolExecutor(8) as ex:
            got = list(ex.map(lambda n: run("--json", "--project", n), names))
        if any(r.returncode for r in got):
            raise ValueError("a project can't be read")
        return [os.path.realpath(json.loads(r.stdout)["state_dir"]) for r in got]
    try:
        for d in states(None):
            if d != os.path.join(root, "state") or os.path.realpath(os.path.join(d, "agents")) != os.path.join(root, "state", "agents"):
                return "a project keeps its records outside the trial folder"
        home = pwd.getpwuid(os.getuid()).pw_dir  # not $HOME, which anybody can set
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("PDO_", "XDG_"))}
        real = [os.path.realpath(os.path.join(home, ".local", "state")), *states(dict(clean, HOME=home))]
    except (OSError, ValueError, KeyError) as e:
        return f"it can't be told what is real ({e})"
    return "it has one of the real folders in it" if any(inside(r, root) or inside(root, r) for r in real) else None


def trial():
    """The trial's settings, or None. Refused unless the trial is a closed world (closed())."""
    f = os.path.join(folder(), "trial.json")
    if not os.path.lexists(f):
        return None
    fleet = os.path.realpath(pdo_config.fleet_dir())
    now = (fleet, os.environ.get("PDO_STATE_DIR"), os.environ.get("PDO_CONFIG_DIRS"))
    if now not in _CLOSED:
        why = closed(fleet)
        if why:
            raise Stop(USAGE, f"{f} isn't a trial that may run: {why}", recorded=False)
        _CLOSED.add(now)
    return read(f, {})


@contextlib.contextmanager
def lock():
    os.makedirs(folder(), exist_ok=True)
    with open(os.path.join(folder(), "lock"), "a", encoding="utf-8") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        yield


def log(what, rec=None, **more):
    row = {"at": int(time.time()), "what": what, **({k: rec[k] for k in ("id", "request", "project", "kind", "ref")} if rec else {}), **more}
    with open(os.path.join(folder(), "log.jsonl"), "a", encoding="utf-8") as fh:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")


def path_of(rid):
    return os.path.join(folder(), f"{rid}.json")


def save(rec):
    pdo_config.write_atomic(path_of(rec["id"]), rec)


_RECORDS = {"stamp": None, "rows": []}


def records():
    """Every record, oldest first. An unreadable one raises: "no answer" must never be a guess."""
    files = [f for f in glob.glob(os.path.join(folder(), "*.json")) if re.fullmatch(r"[0-9a-f]{12}\.json", os.path.basename(f))]
    stamp = [folder()] + sorted((f, os.stat(f).st_mtime_ns, os.stat(f).st_size) for f in files if os.path.exists(f))
    if _RECORDS["stamp"] != stamp:
        _RECORDS.update(stamp=stamp, rows=sorted((r for r in (read(f) for f in files) if r), key=lambda r: r["at"]))
    return _RECORDS["rows"]


def given(card):
    """The standing answers to exactly this card: same card, same wording."""
    out = [r for r in records() if r["key"] == card["key"] and r["base"] == card["base"] and r["state"] == "recorded"]
    if card.get("bare"):  # a gate that has only its label: nothing tells a new one from the old one, so an answer stands for a day
        out = [r for r in out if not r.get("picked_up_at") or time.time() - r["picked_up_at"] < 86400]
    return out


# ---------- cards ----------

def key_of(project, kind, ref):
    return f"{project} {'ask' if kind in ('question', 'decision', 'ux') else kind} {ref}"


def visibility(repo):
    t = trial()
    if t is not None:
        return (t.get("repos") or {}).get(repo)
    c = read(os.path.join(folder(), "visibility.json"), {}) or {}
    v = c.get(repo) or {}
    return v.get("visibility") if time.time() - v.get("checked_at", 0) < 86400 else None


_BOX = {}


def box():
    """The inbox's readers of GitHub and of our repo names, without an inbox: they work where no intake runs, and keep their file in folder()."""
    if "box" not in _BOX:
        ib = mod("inbox")
        b = _BOX["box"] = ib.Inbox.__new__(ib.Inbox)
        b.dir, b.trial, b.idx = folder(), trial(), ib.index()
        b.teams = [dict(t, repos_full=[f"{t['org']}/{r}" for r in t["repos"]]) for t in b.idx["teams"] if t.get("org")]
        b.repos = {r: None for r in b.trial["repos"]} if b.trial else {}
        for t in b.teams:
            for r in t["repos_full"]:
                b.repos.setdefault(r, t)
        os.makedirs(b.dir, exist_ok=True)
    return _BOX["box"]


def refresh_visibility():
    """Keep in mind which repos are public, a few per run and each twice a day, so that a page can say it before the human answers."""
    if trial() is not None:
        return
    have = read(os.path.join(folder(), "visibility.json"), {}) or {}
    for repo in [r for r in sorted(box().repos) if time.time() - (have.get(r) or {}).get("checked_at", 0) > 43200][:5]:
        box().look(repo)


def slots(fresh=False):
    if fresh or "slots" not in _BOX:
        t = trial()
        if t is not None:
            _BOX["slots"] = [{"name": s["name"], "status": s.get("status", "idle"), "blocked": s.get("blocked"), "pane_id": "trial", "agent": {"agent": "claude"}} for s in t.get("slots") or []]
        else:
            try:
                _BOX["slots"] = pdo_herdr.slots()
            except Exception:  # noqa: BLE001 - without herdr nobody is there
                _BOX["slots"] = []
    return _BOX["slots"]


def tab(name):
    return next((s for s in slots() if name and s.get("name") == name and (s.get("agent") or {}).get("agent") == "claude"), None)


def repo_manager(cfg, repo=None):
    return (cfg.get("repo_manager") or {}).get(repo) or cfg.get("manager") or "CEO"


def finish(card):
    """What every card gets at the end: its revision, what is answered already, and whether it can be answered on a page."""
    card.setdefault("after", [COVERS, NOT_COVERED, OWN_STEP])
    got = card["given"] = given(card)
    done = {a["question"] for r in got for a in r["answers"]}
    qs = card["questions"]
    card["questions"] = [dict(q, **({"answered": True} if i in done else {})) for i, q in enumerate(qs)]
    card["open"] = [i for i in range(len(qs)) if i not in done]
    card["complete"] = bool(got) and not card["open"]
    card["revision"] = got[-1]["revision"] if card["complete"] else sha(["card", card["key"], card["base"], sorted(done), card["after"], [[q.get("question"), [[o.get("label"), o.get("description")] for o in q.get("options") or []]] for q in qs]])
    texts = [q.get("question") for q in qs] + [o.get("label") for q in qs for o in q.get("options") or []] + card["after"] + (card.get("texts") or [])
    if not card.get("why_not"):
        if card["complete"]:
            card["why_not"] = "It is answered already, and waits to be picked up."
        elif any(not str(t or "").strip() for t in texts):
            card["why_not"] = "One of its texts is empty, so it can't be shown whole. Answer it in its tab or on GitHub."
        elif any(len(t) > WHOLE for t in texts):
            card["why_not"] = f"One of its texts is longer than {WHOLE:,} characters, so it can't be shown whole. Answer it in its tab or on GitHub."
        elif card["kind"] == "review" and not (card.get("review") or {}).get("commit"):
            card["why_not"] = "The PR's latest commit isn't known, so nobody could say what was reviewed."
    return card


def about_security(card):
    words = "\n".join([str(card.get("title") or "")] + [str(q.get("question") or "") for q in card["questions"]]
                      + [str(o.get("label") or "") for q in card["questions"] for o in q.get("options") or []] + [str(t) for t in card.get("texts") or []])
    return bool(card.get("security") or mod("inbox").SECURITY_WORDS.search(words))


def field(card):
    """The `answer` field of a row."""
    if not card:
        return None
    post = None
    if card.get("issue"):
        post = {"ref": card["issue"], "visibility": visibility(card["issue"].split("#")[0])}
        if post["visibility"] != "private" and about_security(card):
            post["offer_without"] = True
    return {"here": not card.get("why_not"), "why_not": card.get("why_not"), "kind": card["kind"], "ref": card["ref"], "revision": card["revision"],
            "goes_to": card["to"]["name"], "how": card["to"]["how"], "post_to": post, "after": card["after"], "open": card["open"]}


def ask_card(cfg, repo, number, meta=None, held=None, kind=None):
    """The card of an agent's gate or question, of a question that a lead holds, or of a gate that has only its label. None: nothing is asked."""
    project, org = cfg["project"], cfg["org"]
    if meta is None:
        meta = read(os.path.join(cfg["state_dir"], "agents", f"{repo}-{number}.json"), {}) or {}
    ref = f"{org}/{repo}#{number}"
    g, pz, tabbed = pdo_config.gate_open(meta), meta.get("paused") or {}, tab(meta.get("name"))
    name, rm = meta.get("name"), repo_manager(cfg, repo)
    base = pdo_config.card_base(meta, held)
    card = {"project": project, "ref": ref, "issue": ref, "agent": f"{repo}#{number}" if name else None}
    if base:
        asked, menu = pdo_config.asked(meta, held)
        card.update(kind=(g or {}).get("kind") or "question", base=base, title=(g or {}).get("name") or (asked[0].get("question") if asked else None) or f"A question from {name or ref}",
                    questions=asked, texts=[])
        if card["kind"] not in KINDS:
            card["kind"] = "decision"
    elif kind:  # a gate that is only a label on the issue
        rec = pdo_config.label_gate(cfg["state_dir"], repo, number)
        card.update(kind=rec.get("kind") or kind, title=rec.get("name") or ref, questions=[q for q in rec.get("questions") or [] if not pdo_config.filler(q)],
                    base=sha(["label gate", rec or kind]), bare=not rec, agent=None, to={"how": "lead", "name": rm})
        card["key"] = key_of(project, card["kind"], ref)
        return finish(card)
    else:
        return None
    if meta.get("hibernated_at"):
        paused = pz.get("reason") in ("question", "ux-gate", "decision")
        if pdo_config.transcript_missing(meta) or not paused or meta.get("stopped"):
            to = {"how": "lead", "name": rm}  # nothing can resume it by itself
        else:
            to = {"how": "resume", "name": name}
    elif tabbed and name:
        st = tabbed.get("status")
        if st == "blocked" or menu:
            card["why_not"] = "A question, or a permission or trust prompt, is open in its tab. Answer it there: nothing may be typed into it."
        to = {"how": "idle" if st in ("idle", "done") else "next-pause", "name": name}
    else:
        to = {"how": "lead", "name": rm}
    if meta.get("hibernated_at") and (pz.get("answer") or pz.get("reply")) and not pz.get("answer_id"):
        card["why_not"] = "It is answered already, and waits to be picked up."
    card["asks"] = bool(menu and not meta.get("hibernated_at"))  # a new question in its tab: never hidden behind an answered gate
    card.update(key=key_of(project, card["kind"], ref), to=to)
    return finish(card)


_PLANS = {}


def plan_of(cfg):
    p = cfg["project"]
    if p not in _PLANS:
        try:
            _PLANS[p] = mod("merge-plan").view(cfg)
        except Exception:  # noqa: BLE001 - then nobody can say who merges
            _PLANS[p] = None
    return _PLANS[p]


def review_card(cfg, repo, number, head, title=None):
    """The card of a finished PR that waits for the human's review. head: its latest commit."""
    ref, v = f"{cfg['org']}/{repo}#{number}", plan_of(cfg)
    row = next((i for i in (v or {}).get("items") or [] if i["repo"] == repo and i["number"] == number), None)
    need = (row or {}).get("for_human")
    need = need if isinstance(need, dict) else {}
    own = next((e for e in mod("waits").entries() if not e.get("ended") and e["project"] == cfg["project"] and ref in e["about"]), None) or {}
    blocks = [b for b in [need.get("blocks"), own.get("blocks_text"), *(own.get("blocks") or [])] if b]
    steps = need.get("steps") or own.get("steps")
    review = {"site": (row or {}).get("review_url") or own.get("link"), "steps": [s for s in [steps] if s] or None, "minutes": need.get("minutes") or own.get("minutes"),
              "due": need.get("due") or own.get("due"), "blocks": blocks or None, "commit": head}
    if review["site"] and re.match(rf"https://github\.com/{re.escape(cfg['org'])}/{re.escape(repo)}/(pull|issues)/{number}\b", review["site"]):
        review["site"] = None  # the PR itself is no test site
    after = [f"It holds for the commit {str(head or '')[:7]} only. After a new push, it needs a new review."]
    if v:
        after.append("This team merges its own PRs, so \"Passed\" can lead to a merge without another click from you." if v["merged_by"] == "team"
                     else "You still merge it yourself.")
    else:
        after = []
    human = f"Human Review ({cfg['project']})"
    card = {"project": cfg["project"], "kind": "review", "ref": ref, "issue": ref, "agent": None, "title": title or ref, "questions": [], "review": review,
            "base": sha(["review", ref, review]), "key": key_of(cfg["project"], "review", ref), "after": after + [COVERS, OWN_STEP] if after else [],
            "texts": [t for t in (review["steps"] or []) + (review["blocks"] or [])], "to": {"how": "lead", "name": human if tab(human) else repo_manager(cfg, repo)}}
    if not v:
        card["why_not"] = "It isn't known who merges in this project, so nobody could say what \"Passed\" leads to."
    elif row and row.get("for_human") == "later":
        card["why_not"] = "It isn't up yet: " + (row.get("reason") or "its merge plan says that something else comes first")
    return finish(card)


def wait_card(cfg, x):
    """The card of a request in `pdo waits` that is no gate, question, or PR review."""
    e = x.get("entry") or {}
    about = x.get("main") or (sorted(x["about"]) or [None])[0]
    by = e.get("by")
    repo = about.split("/")[1].split("#")[0] if about else None
    name = by if by not in (None, "outside any agent") and tab(by) else repo_manager(cfg, repo)
    return finish({"project": cfg["project"], "kind": "entry", "ref": x["id"], "issue": about, "agent": None, "title": x["title"], "questions": [], "steps": x.get("steps"),
                   "base": sha(["entry", x["id"], mod("waits").revision(e) if e else [x["title"], x.get("steps"), x.get("due"), x.get("blocks_text"), about]]),
                   "key": key_of(cfg["project"], "entry", x["id"]), "texts": [x["title"]] + [x["steps"]] * bool(x.get("steps")), "to": {"how": "lead", "name": name}})


def item_card(x, heads):
    """The card of one row of `pdo waits`, or None when it isn't answered there (a merge)."""
    cfg = pdo_config.cached_load(x["project"])
    if not cfg:
        return None
    m = REF.fullmatch(x.get("main") or "")
    if x["sources"] & {"gate", "question"} and not x.get("entry"):
        if not m or m.group(1).split("/")[0] != cfg["org"]:
            return None
        return ask_card(cfg, m.group(1).split("/")[1], int(m.group(2)), kind="decision" if "gate" in x["sources"] else None)
    if x["ready"]:
        return None
    if x["kind"] == "review" and not x.get("entry") and m and x["main"] in heads:
        return review_card(cfg, m.group(1).split("/")[1], int(m.group(2)), heads[x["main"]], x["title"])
    return wait_card(cfg, x)


def find_card(cfg, kind, ref):
    """The card as it is now, read again. Stop when there is none."""
    gone = Stop(CHANGED, "nothing is asked there any more; nothing was recorded", reason="revision", recorded=False)
    if kind == "entry":
        w = mod("waits")
        x = next((x for x in w.gather(cached=True) if x["id"] == ref and x["project"] == cfg["project"]), None)
        card = x and item_card(x, w.heads())
        if not card or card["kind"] != "entry":
            raise gone
        return card
    m = REF.fullmatch(ref)
    repo, number = m.group(1).split("/")[1], int(m.group(2))
    if kind == "review":
        return review_card(cfg, repo, number, look_pr(ref)["head"])
    held = pdo_config.held_entry(repo, number, cfg["project"])[1]
    card = ask_card(cfg, repo, number, held=held, kind=kind if kind != "question" else None)
    if not card or card["kind"] != kind:
        raise gone
    if not card["agent"] and kind in GATE_LABELS and GATE_LABELS[kind] not in look_labels(ref):
        raise gone
    return card


# ---------- GitHub ----------

def nothing(why):
    return Stop(FAILED, f"{why}, so nothing was recorded or posted", recorded=False, error=why)


def look_repo(repo):
    """"public" or "private", read now."""
    t = trial()
    if t is not None:
        vis = (t.get("repos") or {}).get(repo)
        if vis not in ("public", "private"):
            raise nothing(f"it can't be read whether {repo} is public")
        return vis
    vis, name = box().look(repo)
    if not name:
        raise nothing(f"it can't be read whether {repo} is public")
    if name.lower() != repo.lower():
        raise nothing(f"GitHub calls {repo} now {name}")
    return vis


def api(repo, *args, body=None):
    b = box()
    if body is None:
        r = b.gh(repo, "api", *args)
    else:
        f = os.path.join(folder(), f"post-{os.getpid()}.tmp")
        with open(f, "w", encoding="utf-8") as fh:
            json.dump(body, fh, ensure_ascii=False)
        try:
            r = b.gh(repo, "api", *args, "--input", f)
        finally:
            os.remove(f)
    return r


def look_labels(ref):
    t = trial()
    if t is not None:
        return (t.get("labels") or {}).get(ref) or []
    repo, n = ref.split("#")
    r = api(repo, f"repos/{repo}/issues/{n}", "--jq", "[.labels[].name]")
    try:
        return json.loads(r.stdout) if r.returncode == 0 else 1 / 0
    except (ValueError, ZeroDivisionError):
        raise nothing(f"{ref} can't be read on GitHub") from None


def look_pr(ref):
    t = trial()
    if t is not None:
        d = (t.get("prs") or {}).get(ref)
    else:
        repo, n = ref.split("#")
        r = api(repo, f"repos/{repo}/pulls/{n}", "--jq", "{state, head: .head.sha}")
        try:
            d = json.loads(r.stdout) if r.returncode == 0 else None
        except ValueError:
            d = None
    if not d or not d.get("head"):
        raise nothing(f"{ref} can't be read on GitHub")
    if d.get("state", "open") != "open":
        raise Stop(CHANGED, f"{ref} isn't open any more; nothing was recorded", reason="revision", recorded=False)
    return d


def post(rec):
    """("posted", {url, id, sha}), ("refused", why) when GitHub said no for certain, or ("unsure", why)."""
    c, t = rec["comment"], trial()
    repo, n = rec["issue"].split("#")
    if t is not None:
        crash = t.get("crash")
        if crash == "post-refused":
            return "refused", "HTTP 403 (trial)"
        f = os.path.join(folder(), "trial-comments.json")
        rows = read(f, []) or []
        rows.append({"id": 1000 + len(rows), "ref": rec["issue"], "body": c["body"]})
        pdo_config.write_atomic(f, rows)
        if crash == "post-lost":
            return "unsure", "no reply (trial)"
        return "posted", {"url": f"https://github.com/{repo}/issues/{n}#issuecomment-{rows[-1]['id']}", "id": rows[-1]["id"], "sha": sha(c["body"])}
    r = api(repo, "-X", "POST", f"repos/{repo}/issues/{n}/comments", body={"body": c["body"]})
    try:
        d = json.loads(r.stdout) if r.returncode == 0 else {}
    except ValueError:
        d = {}
    if d.get("html_url") and d.get("id"):
        return "posted", {"url": d["html_url"], "id": d["id"], "sha": sha(d.get("body") or "")}
    err = (r.stderr or "").strip()[-300:]
    # 408 and 429 are refusals of this try only, and with them nothing was written
    return ("refused" if re.search(r"HTTP 4\d\d|no gh login", err) else "unsure"), err or "GitHub gave no usable reply"


def find_posted(rec):
    """The comment with this record's mark: {url, id, sha}, None when it certainly isn't there, or Stop when GitHub can't be read."""
    mark, t = f"<!-- pdo-answer {rec['id']} -->", trial()
    repo, n = rec["issue"].split("#")
    if t is not None:
        hit = next((x for x in read(os.path.join(folder(), "trial-comments.json"), []) or [] if mark in x["body"]), None)
        return hit and {"url": f"https://github.com/{repo}/issues/{n}#issuecomment-{hit['id']}", "id": hit["id"], "sha": sha(hit["body"])}
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(rec["at"] - 300))
    r = api(repo, f"repos/{repo}/issues/{n}/comments?since={when}&per_page=100", "--paginate", "--jq", ".[] | {id, html_url, body}")
    if r.returncode:
        raise Stop(UNSURE, "GitHub can't be read now")
    for line in r.stdout.splitlines():
        try:
            d = json.loads(line)
        except ValueError:
            raise Stop(UNSURE, "GitHub's reply can't be read") from None
        # word for word what was sent: anybody could copy the mark
        if mark in (d.get("body") or "") and (d["body"].strip() == rec["comment"]["body"].strip()):
            return {"url": d["html_url"], "id": d["id"], "sha": sha(d["body"])}
    return None


# ---------- the comment ----------

def plain(text):
    """No hidden comment of its own: a mark in the text must never look like the engine's."""
    return re.sub(r"<!--", "&lt;!--", text)


def words(rec):
    """The answer in words, one line per question."""
    if rec.get("verdict"):
        return ["Passed" if rec["verdict"] == "passed" else "Changes needed"]
    return [a["answer"] for a in rec["answers"] if a["option"] is not None]


def comment_body(rec):
    out = []
    if rec["kind"] == "review":
        out.append(f"**Review: {'passed' if rec['verdict'] == 'passed' else 'changes needed'}**, for commit {rec['commit'][:12]}")
    elif rec["answers"]:
        for a in rec["answers"]:
            out.append(f"**Question {a['question'] + 1}:** {plain(a['asked'])}\n**Answer:** " + (plain(a["answer"]) if a["option"] is not None else "in words, below"))
    else:
        out.append(f"**Answer to:** {plain(rec['title'])}")
    if rec["open"]:
        out.append("Still open: question " + ", ".join(str(i + 1) for i in rec["open"]))
    if rec["text"]:
        out.append(plain(rec["text"]))
    return "\n\n".join(out) + f"\n\n<!-- pdo-answer {rec['id']} -->"


class _W:
    """What the inbox's checks need to know about a text."""
    def __init__(self):
        self.box, self.d, self.id = box(), {"texts": []}, "answer-card"


def check_text(card, rec, vis, labels):
    """Refuse what must never be posted, or recorded. Returns the comment as it will be posted. The errors never repeat the text."""
    ib = mod("inbox")
    typed = [rec["text"]] + [a["answer"] for a in rec["answers"]]
    if any(ib.key_in(r) for t in typed for r in ib.readings(t)):
        raise Stop(REFUSED, "the text has what looks like a key or a password; nothing was recorded", reason="key", recorded=False)
    if vis is None:
        return None
    body = comment_body(rec)

    def no(why):
        return Stop(REFUSED, f"the comment can't be posted: {why}; nothing was recorded", reason="comment", recorded=False, error=why)
    if any(ib.key_in(r) for r in ib.readings(body)):
        raise no("one of the card's own texts has what looks like a key or a password")
    if len(body) > 60000:
        raise no("it is longer than GitHub allows")
    if vis == "public":
        if any(l.lower() == "security" for l in labels) or card.get("security"):
            raise no("this card is about security, and the repo is public")
        if box().idx["errors"]:
            raise no("a project's config can't be read, so it isn't certain that the text names nothing private")
        try:
            ib.check_public(_W(), rec["issue"].split("#")[0], re.sub(MARK, "", body))
        except ib.Stop as e:
            raise no(e.why) from None
    try:
        return ib.safe_mentions(rec["issue"].split("#")[0], vis, body)
    except ib.Stop as e:
        raise no(e.why) from None


# ---------- answering ----------

def shape(rec):
    """An answer as a dashboard shows it."""
    c = rec.get("comment") or {}
    return {"id": rec["id"], "at": rec["at"], "by": rec["by"], "text": rec["text"], "options": words(rec), "comment_url": c.get("url"),
            "comment": {"posted": "posted", "missing": "missing", None: "none"}.get(c.get("state"), "pending")}


def result(rec, name="done"):
    c = rec.get("comment") or {}
    return {"result": name, "id": rec["id"], "recorded": True, "comment": {"url": c["url"]} if c.get("url") else c.get("state") and ("missing" if c["state"] == "missing" else "pending"),
            "goes_to": rec["to"]["name"], "how": rec["to"]["how"], "open": rec["open"]}


def agent_file(rec):
    cfg = pdo_config.load(rec["project"], "answer-card")
    repo, n = rec["agent"].split("#")
    return cfg, repo, int(n), os.path.join(cfg["state_dir"], "agents", f"{repo}-{n}.json")


def change_agent(rec, change):
    """change(meta) under the agent's own lock; saved unless it returns False. None when the agent's record is gone."""
    cfg, repo, n, f = agent_file(rec)
    held = pdo_config.meta_lock(cfg["state_dir"], repo, n)
    try:
        meta = read(f)
        if meta is None:
            return None
        if change(meta) is not False:
            pdo_config.write_atomic(f, meta)
        return meta
    finally:
        held.close()


def elsewhere(meta):
    """An answer that came another way, for a card that is still listed: the tab, a lead, a comment, or a command."""
    g, pz = pdo_config.gate_open(meta) or {}, meta.get("paused") or {}
    row = {"id": None, "comment_url": pz.get("url"), "options": [], "comment": "none"}
    if meta.get("hibernated_at") and (pz.get("answer") or pz.get("reply")) and not pz.get("answer_id"):
        r = pz.get("reply") or {}
        return dict(row, at=pz.get("answered_at") or r.get("at"), by=pz.get("answered_by_lead") or "the human", text=pz.get("answer") or r.get("detail"), comment_url=r.get("url"))
    if g.get("answered_by"):
        return dict(row, at=g["answered_by"].get("at"), by=g["answered_by"].get("who"), text=g["answered_by"].get("answer"))
    q = pdo_config.last_question(meta.get("session_id")) if g and not meta.get("hibernated_at") else {}
    if q.get("state") == "answered" and (q.get("at") or 0) >= g["since"]:
        return dict(row, at=q["at"], by="the human, in its tab", text=q["answer"])
    return None


def parse(raw, kind):
    def bad(why):
        return Stop(USAGE, why, recorded=False, error=why)
    try:
        d = json.loads(raw)
    except ValueError:
        raise bad("stdin must be JSON") from None
    if not isinstance(d, dict) or set(d) - {"answers", "verdict", "text", "confirm", "post"}:
        raise bad("stdin must be an object with answers or verdict, text, confirm, and post")
    text, confirm, posts, answers = d.get("text", ""), d.get("confirm", []), d.get("post", True), d.get("answers", [])
    if not isinstance(text, str) or not isinstance(posts, bool) or not isinstance(confirm, list) or not all(isinstance(c, str) for c in confirm):
        raise bad("text must be a string, confirm a list of strings, and post true or false")
    text = text.replace("\r\n", "\n").strip()
    if len(text) > MAX_TEXT:
        raise bad(f"an answer has at most {MAX_TEXT} characters")
    if kind == "review":
        if d.get("verdict") not in ("passed", "changes") or answers:
            raise bad('a review needs "verdict": "passed" or "changes", and no answers')
        if d["verdict"] == "changes" and not text:
            raise bad("say what has to change")
    elif "verdict" in d:
        raise bad("only a review has a verdict")
    whole = isinstance(answers, list) and all(isinstance(x, dict) and set(x) == {"question", "option"} and type(x["question"]) is int
                                              and (x["option"] is None or type(x["option"]) is int) for x in answers)
    if not whole or len({x["question"] for x in answers}) != len(answers):
        raise bad('each answer is {"question": <number>, "option": <number or null>}, and each question comes once')
    return {"answers": sorted(answers, key=lambda x: x["question"]), "verdict": d.get("verdict"), "text": text, "confirm": confirm, "post": posts}


def match(card, said):
    """What was picked, in the card's words."""
    def bad(why):
        return Stop(USAGE, why, recorded=False, error=why)
    out = []
    for x in said["answers"]:
        q = card["questions"][x["question"]] if 0 <= x["question"] < len(card["questions"]) else None
        if not q or q.get("answered"):
            raise bad(f"question {x['question']} isn't open on this card")
        opts = q.get("options") or []
        if x["option"] is not None and not 0 <= x["option"] < len(opts):
            raise bad(f"question {x['question']} has no option {x['option']}")
        out.append({"question": x["question"], "asked": q["question"], "options": [o["label"] for o in opts], "option": x["option"],
                    "answer": opts[x["option"]]["label"] if x["option"] is not None else said["text"]})
    if card["kind"] != "review":
        if card["open"] and not out:
            raise bad("name the question that this answers")
        if not said["text"] and (not out or any(x["option"] is None for x in out)):
            raise bad("write the answer")
    return out


def replay(rec, digest):
    if rec["digest"] != digest:
        raise Stop(REFUSED, "this request ID was used for another answer; nothing was recorded", reason="request", recorded=False)
    if (rec.get("comment") or {}).get("state") in ("posting", "unsure"):
        raise Stop(UNSURE, "the answer is recorded, and its comment is still being posted", **result(rec, "unsure"))
    return result(rec, "already")


def recorded(request):
    """The standing record of this request, or None."""
    try:
        rec = read(path_of(sha(["answer", str(uuid.UUID(request))])[:12]))
    except ValueError:
        return None
    return rec if rec and rec["state"] != "taken back" else None


def answer(cfg, kind, ref, revision, shown, request, raw):
    said = parse(raw, kind)
    digest = sha([cfg["project"], kind, ref, revision, {k: v for k, v in said.items() if k != "confirm"}])
    rid, t = sha(["answer", request])[:12], trial()

    def earlier():
        old = read(path_of(rid))
        return replay(old, digest) if old and old["state"] != "taken back" else None
    if earlier():
        return earlier()
    card = find_card(cfg, kind, ref)
    posts = bool(card["issue"]) and said["post"]
    vis = look_repo(card["issue"].split("#")[0]) if posts else None
    labels = look_labels(card["issue"]) if vis == "public" else []
    if card["agent"]:
        c, repo, n, f = agent_file(card)
    with lock():
        if earlier():
            return earlier()
        meta_lock = pdo_config.meta_lock(c["state_dir"], repo, n) if card["agent"] else None
        try:
            meta = read(f, {}) or {} if card["agent"] else {}
            if card["agent"]:  # what was read before the lock may be old
                slots(fresh=True)
                card = ask_card(cfg, repo, n, meta=meta, held=pdo_config.held_entry(repo, n, cfg["project"])[1])
                if not card or card["kind"] != kind:
                    raise Stop(CHANGED, "nothing is asked there any more; nothing was recorded", reason="revision", recorded=False)
            else:
                slots(fresh=True)
                card = find_card(cfg, kind, ref)
            if any((r.get("comment") or {}).get("state") == "posting" for r in card["given"]):  # GitHub may still refuse that one, and then it is taken back
                raise Stop(FAILED, "an earlier answer to this card is being posted right now, so nothing was recorded: try again in a minute", reason="busy", recorded=False)
            other = elsewhere(meta) or (shape(card["given"][-1]) if card["complete"] else None)
            if other:
                raise Stop(CHANGED, "it was answered before; nothing was recorded", reason="answered", recorded=False, answer=other)
            if card["revision"] != revision:
                raise Stop(CHANGED, "the card changed since it was shown; nothing was recorded", reason="revision", recorded=False, revision=card["revision"])
            if card.get("why_not"):
                raise Stop(NOT_ALLOWED, card["why_not"], recorded=False, error=card["why_not"])
            if posts and vis != shown:
                raise Stop(CHANGED, f"the repo is {vis}, and {shown or 'nothing'} was shown; nothing was recorded", reason="visibility", recorded=False, visibility=vis)
            answers = match(card, said)
            rec = {"id": rid, "request": request, "digest": digest, "project": cfg["project"], "kind": kind, "ref": ref, "key": card["key"], "base": card["base"], "revision": revision,
                   "agent": card["agent"], "issue": card["issue"], "title": card["title"], "steps": card.get("steps"), "questions": len(card["questions"]), "answers": answers,
                   "verdict": said["verdict"], "commit": (card.get("review") or {}).get("commit"), "text": said["text"], "at": int(time.time()), "by": "the human", "where": "desk",
                   "after": card["after"], "open": [i for i in card["open"] if i not in {x["question"] for x in answers}], "earlier": [r["id"] for r in card["given"]],
                   "ask_revision": pdo_config.question_revision(meta) if card["agent"] else None, "to": card["to"], "state": "recorded", "comment": None,
                   "delivered_at": None, "picked_up_at": None, "late_told": None, "trial": t is not None}
            body = check_text(card, rec, vis if posts else None, labels)
            if posts:
                code = "comment:" + sha([digest, vis, body])  # for this whole answer: card, revision, and content
                if vis == "public" and code not in said["confirm"]:
                    raise Stop(CHANGED, "the repo is public: show the comment first; nothing was recorded", reason="needs-confirm", recorded=False, comment=body,
                               needs=[{"code": code, "text": "This repo is public. Anyone can read this comment, and it can be copied even when it is deleted later."}])
                rec["comment"] = {"state": "posting", "body": body, "at": int(time.time()), "tries": 1, "url": None, "id": None, "sha": sha(body)}
            save(rec)  # from here on the answer counts
            if card["agent"]:
                meta["card"] = {"base": card["base"], "ids": rec["earlier"] + [rid], "complete": not rec["open"], "picked_up_at": None}
                pdo_config.write_atomic(f, meta)
            log("recorded", rec, answers=[[x["question"], x["option"]] for x in answers], verdict=rec["verdict"], open=rec["open"], public=vis == "public")
        finally:
            if meta_lock:
                meta_lock.close()
    try:
        if t is not None and t.get("crash") == "after-record":
            raise RuntimeError("a trial crash after the record")
        if posts:
            state, got = post(rec)
            with lock():
                rec = read(path_of(rid))
                if state == "refused":
                    take_back(rec, got)
                    raise nothing("GitHub refused the comment")
                rec["comment"].update(got if state == "posted" else {"error": got}, state=state)
                save(rec)
                log("comment", rec, state=state)
        deliver(rid)
        rec = read(path_of(rid))
    except Stop as e:
        if e.code != UNSURE and recorded(request):  # whatever stopped it, the answer stands
            raise Stop(UNSURE, "the answer is recorded, and the rest goes on by itself", **result(read(path_of(rid)), "unsure")) from None
        raise
    except Exception as e:  # noqa: BLE001 - it is recorded, so this must never look like a failure
        raise Stop(UNSURE, f"the answer is recorded, and the rest goes on by itself ({type(e).__name__})", **result(rec, "unsure")) from None
    if (rec.get("comment") or {}).get("state") == "unsure":
        raise Stop(UNSURE, "the answer is recorded, and its comment is still being posted", **result(rec, "unsure"))
    return result(rec)


def take_back(rec, why):
    """GitHub refused the comment for certain, and nobody has the answer yet: the card is open again. Under lock()."""
    if rec["agent"]:
        def undo(m):
            c = m.get("card") or {}
            if rec["id"] not in (c.get("ids") or []):
                return False
            ids = [x for x in c["ids"] if x != rec["id"]]
            m["card"] = {"base": c["base"], "ids": ids, "complete": False, "picked_up_at": None} if ids else None
        change_agent(rec, undo)
    rec.update(state="taken back", error=why[:300], text="", answers=[], comment=None)
    save(rec)
    log("taken back", rec, why=why[:300])


# ---------- delivery ----------

def line_for(rid):
    return f"From the engine: an answer from the human is waiting. Run `pdo answered show {rid}` and go by what it prints."


def tell(name, line):
    """Type one fixed line into a tab, never over a question or unsent text. None when it was sent, else why not."""
    slot = tab(name)
    if not slot:
        return "nobody is in its tab"
    if trial() is not None:
        if slot.get("blocked"):
            return "a question or unsent text is on its screen"
        if slot["status"] not in ("idle", "done"):
            return "it is working"
        f = os.path.join(folder(), "trial-sent.json")
        pdo_config.write_atomic(f, (read(f, []) or []) + [{"to": name, "line": line}])
        return None
    if slot.get("status") not in ("idle", "done"):
        return "it is working"
    if pdo_herdr.question_pending(slot):
        return "a question or unsent text is on its screen"
    return "herdr refused the line" if pdo_herdr.call("agent", "prompt", slot["pane_id"], line) is None else None


def current(rec):
    """Is the card that this answered still worded the same? (for an agent's card, from its own record)"""
    if not rec["agent"]:
        return True
    _, repo, n, f = agent_file(rec)
    meta = read(f, {}) or {}
    return pdo_config.card_base(meta, pdo_config.held_entry(repo, n, rec["project"])[1]) == rec["base"]


def deliver(rid):
    """Hand one recorded answer to whoever waits for it, if that is possible now. Safe to call again."""
    with lock():
        rec = read(path_of(rid))
        if not rec or rec["state"] != "recorded" or rec.get("delivered_at") or (rec.get("comment") or {}).get("state") == "posting":
            return None
        if any(r["key"] == rec["key"] and r["base"] == rec["base"] and rid in r["earlier"] and r["state"] == "recorded" for r in records()):
            rec.update(delivered_at=int(time.time()), waiting=None)  # a later answer to the same card shows this one too
            save(rec)
            return None
        why, cfg = None, pdo_config.load(rec["project"], "answered")
        rm = repo_manager(cfg, (rec["issue"] or "/#").split("/")[1].split("#")[0])
        if rec["agent"]:
            if not current(rec):
                rec["state"] = "question changed"  # it belongs to its question only: the new one is asked again
                save(rec)
                log("question changed", rec)
                return None
            _, repo, n, f = agent_file(rec)
            meta = read(f, {}) or {}
            card = ask_card(cfg, repo, n, meta=meta, held=pdo_config.held_entry(repo, n, rec["project"])[1])
            to = card["to"] if card else {"how": "lead", "name": rm}
            if to["how"] == "resume":
                if rec["open"]:
                    why = "its agent is paused, and starts again when every question is answered"
                else:
                    def hand(m):
                        pz = m.get("paused") or {}
                        if not m.get("hibernated_at") or pz.get("answer"):
                            return False
                        pdo_config.mark_answered(m, pz.get("reason"), "human", "; ".join(words(rec) + [rec["text"]] * bool(rec["text"])), rec["at"], rec["ask_revision"])
                        m["answered"]["id"] = rid
                        pz.update(answer=line_for(rid), answer_id=rid, answered_at=int(time.time()), answered_by_lead=None, answered_remote=None)
                    m = change_agent(rec, hand)
                    why = None if ((m or {}).get("paused") or {}).get("answer_id") == rid else "its agent has just started again"
            else:
                why = tell(to["name"], line_for(rid))
        else:
            to = rec["to"] if tab(rec["to"]["name"]) else {"how": "lead", "name": rm}
            why = tell(to["name"], line_for(rid))
        now = dict(rec, to=to, waiting=why, delivered_at=None if why else int(time.time()))
        if now != rec:
            rec = now
            save(rec)
        if not why:
            log("delivered", rec, to=to["name"], how=to["how"])
        return why


def picked(rec):
    """When it was picked up: read with `answered show` in the tab that it is for, or its agent was resumed with it."""
    if rec.get("picked_up_at") or not rec.get("delivered_at") or not rec["agent"]:
        return rec.get("picked_up_at")
    a = (read(agent_file(rec)[3], {}) or {}).get("answered") or {}
    return a.get("picked_up_at") if a.get("id") == rec["id"] else None


def late(rec):
    return rec["state"] == "recorded" and not rec["open"] and not picked(rec) and time.time() - rec["at"] > LATE


def tick():
    """Every minute: finish comments, hand out what waits, and tell the Repo Manager once about an answer nobody came for."""
    todo = [r for r in records() if r["state"] == "recorded" and time.time() - r["at"] < 14 * 86400
            and not (r.get("picked_up_at") and (r.get("comment") or {}).get("state") not in ("posting", "unsure"))]
    if todo:
        slots(fresh=True)
    bad = 0
    for rec in todo:
        try:
            tick_one(rec)
        except Exception as e:  # noqa: BLE001 - one bad record must not hold up the others
            bad += 1
            print(f"answered: {rec['id']}: {type(e).__name__}: {e}", file=sys.stderr)
    try:
        refresh_visibility()
    except Exception as e:  # noqa: BLE001 - the answers are what matters
        print(f"answered: which repos are public can't be read: {type(e).__name__}", file=sys.stderr)
    return 1 if bad else 0


def tick_one(rec):
    rid, c = rec["id"], rec.get("comment") or {}
    if c.get("state") == "unsure" and time.time() - c["at"] > 60 or c.get("state") == "posting" and time.time() - c["at"] > POSTING:
        retry_comment(rid)
    if not rec.get("delivered_at"):
        deliver(rid)
    with lock():
        rec = read(path_of(rid))
        at = picked(rec)
        if at and not rec.get("picked_up_at"):
            rec["picked_up_at"] = at
            save(rec)
        if late(rec) and not rec.get("late_told"):
            cfg = pdo_config.load(rec["project"], "answered")
            rm = repo_manager(cfg, (rec["issue"] or "/#").split("/")[1].split("#")[0])
            if not tell(rm, f"From the engine: an answer from the human has waited for 30 minutes, and nobody has picked it up. See why: `pdo answered list`, id {rid}."):
                rec["late_told"] = int(time.time())
                save(rec)
                log("late", rec, told=rm)


def retry_comment(rid):
    """An earlier try stopped halfway: look for the comment, and post it only when it certainly isn't there."""
    with lock():
        rec = read(path_of(rid))
        c = rec["comment"]
        try:
            got = find_posted(rec)
        except Stop as e:
            c.update(at=int(time.time()), error=e.why)
            save(rec)
            return
        if got:
            c.update(got, state="posted", error=None)
        elif c["tries"] >= TRIES:
            c.update(state="missing")
        else:
            c.update(tries=c["tries"] + 1, at=int(time.time()), state="posting")
            save(rec)
            state, got = post(rec)
            # the answer counts since its record, so a refusal now only means that the comment is missing
            c.update(got if state == "posted" else {"error": got[:300]}, state={"refused": "missing"}.get(state, state))
        save(rec)
        log("comment", rec, state=c["state"])


# ---------- for the watcher ----------

def is_ours(repo, cid, body):
    """Is this comment exactly the one that a record posted? True, False, or None while its record isn't finished. The mark alone proves
    nothing: anybody who reads the comment can copy it."""
    m = MARK.search(body or "")
    if not m:
        return False
    rec = read(path_of(m.group(1)))
    c = (rec or {}).get("comment") or {}
    if not c or rec["issue"].split("#")[0].lower() != repo.lower():
        return False
    if c.get("id"):
        return c["id"] == cid and c["sha"] == sha(body)
    return None if c.get("state") in ("posting", "unsure") and c["body"].strip() == (body or "").strip() else False
