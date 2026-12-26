"""pdo_p4 — the P4 switch: in the mode "p4-flush" the orchestrator also starts P4 issues by itself, after P1 to P3; in "normal" they wait.

One file for all projects (p4-mode.json in the fleet folder), so that a switch of several is all or nothing. A mode that can't be read counts as normal.
Everything else still holds an issue back as before: the floor, slots, caps, holds, claims, and triage. Issues without a priority still wait for `drain`.
"""
import contextlib
import fcntl
import json
import os
import re
import sys
import time
import uuid

sys.dont_write_bytecode = True  # keep the engine checkout free of __pycache__
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import pdo_config  # noqa: E402
import pdo_issue as I  # noqa: E402
from pdo_card import CHANGED, FAILED, NOT_ALLOWED, REFUSED, USAGE, Stop, mod, sha, trial  # noqa: E402

FLUSH, NORMAL = "p4-flush", "normal"
OLD = 30 * 60  # a list of the watcher that is older than this counts as unknown
KEEP = 100  # requests that are remembered
PEOPLE = 6 * 3600  # how long the lists may go by an earlier answer to "may this person write to the repo"; a start always asks again
WAIT = 5  # seconds that the brake waits for the lock


def path():
    return os.path.join(pdo_config.fleet_dir(), "p4-mode.json")


def read():
    """The stored modes; an error when the file is there and can't be read."""
    try:
        with open(path(), encoding="utf-8") as f:
            d = json.load(f)
    except FileNotFoundError:
        return {"projects": {}, "requests": {}}
    if not isinstance(d, dict) or not isinstance(d.get("projects"), dict) or not isinstance(d.get("requests"), dict) or not all(isinstance(v, dict) for v in d["projects"].values()):
        raise ValueError("p4-mode.json has an unknown form")
    return d


def mode(project):
    """The mode right now. Not readable: normal, so that nothing more starts."""
    try:
        return FLUSH if read()["projects"].get(project, {}).get("mode") == FLUSH else NORMAL
    except (OSError, ValueError):
        return NORMAL


def maybe_on(project):
    """For a warning: also true when the mode can't be read."""
    try:
        return read()["projects"].get(project, {}).get("mode") == FLUSH
    except (OSError, ValueError):
        return True


# ---------- who wrote an issue ----------

WHO_Q = """query($o:String!,$r:String!){{repository(owner:$o,name:$r){{{0}}}}}"""
WHO_F = ("author{login __typename} editor{login __typename} lastEditedAt "
         "timelineItems(last:1,itemTypes:[RENAMED_TITLE_EVENT]){nodes{... on RenamedTitleEvent{actor{login __typename}}}} "
         "comments(first:100){totalCount pageInfo{hasNextPage endCursor} nodes{author{login __typename} editor{login __typename} lastEditedAt}}")


def known_people(repo):
    """The answers of the last hours, for the lists only: else each look at the queue would ask GitHub about every author again."""
    try:
        with open(os.path.join(pdo_config.fleet_dir(), "p4-people.json"), encoding="utf-8") as f:
            d = json.load(f)
        return {k: [bool(v[0]), float(v[1])] for k, v in d.items() if time.time() - PEOPLE < v[1] <= time.time()}
    except (OSError, ValueError, TypeError, AttributeError, IndexError, KeyError):
        return {}


def for_lists(repo, numbers):
    """outsiders(), with those answers."""
    old = known_people(repo)
    for k, (trusted, _) in old.items():
        r, _, login = k.rpartition("/")
        I._TRUST.setdefault((r, login), trusted)
    out = outsiders(repo, numbers)
    new = {f"{r}/{login}": old.get(f"{r}/{login}") or [t, int(time.time())] for (r, login), t in I._TRUST.items()}
    if new != old:
        with contextlib.suppress(OSError):
            pdo_config.write_atomic(os.path.join(pdo_config.fleet_dir(), "p4-people.json"), new)
    return out


def comments_of(repo, n, first):
    """All comments of an issue, from its first page on. An error when one is missing: a builder reads them all."""
    out, page = list(first["nodes"]), first
    for _ in range(100):
        if not page["pageInfo"]["hasNextPage"]:
            break
        page = I.ask(repo, I.COMMENTS_Q, n=n, c=page["pageInfo"]["endCursor"])["issue"]["comments"]
        out += page["nodes"]
    if None in out or len(out) != page["totalCount"]:
        raise ValueError
    return out


