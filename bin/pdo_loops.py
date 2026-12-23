"""pdo_loops — which /loop sessions are ticking, which stopped, and restarting the stopped ones (bin/loops).

A loop's record is its own transcript: every tick ends with a ScheduleWakeup call, which holds when the tick ran,
when the next is due, and the /loop command. Nothing has to be reported by the agent, so every way a loop can
end is seen: a restart (wakeups live only in the session), Claude Code's maximum loop duration, a tick that failed
before it scheduled the next one. Transcripts are read incrementally; $PDO_STATE_DIR/loops.json (the install-wide
state dir) keeps how far, the pauses, and what `rearm` sent.
"""
import contextlib
import datetime
import fcntl
import glob
import json
import os
import re
import sys
import time

import pdo_config
import pdo_herdr

MIN_LATE = 15 * 60      # never flagged sooner than this after the expected tick
MAX_TICK = 2 * 3600     # a tab still working this long after its tick was due: the tick hangs
READY = ("idle", "done")


def _path():
    return os.path.join(pdo_config.global_state_dir(), "loops.json")


@contextlib.contextmanager
def state(write=True):
    """The stored state under a lock; saved on exit when write. A damaged file starts over."""
    p = _path()
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p + ".lock", "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        try:
            with open(p, encoding="utf-8") as f:
                st = json.load(f)
        except (OSError, ValueError):
            st = {}
        for k in ("sessions", "paused", "sent"):
            if not isinstance(st.get(k), dict):
                st[k] = {}
        yield st
        if write:
            with open(p + ".tmp", "w", encoding="utf-8", newline="\n") as f:
                json.dump(st, f, indent=1)
            os.replace(p + ".tmp", p)


def _epoch(ts):
    try:
        return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def scan(path, rec):
    """Update rec {path, offset, at, delay, prompt, stopped} from the transcript's new lines."""
    try:
        size = os.path.getsize(path)
        if rec.get("path") != path or size < rec.get("offset", 0):
            rec.clear()
            rec.update(path=path, offset=0)
        with open(path, "rb") as f:
            f.seek(rec["offset"])
            for raw in f:
                if not raw.endswith(b"\n"):
                    break  # still being written
                rec["offset"] += len(raw)
                if b'"ScheduleWakeup"' not in raw:
                    continue
                try:
                    o = json.loads(raw)
                except ValueError:
                    continue
                content = (o.get("message") or {}).get("content") if o.get("type") == "assistant" else None
                at = _epoch(o.get("timestamp"))
                for x in content if isinstance(content, list) and at else []:
                    if not (isinstance(x, dict) and x.get("type") == "tool_use" and x.get("name") == "ScheduleWakeup"):
                        continue
                    i = x.get("input") or {}
                    if str(i.get("stop")).lower() == "true":
                        rec.update(at=at, stopped=True)
                        continue
                    try:
                        delay = min(3600.0, max(60.0, float(i.get("delaySeconds"))))
                    except (TypeError, ValueError):
                        continue
                    rec.update(at=at, delay=delay, prompt=" ".join(str(i.get("prompt") or "").split()), stopped=False)
    except OSError:
        pass
    return rec


def session_starts():
    """{session id: when its Claude process started}, from Claude Code's session files; running ones only."""
    out = {}
    root = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    for p in glob.glob(os.path.join(root, "sessions", "*.json")):
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
            if os.path.exists(f"/proc/{int(d['pid'])}"):
                out[d["sessionId"]] = d["startedAt"] / 1000
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return out


