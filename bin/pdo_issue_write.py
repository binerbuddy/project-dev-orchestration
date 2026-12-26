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
import time
import urllib.parse
import uuid

sys.dont_write_bytecode = True  # keep the engine checkout free of __pycache__
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import pdo_card  # noqa: E402
import pdo_config  # noqa: E402
import pdo_issue as I  # noqa: E402
import pdo_p4  # noqa: E402
from pdo_card import CHANGED, FAILED, NOT_ALLOWED, REFUSED, UNSURE, USAGE, Stop, mod, sha  # noqa: E402

FIELDS = {"change": ("add_labels", "remove_labels", "priority", "title", "body", "state", "reason", "blocked_by", "comment", "confirm"),
          "new": ("title", "body", "labels", "priority", "type", "blocked_by", "confirm")}
LIMITS = {"title": 200, "body": 60000, "comment": 10000}
CODE = re.compile(r"(starts-work|claimed|gate-open|wakes-agent|security-words|untrusted-author:(issue|title|body|comment:\d{1,20})|label:[^\r\n]{1,200}):[0-9a-f]{64}")
INPUT = 2_000_000  # bytes on stdin
CHAIN = 30  # issues that are tied to one another and not held; more than that counts as "could start"
MANY = f"some of the more than {CHAIN} issues that are tied to this one"
WAIT = 45  # seconds until a write whose answer was lost is looked for


# ---------- the call ----------

