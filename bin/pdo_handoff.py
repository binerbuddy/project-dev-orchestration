"""pdo_handoff — a lead's handoff file, and what its session still has open (bin/team-refresh, bin/promises).

One file per lead, <fleet folder>/handoffs/<lead>.md, private to this machine and never in a repo. Free text, with two tables in a fixed form:

  ## Open promises
  | id | to | what | who has it | due | waits id |
  ## Session jobs
  | what | when | until | prompt |

A cell writes "|" as "\\|", and a line break as "<br>". An empty table keeps its header, so that "none" is something the lead wrote.
From a session's record only jobs, their times, and the ids of background commands are read. No other text of it is kept or printed.
"""
import datetime
import functools
import json
import os
import re
import time
from importlib import machinery, util

import pdo_config

PROMISES = ("id", "to", "what", "who has it", "due", "waits id")
JOBS = ("what", "when", "until", "prompt")
KEEP = 10
SOON = 30 * 60           # a job due this soon holds a fresh start back
EXPIRES = 30 * 86400     # Claude Code drops a repeating job by itself after 30 days
LATE = 2 * 3600          # a one-time job this long past its time won't run any more


@functools.cache
def _inbox():
    spec = util.spec_from_loader("inbox", machinery.SourceFileLoader("inbox", os.path.join(os.path.dirname(os.path.realpath(__file__)), "inbox")))
    m = util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def folder():
    d = os.path.join(pdo_config.fleet_dir(), "handoffs")
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def path(lead):
    slug = re.sub(r"[^a-z0-9]+", "-", lead.lower()).strip("-")
    if not slug:
        raise ValueError("a lead without a name")
    return os.path.join(folder(), slug + ".md")


BUILDER = re.compile(r"(\S+-\d+) .")


def path_for(tab):
    """The file of the agent in a tab: a lead's by its whole name, a builder's by its "<repo>-<n>"."""
    m = BUILDER.match(tab)
    return path(m[1] if m else tab)


def keep(p):
    """Put a copy of the file with its earlier versions, and drop all but the last KEEP."""
    d = os.path.join(os.path.dirname(p), "earlier")
    os.makedirs(d, mode=0o700, exist_ok=True)
    name = os.path.basename(p)[:-len(".md")]
    with open(p, "rb") as f:
        data = f.read()
    out = os.path.join(d, f"{name}.{time.strftime('%Y%m%d-%H%M%S')}.md")
    fd = os.open(out + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.replace(out + ".tmp", out)
    mine = sorted(x for x in os.listdir(d) if re.fullmatch(re.escape(name) + r"\.\d{8}-\d{6}\.md", x))
    for x in mine[:-KEEP]:
        os.remove(os.path.join(d, x))
    return out


# ---------- the two tables ----------

def _cells(line):
    parts = re.split(r"(?<!\\)\|", line.strip())
    return [c.strip().replace("\\|", "|") for c in parts[1:-1]] if len(parts) > 2 and not parts[0] and not parts[-1] else None


def table(text, title, columns):
    """The rows of the table under "## <title>" as dicts. ValueError says in plain words what is wrong with it."""
    lines = text.splitlines()
    heads = [i for i, ln in enumerate(lines) if re.fullmatch(r"##\s+" + re.escape(title) + r"\s*", ln, re.I)]
    if len(heads) != 1:
        raise ValueError(f'there must be exactly one section "## {title}"')
    body = []
    for n, ln in enumerate(lines[heads[0] + 1:], heads[0] + 2):
        if re.match(r"#{1,2}\s", ln):
            break
        if ln.strip().startswith("|"):
            body.append((n, _cells(ln)))
    if not body or [c.lower() for c in body[0][1] or []] != list(columns):
        raise ValueError(f'"## {title}" needs the header | {" | ".join(columns)} |')
    rows = []
    for n, c in body[1:]:
        if c and all(re.fullmatch(r":?-+:?", x) for x in c) and not rows:
            continue
        if not c or len(c) != len(columns):
            raise ValueError(f'line {n}, under "## {title}": it needs {len(columns)} cells (write a "|" inside a cell as "\\|")')
        rows.append(dict(zip(columns, c), line=n))
    return rows


def due(value):
    """The moment after which a promise is late: a date (its end), a date with a time, or None for "none"."""
    v = value.strip()
    if v.lower() == "none":
        return None
    for form in ("%Y-%m-%d %H:%M", "%Y-%m-%d"):
        try:
            t = datetime.datetime.strptime(v, form)
        except ValueError:
            continue
        return (t if "H" in form else t + datetime.timedelta(days=1)).timestamp()
    raise ValueError(f'"{v[:20]}" is not a due date: write 2026-01-31, 2026-01-31 14:00, or none')


def promises(text):
    rows, ids = table(text, "Open promises", PROMISES), set()
    for r in rows:
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,24}", r["id"]) or r["id"] in ids:
            raise ValueError(f'line {r["line"]}: each promise needs its own short id')
        ids.add(r["id"])
        if not r["what"]:
            raise ValueError(f'line {r["line"]}: the promise {r["id"]} says nothing')
        try:
            r["due_at"] = due(r["due"])
        except ValueError as e:
            raise ValueError(f'line {r["line"]}: {e}') from None
    return rows


