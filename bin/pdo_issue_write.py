"""pdo_issue_write — what `pdo issue change` and `pdo issue new` do: the human's own change of an issue, from a dashboard at the desk.

Everything is checked before the first write: the revision, the repo's visibility, the text, and each warning that the human has to accept. Then a record
of the request, then the writes in a fixed order, each only if it isn't done yet, so that the same request can go on after a failure and never writes
twice. The record has checksums of the texts, never the texts.
"""
import contextlib
import fcntl
import itertools
import json
import os
import re
import sys
import tempfile
import time
import urllib.parse
import uuid

sys.dont_write_bytecode = True  # keep the engine checkout free of __pycache__
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import pdo_card  # noqa: E402
import pdo_config  # noqa: E402
import pdo_issue as I  # noqa: E402
from pdo_card import CHANGED, FAILED, NOT_ALLOWED, REFUSED, UNSURE, USAGE, Stop, mod, sha  # noqa: E402

FIELDS = {"change": ("add_labels", "remove_labels", "priority", "title", "body", "state", "reason", "blocked_by", "comment", "confirm"),
          "new": ("title", "body", "labels", "priority", "type", "blocked_by", "confirm")}
LIMITS = {"title": 200, "body": 60000, "comment": 10000}
CHAIN = 30  # issues that are held up one behind the other; more than that counts as "could start"
WAIT = 45  # seconds until a write whose answer was lost is looked for


# ---------- the call ----------

def parse(kind, raw):
    """The fields as they were sent, checked for their form."""
    def bad(why):
        return Stop(USAGE, why)
    try:
        d = json.loads(raw)
    except ValueError:
        raise bad("stdin isn't JSON") from None
    if not isinstance(d, dict) or set(d) - set(FIELDS[kind]):
        raise bad("stdin must be one JSON object with only these fields: " + ", ".join(FIELDS[kind]))
    for k in ("add_labels", "remove_labels", "labels", "blocked_by", "confirm"):
        if k in d and not (isinstance(d[k], list) and all(isinstance(v, str) and v for v in d[k]) and len({v.lower() for v in d[k]}) == len(d[k]) and len(d[k]) <= 50):
            raise bad(f"{k} must be a list of different texts, at most 50")
    for k, most in LIMITS.items():
        if k not in d:
            continue
        if not isinstance(d[k], str):
            raise bad(f"{k} must be a text")
        d[k] = d[k].replace("\r\n", "\n").replace("\r", "\n").strip()
        if len(d[k]) > most:
            raise bad(f"{k} is longer than {most} characters")
        if not d[k] and k != "body" or k == "title" and "\n" in d[k]:
            raise bad(f"{k} is empty or has more than one line")
    if d.get("priority") is not None and d["priority"] not in I.LEVELS:
        raise bad("priority must be P1, P2, P3, P4, or null")
    if any(not I.REF.fullmatch(b) for b in d.get("blocked_by") or []):
        raise bad("blocked_by takes refs of the form org/repo#number")
    if kind == "new":
        if not d.get("title") or "body" not in d:
            raise bad("title and body are needed")
        if "type" in d and not (isinstance(d["type"], str) and d["type"]):
            raise bad("type must be a text")
    else:
        if not set(d) - {"confirm", "reason"}:
            raise bad("nothing to change")
        if "state" in d and d["state"] not in ("open", "closed") or "reason" in d and d.get("state") != "closed" or d.get("state") == "closed" and d.get("reason") not in ("completed", "not_planned"):
            raise bad("state is open, or closed with the reason completed or not_planned")
        if d.get("state") == "closed" and not d.get("comment"):
            raise bad("closing needs a comment")
        both = {l.lower() for l in d.get("add_labels") or []} & {l.lower() for l in d.get("remove_labels") or []}
        if both:
            raise bad("a label can't be added and removed at once")
    return d


def folder():
    return os.path.join(pdo_config.fleet_dir(), "issue-requests")


def path_of(request):
    return os.path.join(folder(), f"{request}.json")