def parse(kind, raw):
    """The fields as they were sent, checked for their form."""
    def bad(why):
        return Stop(USAGE, why)
    try:
        if len(raw) > INPUT:
            raise ValueError
        d = json.loads(raw.decode("utf-8") if isinstance(raw, bytes) else raw)
        json.dumps(d, ensure_ascii=False).encode()  # half a character can't be written anywhere
    except (ValueError, RecursionError):
        raise bad("stdin isn't JSON in UTF-8, or it is too long") from None
    if not isinstance(d, dict) or set(d) - set(FIELDS[kind]):
        raise bad("stdin must be one JSON object with only these fields: " + ", ".join(FIELDS[kind]))
    for k in ("add_labels", "remove_labels", "labels", "blocked_by", "confirm"):
        if k in d and not (isinstance(d[k], list) and all(isinstance(v, str) and v for v in d[k]) and len({v.lower() for v in d[k]}) == len(d[k]) and len(d[k]) <= (5000 if k == "confirm" else 50)):
            raise bad(f"{k} must be a list of different texts, at most 50")
    names = [v for k in ("add_labels", "remove_labels", "labels") for v in d.get(k) or []] + [v for v in (d.get("type"),) if isinstance(v, str)]
    if any(len(v) > 200 or mod("inbox").key_in(v) for v in names):  # they are repeated in errors and in the log
        raise bad("a label or a type is too long or looks like a key")
    if any(not CODE.fullmatch(c) for c in d.get("confirm") or []):  # by its form: a label's name in it may look like a password
        raise bad("a confirm code has an unknown form")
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
           "labels": {k: spec[k] for k in ("add_labels", "remove_labels", "labels", "priority") if k in spec}, "confirm": [re.sub(r"^label:.*:", "label:", c) for c in spec.get("confirm") or []], **more}
    try:
        os.makedirs(pdo_config.fleet_dir(), exist_ok=True)
        with open(os.path.join(pdo_config.fleet_dir(), "issue-log.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
        return True
    except OSError:  # what was done is done, and the caller has to hear that
        print("pdo issue: the log can't be written", file=sys.stderr)
        return False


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

class Others:
    """The other issues, read when they are needed."""
    def __init__(self):
        self.owners, self.seen = I.owners(), {}

    def get(self, ref):
        """(cfg, issue), (None, None) for a repo of no project, or Unread."""
        repo, n = ref.split("#")
        cfg = next((c for r, c in self.owners.items() if r.lower() == repo.lower()), None)
        if not cfg and I.box().idx["errors"]:
            raise I.Unread("a project's settings can't be read")
        if ref not in self.seen:
            x = I.ask(repo, I.SHOW_Q, n=int(n), b=bool(cfg.get("project_number")))["issue"] if cfg else None
            if cfg:
                I.whole(x)
            self.seen[ref] = cfg, x
        return self.seen[ref]


def ref_of(node):
    return f"{node['repository']['nameWithOwner']}#{node['number']}"


def open_refs(blockers):
    return {r for r, b in blockers.items() if b["state"] == "OPEN"}


class Node:
    """An issue as the queue sees it. sides: (open, labels, open blockers) before and after the change. columns: every one that it may stand in."""
    def __init__(self, world, cfg, ref, x, sides, columns):
        self.world, self.cfg, self.ref, self.x, self.sides, self.columns = world, cfg, ref, x, sides, columns
        self.repo, self.short = ref.split("#")[0], ref.split("#")[0].split("/")[1]
        self.queued = not (cfg.get("team_kind") in ("special", "epic", "category") or not (cfg.get("project_number") or cfg.get("queue_label")) or self.short in (cfg.get("self_managed_repos") or []))

    def excluded(self, side, column):
        """What keeps the queue from it, without what ends by itself (no orchestrator, a pause, a failed start, an open tab)."""
        _, labels, blocked = self.sides[side]
        rest = {"assignees": self.x["assignees"]["nodes"], "labels": [{"name": l} for l in labels], "type": self.x["issueType"], "issue_dependencies_summary": {"blocked_by": len(blocked)}}
        return self.world.q.exclusions(self.cfg, rest, self.short, column, False, False, sorted(blocked))

    def held(self):
        """Before and after, in every column, something else than a wait keeps it back: then it neither starts nor passes anything on."""
        return not self.queued or all(any(not e.startswith("blocked-by:") and e != "not-queued" for e in self.excluded(side, c)) for side in (0, 1) for c in self.columns)

    def row(self, side, column):
        low = {l.lower() for l in self.sides[side][1]}
        return {"ref": self.ref, "repo": self.short, "number": self.x["number"], "excluded": list(self.excluded(side, column)), "unblocks": [], "cwt": column == self.cfg["cwt_status"],
                "p_level": min([5] + [i + 1 for i, l in enumerate(self.cfg["p_labels"]) if l.lower() in low])}

    def signs(self, side):
        """Everything about it that the queue goes by."""
        return self.sides[side][0], self.sides[side][2], [(self.row(side, c)["p_level"], sorted(self.excluded(side, c))) for c in self.columns]


def may_start(world, cfg, row):
    aheads = [world.rule == "ahead" and row["ref"].lower() in world.wanted] if world.sure else [False, True]
    return not row["excluded"] and row["p_level"] <= world.floor(cfg) and any(row["cwt"] or row["p_level"] <= world.q.AUTO_MAX_P or a or row["p_level"] == 4 and pdo_p4.maybe_on(cfg["project"]) for a in aheads)


def newly(world, others, cfg, repo, x, before, after):
    """[ref] of every issue on which a builder could start after the change and not before it, with this one: the queue's own rule for passing priorities on
    (inherit_priority), run on this issue and all that it is tied to, as they were and as they will be. before and after: (state, labels, open blockers).
    What can't be read counts as "could start"; so does a net of more than CHAIN issues."""
    ref = f"{repo}#{x['number']}"
    status, sure = I.board(cfg, x)
    columns = ([status] if sure else [None, cfg["cwt_status"]]) + ([None] if before[0] != after[0] and status else [])  # a board may move an issue that opens again
    me = Node(world, cfg, ref, x, [(s[0] == "OPEN", s[1], {b.lower() for b in s[2]}) for s in (before, after)], columns)
    if me.signs(0) == me.signs(1):
        return []
    nodes, hits, unknown, reads = {ref.lower(): me}, [], [], 0
    todo = sorted(before[2] | after[2]) + [ref_of(t) for t in x["blocking"]["nodes"] if t["state"] == "OPEN"]
    while todo:
        r = todo.pop(0)
        if r.lower() in nodes or r in unknown:
            continue
        reads += 1
        if reads > 4 * CHAIN or sum(n is not None and not n.held() for n in nodes.values()) > CHAIN:
            return [*hits, ref, MANY]
        try:
            c, t = others.get(r)
        except (I.Unread, Stop, KeyError, TypeError):
            unknown.append(r)
            continue
        if not t or t["state"] != "OPEN":
            nodes[r.lower()] = None
            continue
        blocked = [{ref_of(b).lower() for b in t["blockedBy"]["nodes"] if (me.sides[side][0] if ref_of(b).lower() == ref.lower() else b["state"] == "OPEN")} for side in (0, 1)]
        for side in (0, 1):  # the change may tie them only now, or no longer
            if r.lower() in me.sides[side][2] and not me.sides[side][0]:
                blocked[side].discard(ref.lower())
        col, known = I.board(c, t)
        node = nodes[r.lower()] = Node(world, c, r, t, [(True, I.names(t), b) for b in blocked], [col] if known else [None, c["cwt_status"]])
        if not node.held():
            todo += [ref_of(b) for k in ("blockedBy", "blocking") for b in t[k]["nodes"] if b["state"] == "OPEN"]
    nodes = {k: n for k, n in nodes.items() if n and n.queued}
    if unknown:
        return [ref, *unknown]
    if sum(len(n.columns) > 1 for n in nodes.values()) > 5:
        return [n.ref for n in nodes.values() if not n.held()]
    found = set()
    for where in itertools.product(*(n.columns for n in nodes.values())):
        can = [set(), set()]
        for side in (0, 1):
            for c in {n.cfg["project"]: n.cfg for n in nodes.values()}.values():
                mine = {k: n.row(side, col) for (k, n), col in zip(nodes.items(), where) if n.cfg["project"] == c["project"] and n.sides[side][0]}
                blocks = {}
                for k in mine:
                    for b in nodes[k].sides[side][2]:
                        if b in mine:
                            blocks.setdefault((mine[b]["repo"], mine[b]["number"]), []).append((mine[k]["repo"], mine[k]["number"]))
                world.q.inherit_priority(c["org"], list(mine.values()), blocks)
                can[side] |= {k for k, r in mine.items() if may_start(world, c, r)}
        found |= can[1] - can[0]
    return [nodes[k].ref for k in sorted(found)]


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


def own_texts(spec, before):
    """The fields whose text the human really changes. One that is only sent along stays the text of whoever wrote it. before: the checksums from before the request."""
    return {k for k in ("title", "body") if k in spec and sha(norm(spec[k])) != before[k]}


def text_needs(digest, now, own, since):
    """A code for each text that a builder would read and that somebody who isn't trusted wrote. own: the fields that the human writes new.
    since: only what is newer (epoch), or None for everything."""
    x, repo, out = now.x, now.repo, []
    fresh = lambda t: since is None or I.when(t).timestamp() >= since  # noqa: E731
    stays = [k for k in ("title", "body") if k not in own]

    def add(place, text, person, words):
        name = person["login"] or "a deleted account"
        out.append(need(f"untrusted-author:{place}", sha([digest, place, text]), f"{name}, who isn't trusted, {words}. The builder reads this text", reason="untrusted-author", by=name))
    author = I.who(repo, x["author"])
    if stays and not author["trusted"] and fresh(x["createdAt"]):
        add("issue", {k: x[k] for k in stays}, author, "wrote this issue")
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


def strangers(cfg, ref):
    """Who else wrote in this issue without being trusted: (words for the human, a checksum of those texts)."""
    try:
        repo, n = ref.split("#")
        found = text_needs("", Now(cfg, repo, int(n), []), (), None)
    except (I.Unread, Stop, KeyError, TypeError):
        return " (its texts can't be read)", None
    who = sorted({n["by"] for n in found})
    return (f" (with text by {', '.join(who)}, who isn't trusted)" if who else ""), sorted(n["code"] for n in found)


def set_free(world, cfg, repo, x, before, after):
    """(may a builder start on this issue because of the change, [(another issue on which work may start or go on, words, checksum)])."""
    others, ref = Others(), f"{repo}#{x['number']}"
    free = newly(world, others, cfg, repo, x, before, after)
    if after[0] == "CLOSED" and before[0] == "OPEN":
        for r in [ref_of(t) for t in x["blocking"]["nodes"] if t["state"] == "OPEN"]:
            try:
                c, t = others.get(r)
                agent = agent_of(c, r, t["number"]) if t else {}
                waits = t and {ref_of(b).lower() for b in t["blockedBy"]["nodes"] if b["state"] == "OPEN"} - {ref.lower()}
                if t and not waits and (agent is None or paused(agent).get("reason") == "blocked"):
                    free.append(r)
            except (I.Unread, Stop, KeyError, TypeError):
                free.append(r)
    out = []
    for r in sorted(set(free) - {ref}):
        c = None
        with contextlib.suppress(I.Unread, Stop, KeyError, TypeError):
            c = others.get(r)[0] if r != MANY else None
        out.append((r, *(strangers(c, r) if c else ("" if r == MANY else " (it can't be read)", None))))
    return ref in free, out


def start_need(digest, starts, also):
    """The code covers the list too: an issue that comes to it later needs a new yes."""
    words = (["a builder may start on this issue by itself"] if starts else []) + ([f"work may start or go on by itself on {', '.join(r + w for r, w, _ in also)}"] if also else [])
    return [need("starts-work", sha([digest, bool(starts), also]), "After this change, " + ", and ".join(words))] if words else []


def warnings(world, now, spec, target, digest, posts, had, own):
    """Everything that the human has to accept for this change, as [{code, text}]. had: the issue as it was before the request, also when a part is written already."""
    cfg, repo, x = now.cfg, now.repo, now.x
    was, wanted, unwanted = had["labels"], {l.lower() for l in spec.get("add_labels") or []}, {l.lower() for l in spec.get("remove_labels") or []}
    out = label_needs(cfg, digest, [l for l in target["labels"] if l not in was and l.lower() in wanted], [l for l in was if l not in target["labels"] and l.lower() in unwanted])
    held_by = {r for r, st in had["blockers"].items() if (now.blockers[r]["state"] if r in now.blockers else st) == "OPEN"}
    before, after = (had["state"], was, held_by), (target["state"].upper(), target["labels"], open_refs(target["blockers"]))
    starts, also = set_free(world, cfg, repo, x, before, after)
    out += start_need(digest, starts, also)
    claim = next((l for l in was if l.lower().startswith("managed-by:") and l.lower() != str(cfg.get("claim_label") or "").lower()), None)
    if claim:
        out.append(need("claimed", digest, f"{claim.split(':', 1)[1]} works on this issue"))
    meta = agent_of(cfg, repo, now.n)
    pz, gate = paused(meta or {}), pdo_config.gate_open(meta or {})
    labelled = [l for l in was if l.lower() in I.GATES]
    since = None
    if spec.get("comment") and (gate or labelled):
        times = [t for t in ((gate or {}).get("since"), pz.get("since")) if isinstance(t, (int, float))]
        since = min(times) if gate and times else 0
        name, n = repo.split("/")[1], now.n
        out.append(need("gate-open", digest, f"This issue has an open question for you. A comment doesn't answer it, and it may wake the agent. `pdo gate clear {name} {n} --note \"...\"` or the card answers it"))
    elif meta is None or pz:
        parked = {"on-hold", "likely-fixed"}
        freed = {l.lower() for l in was} & parked and not {l.lower() for l in target["labels"]} & parked
        if spec.get("comment") or freed and pz.get("reason") in ("parked", None) or pz.get("reason") in ("blocked", None) and held_by and not after[2]:
            since = pz.get("since") or 0
            out.append(need("wakes-agent", digest, "The issue's agent is paused, and goes on because of this change" + (", with your comment as its answer" if spec.get("comment") else "")))
    if starts:
        out += text_needs(digest, now, own, None)
    elif since is not None:
        out += text_needs(digest, now, own, since)
    return out + word_needs(now.vis, digest, posts)


def word_needs(vis, digest, posts):
    m = mod("inbox").SECURITY_WORDS.search("\n".join(posts.values())) if vis == "public" else None
    return [need("security-words", digest, f"The word \"{m.group(0)}\" may mean that this is about security, and the repo is public. Exactly this would be public:\n\n" + "\n\n".join(posts.values()))] if m else []


def accept(needs, given, issue, again=False):
    """again: the request goes on after a failure. What is new since then needs a yes too, and a reason that is gone is no mistake."""
    known = {n["code"] for n in needs}
    if set(given) - known and not again:
        raise Stop(REFUSED, "a confirm code doesn't belong to this change as it is now; nothing was written", reason="confirm")
    left = [n for n in needs if n["code"] not in given]
    if left:
        raise Stop(CHANGED, "this needs a yes first; nothing was written" + (": send the codes with the same request ID" if again else ""), reason="untrusted-author" if any(n.get("reason") for n in left) else "needs-confirm", needs=[{k: v for k, v in n.items() if k != "by"} for n in needs], issue=issue)


# ---------- the text ----------

def ready(repo, vis, labels, spec, marks):
    """The texts as they will be posted, or a refusal. The errors never repeat a text. marks: {field: the engine's mark at its end}."""
    ib, out = mod("inbox"), {}
    for k in LIMITS:
        if k not in spec:
            continue
        if hit := ib.hidden_in(spec[k].replace("\r\n", "\n")):
            raise Stop(REFUSED, f"the {k} has a character that nobody sees or that turns the text around ({hit[0]}, line {hit[1]}); nothing was written", reason="hidden")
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
    else:  # in memory only: never on the command line, and nothing stays on the disk when this is killed
        with os.fdopen(os.memfd_create("issue"), "w", encoding="utf-8") as f:
            json.dump(body, f, ensure_ascii=False)
            f.flush()
            r = I.gh(repo, *args, "--input", f"/proc/{os.getpid()}/fd/{f.fileno()}")
    if r.returncode == 0:
        try:
            return json.loads(r.stdout) if r.stdout.strip() else {}
        except ValueError:
            raise Lost from None
    if re.search(r"HTTP 4\d\d|no gh login", r.stderr or ""):
        raise Denied(re.sub(r".*(HTTP 4\d\d).*", r"\1", r.stderr.strip().replace("\n", " "))[:40])
    raise Lost


def note_comment(repo, n, cid, body):
    if I.wrote(repo, cid, body):
        return
    with open(I.wrote_file(), "a+b") as f:
        size = f.seek(0, os.SEEK_END)
        cut = size and (f.seek(size - 1), f.read(1))[1] != b"\n"  # a line that a crash cut off must not take this one with it
        f.write((("\n" if cut else "") + json.dumps({"at": int(time.time()), "repo": repo, "issue": n, "id": cid, "sha": sha(body)}) + "\n").encode())


def plan(now, target, posts, mark):
    """[(name, what does it)] for everything that isn't done yet, in order: the text, the blockers, and the comment; labels that hold the issue; labels that go;
    the other new ones; the state last. So nothing starts before the text is right, and no hold comes off before the new one is on."""
    repo, n, out = now.repo, now.n, []
    text = {k: posts[k] for k in ("title", "body") if k in posts and norm(posts[k]) != norm(now.x[k])}
    if text:
        out.append(("text", lambda: stored(send(repo, "PATCH", f"issues/{n}", text), text)))
    for r in [r for r in target["blockers"] if r not in now.blockers]:
        out.append((f"blocker {r}", lambda r=r: send(repo, "POST", f"issues/{n}/dependencies/blocked_by", {"issue_id": int(target["blockers"][r]["fullDatabaseId"])})))
    for r in [r for r in now.blockers if r not in target["blockers"]]:
        out.append((f"no blocker {r}", lambda r=r: send(repo, "DELETE", f"issues/{n}/dependencies/blocked_by/{int(now.blockers[r]['fullDatabaseId'])}")))
    if "comment" in posts:
        old = next((c for c in now.comments if mark in (c["body"] or "")), None)  # nobody knew the mark before it was posted, so it was, also if somebody changed it since
        if old:
            if norm(old["body"]) == norm(posts["comment"]):
                note_comment(repo, n, int(old["fullDatabaseId"]), old["body"])
        else:
            def comment():
                c = send(repo, "POST", f"issues/{n}/comments", {"body": posts["comment"]})
                if not c.get("id"):
                    raise Lost
                note_comment(repo, n, c["id"], c.get("body") or "")
            out.append(("comment", comment))
    new = [l for l in target["labels"] if l not in now.labels]
    for name, ls in (("labels that hold", [l for l in new if holds(l)]), ("labels removed", None), ("labels", [l for l in new if not holds(l)])):
        if ls is None:
            out += [(f"without {l}", lambda l=l: send(repo, "DELETE", f"issues/{n}/labels/{urllib.parse.quote(l, safe='')}")) for l in now.labels if l not in target["labels"]]
        elif ls:
            out.append((name, lambda ls=ls: send(repo, "POST", f"issues/{n}/labels", {"labels": ls})))
    if target["state"] != now.x["state"].lower() or target.get("reason") and target["reason"] != (now.x["stateReason"] or "").lower():
        out.append(("state", lambda: send(repo, "PATCH", f"issues/{n}", {"state": target["state"], "state_reason": target.get("reason") or "reopened"})))
    return out


def stored(answer, sent):
    """The checksums of the texts as GitHub keeps them, should it change anything."""
    return {k: sha(norm(answer[k])) for k in sent if isinstance(answer.get(k), str)}


def holds(label):
    return label.lower() in I.HOLDS or label.lower().startswith("managed-by:")


def facts(now):
    return {"title": sha(norm(now.x["title"])), "body": sha(norm(now.x["body"])), "state": [now.x["state"].lower(), (now.x["stateReason"] or "").lower()], "labels": sorted(now.labels), "blockers": sorted(now.blockers)}


def untouched(rec, now):
    """Is everything still as it was before the request, or as the request itself makes it, and is each step that was done still there? Else somebody else changed the issue in between."""
    a, b, c, done = rec["before"], rec["target"], facts(now), {s["step"] for s in rec["steps"] if s["ok"]}
    if any(c[k] != b[k] and ("text" in done or c[k] != a[k]) for k in ("title", "body")) or c["state"][0] != b["state"][0] and ("state" in done or c["state"][0] != a["state"][0]):
        return False
    if not all(set(a[k]) & set(b[k]) <= set(c[k]) <= set(a[k]) | set(b[k]) for k in ("labels", "blockers")):
        return False
    new = [l for l in b["labels"] if l not in a["labels"]]
    must = [l for l in new if ("labels that hold" if holds(l) else "labels") in done] + [f"blocker {r}" for r in b["blockers"] if f"blocker {r}" in done]
    gone = [l for l in a["labels"] if f"without {l}" in done] + [f"blocker {r}" for r in a["blockers"] if f"no blocker {r}" in done]
    there = set(c["labels"]) | {f"blocker {r}" for r in c["blockers"]}
    return set(must) <= there and not set(gone) & there


def save(rec):
    pdo_config.write_atomic(path_of(rec["request"]), rec)


def finish(rec, now, target, posts, mark):
    """Do what is left, note each step, and give the answer with the issue read again. A step that was done is never done again."""
    done = {s["step"] for s in rec["steps"] if s["ok"]}
    left = [(name, do) for name, do in plan(now, target, posts, mark) if name not in done]
    for s in rec["steps"]:
        if s["ok"] is None and s["step"] not in {name for name, _ in left}:
            s["ok"] = True  # its answer was lost, and it is there
    save(rec)
    for name, do in left:
        step = {"step": name, "ok": None}
        rec["steps"] = [s for s in rec["steps"] if s["step"] != name] + [step]
        rec["at"] = int(time.time())
        save(rec)
        try:
            got = do()
            if name == "text":
                rec["target"].update(got)
        except Denied as e:
            step.update(ok=False, error=str(e))
            if not rec["ref_made"] and not any(s["ok"] for s in rec["steps"]):
                os.remove(path_of(rec["request"]))
                raise Stop(FAILED, f"GitHub refused it ({e}); nothing was written") from None
            save(rec)
            raise Stop(UNSURE, f"GitHub refused one step ({e}); the ones before it are done", steps=rec["steps"], ref=rec["ref"]) from None
        except Lost:
            raise Stop(UNSURE, "GitHub's answer is missing, so one step isn't certain: call again with the same request ID after a minute", steps=rec["steps"], ref=rec["ref"]) from None
        step["ok"] = True
        save(rec)
    for s in rec["steps"]:
        s["ok"] = True
        s.pop("error", None)
    rec["state"] = "done"
    save(rec)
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
    if rec["state"] != "done" and any(s["ok"] is None for s in rec["steps"]) and abs(time.time() - rec["at"]) < WAIT:
        raise Stop(UNSURE, "an earlier try may still arrive: call again after a minute", steps=rec["steps"], ref=rec["ref"])
    return rec


# ---------- the commands ----------

def allowed(remote):
    t = I.trial()
    if remote is not None:
        raise Stop(NOT_ALLOWED, "an issue is changed at the desk only")
    if not (t is not None and t.get("allow_agents") is True) and mod("priority").in_agent():
        raise Stop(NOT_ALLOWED, "only the human does this, from the dashboard: not inside an agent's session")


CODES = {USAGE: "usage", FAILED: "failed", NOT_ALLOWED: "not-allowed", REFUSED: "refused", CHANGED: "changed", UNSURE: "unsure"}


def first_look(ref, request, remote):
    """Before anything is read: the request's form, and whether this may be called from here at all."""
    request = uuid_of(request)
    try:
        allowed(remote)
    except Stop:
        log("not-allowed", ref if I.REF.fullmatch(ref) or re.fullmatch(r"[\w.-]{1,100}/[\w.-]{1,100}", ref) else "?", request, {})
        raise
    return request


def begun(request):
    """{steps, ref} of this request so far, or None when it has no record."""
    try:
        with open(path_of(request), encoding="utf-8") as f:
            d = json.load(f)
            return {"steps": d["steps"], **({"ref": d["ref"]} if d["ref"] else {})}
    except FileNotFoundError:
        return None
    except (OSError, ValueError, KeyError, TypeError):
        return {"steps": []}


def guarded(ref, request, spec, do):
    """do() under the lock, with a line in the log for whatever comes of it. After the first write nothing says that nothing was written."""
    try:
        with lock():
            out = do()
    except Stop as e:
        so_far = begun(request) if e.code != UNSURE and e.out.get("reason") != "request" else None
        if so_far and any(s["ok"] is not False for s in so_far["steps"]):
            e.out = {**so_far, **e.out}
            e.why = e.why.replace("nothing was written", "what is left wasn't written") if "nothing was written" in e.why else e.why if "what is left" in e.why else f"{e.why}; what is left wasn't written"
        log(CODES[e.code], ref, request, spec, reason=e.out.get("reason"))
        raise
    except Exception as e:  # noqa: BLE001  whatever it is: the caller has to know whether something may be written
        why = str(e) if isinstance(e, I.Unread) else f"it ended with an error ({type(e).__name__})"
        so_far = begun(request)
        log("failed" if so_far is None else "unsure", ref, request, spec)
        if so_far is None:
            raise Stop(FAILED, f"{why}; nothing was written") from None
        raise Stop(UNSURE, f"{why}; call again with the same request ID", **so_far) from None
    if not log(out["result"], out["ref"], request, spec):
        out["note"] = "it is done, but the log can't be written"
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
    request = first_look(ref, request, remote)
    spec = parse("change", raw)
    repo, n, cfg = I.home_of(ref)
    said = {k: v for k, v in spec.items() if k != "confirm"}
    digest = sha(["change", ref, revision, shown, said])  # without the codes: a request that stopped halfway goes on with more of them
    mark = f"<!-- pdo-comment {request} -->"

    def do():
        rec, now = earlier(request, digest), None
        if rec and rec["state"] == "done":
            return again(rec, "already")
        now = Now(cfg, repo, n)
        seen_as(shown, now.vis, issue=now.shape())
        if not rec and now.revision != revision:
            raise Stop(CHANGED, "the issue changed since it was shown; nothing was written", reason="revision", issue=now.shape())
        base = rec["had"] if rec else {"state": now.x["state"], "labels": now.labels, "blockers": {r: b["state"] for r, b in now.blockers.items()}}
        labels = labels_after(cfg, now.all_labels, base["labels"], spec.get("add_labels") or [], spec.get("remove_labels") or [], spec.get("priority"), "priority" in spec)
        target = {"labels": labels, "state": spec.get("state") or base["state"].lower(), "reason": spec.get("reason"),
                  "blockers": blockers_after(repo, now.vis, spec.get("blocked_by", sorted(base["blockers"])), now.blockers)}
        if spec.get("priority") and target["state"] == "closed":
            raise Stop(REFUSED, "the issue is closed, so it gets no priority; nothing was written", reason="closed")
        posts = ready(repo, now.vis, [*base["labels"], *labels], spec, {"comment": mark})
        if now.vis == "public" and spec.get("state") == "closed" and "security" in {l.lower() for l in base["labels"]}:
            raise Stop(REFUSED, "a public security issue is closed on GitHub, not here; nothing was written", reason="security")
        if rec and not untouched(rec, now):
            raise Stop(CHANGED, "somebody else changed the issue in between; what is left wasn't written", reason="revision", issue=now.shape(), steps=rec["steps"])
        # also when an earlier try goes on: a blocker may have closed since, or a stranger written something
        needs = warnings(I.World(), now, spec, target, sha([ref, revision, now.vis, said]), posts, base, own_texts(spec, rec["before"] if rec else facts(now)))
        accept(needs, spec.get("confirm") or [], now.shape({int(m.group(1)) for m in (re.match(r"untrusted-author:comment:(\d+):", k["code"]) for k in needs) if m}) if needs else None, bool(rec))
        if not rec:
            rec = {"request": request, "digest": digest, "ref": ref, "at": int(time.time()), "state": "started", "steps": [], "ref_made": False, "had": base, "before": facts(now),
                   "target": {**facts(now), **{k: sha(norm(posts[k])) for k in ("title", "body") if k in posts}, "labels": sorted(labels), "blockers": sorted(target["blockers"]),
                              "state": [target["state"], target["reason"] or ""]}}
        return finish(rec, now, target, posts, mark)
    return guarded(ref, request, spec, do)


def new(repo, shown, request, raw, remote=None):
    request = first_look(repo, request, remote)
    spec = parse("new", raw)
    cfg = I.owners().get(repo)
    if not cfg:
        raise Stop(USAGE, f"{repo[:80]} is in no project's settings")
    said = {k: v for k, v in spec.items() if k != "confirm"}
    digest = sha(["new", repo, shown, said])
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
        code = sha([repo, vis, said])
        added = [l for l in labels if l.lower() in {a.lower() for a in spec.get("labels") or []}]
        now = None
        if rec and not rec["ref"]:
            made = find_issue(repo, mark, rec["at"])
            if made:
                made_as(rec, repo, made)
        if rec and rec["ref"]:  # it goes on: is the issue still as this request left it, and who else wrote in it?
            now = Now(cfg, repo, int(rec["ref"].split("#")[1]), all_labels)
            if not untouched(rec, now):
                raise Stop(CHANGED, "somebody else changed the new issue in between; what is left wasn't written", reason="revision", issue=now.shape())
        x = now.x if now else {"number": 0, "state": "OPEN", "assignees": {"nodes": []}, "issueType": {"name": spec["type"]} if spec.get("type") else None, "blocking": {"nodes": []}, "projectItems": {"nodes": []}}
        starts, also = set_free(I.World(), cfg, repo, x, ("CLOSED", [], set()), ("OPEN", labels, open_refs(blockers)))
        needs = label_needs(cfg, code, added, []) + start_need(code, starts, also) + (text_needs(code, now, ("title", "body"), None) if now and starts else []) \
            + word_needs(vis, code, {k: posts[k].replace(mark, "").strip() for k in posts})
        accept(needs, spec.get("confirm") or [], now.shape() if now else None, bool(rec))
        if not rec:
            text = {k: sha(norm(posts[k])) for k in ("title", "body")}
            rec = {"request": request, "digest": digest, "ref": None, "state": "started", "steps": [{"step": "issue", "ok": None}], "ref_made": True,
                   "before": {**text, "state": ["open", ""], "labels": start, "blockers": []}, "target": {**text, "state": ["open", ""], "labels": labels, "blockers": sorted(blockers)}}
        if not rec["ref"]:
            rec["at"] = int(time.time())
            save(rec)
            try:
                d = send(repo, "POST", "issues", {"title": posts["title"], "body": posts["body"], "labels": start, **({"type": spec["type"]} if spec.get("type") else {})})
            except Denied as e:
                os.remove(path_of(request))
                raise Stop(FAILED, f"GitHub refused it ({e}); nothing was written") from None
            except Lost:
                d = {}
            if not d.get("number"):
                raise Stop(UNSURE, "GitHub's answer is missing, so it isn't certain that the issue exists: call again with the same request ID after a minute", steps=rec["steps"])
            made_as(rec, repo, d["number"], stored(d, ("title", "body")))
        if not now:
            now = Now(cfg, repo, int(rec["ref"].split("#")[1]), all_labels)
            if not untouched(rec, now):
                raise Stop(CHANGED, "somebody else changed the new issue in between; what is left wasn't written", reason="revision", issue=now.shape())
        return finish(rec, now, {"labels": labels, "blockers": blockers, "state": "open"}, {}, mark)
    return guarded(repo, request, spec, do)


def made_as(rec, repo, n, text=None):
    rec.update(ref=f"{repo}#{n}", steps=[{"step": "issue", "ok": True}])
    for k in ("before", "target"):
        rec[k].update(text or {})
    save(rec)


def find_issue(repo, mark, since):
    """The number of the issue that has our mark, or None when it certainly isn't there."""
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since - 86400))  # this machine's clock may be ahead of GitHub's
    r = I.gh(repo, "api", f"repos/{repo}/issues?state=all&since={when}&per_page=100", "--paginate", "--jq", ".[] | {number, body}")
    if r.returncode:
        raise Stop(UNSURE, "GitHub can't be read now, so it isn't certain that the issue exists")
    try:
        return next((d["number"] for d in map(json.loads, r.stdout.splitlines()) if mark in (d.get("body") or "")), None)
    except (ValueError, KeyError):
        raise Stop(UNSURE, "GitHub's reply can't be read") from None