# ---------- what the session still has open ----------

def _plain(prompt):
    return " ".join(prompt.replace("<br>", " ").split())


def _field(spec, lo, hi):
    out = set()
    for part in spec.split(","):
        m = re.fullmatch(r"(\*|\d+)(?:-(\d+))?(?:/(\d+))?", part)
        if not m:
            raise ValueError(spec)
        a, b, step = m.groups()
        first = lo if a == "*" else int(a)
        last = hi if a == "*" or (step and not b) else int(b or a)
        out |= set(range(first, last + 1, int(step or 1)))
    return out


def fires(cron, start, seconds):
    """The times at which a five-field cron line fires within <seconds> after <start>."""
    mi, ho, dom, mon, dow = cron.split()
    f = (_field(mi, 0, 59), _field(ho, 0, 23), _field(dom, 1, 31), _field(mon, 1, 12), {d % 7 for d in _field(dow, 0, 7)})
    out, t = [], int(start) // 60 * 60 + 60
    while t <= start + seconds:
        x = datetime.datetime.fromtimestamp(t)
        in_month, in_week = x.day in f[2], x.isoweekday() % 7 in f[4]
        day = (in_month or in_week) if dom != "*" and dow != "*" else (in_month and in_week)
        if x.minute in f[0] and x.hour in f[1] and x.month in f[3] and day:
            out.append(t)
        t += 60
    return out


def _records(p, seen=()):
    """The session's record, and before it those that it goes on from after a /clear, oldest first."""
    chain = [p]
    with open(p, encoding="utf-8", errors="replace") as f:
        for _, ln in zip(range(40), f):
            if '"derived-from"' not in ln:
                continue
            try:
                d = json.loads(ln)
            except ValueError:
                continue
            for s in d.get("sessions") or [] if d.get("type") == "derived-from" else []:
                old = os.path.join(os.path.dirname(p), f"{s.get('id')}.jsonl")
                if s.get("via") == "clear" and re.fullmatch(r"[0-9a-f-]{36}", str(s.get("id"))) and old not in seen and os.path.exists(old) and len(seen) < 20:
                    return _records(old, (*seen, p)) + chain
    return chain


def cleared_from(slot, sid):
    """The tab's session id when that session goes on from session <sid> after a /clear, else None."""
    import pdo_herdr
    new = ((slot.get("agent") or {}).get("agent_session") or {}).get("value")
    if not sid or not new or new == sid:
        return None
    try:
        p = pdo_herdr.transcript_of(slot)
        return new if p and any(os.path.basename(x) == f"{sid}.jsonl" for x in _records(p)[:-1]) else None
    except OSError:
        return None


def process(slot):
    """Claude Code's own file about the session's process: {"status", "startedAt"}, and the process's number, or None. Nothing else is taken from it."""
    sid = ((slot.get("agent") or {}).get("agent_session") or {}).get("value")
    root = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "sessions")
    for name in os.listdir(root) if sid and os.path.isdir(root) else []:
        if not re.fullmatch(r"\d+\.json", name) or not os.path.exists(f"/proc/{name[:-5]}"):
            continue
        try:
            with open(os.path.join(root, name), encoding="utf-8") as f:
                d = json.load(f)
            if d.get("sessionId") == sid:
                return {"pid": int(name[:-5]), "status": d.get("status"), "startedAt": d["startedAt"] / 1000}
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return None


def jobs(p, started, now=None):
    """The session's jobs that haven't ended: [{id, cron, prompt, recurring, next}]. They live as long as the program does: a /clear keeps them,
    and one made before <started> is gone."""
    now, asked, open_ = now or time.time(), {}, {}
    for rec in _records(p):
        with open(rec, encoding="utf-8", errors="replace") as f:
            for ln in f:
                if '"Cron' not in ln and '"nextFireAt"' not in ln and '"scheduled_task_fire"' not in ln and '"tool_result"' not in ln:
                    continue
                try:
                    d = json.loads(ln)
                    at = datetime.datetime.fromisoformat(d["timestamp"].replace("Z", "+00:00")).timestamp()
                except (ValueError, KeyError, AttributeError, TypeError):
                    continue
                if d.get("isSidechain") and d.get("type") != "system":
                    continue
                if d.get("type") == "system" and d.get("subtype") == "scheduled_task_fire":
                    if not (open_.get(d.get("taskId")) or {"recurring": True})["recurring"]:
                        open_.pop(d["taskId"])
                    continue
                content = (d.get("message") or {}).get("content") if isinstance(d.get("message"), dict) else None
                for x in content if isinstance(content, list) else []:
                    if not isinstance(x, dict):
                        continue
                    if x.get("type") == "tool_use" and x.get("name") in ("CronCreate", "CronDelete"):
                        asked[x.get("id")] = (x["name"], x.get("input") or {})
                    elif x.get("type") == "tool_result" and x.get("tool_use_id") in asked and not x.get("is_error"):
                        name, i = asked.pop(x["tool_use_id"])
                        r = d.get("toolUseResult") if isinstance(d.get("toolUseResult"), dict) else {}
                        if name == "CronDelete":
                            open_.pop(i.get("id"), None)
                        elif r.get("id") and at >= started:
                            open_[r["id"]] = {"id": r["id"], "cron": str(i.get("cron")), "prompt": str(i.get("prompt")), "made": at,
                                              "recurring": bool(r.get("recurring")), "next": (r.get("nextFireAt") or 0) / 1000}
    out = []
    for j in open_.values():
        if j["recurring"]:
            if now - j["made"] > EXPIRES:
                continue
            try:
                j["next"] = next(iter(fires(j["cron"], now, 86400)), None)
            except ValueError:
                j["next"] = now  # not understood: as if it were due
        elif j["next"] < now - LATE:
            continue
        out.append(j)
    return out


