"""pdo_refresh — a fresh start for the CEO and the Repo Managers (bin/team-refresh --leads and --lead).

ask for the handoff -> check it -> /clear -> reload the role -> hear back. One lead at a time. Nothing is cleared unless every check passes
twice: before the request, and again right before the /clear. A lead is only touched when its name was switched on (`team-refresh --on`).
"""
import contextlib
import datetime
import fcntl
import json
import os
import re
import secrets
import shutil
import subprocess
import time

import pdo_config
import pdo_context
import pdo_handoff
import pdo_herdr

FULL = 70                # percent of the size at which the session is summarized
HOURS = 20               # or this long after the last fresh start
REPLY = 10 * 60          # this long to hear back after the reload, twice
POLL = float(os.environ.get("TEAM_REFRESH_POLL_SEC", "5"))
SETTLE = float(os.environ.get("TEAM_REFRESH_SETTLE_SEC", "3"))
TYPE = 15 * 60           # this long to get the reload typed when somebody is writing in the tab
AGAIN = 3600             # after a run that stopped, the timer leaves the lead alone for this long
GONE = 6 * 3600          # a helper agent that hasn't written for this long, and didn't end, was cut off
CEO = "CEO"


def _file(name):
    return os.path.join(pdo_config.fleet_dir(), name)


def state():
    """{"on": [names], "leads": {name: {at, not_now, count, reason, result}}}. A damaged file means that nobody is switched on."""
    try:
        with open(_file("lead-refresh.json"), encoding="utf-8") as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    st = st if isinstance(st, dict) else {}
    return {"on": [x for x in st.get("on") or [] if isinstance(x, str)] if isinstance(st.get("on"), list) else [],
            "leads": st.get("leads") if isinstance(st.get("leads"), dict) else {}}


def store(st):
    pdo_config.write_atomic(_file("lead-refresh.json"), st)