def outsiders(repo, numbers):
    """{number: the first person who wrote or last changed the issue or a comment on it without being trusted, or None}: the builder reads all of it.
    An error when GitHub doesn't tell it for all."""
    out, numbers = {}, sorted(set(numbers))
    for i in range(0, len(numbers), 50):
        part = numbers[i:i + 50]
        got = I.gh(repo, "api", "graphql", "-f", "query=" + WHO_Q.format(" ".join(f"i{n}:issue(number:{n}){{{WHO_F}}}" for n in part)),
                   "-F", f"o={repo.split('/')[0]}", "-F", f"r={repo.split('/')[1]}")
        try:
            data = json.loads(got.stdout)
            rows = data["data"]["repository"]
            if got.returncode or data.get("errors"):
                raise ValueError
            for n in part:
                x = rows[f"i{n}"]
                people = [x["author"]] + ([x["editor"]] if x["lastEditedAt"] else []) + [e["actor"] for e in x["timelineItems"]["nodes"] if e]
                for c in comments_of(repo, n, x["comments"]):
                    people += [c["author"]] + ([c["editor"]] if c["lastEditedAt"] else [])
                bad = [p for p in (I.who(repo, a) for a in people) if not p["trusted"]]
                if any(p["login"] and (repo.lower(), p["login"].lower()) in I.UNSURE for p in bad):
                    raise ValueError
                out[n] = (bad[0]["login"] or "a deleted account") if bad else None
        except (ValueError, KeyError, TypeError, I.Unread):
            raise I.Unread(f"who wrote the P4 issues of {repo} can't be read") from None
    return out


# ---------- the queue's part ----------

def split(org, rows, rule):
    """The P4 issues that only the mode (and the floor) holds back, from the queue's rows without a hold:
    {could_start, strangers, unread, all, free}. Marks each row: p4 = "trusted", "stranger", or "unknown". all: every P4 without a hold of its own, also one that
    the fleet advice holds. free: the P4 issues that start without a flush, because of what waits for them, for instance. An issue without a priority that a P4 waits for still waits for `drain`."""
    mine = [r for r in rows if r["p_level"] == 4 and r["own_p_level"] == 4 and not r["cwt"] and not (r["team_priority"] and rule == "ahead")]
    out = {"could_start": [], "strangers": [], "unread": None, "all": [f"{org}/{r['repo']}#{r['number']}" for r in mine],
           "free": [f"{org}/{r['repo']}#{r['number']}" for r in rows if r["own_p_level"] == 4 and r not in mine]}
    mine = [r for r in mine if not r["fleet_hold"]]
    for repo in sorted({r["repo"] for r in mine}):
        here = [r for r in mine if r["repo"] == repo]
        try:
            by = for_lists(f"{org}/{repo}", [r["number"] for r in here])
        except Exception as e:  # noqa: BLE001  the queue itself goes on: these issues just don't start
            out["unread"] = str(e) if isinstance(e, I.Unread) else "who wrote the P4 issues can't be read"
            for r in here:
                r["p4"] = "unknown"
            continue
        for r in here:
            who, ref = by[r["number"]], {"ref": f"{org}/{repo}#{r['number']}", "title": r["title"]}
            r["p4"] = "stranger" if who else "trusted"
            out["strangers" if who else "could_start"].append({**ref, "by": who} if who else ref)
    if out["unread"]:
        out.update(could_start=None, strangers=None)
    return out


# ---------- status ----------

def configs():
    """{project: its settings}, or an error for the one that can't be read."""
    out = {}
    for t in I.box().teams:
        cfg = pdo_config.cached_load(t["project"])
        if cfg:
            out[t["project"]] = cfg
    return out


def configs_or_none():
    """For the brake, which goes on without them: a full disk can stop even the reading."""
    try:
        return configs()
    except Exception:  # noqa: BLE001
        return {}


def cant(cfg):
    if cfg.get("team_kind") in ("special", "epic", "category"):
        return "this team has no orchestrator: its lead works on its issues"
    if not (cfg.get("project_number") or cfg.get("queue_label")):
        return "this project has no queue"
    return None


def last_list(cfg):
    """What the watcher read last: {could_start, strangers, at, unread}. Too old or incomplete is null, never an empty list."""
    none = {"could_start": None, "strangers": None, "at": None}
    try:
        with open(os.path.join(cfg["state_dir"], f"{cfg['project']}-watch.json"), encoding="utf-8") as f:
            d = json.load(f)
        p4, at = d["p4"], d["p4"]["at"]
        if p4.get("unread"):
            return {**none, "at": at, "unread": str(p4["unread"])}
        if not (isinstance(at, (int, float)) and 0 <= time.time() - at + 60 <= OLD + 60):
            return {**none, "at": at, "unread": "the watcher's last look at the queue is older than 30 minutes"}
        lists = {k: [{f: str(r[f]) for f in keys} for r in p4[k]] for k, keys in (("could_start", ("ref", "title")), ("strangers", ("ref", "title", "by")))}
        return {**lists, "at": at, "unread": None}
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return {**none, "unread": "the watcher hasn't read the queue yet"}