def soon(js, now=None):
    """The jobs that hold a fresh start back: due within SOON, except one that comes several times an hour, which would hold it back forever."""
    now, out = now or time.time(), []
    for j in js:
        if j["next"] is None or j["next"] > now + SOON:
            continue
        try:
            if j["recurring"] and len(fires(j["cron"], now, 3600)) > 1:
                continue
        except ValueError:
            pass
        out.append(j)
    return out


def row(j):
    """The line for "## Session jobs"."""
    cell = lambda s: " ".join(s.replace("|", "\\|").replace("\r", "").replace("\n", "<br>").split())  # noqa: E731
    return f"| {'repeats' if j['recurring'] else 'once'} | {j['cron']} | - | {cell(j['prompt'])} |"


def faults(p, asked, token, js):
    """Why the handoff isn't good enough for a /clear, in plain words; empty when it is."""
    try:
        if os.path.islink(p) or os.path.getmtime(p) < asked:
            return ["the file hasn't been written since the request"]
        with open(p, encoding="utf-8") as f:
            text = f.read()
    except FileNotFoundError:
        return ["the file isn't there"]
    except (OSError, UnicodeDecodeError):
        return ["the file can't be read as text"]
    out = [] if token in text else [f"it doesn't hold this run's code, {token}"]
    hit = _inbox().key_in(text)
    if hit:
        out.append(f"line {hit[1]} looks like {hit[0]}: say where it is kept, never the value")
    try:
        promises(text)
    except ValueError as e:
        out.append(str(e))
    try:
        listed = {(" ".join(r["when"].split()), _plain(r["prompt"])) for r in table(text, "Session jobs", JOBS)}
        out += [f'the session job "{j["cron"]}" ({j["id"]}) isn\'t under "## Session jobs" with its exact time and prompt'
                for j in js if (" ".join(j["cron"].split()), _plain(j["prompt"])) not in listed]
    except ValueError as e:
        out.append(str(e))
    return out


# ---------- every lead's promises ----------

OLD = 26 * 3600


def everyone(now=None):
    """({lead, id, to, what, who has it, due, waits id, due_at, late} sorted by due, [{lead, why}] for files that are old or can't be read)"""
    now, rows, notes = now or time.time(), [], []
    end = datetime.datetime.combine(datetime.date.fromtimestamp(now) + datetime.timedelta(days=1), datetime.time()).timestamp()
    for name in sorted(os.listdir(folder())):
        p = os.path.join(folder(), name)
        if not name.endswith(".md") or os.path.islink(p) or not os.path.isfile(p):
            continue
        lead = name[:-len(".md")]
        try:
            with open(p, encoding="utf-8") as f:
                text = f.read()
            if re.search(r"-\d+$", lead) and "## Open promises" not in text:
                continue  # a builder's own notes (bin/reminder): no promises in there
            got = promises(text)
            age = now - os.path.getmtime(p)
        except (OSError, UnicodeDecodeError):
            notes.append({"lead": lead, "why": "can't be read"})
            continue
        except ValueError as e:
            notes.append({"lead": lead, "why": str(e)})
            continue
        if age > OLD:
            notes.append({"lead": lead, "why": f"last written {round(age / 3600)} hours ago"})
        for r in got:
            late = r["due_at"] is not None and r["due_at"] <= now
            rows.append(dict({k: v for k, v in r.items() if k != "line"}, lead=lead, late=late, today=late or (r["due_at"] is not None and r["due_at"] <= end)))
    rows.sort(key=lambda r: (r["due_at"] is None, r["due_at"] or 0, r["lead"], r["id"]))
    return rows, notes


def due_line(now=None):
    """The fixed line for the daily message: a number and a command, never a word from a file. Empty when nothing is due and every file can be read."""
    rows, notes = everyone(now)
    n, bad = sum(r["today"] for r in rows), any("hours ago" not in x["why"] for x in notes)
    if not n and not bad:
        return ""
    return f"{n} promise{'s are' if n != 1 else ' is'} due today or overdue" + (" (some handoff files couldn't be read)" if bad else "") + ". Run `pdo promises`."