@contextlib.contextmanager
def state_lock():
    """Held only while the state file is changed, never during a run: switching a lead off takes effect at once."""
    with open(_file("lead-refresh.state.lock"), "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def note(name, **more):
    with state_lock():
        st = state()
        st["leads"].setdefault(name, {}).update(more)
        store(st)


def switch(name, on):
    with state_lock():
        st = state()
        st["on"] = sorted({*st["on"], name} if on else set(st["on"]) - {name})
        store(st)


def log(name, msg):
    line = f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} [{name}] {msg}"
    print(line, flush=True)
    try:
        with open(_file("lead-refresh.log"), "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


# ---------- quiet windows ----------

def quiet(now=None):
    """{"from", "until", "by"} while a quiet window is on, else None. A file that can't be read counts as quiet."""
    try:
        with open(_file("quiet.json"), encoding="utf-8") as f:
            d = json.load(f)
        start, end = float(d["from"]), float(d["until"])
    except FileNotFoundError:
        return None
    except (OSError, ValueError, KeyError, TypeError):
        return {"from": None, "until": None, "by": "unknown (its file can't be read)"}
    return {"from": start, "until": end, "by": str(d.get("by"))} if start <= (now or time.time()) < end else None


# ---------- who ----------

def leads():
    """{name: the command that starts its role}: the CEO and every Repo Manager. Not the System Manager, special teams, or category leads."""
    out = {}
    for t in pdo_config.team_index():
        if t["team_kind"] not in (None, "", "full"):
            continue
        cfg = pdo_config.cached_load(t["project"]) if hasattr(pdo_config, "cached_load") else pdo_config.try_load(t["project"])[0]
        if not isinstance(cfg, dict):
            continue
        skill, never = cfg.get("repo_manager_skill") or "/pdo:project-repo-manager", {cfg.get("system_manager_workspace") or "System Manager", "System Manager"}
        for repo, name in (cfg.get("repo_manager") or {}).items():
            if name and name not in never and name != cfg.get("manager"):
                out.setdefault(name, f"{skill} project={t['project']} repo={repo}")
        m = cfg.get("manager")
        if m and m not in never and not m.startswith("Orchestrator ("):
            out[m] = f"{skill} project={t['project']}"
        out.setdefault(CEO, skill.replace("project-repo-manager", "ceo") if "project-repo-manager" in skill else "/pdo:ceo")
    return out


def slot_of(name):
    snap = pdo_herdr.slots()
    s = pdo_herdr.find(name, snap)
    if name == CEO and (not s or (s.get("agent") or {}).get("agent") != "claude"):  # its tab may have another label
        ws = pdo_herdr.workspace_named(name)
        s = next((x for x in snap if ws and x.get("workspace_id") == ws.get("workspace_id") and (x.get("agent") or {}).get("agent") == "claude"), None)
    return s if s and (s.get("agent") or {}).get("agent") == "claude" and s.get("pane_id") else None


# ---------- may it be touched now ----------

def helpers(path, now=None):
    """Is a helper agent of this session still at work? Its own record tells: it has ended when the last thing in it is an answer without a tool call.
    One that waits for a long command writes nothing meanwhile, so the time alone isn't enough; after GONE without a word it counts as dead."""
    d = os.path.join(path[:-len(".jsonl")], "subagents")
    try:
        names = [f for f in os.listdir(d) if f.startswith("agent-") and f.endswith(".jsonl")]
        for f in names:
            q = os.path.join(d, f)
            age = (now or time.time()) - os.path.getmtime(q)
            if age < GONE and (age < 30 or not _ended(q)):
                return True
    except FileNotFoundError:
        return False
    except OSError:
        return True
    return False


def _ended(q):
    for raw in pdo_context._lines_back(q, 8 << 20):
        try:
            d = json.loads(raw)
        except ValueError:
            continue
        if d.get("type") == "user":
            return False
        if d.get("type") == "assistant":
            m = d.get("message") or {}
            c = m.get("content") if isinstance(m.get("content"), list) else []
            return m.get("stop_reason") in ("end_turn", "stop_sequence") and not any(isinstance(x, dict) and x.get("type") == "tool_use" for x in c)
    return False


def cleared(path):
    """When this session began with a /clear, whoever sent it, else 0."""
    if len(pdo_handoff._records(path)) < 2:
        return 0
    with open(path, encoding="utf-8", errors="replace") as f:
        for _, ln in zip(range(60), f):
            try:
                return datetime.datetime.fromisoformat(json.loads(ln)["timestamp"].replace("Z", "+00:00")).timestamp()
            except (ValueError, KeyError, AttributeError, TypeError):
                continue
    return 0


def busy(slot, path):
    """Why this session mustn't be touched now, or None. What can't be told counts as a reason. It reads the whole record, which takes a moment, so
    the screen isn't its business: type_into looks at that, right before it types."""
    if quiet():
        return "a quiet window is on"
    if slot.get("status") not in ("idle", "done"):
        return f"it is {slot.get('status') or 'in an unknown state'}"
    pr = pdo_handoff.process(slot)
    if not pr or not path:
        return "its session can't be read"
    if pr["status"] != "idle":
        return "a background command is still running" if pr["status"] == "shell" else f"Claude Code says that it is {pr['status']}"
    if helpers(path):
        return "a helper agent is running, or has just ended"
    try:
        near = pdo_handoff.soon(pdo_handoff.jobs(path, pr["startedAt"]))
    except OSError:
        return "its session jobs can't be read"
    return f"a session job is due within {pdo_handoff.SOON // 60} minutes" if near else None


def due(name, path, started):
    """Why it is time for a fresh start, or None."""
    lv = pdo_context.levels({name: path}).get(name) if path else None
    if lv and lv["percent"] >= FULL:
        return f"{lv['percent']}% full"
    last = max(started, (state()["leads"].get(name) or {}).get("at") or 0, cleared(path) if path else 0)
    return f"{(time.time() - last) / 3600:.0f} hours since the last one" if time.time() - last >= HOURS * 3600 else None


# ---------- talking to it ----------

def say(slot, text):
    return pdo_herdr.call("agent", "prompt", slot["pane_id"], text) is not None


def type_into(name, text, path=None, last=None):
    """Type a text into a lead's tab, if that is all right at this moment. None when it was typed, else why not. Everything that this file types goes
    through here. <path>: only while the tab still has this session. <last>: one more quick check, a reason or None, made at the very end."""
    slot = slot_of(name)
    if slot and path and pdo_herdr.transcript_of(slot) != path:
        return "its session changed"
    why = pdo_herdr.typing_hold(slot) or (last() if last else None)
    return why or (None if say(slot, text) else "herdr refused the text")


# What Claude Code itself writes after a finished answer. Anything else means that something came in or that the lead went on.
CALM = {"data-flow-records", "data-flow-incomplete", "api-request", "api-request-route", "api-request-blob", "api-request-shape", "last-prompt", "session-owner", "mode",
        "atis-latch", "permission-mode", "ai-title", "file-history-snapshot", "bridge-session", "pr-link", "repl-mode", "custom-title", "agent-name", "cost-state",
        "tools-used", "artifact-autoreact-ledger", "frame-link", ("system", "stop_hook_summary"), ("system", "turn_duration"), ("system", "away_summary"),
        ("attachment", "hook_success")}


def came_after(path, line):
    """Did anything come into the session after the lead's own reply with this line? What can't be read, or isn't known, counts as something."""
    try:
        for raw in pdo_context._lines_back(path, 4 << 20):
            if not raw.strip():
                continue
            d = json.loads(raw)
            kind = d.get("type")
            if kind == "assistant" and not d.get("isSidechain"):
                c = (d.get("message") or {}).get("content") or []
                return not (all(isinstance(x, dict) and x.get("type") == "text" for x in c)
                            and line in [ln.strip().strip("`*") for x in c for ln in str(x.get("text")).splitlines()])
            sub = d.get("subtype") if kind == "system" else (d.get("attachment") or {}).get("type") if kind == "attachment" else None
            if (kind, sub) not in CALM and kind not in CALM:
                return True
    except (OSError, ValueError, AttributeError, TypeError):
        pass
    return True


def replies(path, since):
    """The lines of the lead's own replies since then. Only used to look for the fixed answers."""
    out = []
    try:
        with open(path, "rb") as f:
            f.seek(max(0, os.path.getsize(path) - (4 << 20)))
            raws = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return out
    for raw in raws:
        if '"assistant"' not in raw:
            continue
        try:
            d = json.loads(raw)
            at = datetime.datetime.fromisoformat(d["timestamp"].replace("Z", "+00:00")).timestamp()
        except (ValueError, KeyError, AttributeError, TypeError):
            continue
        if d.get("type") != "assistant" or d.get("isSidechain") or at < since:
            continue
        for x in (d.get("message") or {}).get("content") or []:
            if isinstance(x, dict) and x.get("type") == "text":
                out += [ln.strip().strip("`*") for ln in str(x.get("text")).splitlines()]
    return out


def later(line, now=None):
    """(time, reason) of "NOT-NOW 14:30 <reason>": the next such time, at most 12 hours away; without a readable time, in an hour."""
    now = now or time.time()
    m = re.match(r"NOT-NOW\s+(\d{1,2}):(\d{2})\b\s*(.*)", line)
    if not m or int(m[1]) > 23 or int(m[2]) > 59:
        return now + 3600, line[len("NOT-NOW"):].strip()[:200]
    t = datetime.datetime.fromtimestamp(now).replace(hour=int(m[1]), minute=int(m[2]), second=0, microsecond=0)
    if t.timestamp() <= now:
        t += datetime.timedelta(days=1)
    return min(t.timestamp(), now + 12 * 3600), m[3][:200]


def tell_ceo(name, text):
    """A fixed line to the CEO. For the CEO's own session, or when its tab can't take it, a silent desktop notification. The log has it in any case."""
    log(name, f"told: {text}")
    if name != CEO and not type_into(CEO, f"From the engine: {text}"):
        return
    if shutil.which("notify-send"):
        subprocess.run(["notify-send", "--urgency=low", "--hint=boolean:suppress-sound:true", "Fresh start", text], capture_output=True, timeout=15)


def request(p, token, js):
    rows = "\n".join(pdo_handoff.row(j) for j in js) or "(none that the engine can see: leave only the header)"
    return (f"Fresh start ({token}): please write your handoff now, to {p}. It is private to this machine; still, no keys or passwords in it.\n"
            f"Write what the next session needs: what is going on, who waits for whom, decisions with their dates, and the next step. Put {token} somewhere in it. It needs these two tables:\n\n"
            f"## Open promises\n| {' | '.join(pdo_handoff.PROMISES)} |\n(a line for each thing that you owe to somebody; due is 2026-01-31, 2026-01-31 14:00, or none)\n\n"
            f"## Session jobs\n| {' | '.join(pdo_handoff.JOBS)} |\n{rows}\n\n"
            f"Then answer with one line of its own: HANDOFF-READY {token}\nThe engine checks the file, sends /clear, and starts your role again.\n"
            "If a merge, a deployment, or a question to the human is under way, answer instead with one line: NOT-NOW <HH:MM> <reason>")


def refresh(name, skill, wait_min=30, force=False):
    """One fresh start. 0 done or skipped, 1 failed, 4 refused now."""
    slot = slot_of(name)
    if not slot:
        log(name, "skip: it isn't running")
        return 0
    path, pr, mine = pdo_herdr.transcript_of(slot), pdo_handoff.process(slot), state()["leads"].get(name) or {}
    why = due(name, path, pr["startedAt"]) if pr and path else None
    if not force and not why and pr:
        return 0
    if not force and (mine.get("not_now") or 0) > time.time():
        return 0

    def stop(result, tell=None):
        """The end of a run without a /clear. The timer comes back in an hour, not in ten minutes."""
        log(name, f"stopped: {result}; no /clear")
        note(name, result=f"stopped: {result}", not_now=int(time.time() + AGAIN))
        if tell:
            tell_ceo(name, f"the fresh start of {name} stopped before /clear: {tell}. Nothing was lost.")
        return 1

    def off():
        return "it was switched off meanwhile" if not force and name not in state()["on"] else None

    def code():
        return (os.environ.get("TEAM_REFRESH_TOKEN") or secrets.token_hex(3)) + (f"-{again}" if again else "")

    again = 0
    token, p, asked = code(), pdo_handoff.path(name), time.time()
    no = busy(slot, path)
    if not no:
        js = pdo_handoff.jobs(path, pr["startedAt"])
        no = type_into(name, request(p, token, js), path)
    if no:
        log(name, f"not now: {no}")
        return 4 if force else 0
    log(name, f"handoff asked for ({token}): {why or 'by hand'}")
    since, tries, end, no = asked, 0, asked + wait_min * 60, None
    while True:
        time.sleep(POLL)
        if off():
            return stop(off())
        slot = slot_of(name)
        if not slot or pdo_herdr.transcript_of(slot) != path:
            return stop("its session changed during the handoff")
        said, ready = replies(path, since), f"HANDOFF-READY {token}"
        put_off = next((x for x in said if x.startswith("NOT-NOW")), None)
        if put_off:
            at, reason = later(put_off)
            n = (mine.get("count") or 0) + 1
            note(name, not_now=int(at), count=n, reason=reason, result="put off")
            log(name, f"put off until {time.strftime('%H:%M', time.localtime(at))}, for the {n}. time")
            if n >= 3:
                tell_ceo(name, f"{name} has put off its fresh start {n} times. Run `pdo team-refresh --status` for the reasons.")
            return 0
        if ready in said and slot.get("status") in ("idle", "done"):
            if came_after(path, ready):  # a message, a loop's tick, or more work: the handoff doesn't know about it
                if again >= 3:
                    return stop("something new came in after each handoff", "new work came in after each of its handoffs")
                again += 1
                fresh, now = code(), time.time()
                no = type_into(name, f"Something came in after your handoff, so nothing is cleared yet. Please bring {p} up to date with it, put {fresh} in the file, "
                                     f"and answer with one line of its own: HANDOFF-READY {fresh}\nOr put it off: NOT-NOW <HH:MM> <reason>", path)
                if no:
                    again -= 1  # not typed: the next round looks again
                else:
                    token, asked, since = fresh, now, now
                    log(name, f"something came in after the handoff; asked again ({token})")
            else:
                js = pdo_handoff.jobs(path, pr["startedAt"])
                bad = pdo_handoff.faults(p, asked, token, js)
                if bad:
                    if tries >= 2:
                        return stop("the handoff has mistakes", "its handoff doesn't pass the check")
                    now = time.time()
                    no = type_into(name, "The handoff isn't complete yet, so nothing is cleared:\n- " + "\n- ".join(bad) + f"\nPlease correct {p}, then answer again: {ready}", path)
                    if not no:
                        tries, since = tries + 1, now
                else:
                    no = busy(slot, path)
                    if not no:
                        pdo_handoff.keep(p)
                        # the slow checks are done; these are quick, and the last ones before the key press
                        no = type_into(name, "/clear", path, lambda: off() or (quiet() and "a quiet window is on") or (came_after(path, ready) and "something came in"))
                        if not no:
                            break
        if time.time() > end:
            return stop(f"no /clear was possible within {wait_min:g} minutes ({no})" if no else f"no finished handoff within {wait_min:g} minutes",
                        f"{'it could not be cleared' if no else 'there was no finished handoff'} within {wait_min:g} minutes")
    new, until = None, time.time() + max(60, 20 * POLL)
    while not new:
        time.sleep(SETTLE)
        slot = slot_of(name)
        now_path = pdo_herdr.transcript_of(slot) if slot else None
        new = now_path if now_path and now_path != path and path in pdo_handoff._records(now_path) else None
        if not new and time.time() > until:
            log(name, "failed: no new session seen after /clear; nothing more was sent")
            tell_ceo(name, f"{name} was sent /clear, but no new session was seen. Look at its tab; its handoff is {p}")
            note(name, result="failed after /clear")
            return 1
    log(name, f"cleared; the earlier session is {os.path.basename(path)[:-len('.jsonl')]}")
    note(name, at=int(time.time()), not_now=0, count=0, reason="", result="cleared", before=os.path.basename(path)[:-len(".jsonl")])
    reload = (f"{skill} This is a fresh start. Read your handoff first, all of it: {p} Your session jobs are still running: list them with CronList, compare them with "
              f"\"Session jobs\" there, and make only one that is missing. Then answer with one line of its own: REFRESHED {token}")
    until = time.time() + TYPE
    while True:  # somebody may be writing in the tab: then their text comes first
        since = time.time()
        no = type_into(name, reload, new)
        if not no:
            break
        if time.time() > until:
            log(name, f"failed: the reload couldn't be typed: {no}")
            note(name, result="cleared, but its role wasn't started again")
            tell_ceo(name, f"{name} was cleared, but its role couldn't be started again: {no}. Type this into its tab: {skill} Its handoff is {p}")
            return 1
        time.sleep(POLL)
    until, asked_again = since + REPLY, False
    while True:
        time.sleep(POLL)
        if f"REFRESHED {token}" in replies(new, since):
            break
        if time.time() > until:
            if not asked_again and time.time() < since + 2 * REPLY:
                if not type_into(name, f"Please read your handoff, {p}, and answer with one line: REFRESHED {token}", new):
                    asked_again, until = True, time.time() + REPLY
                continue
            log(name, "no answer after the reload")
            note(name, result="cleared, but no answer")
            tell_ceo(name, f"{name} had its fresh start, but hasn't said that it read its handoff. Please look at its tab.")
            return 1
    left, had = pdo_handoff.jobs(new, pr["startedAt"]), sorted((j["cron"], j["prompt"]) for j in js)
    twice = len(left) != len({(j["cron"], j["prompt"]) for j in left}) and len(had) == len(set(had))
    gone = [j for j in js if j["recurring"] and (j["cron"], j["prompt"]) not in {(x["cron"], x["prompt"]) for x in left}]
    if twice or gone:
        tell_ceo(name, f"{name} had its fresh start, but its session jobs {'run twice' if twice else 'are not all there'}. Please ask it to compare them.")
    note(name, result="done" + (", jobs differ" if twice or gone else ""))
    log(name, "done: handoff, /clear, reloaded, answered")
    return 0