def began(path):
    """When a transcript starts (its first timestamp)."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for _, ln in zip(range(50), f):
                m = re.search(r'"timestamp":\s*"([^"]+)"', ln)
                if m:
                    return _epoch(m[1])
    except OSError:
        pass
    return None


def standing(cfgs):
    """{tab label: (project, its /loop command)} for the tabs that must loop."""
    out = {}
    for c in cfgs:
        p = c["project"]
        if c.get("team_kind", "full") in ("full", None, ""):
            out[f"Orchestrator ({p})"] = (p, f"/loop {c.get('orchestrate_skill') or '/pdo:project-orchestrate'} project={p}")
        if c.get("agent_qc_ports"):
            out[f"QC Agent ({p})"] = (p, f"/loop {c.get('agent_qc_skill') or '/pdo:project-agent-qc'} project={p}")
        dl = c.get("design_lead")
        if dl:
            out[dl["name"]] = (p, f"/loop {dl.get('skill') or '/pdo:project-design-lead'} project={p}")
    return out


def ago(sec):
    m = max(0, int(sec // 60))
    return f"{m} min" if m < 120 else f"{m / 60:.1f} h" if m < 2880 else f"{m // 1440} days"


def survey(cfgs, snap=None, now=None, st=None):
    """Every open tab whose session loops, or should: [{project, workspace, state, reason, last_tick, next_expected,
    interval_sec, status, pane_id, session, command, lost}]. state: running, working (mid-tick), overdue, paused
    (`loops pause`), ended (a loop that isn't a standing one and stopped itself), or unknown (a standing tab with
    no loop in its record)."""
    if st is None:
        with state() as st:
            return survey(cfgs, snap, now, st)
    now = now or time.time()
    snap = pdo_herdr.slots() if snap is None else snap
    must, starts, out, live = standing(cfgs), session_starts(), [], set()
    for s in snap:
        name, agent = s.get("name"), s.get("agent") or {}
        sid = (agent.get("agent_session") or {}).get("value")
        path = pdo_herdr.transcript_of(s) if sid else None
        if not name or not path:
            continue
        live.add(sid)
        rec = scan(path, st["sessions"].setdefault(sid, {}))
        project, command = must.get(name, (None, None))
        at, delay = rec.get("at"), rec.get("delay")
        if not at and not command:
            continue
        r = {"project": project, "workspace": name, "state": "running", "reason": None,
             "last_tick": int(at) if at else None,
             "next_expected": int(at + delay) if at and delay and not rec.get("stopped") else None,
             "interval_sec": int(delay) if delay else None, "status": s.get("status"), "pane_id": s.get("pane_id"),
             "session": sid, "command": rec["prompt"] if (rec.get("prompt") or "").startswith("/loop ") else command, "lost": False}
        # a wakeup lives only in the process that set it
        started = starts.get(sid)
        r["lost"] = bool(at and started and started > at)
        pause = st["paused"].get(name)
        if pause:
            r.update(state="paused", reason=pause.get("reason"))
        elif s.get("status") == "working":
            r["state"] = "working"
            due = max(r["next_expected"] or 0, started or 0)
            if at and delay and not rec.get("stopped") and now - due > MAX_TICK:
                r.update(state="overdue", reason=f"it has been working for {ago(now - due)} without finishing a tick; read its tab")
        elif not at:
            r.update(state="unknown", reason="no /loop tick in its session's record")
        elif rec.get("stopped") or not delay:
            if not command:
                r.update(state="ended", reason="it ended its own loop")
            elif now - at > MIN_LATE:
                r.update(state="overdue", reason=f"it ended its loop {ago(now - at)} ago")
        elif r["lost"] and now - started > MIN_LATE:
            r.update(state="overdue", reason=f"its session restarted {ago(now - started)} ago, which drops the loop; last tick {ago(now - at)} ago")
        elif now > at + max(2 * delay, delay + MIN_LATE):
            r.update(state="overdue", reason=f"no tick for {ago(now - at)} (expected every {ago(delay)})")
        out.append(r)
    for sid in [k for k in st["sessions"] if k not in live]:
        del st["sessions"][sid]
    return out


def rearm(cfgs, only=None, dry=False, now=None):
    """Send each stopped loop its own /loop command, once: [{workspace, result, why}]. Only a tab that is idle,
    with no question and no unsent text."""
    out = []
    with state() as st:
        now = now or time.time()
        snap = pdo_herdr.slots()
        for r in survey(cfgs, snap, now, st):
            name = r["workspace"]
            if only and only not in (r["project"], name):
                continue

            def row(result, why=None):
                out.append({"workspace": name, "result": result, "why": why})
            if r["state"] in ("paused", "ended"):
                row("skipped", f"paused: {r['reason']}" if r["state"] == "paused" else r["reason"])
                continue
            # a restarted session has lost its wakeup, so there is no need to wait until it is overdue
            if r["state"] not in ("overdue", "unknown") and not (r["lost"] and r["state"] == "running"):
                row("running")
                continue
            sent = st["sent"].get(name) or {}
            started = session_starts().get(r["session"]) or 0
            if sent.get("session") == r["session"] and sent.get("at", 0) > max(r["last_tick"] or 0, started):
                row("skipped", f"already sent {ago(now - sent['at'])} ago, with no tick since; read its tab")
                continue
            if r["state"] == "unknown":
                # /clear starts a new transcript in the same process, and the pending wakeup survives it
                first = began((st["sessions"].get(r["session"]) or {}).get("path") or "")
                if first and started and started < first and now - first < 75 * 60:
                    row("skipped", "its session was cleared, so its next tick may still be pending; try again later")
                    continue
            slot = pdo_herdr.find(name)
            if not slot or slot.get("status") not in READY:
                row("skipped", f"its tab is {(slot or {}).get('status') or 'gone'}")
            elif pdo_herdr.question_pending(slot):
                row("skipped", "a question or unsent text is in its tab")
            elif not r["command"] or len(r["command"]) > 500:
                row("skipped", "its /loop command isn't known")
            elif dry:
                row("would send", r["command"])
            else:
                # recorded first: if the send's outcome is unclear, a second run must not send it again
                st["sent"][name] = {"at": now, "session": r["session"]}
                if pdo_herdr.call("agent", "prompt", slot["pane_id"], r["command"]) is None:
                    row("failed", "herdr didn't confirm the prompt; read its tab")
                else:
                    row("sent", r["command"])
    return out


def teams(cfgs, snap=None, rows=None):
    """Every open agent, for a shutdown or all-clear message: [{workspace, role, project, status, loop, pane_id}],
    then the standing tabs that are configured but not open (status "not open")."""
    snap = pdo_herdr.slots() if snap is None else snap
    loops = {r["workspace"]: r["state"] for r in (survey(cfgs, snap) if rows is None else rows)}
    roles, repos, optional = {"intake": ("intake", "")}, {}, set()
    for c in cfgs:
        p, dl = c["project"], c.get("design_lead") or {}
        managers = {c.get("manager")} | set((c.get("repo_manager") or {}).values())
        for label in pdo_herdr.standing_names(c):
            role = ("design lead" if label == dl.get("name") else "manager" if label in managers else
                    "orchestrator" if label.startswith("Orchestrator (") else "QC agent" if label.startswith("QC Agent (") else "human review")
            roles.setdefault(label, (role, p))
            if role == "human review" or label.startswith("QC ("):
                optional.add(label)
        for m in managers - {None, ""}:
            roles.setdefault(m, ("manager", p))
        for r in c.get("repo_root") or {}:
            if r not in (c.get("self_managed_repos") or []) or r == c.get("primary_repo"):
                repos.setdefault(r, p)
    out, seen = [], set()
    for s in snap:
        if not s.get("agent"):
            continue
        name = s.get("name") or s.get("workspace") or s.get("pane_id")
        m = re.match(r"^(\S+)-(\d+) ", name)
        role, project = roles.get(name) or roles.get(s.get("workspace")) or \
            (("agent", repos[m.group(1)]) if m and m.group(1) in repos else ("other", None))
        seen |= {name, s.get("workspace")}
        out.append({"workspace": name, "role": role, "project": project or None, "status": s.get("status"),
                    "loop": loops.get(name), "pane_id": s.get("pane_id")})
    order = ("manager", "design lead", "orchestrator", "QC agent", "human review", "intake", "agent", "other")
    out.sort(key=lambda x: (x["project"] is None, x["project"] or "", order.index(x["role"]), x["workspace"]))
    out += [{"workspace": n, "role": role, "project": p or None, "status": "not open", "loop": None, "pane_id": None}
            for n, (role, p) in sorted(roles.items(), key=lambda x: (x[1][1], x[0])) if n not in seen and n not in optional]
    return out


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(prog="loops", description=open(os.path.join(pdo_config.BIN, "loops"), encoding="utf-8").read().split('"""')[1],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("action", nargs="?", default="show", choices=("show", "rearm", "pause", "resume"))
    ap.add_argument("tab", nargs="?")
    ap.add_argument("--project")
    ap.add_argument("--reason")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_intermixed_args(argv)
    if a.action in ("pause", "resume"):
        if not a.tab or (a.action == "pause" and not a.reason):
            ap.error('pause takes "<tab label>" --reason "<why>"; resume takes "<tab label>"')
        with state() as st:
            if a.action == "pause":
                st["paused"][a.tab] = {"reason": " ".join(a.reason.split()), "at": int(time.time())}
            elif not st["paused"].pop(a.tab, None):
                print(f"loops: {a.tab} wasn't paused", file=sys.stderr)
                return 1
        print(f"loops: {a.tab} " + ("is paused: not reported as overdue, and rearm skips it" if a.action == "pause" else "is watched again"))
        return 0
    if a.tab and a.action == "show":
        ap.error(f"unexpected argument: {a.tab}")
    if pdo_herdr.call("agent", "list") is None:
        print("loops: herdr isn't running", file=sys.stderr)
        return 1
    cfgs = [c for c in (pdo_config.try_load(p)[0] for p in pdo_config.projects()) if c]
    if a.action == "rearm":
        rows = rearm(cfgs, a.tab or a.project, a.dry_run)
        if a.json:
            print(json.dumps(rows))
        for r in [] if a.json else rows:
            print(f"{r['result']:<11} {r['workspace']}" + (f": {r['why']}" if r["why"] else ""))
        return 1 if any(r["result"] == "failed" for r in rows) else 0
    rows = [r for r in survey(cfgs) if not a.project or r["project"] == a.project]
    if a.json:
        print(json.dumps({"loops": rows}))
    for r in [] if a.json else rows:
        nxt = r["next_expected"]
        print(f"{r['state']:<9} {r['workspace']}" + (f": {r['reason']}" if r["reason"] else "")
              + (f" (next {time.strftime('%H:%M', time.localtime(nxt))})" if nxt and r["state"] == "running" else ""))
    return 0