def row(cfg, stored):
    """The project's row. One that can't be worked out says so, and never stops the others or the brake."""
    try:
        return whole_row(cfg, stored)
    except (OSError, ValueError, KeyError, TypeError) as e:
        was, why = stored["projects"].get(cfg["project"], {}), f"its floor or its list can't be read ({type(e).__name__})"
        return {"project": cfg["project"], "mode": FLUSH if was.get("mode") == FLUSH else NORMAL, "since": was.get("since"), "by": was.get("by"), "can": False, "why_not": why, "floor": None,
                "floor_blocks": False, "could_start": None, "strangers": None, "at": None, "unread": why, "revision": None, "error": why}


def whole_row(cfg, stored):
    p, why = cfg["project"], cant(cfg)
    was, floor = stored["projects"].get(p, {}), I.World.floor(None, cfg)
    out = {"project": p, "mode": FLUSH if was.get("mode") == FLUSH else NORMAL, "since": was.get("since"), "by": was.get("by"), "can": not why, "why_not": why,
           "floor": f"P{floor}" if floor < 5 else None, "floor_blocks": floor < 4, **(last_list(cfg) if not why else {"could_start": None, "strangers": None, "at": None, "unread": why})}
    # what the human sees before a flush: an issue that comes to the list or leaves it changes this
    seen = [[(r["ref"], r["title"]) for r in sorted(out[k], key=lambda r: r["ref"])] if out[k] is not None else None for k in ("could_start", "strangers")]
    return {**out, "revision": sha([p, out["mode"], out["floor"], *seen])}


def stored_or_stop():
    try:
        return read()
    except (OSError, ValueError):
        raise Stop(FAILED, "the stored P4 modes can't be read: every project counts as normal. `pdo p4 set normal --project <project>` writes the file new") from None


def status():
    stored = stored_or_stop()
    return {"projects": [row(c, stored) for _, c in sorted(configs().items())]}


# ---------- set ----------

@contextlib.contextmanager
def lock(brake=False):
    """The brake waits for it only a moment, and goes on without it when it can't have it."""
    f = None
    try:
        os.makedirs(pdo_config.fleet_dir(), exist_ok=True)
        f = open(path() + ".lock", "a", encoding="utf-8")
        for i in range(WAIT * 10):
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(0.1)
        else:
            raise OSError("the lock is held")
    except OSError:
        if not brake:
            if f:
                f.close()
            raise Stop(FAILED, "the lock of the P4 modes can't be had; nothing was switched") from None
    try:
        yield
    finally:
        if f:
            f.close()


def log(what, wanted, request, **more):
    """A line in the log. What is switched stays switched when that can't be written."""
    try:
        with open(os.path.join(pdo_config.fleet_dir(), "p4-log.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": int(time.time()), "what": what, "mode": wanted, "request": request, "by": "the human", **more}) + "\n")
    except OSError:
        print("pdo p4: the log can't be written", file=sys.stderr)


def change(wanted, projects, request, remote=None):
    """wanted: flush or normal. projects: ["acme=<revision>"] for flush, ["acme"] for normal."""
    try:
        request = str(uuid.UUID(request))
    except ValueError:
        raise Stop(USAGE, "--request must be a UUID") from None
    asked = {}
    for p in projects:
        m = re.fullmatch(r"([\w.-]{1,100})(?:=([0-9a-f]{64}))?", p)
        if not m or bool(m[2]) != (wanted == "flush") or m[1] in asked:
            raise Stop(USAGE, "each project once: --project <project>=<revision> for flush, and --project <project> for normal")
        asked[m[1]] = m[2]
    t = trial()
    if remote is not None or not (t is not None and t.get("allow_agents") is True) and mod("priority").in_agent():
        log("not-allowed", wanted, request, projects=sorted(asked))
        raise Stop(NOT_ALLOWED, "only the human does this, at the desk: not from a remote device, and not inside an agent's session")
    digest = sha([wanted, sorted(asked.items())])
    with lock(brake=wanted == "normal"):
        return flush(asked, request, digest) if wanted == "flush" else normal(asked, request, digest)


def seen_before(stored, request, digest, wanted, asked):
    """The answer to a request ID that was used already, or None."""
    old = stored["requests"].get(request)
    if old is None:
        return None
    if old != digest:
        log("refused", wanted, request, projects=sorted(asked), reason="request")
        raise Stop(REFUSED, "this request ID was used for another change; nothing was switched", reason="request")
    cfgs = configs_or_none()
    return {"result": "already", "projects": [row(cfgs[p], stored) for p in asked if p in cfgs]}