@contextlib.contextmanager
def lock():
    os.makedirs(folder(), mode=0o700, exist_ok=True)
    with open(os.path.join(folder(), "lock"), "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def log(what, ref, request, spec, **more):
    """One line for each write and each refusal, never the text."""
    row = {"at": int(time.time()), "what": what, "ref": ref, "request": request, "fields": sorted(k for k in spec if k != "confirm"),
           "labels": {k: spec[k] for k in ("add_labels", "remove_labels", "labels", "priority") if k in spec}, "confirm": spec.get("confirm") or [], **more}
    os.makedirs(pdo_config.fleet_dir(), exist_ok=True)
    with open(os.path.join(pdo_config.fleet_dir(), "issue-log.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")


# ---------- what is there now ----------

class Now:
    """An issue as GitHub has it now, whole: with every comment, and every label of its repo."""
    def __init__(self, cfg, repo, n, all_labels=None):
        self.cfg, self.repo, self.n, self.ref = cfg, repo, n, f"{repo}#{n}"
        x = I.ask(repo, I.SHOW_Q, n=n, b=bool(cfg.get("project_number")))
        self.vis, self.x = I.visibility(x), x["issue"]
        I.whole(self.x)
        self.all_labels = all_labels if all_labels is not None else I.repo_labels(repo)[1]
        self.comments, cur = [], None
        for _ in range(100):
            c = I.ask(repo, I.COMMENTS_Q, n=n, c=cur)["issue"]["comments"]
            self.comments += c["nodes"]
            cur = c["pageInfo"]["endCursor"]
            if not c["pageInfo"]["hasNextPage"]:
                break
        if len(self.comments) != c["totalCount"] or None in self.comments:
            raise I.Unread("not every comment can be read")
        self.labels = I.names(self.x)
        self.blockers = {f"{b['repository']['nameWithOwner']}#{b['number']}": b for b in self.x["blockedBy"]["nodes"]}
        self.revision = I.revision(self.x)

    def shape(self, also=()):
        """`issue` in an answer: the newest comments, and each older one that a warning names."""
        keep = self.comments[-I.NEWEST:]
        keep = [c for c in self.comments[:-I.NEWEST] if int(c["fullDatabaseId"]) in also] + keep
        return I.view(self.cfg, self.repo, self.vis, self.x, keep, len(self.comments), self.all_labels)


def norm(t):
    return (t or "").replace("\r\n", "\n").strip()


def own_name(labels, name):
    """The label as the repo spells it, or None."""
    return next((l for l in labels if l.lower() == name.lower()), None)


# ---------- could a builder start ----------

def could(world, cfg, repo, x, labels, blocked, status, ahead, lift):
    """In a world where this issue has these labels and open blockers, stands in this column, and inherits lift = (level, on the board's own start column,
    in the queue): may a builder start by itself? What ends by itself (no orchestrator, a pause, a failed start, an open tab) isn't a reason against it."""
    if x["state"] != "OPEN" or cfg.get("team_kind") in ("special", "epic", "category") or not (cfg.get("project_number") or cfg.get("queue_label")) \
            or repo.split("/")[1] in (cfg.get("self_managed_repos") or []):
        return False
    rest = {"assignees": x["assignees"]["nodes"], "labels": [{"name": l} for l in labels], "type": x["issueType"], "issue_dependencies_summary": {"blocked_by": len(blocked)}}
    held = set(world.q.exclusions(cfg, rest, repo.split("/")[1], status, False, False, sorted(blocked)))
    if lift[2]:
        held.discard("not-queued")
    if held:
        return False
    p, low = [l.lower() for l in cfg["p_labels"]], {l.lower() for l in labels}
    level = min([lift[0]] + [i + 1 for i, l in enumerate(p) if l in low])
    cwt = lift[1] or status == cfg["cwt_status"]
    return level <= world.floor(cfg) and (cwt or level <= world.q.AUTO_MAX_P or ahead)


NO_LIFT = (5, False, False)


class Others:
    """The issues that this one blocks or is blocked by, read when they are needed."""
    def __init__(self):
        self.owners, self.seen = I.owners(), {}

    def get(self, ref):
        """(cfg, issue), (None, None) for a repo of no project, or Unread."""
        repo, n = ref.split("#")
        cfg = next((c for r, c in self.owners.items() if r.lower() == repo.lower()), None)
        if ref not in self.seen:
            x = I.ask(repo, I.SHOW_Q, n=int(n), b=bool(cfg.get("project_number")))["issue"] if cfg else None
            if x:
                I.whole(x)
            self.seen[ref] = cfg, x
        return self.seen[ref]

    def lift_of(self, x):
        """The best that this issue can inherit from everything that it holds up, along the whole chain. What can't be read counts as the most."""
        best, todo, done = NO_LIFT, [ref_of(t) for t in x["blocking"]["nodes"] if t["state"] == "OPEN"], set()
        while todo:
            ref = todo.pop()
            if ref in done:
                continue
            done.add(ref)
            if len(done) > CHAIN:
                return 1, True, True
            try:
                cfg, t = self.get(ref)
            except (I.Unread, Stop, KeyError, TypeError):
                return 1, True, True
            if not t:
                continue
            low, (status, sure) = {l.lower() for l in I.names(t)}, I.board(cfg, t)
            best = (min([best[0]] + [i + 1 for i, l in enumerate(cfg["p_labels"]) if l.lower() in low]), best[1] or status == cfg["cwt_status"] or not sure,
                    best[2] or str(cfg.get("queue_label") or "").lower() in low)
            todo += [ref_of(b) for b in t["blocking"]["nodes"] if b["state"] == "OPEN"]
        return best


def ref_of(node):
    return f"{node['repository']['nameWithOwner']}#{node['number']}"


def open_refs(blockers):
    return {r for r, b in blockers.items() if b["state"] == "OPEN"}


def newly(world, cfg, repo, x, before, after, lifts):
    """Could a builder start after the change and not before it, in any world that fits what could be read? before and after: (state, labels, open blockers, own lift)."""
    status, sure = I.board(cfg, x)
    columns = [status] if sure else [None, cfg["cwt_status"]]
    aheads = [world.rule == "ahead" and f"{repo}#{x['number']}".lower() in world.wanted] if world.sure else [False, True]

    def one(w, side):
        state, labels, blocked, more = side
        lift = (min(w[2][0], more[0]), w[2][1] or more[1], w[2][2] or more[2])
        return could(world, cfg, repo, {**x, "state": state}, labels, blocked, w[0], w[1], lift)
    return any(one(w, after) and not one(w, before) for w in itertools.product(columns, aheads, lifts))


# ---------- the warnings ----------

def need(code, digest, text, **more):
    return {"code": f"{code}:{digest}", "text": text, **more}


def label_needs(cfg, digest, added, removed):
    out = []
    for l, how in [(l, "adding") for l in added] + [(l, "removing") for l in removed]:
        kind, lets = I.kind_of(cfg, l)
        if kind != "plain":
            out.append(need(f"label:{l}", digest, f"{how} the label \"{l}\": {lets}"))
    return out


def text_needs(digest, now, spec, since):
    """A code for each text that a builder would read and that somebody who isn't trusted wrote. since: only what is newer (epoch), or None for everything."""
    x, repo, out = now.x, now.repo, []
    fresh = lambda t: since is None or I.when(t).timestamp() >= since  # noqa: E731
    stays = [k for k in ("title", "body") if k not in spec]

    def add(place, text, person, words):
        name = person["login"] or "a deleted account"
        out.append(need(f"untrusted-author:{place}", sha([digest, place, text]), f"{name}, who isn't trusted, {words}. The builder reads this text", reason="untrusted-author"))
    author = I.who(repo, x["author"])
    if stays and not author["trusted"] and fresh(x["createdAt"]):
        add("issue", [x["title"], x["body"]], author, "wrote this issue")
    renamed = next((e for e in x["timelineItems"]["nodes"] if e), None)
    if renamed and "title" in stays and fresh(renamed["createdAt"]) and not I.who(repo, renamed["actor"])["trusted"]:
        add("title", x["title"], I.who(repo, renamed["actor"]), "changed the title last")
    if x["lastEditedAt"] and "body" in stays and fresh(x["lastEditedAt"]) and not I.who(repo, x["editor"])["trusted"]:
        add("body", x["body"], I.who(repo, x["editor"]), "changed the text last")
    for c in now.comments:
        people = [(c["createdAt"], I.who(repo, c["author"]))] + ([(c["lastEditedAt"], I.who(repo, c["editor"]))] if c["lastEditedAt"] else [])
        bad = next((p for t, p in people if not p["trusted"] and fresh(max(t, c["lastEditedAt"] or t))), None)
        if bad:
            add(f"comment:{int(c['fullDatabaseId'])}", c["body"], bad, f"wrote or changed the comment of {c['createdAt'][:10]}")
    return out


def agent_of(cfg, repo, n):
    """The record of the issue's agent: {} without one, None when it can't be read."""
    try:
        with open(os.path.join(cfg["state_dir"], "agents", f"{repo.split('/')[1]}-{n}.json"), encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else None
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        return None


def paused(meta):
    return (meta.get("paused") or {}) if meta.get("hibernated_at") and not meta.get("done_tracking") else {}


def warnings(world, now, spec, target, digest, posts):
    """Everything that the human has to accept for this change, as [{code, text}]."""
    cfg, repo, x, ref = now.cfg, now.repo, now.x, now.ref
    out = label_needs(cfg, digest, [l for l in target["labels"] if l not in now.labels and l.lower() in {a.lower() for a in spec.get("add_labels") or []}],
                      [l for l in now.labels if l not in target["labels"] and l.lower() in {a.lower() for a in spec.get("remove_labels") or []}])
    others = Others()
    state = target["state"].upper()
    before, after = (x["state"], now.labels, open_refs(now.blockers), NO_LIFT), (state, target["labels"], open_refs(target["blockers"]), NO_LIFT)
    starts = newly(world, cfg, repo, x, before, after, [NO_LIFT, others.lift_of(x)] if state == "OPEN" else [NO_LIFT])
    also = []  # other issues that this change sets free

    def look(r, change):
        try:
            c, t = others.get(r)
            if not t:
                return
            hit = change(c, r.split("#")[0], t)
            names = [p for p in (I.who(r.split("#")[0], t["author"]),) if not p["trusted"]]
        except (I.Unread, Stop, KeyError, TypeError):
            hit, names = True, []
        if hit:
            also.append(r + (f" (written by {names[0]['login'] or 'a deleted account'}, who isn't trusted)" if names else ""))
    if state == "CLOSED" and x["state"] == "OPEN":
        def freed(c, r, t):
            b = open_refs({ref_of(k): k for k in t["blockedBy"]["nodes"]})
            rest = {k for k in b if k.lower() != ref.lower()}
            agent = agent_of(c, r, t["number"])
            if not rest and (agent is None or paused(agent).get("reason") == "blocked"):
                return True
            return newly(world, c, r, t, (t["state"], I.names(t), b, NO_LIFT), (t["state"], I.names(t), rest, NO_LIFT), [NO_LIFT, others.lift_of(t)])
        for t in x["blocking"]["nodes"]:
            if t["state"] == "OPEN":
                look(ref_of(t), freed)
    elif state == "OPEN" and (x["state"] != "OPEN" or set(target["labels"]) != set(now.labels) or set(target["blockers"]) != set(now.blockers)):
        def level(labels):
            return min([5] + [i + 1 for i, l in enumerate(cfg["p_labels"]) if l.lower() in {k.lower() for k in labels}])
        up = I.board(cfg, x)
        inherits = (min(level(target["labels"]), others.lift_of(x)[0]), up[0] == cfg["cwt_status"] or not up[1], own_name(target["labels"], cfg.get("queue_label") or "") is not None)

        def lifted(c, r, t):
            side = (t["state"], I.names(t), open_refs({ref_of(k): k for k in t["blockedBy"]["nodes"]}))
            return newly(world, c, r, t, side + (NO_LIFT,), side + (inherits,), [NO_LIFT])
        for r in sorted(open_refs(target["blockers"])):
            look(r, lifted)
    if starts or also:
        words = (["a builder may start on this issue by itself"] if starts else []) + ([f"work may start or go on by itself on {', '.join(also)}"] if also else [])
        out.append(need("starts-work", digest, "After this change, " + ", and ".join(words)))
    claim = next((l for l in now.labels if l.lower().startswith("managed-by:") and l.lower() != str(cfg.get("claim_label") or "").lower()), None)
    if claim:
        out.append(need("claimed", digest, f"{claim.split(':', 1)[1]} works on this issue"))
    meta = agent_of(cfg, repo, now.n)
    pz, gate = paused(meta or {}), pdo_config.gate_open(meta or {})
    labelled = [l for l in now.labels if l.lower() in I.GATES]
    wakes, since = False, None
    if spec.get("comment") and (gate or labelled):
        since = (gate or {}).get("since") or 0
        name, n = repo.split("/")[1], now.n
        out.append(need("gate-open", digest, f"This issue has an open question for you. A comment doesn't answer it, and it may wake the agent. `pdo gate clear {name} {n} --note \"...\"` or the card answers it"))
    elif meta is None or pz:
        freed = {l.lower() for l in now.labels} & {"on-hold", "likely-fixed"} and not {l.lower() for l in target["labels"]} & {"on-hold", "likely-fixed"}
        wakes = bool(spec.get("comment")) or bool(freed) and pz.get("reason") in ("parked", None) or pz.get("reason") in ("blocked", None) and open_refs(now.blockers) and not open_refs(target["blockers"])
        if wakes:
            since = pz.get("since") or 0
            out.append(need("wakes-agent", digest, "The issue's agent is paused, and goes on because of this change" + (", with your comment as its answer" if spec.get("comment") else "")))
    if starts:
        out += text_needs(digest, now, spec, None)
    elif since is not None:
        out += text_needs(digest, now, spec, since)
    return out + word_needs(now.vis, digest, posts)


def word_needs(vis, digest, posts):
    m = mod("inbox").SECURITY_WORDS.search("\n".join(posts.values())) if vis == "public" else None
    return [need("security-words", digest, f"The word \"{m.group(0)}\" may mean that this is about security, and the repo is public. Exactly this would be public:\n\n" + "\n\n".join(posts.values()))] if m else []


def accept(needs, given, issue):
    known = {n["code"] for n in needs}
    if set(given) - known:
        raise Stop(REFUSED, "a confirm code doesn't belong to this change as it is now; nothing was written", reason="confirm")
    left = [n for n in needs if n["code"] not in given]
    if left:
        raise Stop(CHANGED, "this needs a yes first; nothing was written", reason="untrusted-author" if any(n.get("reason") for n in left) else "needs-confirm", needs=needs, issue=issue)


# ---------- the text ----------

def ready(repo, vis, labels, spec, marks):
    """The texts as they will be posted, or a refusal. The errors never repeat a text. marks: {field: the engine's mark at its end}."""
    ib, out = mod("inbox"), {}
    for k in LIMITS:
        if k not in spec:
            continue
        t = pdo_card.plain(spec[k]) if k == "comment" else spec[k]  # a hidden mark in a comment must never look like the engine's
        if any(ib.key_in(r) for r in ib.readings(t)):
            raise Stop(REFUSED, f"the {k} has what looks like a key or a password; nothing was written", reason="key")
        if vis == "public":
            if I.box().idx["errors"]:
                raise Stop(REFUSED, "a project's settings can't be read, so it isn't certain that the text names nothing private; nothing was written", reason="private")
            try:
                ib.check_public(pdo_card._W(), repo, t)
            except ib.Stop as e:
                raise Stop(REFUSED, f"the {k}: {e.why}; nothing was written", reason="private") from None
        if k != "title":
            try:
                t = ib.safe_mentions(repo, vis, t)
            except ib.Stop as e:
                raise Stop(REFUSED, f"the {k}: {e.why}; nothing was written", reason="mention") from None
        out[k] = t + (f"\n\n{marks[k]}" if k in marks else "")
    if vis == "public" and (out or "security" in {l.lower() for l in spec.get("add_labels") or spec.get("labels") or []}) and "security" in {l.lower() for l in labels}:
        raise Stop(REFUSED, "this is a security issue, and the repo is public: write to it on GitHub, or file it in a private repo. Nothing was written", reason="security")
    return out


# ---------- the change as a target ----------

def labels_after(cfg, all_labels, now, add, remove, priority, sets_priority):
    """The labels after the change, as the repo spells them. Priority labels, gate labels, and unknown ones are refused."""
    p = {l.lower() for l in cfg["p_labels"]}
    for l in [*add, *remove]:
        if I.kind_of(cfg, l)[0] == "gate":
            raise Stop(REFUSED, f"\"{l}\" belongs to an open question: `pdo gate clear <repo> <issue#> --note \"...\"` or the card answers it. Nothing was written", reason="gate")
        if l.lower() in p:
            raise Stop(USAGE, f"\"{l}\" is a priority: it goes through the field priority")
        if not own_name(all_labels, l) and not own_name(now, l):
            raise Stop(USAGE, f"the repo has no label \"{l}\"")
    gone = {l.lower() for l in remove} | (p if sets_priority else set()) | ({I.TRIAGE} if priority and I.TRIAGE not in {l.lower() for l in add} else set())
    out = [l for l in now if l.lower() not in gone]
    new = [own_name(all_labels, l) for l in add]
    if priority:
        name = own_name(all_labels, cfg["p_labels"][I.LEVELS.index(priority)])
        if not name:
            raise Stop(REFUSED, f"the repo has no label \"{cfg['p_labels'][I.LEVELS.index(priority)]}\"; nothing was written", reason="label")
        new.append(name)
    return out + [l for l in new if l and l.lower() not in {o.lower() for o in out}]


def blockers_after(repo, vis, refs, now):
    """{ref: node} for the complete new list. Each must be an issue of a project's repo, and never a private one on a public issue."""
    owners, out = I.owners(), {}
    for r in refs:
        old = next((k for k in now if k.lower() == r.lower()), None)
        if old:
            out[old] = now[old]
            continue
        name, n = r.split("#")
        cfg = owners.get(name)
        if not cfg:
            raise Stop(USAGE, f"{name} is in no project's settings")
        x = I.ask(name, I.SHOW_Q, n=int(n), b=False)
        if vis == "public" and I.visibility(x) != "public":
            raise Stop(REFUSED, f"{repo} is public, and one of the blockers is in a private repo; nothing was written", reason="private")
        b = x["issue"]
        out[f"{name}#{n}"] = {"number": int(n), "state": b["state"], "title": b["title"], "fullDatabaseId": b["fullDatabaseId"], "repository": {"nameWithOwner": x["nameWithOwner"]}}
    return out


# ---------- the writes ----------

class Lost(Exception):
    """GitHub's answer to a write is missing: it may have happened."""


class Denied(Exception):
    """GitHub refused a write for certain."""


def send(repo, method, path, body=None):
    args = ["api", "-X", method, f"repos/{repo}/{path}"]
    if body is None:
        r = I.gh(repo, *args)
    else:
        with tempfile.NamedTemporaryFile("w", suffix=".json", encoding="utf-8", dir=folder()) as f:  # never on the command line
            json.dump(body, f, ensure_ascii=False)
            f.flush()
            r = I.gh(repo, *args, "--input", f.name)
    if r.returncode == 0:
        try:
            return json.loads(r.stdout) if r.stdout.strip() else {}
        except ValueError:
            raise Lost from None
    if re.search(r"HTTP 4\d\d|no gh login", r.stderr or ""):
        raise Denied(re.sub(r".*(HTTP 4\d\d).*", r"\1", r.stderr.strip().replace("\n", " "))[:40])
    raise Lost


def find_comment(now, mark, body):
    return next((c for c in now.comments if mark in (c["body"] or "") and norm(c["body"]) == norm(body)), None)


def note_comment(repo, n, cid, body):
    if I.wrote(repo, cid, body):
        return
    with open(I.wrote_file(), "a", encoding="utf-8") as f:
        f.write(json.dumps({"at": int(time.time()), "repo": repo, "issue": n, "id": cid, "sha": sha(body)}) + "\n")


def plan(now, target, posts, mark):
    """[(name, what does it)] for everything that isn't done yet, in order: the text, the blockers, and the comment; labels that hold the issue; labels that go;
    the other new ones; the state last. So nothing starts before the text is right, and no hold comes off before the new one is on."""
    repo, n, out = now.repo, now.n, []
    text = {k: posts[k] for k in ("title", "body") if k in posts and norm(posts[k]) != norm(now.x[k])}
    if text:
        out.append(("text", lambda: send(repo, "PATCH", f"issues/{n}", text)))
    for r in [r for r in target["blockers"] if r not in now.blockers]:
        out.append((f"blocker {r}", lambda r=r: send(repo, "POST", f"issues/{n}/dependencies/blocked_by", {"issue_id": int(target["blockers"][r]["fullDatabaseId"])})))
    for r in [r for r in now.blockers if r not in target["blockers"]]:
        out.append((f"no blocker {r}", lambda r=r: send(repo, "DELETE", f"issues/{n}/dependencies/blocked_by/{int(now.blockers[r]['fullDatabaseId'])}")))
    if "comment" in posts:
        old = find_comment(now, mark, posts["comment"])
        if old:
            note_comment(repo, n, int(old["fullDatabaseId"]), old["body"])
        else:
            def comment():
                c = send(repo, "POST", f"issues/{n}/comments", {"body": posts["comment"]})
                if not c.get("id"):
                    raise Lost
                note_comment(repo, n, c["id"], c.get("body") or "")
            out.append(("comment", comment))
    new = [l for l in target["labels"] if l not in now.labels]
    holds = [l for l in new if l.lower() in I.HOLDS or l.lower().startswith("managed-by:")]
    for name, ls in (("labels that hold", holds), ("labels removed", None), ("labels", [l for l in new if l not in holds])):
        if ls is None:
            out += [(f"without {l}", lambda l=l: send(repo, "DELETE", f"issues/{n}/labels/{urllib.parse.quote(l, safe='')}")) for l in now.labels if l not in target["labels"]]
        elif ls:
            out.append((name, lambda ls=ls: send(repo, "POST", f"issues/{n}/labels", {"labels": ls})))
    if target["state"] != now.x["state"].lower() or target.get("reason") and target["reason"] != (now.x["stateReason"] or "").lower():
        out.append(("state", lambda: send(repo, "PATCH", f"issues/{n}", {"state": target["state"], "state_reason": target.get("reason") or "reopened"})))
    return out


def facts(now):
    return {"title": sha(norm(now.x["title"])), "body": sha(norm(now.x["body"])), "state": [now.x["state"].lower(), (now.x["stateReason"] or "").lower()], "labels": sorted(now.labels), "blockers": sorted(now.blockers)}


def untouched(rec, now):
    """Is everything still as it was before the request, or as the request itself makes it? Else somebody else changed the issue in between."""
    a, b, c = rec["before"], rec["target"], facts(now)
    if any(c[k] not in (a[k], b[k]) for k in ("title", "body")) or c["state"][0] not in (a["state"][0], b["state"][0]):
        return False
    return all(set(a[k]) & set(b[k]) <= set(c[k]) <= set(a[k]) | set(b[k]) for k in ("labels", "blockers"))


def finish(rec, now, target, posts, mark):
    """Do what is left, note each step, and give the answer with the issue read again."""
    for name, do in plan(now, target, posts, mark):
        step = {"step": name, "ok": None}
        rec["steps"] = [s for s in rec["steps"] if s["step"] != name] + [step]
        rec["at"] = int(time.time())
        pdo_config.write_atomic(path_of(rec["request"]), rec)
        try:
            do()
        except Denied as e:
            step.update(ok=False, error=str(e))
            first = not rec["ref_made"] and not any(s["ok"] for s in rec["steps"])
            if first:
                os.remove(path_of(rec["request"]))
                raise Stop(FAILED, f"GitHub refused it ({e}); nothing was written") from None
            pdo_config.write_atomic(path_of(rec["request"]), rec)
            raise Stop(UNSURE, f"GitHub refused one step ({e}); the ones before it are done", steps=rec["steps"], ref=rec["ref"]) from None
        except Lost:
            pdo_config.write_atomic(path_of(rec["request"]), rec)
            raise Stop(UNSURE, "GitHub's answer is missing, so one step isn't certain: call again with the same request ID after a minute", steps=rec["steps"], ref=rec["ref"]) from None
        step["ok"] = True
    for s in rec["steps"]:
        s["ok"] = True
        s.pop("error", None)
    rec["state"] = "done"
    pdo_config.write_atomic(path_of(rec["request"]), rec)
    return again(rec, "done")


def again(rec, result):
    out = {"result": result, "ref": rec["ref"], "issue": None, "steps": rec["steps"]}
    try:
        repo, n, cfg = I.home_of(rec["ref"])
        out["issue"] = Now(cfg, repo, n).shape()
    except (I.Unread, Stop):
        out["note"] = "it is done, but the issue can't be read right now"
    return out


def earlier(request, digest):
    """The record of this request, or None. The same ID with other content is refused."""
    try:
        with open(path_of(request), encoding="utf-8") as f:
            rec = json.load(f)
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        raise Stop(UNSURE, "the record of this request can't be read, so nothing was written") from None
    if rec["digest"] != digest:
        raise Stop(REFUSED, "this request ID was used for another change; nothing was written", reason="request")
    if rec["state"] != "done" and any(s["ok"] is None for s in rec["steps"]) and time.time() - rec["at"] < WAIT:
        raise Stop(UNSURE, "an earlier try may still arrive: call again after a minute", steps=rec["steps"], ref=rec["ref"])
    return rec


# ---------- the commands ----------

def allowed(remote):
    t = pdo_card.trial()
    if remote is not None:
        raise Stop(NOT_ALLOWED, "an issue is changed at the desk only")
    if not (t is not None and t.get("allow_agents") is True) and mod("priority").in_agent():
        raise Stop(NOT_ALLOWED, "only the human does this, from the dashboard: not inside an agent's session")


def guarded(ref, request, spec, remote, do):
    """do() under the lock, with a line in the log for whatever comes of it."""
    try:
        allowed(remote)
        with lock():
            out = do()
    except Stop as e:
        log({USAGE: "usage", FAILED: "failed", NOT_ALLOWED: "not-allowed", REFUSED: "refused", CHANGED: "changed", UNSURE: "unsure"}[e.code], ref, request, spec, reason=e.out.get("reason"))
        raise
    except (I.Unread, KeyError, TypeError, AttributeError) as e:
        why = str(e) if isinstance(e, I.Unread) else "GitHub's answer has an unknown form"
        started = os.path.exists(path_of(request))
        log("unsure" if started else "failed", ref, request, spec)
        raise Stop(UNSURE if started else FAILED, f"{why}; " + ("call again with the same request ID" if started else "nothing was written")) from None
    log(out["result"], out["ref"], request, spec)
    return out


def uuid_of(text):
    try:
        return str(uuid.UUID(text))
    except ValueError:
        raise Stop(USAGE, "--request must be a UUID") from None


def seen_as(shown, vis, **out):
    if shown != vis:
        raise Stop(CHANGED, f"the repo is {vis} now; nothing was written", reason="visibility", **out)


def change(ref, revision, shown, request, raw, remote=None):
    request, spec = uuid_of(request), {}
    allowed(remote)  # before anything is read
    spec = parse("change", raw)
    repo, n, cfg = I.home_of(ref)
    said = {k: v for k, v in spec.items() if k != "confirm"}
    digest = sha(["change", ref, revision, shown, spec])
    mark = f"<!-- pdo-comment {request} -->"

    def do():
        rec, now = earlier(request, digest), None
        if rec and rec["state"] == "done":
            return again(rec, "already")
        now = Now(cfg, repo, n)
        seen_as(shown, now.vis, issue=now.shape())
        if not rec and now.revision != revision:
            raise Stop(CHANGED, "the issue changed since it was shown; nothing was written", reason="revision", issue=now.shape())
        base = rec["had"] if rec else {"labels": now.labels, "blockers": sorted(now.blockers)}
        labels = labels_after(cfg, now.all_labels, base["labels"], spec.get("add_labels") or [], spec.get("remove_labels") or [], spec.get("priority"), "priority" in spec)
        target = {"labels": labels, "state": spec.get("state") or (rec["before"]["state"][0] if rec else now.x["state"].lower()), "reason": spec.get("reason"),
                  "blockers": blockers_after(repo, now.vis, spec.get("blocked_by", base["blockers"]), now.blockers)}
        if spec.get("priority") and target["state"] == "closed":
            raise Stop(REFUSED, "the issue is closed, so it gets no priority; nothing was written", reason="closed")
        posts = ready(repo, now.vis, [*base["labels"], *labels], spec, {"comment": mark})
        if now.vis == "public" and spec.get("state") == "closed" and "security" in {l.lower() for l in base["labels"]}:
            raise Stop(REFUSED, "a public security issue is closed on GitHub, not here; nothing was written", reason="security")
        if rec:
            if not untouched(rec, now):
                raise Stop(CHANGED, "somebody else changed the issue in between; what is left wasn't written", reason="revision", issue=now.shape(), steps=rec["steps"])
        else:
            needs = warnings(I.World(), now, spec, target, sha([ref, revision, now.vis, said]), posts)
            accept(needs, spec.get("confirm") or [], now.shape({int(m.group(1)) for m in (re.match(r"untrusted-author:comment:(\d+):", k["code"]) for k in needs) if m}) if needs else None)
            rec = {"request": request, "digest": digest, "ref": ref, "at": int(time.time()), "state": "started", "steps": [], "ref_made": False, "had": base, "before": facts(now),
                   "target": {**facts(now), **{k: sha(norm(posts[k])) for k in ("title", "body") if k in posts}, "labels": sorted(labels), "blockers": sorted(target["blockers"]),
                              "state": [target["state"], target["reason"] or ""]}}
        return finish(rec, now, target, posts, mark)
    return guarded(ref, request, spec, remote, do)


def new(repo, shown, request, raw, remote=None):
    request = uuid_of(request)
    allowed(remote)
    spec = parse("new", raw)
    cfg = I.owners().get(repo)
    if not cfg:
        raise Stop(USAGE, f"{repo[:80]} is in no project's settings")
    said = {k: v for k, v in spec.items() if k != "confirm"}
    digest = sha(["new", repo, shown, spec])
    mark = f"<!-- pdo-issue {request} -->"

    def do():
        rec = earlier(request, digest)
        if rec and rec["state"] == "done":
            return again(rec, "already")
        first, all_labels = I.repo_labels(repo)
        vis = I.visibility(first)
        seen_as(shown, vis)
        types = [t["name"] for t in (first["issueTypes"] or {}).get("nodes") or [] if t["isEnabled"]]
        if spec.get("type") and spec["type"] not in types:
            raise Stop(USAGE, f"the repo has no issue type \"{spec['type'][:40]}\"")
        triage = own_name(all_labels, I.TRIAGE)
        start = [triage] if triage else []  # it holds the issue until its blockers are there
        labels = labels_after(cfg, all_labels, start, spec.get("labels") or [], [], spec.get("priority"), True)
        blockers = blockers_after(repo, vis, spec.get("blocked_by") or [], {})
        posts = ready(repo, vis, labels, spec, {"body": mark})
        if not rec:
            code = sha([repo, vis, said])
            added = [l for l in labels if l.lower() in {a.lower() for a in spec.get("labels") or []}]
            needs = label_needs(cfg, code, added, [])
            x = {"number": 0, "state": "OPEN", "assignees": {"nodes": []}, "issueType": {"name": spec["type"]} if spec.get("type") else None, "blocking": {"nodes": []}, "projectItems": {"nodes": []}}
            side = ("OPEN", labels, open_refs(blockers), NO_LIFT)
            if newly(I.World(), cfg, repo, x, ("CLOSED", *side[1:]), side, [NO_LIFT]):
                needs.append(need("starts-work", code, "After this, a builder may start on the issue by itself"))
            accept(needs + word_needs(vis, code, {k: posts[k].replace(mark, "").strip() for k in posts}), spec.get("confirm") or [], None)
            rec = {"request": request, "digest": digest, "ref": None, "at": int(time.time()), "state": "started", "steps": [{"step": "issue", "ok": None}], "ref_made": True}
            pdo_config.write_atomic(path_of(request), rec)
            tried = False
        else:
            tried = True
        if not rec["ref"]:
            made = find_issue(repo, mark, rec["at"]) if tried else None
            if not made:
                try:
                    d = send(repo, "POST", "issues", {"title": posts["title"], "body": posts["body"], "labels": start, **({"type": spec["type"]} if spec.get("type") else {})})
                    made = d.get("number")
                except Denied as e:
                    os.remove(path_of(request))
                    raise Stop(FAILED, f"GitHub refused it ({e}); nothing was written") from None
                except Lost:
                    made = None
                if not made:
                    raise Stop(UNSURE, "GitHub's answer is missing, so it isn't certain that the issue exists: call again with the same request ID after a minute", steps=rec["steps"])
            rec.update(ref=f"{repo}#{made}", steps=[{"step": "issue", "ok": True}])
            pdo_config.write_atomic(path_of(request), rec)
        now = Now(cfg, repo, int(rec["ref"].split("#")[1]), all_labels)
        if norm(now.x["title"]) != norm(posts["title"]) or norm(now.x["body"]) != norm(posts["body"]) or now.x["state"] != "OPEN" or set(now.labels) - set(start) - set(labels) or set(now.blockers) - set(blockers):
            raise Stop(CHANGED, "somebody else changed the new issue in between; what is left wasn't written", reason="revision", issue=now.shape(), steps=rec["steps"], ref=rec["ref"])
        return finish(rec, now, {"labels": labels, "blockers": blockers, "state": "open"}, {}, mark)
    return guarded(repo, request, spec, remote, do)


def find_issue(repo, mark, since):
    """The number of the issue that has our mark, or None when it certainly isn't there."""
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since - 300))
    r = I.gh(repo, "api", f"repos/{repo}/issues?state=all&since={when}&per_page=100", "--paginate", "--jq", ".[] | {number, body}")
    if r.returncode:
        raise Stop(UNSURE, "GitHub can't be read now, so it isn't certain that the issue exists")
    try:
        return next((d["number"] for d in map(json.loads, r.stdout.splitlines()) if mark in (d.get("body") or "")), None)
    except (ValueError, KeyError):
        raise Stop(UNSURE, "GitHub's reply can't be read") from None