def save(stored, request, digest, to, names, was=None):
    """was: the file as it was read. The brake may have gone on without the lock since, and its answer must not be written over."""
    now, old = int(time.time()), {p: stored["projects"].get(p, {}).get("mode", NORMAL) for p in names}
    for p in names:
        if old[p] != to:
            stored["projects"][p] = {"mode": to, "since": now, "by": "the human"}
    if was is not None and read() != was:
        log("changed", to, request, projects=sorted(names), reason="revision")
        raise Stop(CHANGED, "the modes were changed at the same moment; nothing was switched", reason="revision", projects=status()["projects"])
    stored["requests"] = dict([*stored["requests"].items(), (request, digest)][-KEEP:])
    pdo_config.write_atomic(path(), stored)
    log("switched", to, request, projects=[{"project": p, "from": old[p], "to": to} for p in names])


def flush(asked, request, digest):
    stored = stored_or_stop()
    was = json.loads(json.dumps(stored))
    done = seen_before(stored, request, digest, "flush", asked)
    if done:
        return done
    cfgs = configs()
    if set(asked) - set(cfgs):
        raise Stop(USAGE, f"no such project, or its settings can't be read: {', '.join(sorted(set(asked) - set(cfgs)))}")
    rows = {p: row(cfgs[p], stored) for p in asked}
    for why, reason, code, bad in (("no orchestrator works there", "no-orchestrator", REFUSED, [p for p, r in rows.items() if not r["can"]]),
                                   ("it isn't known which P4 issues could start", "unread", REFUSED, [p for p, r in rows.items() if r["can"] and r["could_start"] is None]),
                                   ("something changed since it was shown", "revision", CHANGED, [p for p, r in rows.items() if r["revision"] != asked[p]])):
        if bad:
            log("refused" if code == REFUSED else "changed", "flush", request, projects=sorted(asked), reason=reason)
            raise Stop(code, f"{', '.join(bad)}: {why}; nothing was switched", reason=reason, projects=list(rows.values()))
    save(stored, request, digest, FLUSH, list(asked), was)
    return {"result": "done", "projects": [row(cfgs[p], stored) for p in asked]}


def normal(asked, request, digest):
    """The brake: it never fails because of a list, an unreadable project, or an unreadable file. A file that can't be read counts as normal for everyone, so it is written new."""
    try:
        stored = read()
    except (OSError, ValueError):
        with contextlib.suppress(OSError):
            os.replace(path(), f"{path()}.unreadable-{int(time.time())}")
        stored = {"projects": {}, "requests": {}}
    done = seen_before(stored, request, digest, "normal", asked)
    if done:
        return done
    cfgs = configs_or_none()
    known = [p for p in asked if p in cfgs or p in stored["projects"]]
    if not known:
        raise Stop(USAGE, f"no such project, or its settings can't be read: {', '.join(asked)}")
    note = None
    try:
        save(stored, request, digest, NORMAL, known)
    except OSError:  # a full disk, for instance: without the file, everything is normal
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path())
        stored, note = {"projects": {}, "requests": {}}, "the modes couldn't be written, so they were deleted: every project is normal now"
        log("switched", NORMAL, request, projects=sorted(asked), note=note)
    rows = [row(cfgs[p], stored) if p in cfgs else {"project": p, "mode": NORMAL, "error": "it is normal now, but its settings can't be read"} for p in known]
    lost = [{"project": p, "error": "no such project, or its settings can't be read"} for p in asked if p not in known]
    return {"result": "partial" if lost else "done", "projects": rows + lost, **({"note": note} if note else {})}


# ---------- right before a start ----------

def needs_flush(cfg, repo, n, labels):
    """Would this issue start only because of a flush, as far as anybody knows? Its labels of this moment come first. A P4 that starts without a flush, because
    a P1 waits for it, for instance, is known from the watcher's last look; one that isn't there needs the flush."""
    ref, low, levels = f"{cfg['org']}/{repo}#{n}".lower(), {l.lower() for l in labels}, [l.lower() for l in cfg["p_labels"]]
    if low & set(levels[:3]):
        return False
    listed, free = set(), set()
    try:
        with open(os.path.join(cfg["state_dir"], f"{cfg['project']}-watch.json"), encoding="utf-8") as f:
            p4 = json.load(f)["p4"]
        listed = {str(r).lower() for r in p4["all"]}
        if 0 <= time.time() + 60 - p4["at"] <= OLD:
            free = {str(r).lower() for r in p4["free"]}
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        pass
    return ref in listed or levels[3] in low and ref not in free


def may_start(cfg, repo, n, author=True):
    """None, or why the flush doesn't start this issue now. Reads the mode, and who wrote the issue, at this moment."""
    if mode(cfg["project"]) != FLUSH:
        return "the P4 flush is off"
    if author:
        try:
            who = outsiders(f"{cfg['org']}/{repo}", [int(n)])[int(n)]
        except Exception:  # noqa: BLE001  not known means no
            return "it can't be read who wrote it"
        if who:
            return f"{who}, who isn't trusted, wrote or changed it, or a comment on it: the human starts it"
    return None
