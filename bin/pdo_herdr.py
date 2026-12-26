"""herdr layout helpers shared by the engine scripts.

An agent's name is its herdr label. Two layouts are in use, and both resolve the same way:
  - tabs (engine 0.12+, AGENT_LAYOUT=tabs): one workspace per manager (its "home", labelled with the
    project or self-managed repo name), one tab per agent, labelled with the agent's name;
  - workspaces (older): one workspace per agent, labelled with its name (its tab keeps herdr's
    default label, the tab number).
A "slot" is one agent place: {name, workspace_id, workspace, tab_id, pane_id, agent, status, layout}.
Lookups match a tab label first, then a workspace label, so agents of both layouts are found.

Closing an agent always closes its TAB, never its workspace: herdr closes a workspace when its last
tab goes, so an old-layout agent's own workspace still disappears, and a manager's home (other tabs)
never does.

CLI (bin/herdr-agent wraps it):
  find <name>                    print the slot as JSON (exit 1: not found)
  names                          every slot name, one per line
  slots                          every slot as a JSON list
  place <home> <name> <cwd>      open a tab <name> in workspace <home> (creating the home, with this
                                 agent as tab 1, if missing); AGENT_LAYOUT=workspaces opens a
                                 workspace <name> instead. Prints {workspace_id, tab_id, pane_id, home}
  close <name>                   close that agent's tab (exit 1: not found)
  draft <name> | --pane <id>     (name: the tab label or herdr's agent name) what sits in the agent's input box: "draft: <text>" for text a person
                                 typed and hasn't sent, "suggestion: <text>" for Claude Code's dim
                                 prompt suggestion (ghost text, never anyone's). Exit 0: a real draft
                                 is there (don't type into this pane); 1: none; 2: not found
  loops [--project P]            standing loops that are down (loops_down), as JSON; read-only
  agent-name <name> | --issue <repo> <n>
                                 herdr's agent name for it: <name> itself, or its short form when it is
                                 over herdr's 32 characters. Use it to address an agent by name:
                                 herdr agent prompt "$(pdo herdr-agent agent-name orchestrator-<p>)" "..."
  name-agent <pane> <name>       give the pane's agent that name (exit 1, with a warning, if herdr refuses)
"""
import hashlib
import json
import os
import re
import subprocess
import sys


def call(*args, timeout=15):
    """herdr <args> -> its result dict, or None when herdr fails or isn't running."""
    try:
        r = subprocess.run(["herdr", *args], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    try:
        return json.loads(r.stdout).get("result") or {}
    except ValueError:
        return None


AGENT_NAME_MAX = 32  # herdr: a lower-case letter first, then a-z 0-9 - _, 1 to 32 characters


def agent_name(name):
    """The herdr agent name for <name>. Every script that sets or looks up a name goes through here, so
    both sides agree. A name that fits is only lower-cased, with other characters as "-". A longer one
    keeps its first 23 characters and ends in 8 hex digits of the full name's hash, so two long names
    that start alike stay apart (restore_names also checks, and refuses, a clash)."""
    raw = name.lower()
    n = re.sub(r"[^a-z0-9_-]+", "-", raw).strip("-")
    if not re.match(r"[a-z]", n):
        n = f"a-{n}".rstrip("-")
    if len(n) <= AGENT_NAME_MAX:
        return n
    return f"{n[:AGENT_NAME_MAX - 9].rstrip('-_')}-{hashlib.sha1(raw.encode()).hexdigest()[:8]}"


def issue_agent_name(repo, number):
    """A command agent's herdr name: <repo>-<n>, the repo without characters herdr refuses."""
    short = f"{re.sub(r'[^a-z0-9-]', '', repo.lower())}-{number}"
    return agent_name(short if len(short) <= AGENT_NAME_MAX else f"{repo}-{number}")


def name_agent(pane, name):
    """Name the agent in <pane>. Returns None, or why herdr refused."""
    try:
        r = subprocess.run(["herdr", "agent", "rename", pane, agent_name(name)], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as e:
        return str(e)
    if r.returncode == 0:
        return None
    for text in (r.stdout, r.stderr):
        try:
            return json.loads(text)["error"]["message"]
        except (ValueError, KeyError, TypeError):
            pass
    return (r.stderr or r.stdout).strip() or f"herdr exit {r.returncode}"


def _slug(text):  # lib.sh pdo_slug
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def standing_names(cfg):
    """{tab label: full agent name} for a project's standing tabs, as the start-* scripts name them."""
    p, kind, dl = cfg["project"], cfg.get("team_kind") or "full", cfg.get("design_lead")
    out = {}
    if kind == "full":
        out.update({f"Orchestrator ({p})": f"orchestrator-{p}", f"Human Review ({p})": f"review-{p}",
                    f"QC ({p})": f"review-{p}", f"QC Agent ({p})": f"qc-agent-{p}"})
    if dl and dl.get("name"):
        out.setdefault(dl["name"], f"design-lead-{_slug(p)}")
    if kind != "category" and cfg.get("manager"):
        out.setdefault(cfg["manager"], f"manager-{_slug(p)}")
    for repo, name in (cfg.get("repo_manager") or {}).items():
        if name and repo in (cfg.get("self_managed_repos") or []):
            out.setdefault(name, f"manager-{_slug(repo)}")
    return out


def restore_names(cfgs, snap=None, dry=False):
    """Put the standard names back on unnamed Claude agents (herdr forgets them when it restarts), matched
    by tab label; a workspace's label counts when it holds a single tab. An agent that has a name keeps
    it. Returns [{result, name, label, pane_id, why}]; result is set, already, kept (another name),
    duplicate (a second tab for a name in use), or a problem, which names nothing: ambiguous (several
    unnamed tabs fit), clash (two agents would share a name) or failed (herdr refused)."""
    snap = slots() if snap is None else snap
    full, repos = {"intake": "intake"}, set()
    for c in cfgs:
        for label, name in standing_names(c).items():
            full.setdefault(label, name)
        repos |= set(c.get("repo_root") or {})
    users = {}  # herdr name -> the full names that lead to it, running or not
    for name in full.values():
        users.setdefault(agent_name(name), set()).add(name)
    per_ws = {}
    for s in snap:
        per_ws[s.get("workspace_id")] = per_ws.get(s.get("workspace_id"), 0) + 1
    groups = {}
    for s in snap:
        if (s.get("agent") or {}).get("agent") != "claude":
            continue
        labels = [s.get("name") or ""] + ([s.get("workspace") or ""] if per_ws[s.get("workspace_id")] == 1 else [])
        for label in labels:
            m = re.match(r"^(\S+)-(\d+) ", label)
            if label in full:
                want = agent_name(full[label])
            elif m and m.group(1) in repos:
                want = issue_agent_name(m.group(1), m.group(2))
                users.setdefault(want, set()).add(f"{m.group(1)}-{m.group(2)}")
            else:
                continue
            groups.setdefault(want, []).append((label, s))
            break
    out = []
    for want, members in groups.items():
        def row(result, label, s, why=None):
            out.append({"result": result, "name": want, "label": label, "pane_id": s.get("pane_id"), "why": why})
        held = any(s["agent"].get("name") == want for _, s in members)
        blank = [(label, s) for label, s in members if not s["agent"].get("name")]
        for label, s in members:
            if s["agent"].get("name"):
                row("already" if s["agent"]["name"] == want else "kept", label, s,
                    None if s["agent"]["name"] == want else f"named {s['agent']['name']}")
        for label, s in blank:
            if len(users[want]) > 1:
                row("clash", label, s, "also the short name of " + " and ".join(sorted(users[want])))
            elif held:
                row("duplicate", label, s, "another tab with this label has the name")
            elif len(blank) > 1:
                row("ambiguous", label, s, f"{len(blank)} unnamed tabs fit this name")
            else:
                why = None if dry else name_agent(s["pane_id"], want)
                row("failed" if why else "set", label, s, why)
    return out


NAME_PROBLEMS = ("ambiguous", "clash", "failed")


def _default_label(tab):
    label = tab.get("label") or ""
    return label == "" or label == str(tab.get("number"))


def _folder_label(tab, agents):
    """herdr's own label for a tab that nobody named: the name of its folder. (A person can choose the same word, and then it means the same.)"""
    label = tab.get("label") or ""
    return bool(label) and any(label == os.path.basename((a.get("cwd") or "").rstrip("/")) for a in agents)


def slots(workspaces=None, tabs=None, agents=None):
    """Every agent place, both layouts. Pass the three lists to reuse a snapshot."""
    if workspaces is None:
        workspaces = (call("workspace", "list") or {}).get("workspaces", [])
    if agents is None:
        agents = (call("agent", "list") or {}).get("agents", [])
    if tabs is None:
        tabs = (call("tab", "list") or {}).get("tabs", [])
    ws_by_id = {w.get("workspace_id"): w for w in workspaces}

    def pick(cands):  # a claude pane first, else any agent pane
        cands = [a for a in cands if a]
        return next((a for a in cands if a.get("agent") == "claude"), cands[0] if cands else {})

    out = []
    if not tabs:  # herdr without tab data (or a fake one): one slot per workspace, as before 0.12
        for w in workspaces:
            a = pick([x for x in agents if x.get("workspace_id") == w.get("workspace_id")])
            out.append({"name": w.get("label") or "", "workspace_id": w.get("workspace_id"),
                        "workspace": w.get("label") or "", "tab_id": a.get("tab_id"),
                        "pane_id": a.get("pane_id"), "agent": a,
                        "status": a.get("agent_status") or w.get("agent_status") or "unknown",
                        "layout": "workspace"})
        return out
    by_tab = {}
    for a in agents:
        by_tab.setdefault(a.get("tab_id"), []).append(a)
    first = {}
    for t in tabs:
        wid = t.get("workspace_id")
        if wid not in first or (t.get("number") or 0) < (first[wid].get("number") or 0):
            first[wid] = t
    for t in tabs:
        w = ws_by_id.get(t.get("workspace_id"), {})
        if _default_label(t):
            # an unnamed tab stands for its workspace only when it is the workspace's first tab
            if first.get(t.get("workspace_id")) is not t:
                continue
            name, layout = w.get("label") or "", "workspace"
        else:
            name, layout = t.get("label"), "tab"
            # a workspace's only tab, with nothing but its folder's name on it, goes by the workspace's label (the CEO, intake)
            if w.get("label") and sum(x.get("workspace_id") == t.get("workspace_id") for x in tabs) == 1 and first.get(t.get("workspace_id")) is t and _folder_label(t, by_tab.get(t.get("tab_id"), [])):
                name = w["label"]
        a = pick(by_tab.get(t.get("tab_id"), []))
        out.append({"name": name, "workspace_id": t.get("workspace_id"), "workspace": w.get("label") or "",
                    "tab_id": t.get("tab_id"), "pane_id": a.get("pane_id"), "agent": a,
                    "status": a.get("agent_status") or t.get("agent_status") or "unknown", "layout": layout})
    for w in workspaces:  # a workspace the tab list didn't mention (it raced a create): one slot, as before
        if w.get("workspace_id") not in first:
            a = pick([x for x in agents if x.get("workspace_id") == w.get("workspace_id")])
            out.append({"name": w.get("label") or "", "workspace_id": w.get("workspace_id"),
                        "workspace": w.get("label") or "", "tab_id": a.get("tab_id"), "pane_id": a.get("pane_id"),
                        "agent": a, "status": a.get("agent_status") or w.get("agent_status") or "unknown",
                        "layout": "workspace"})
    return out


def find(name, snapshot=None):
    """The slot named <name>: a tab label wins over a workspace label."""
    s = snapshot if snapshot is not None else slots()
    hits = [x for x in s if x["name"] == name]
    return next((x for x in hits if x["layout"] == "tab"), hits[0] if hits else None)


def claude_above(pid=None):
    """The outermost Claude Code process above this command: its pid, 0 when there is none, None when that can't be read."""
    pid, top = pid or os.getppid(), 0
    while pid > 1:
        try:
            with open(f"/proc/{pid}/stat", encoding="utf-8", errors="replace") as fh:
                name, rest = fh.read().split("(", 1)[1].rsplit(")", 1)
            if name == "claude":
                top = pid
            pid = int(rest.split()[1])
        except (OSError, IndexError, ValueError):
            return None
    return top


def caller(pid=None, snap=None):
    """The tab name of the Claude Code session that runs this command, or None when that isn't certain. It goes by the
    parent processes and the session file Claude Code keeps for its own process, never by an argument or by this
    shell's environment. The outermost session counts, so an agent can't pose as another by starting one."""
    top = claude_above(pid)
    if not top:
        return None
    try:
        with open(f"/proc/{top}/environ", "rb") as fh:
            env = dict(x.split(b"=", 1) for x in fh.read().split(b"\0") if b"=" in x)
        home = (env.get(b"CLAUDE_CONFIG_DIR") or env.get(b"HOME", b"") + b"/.claude").decode()
        with open(os.path.join(home, "sessions", f"{top}.json"), encoding="utf-8") as fh:
            session = json.load(fh)["sessionId"]
    except (OSError, ValueError, KeyError):
        return None
    hits = {s["name"] for s in (slots() if snap is None else snap)
            if session and ((s.get("agent") or {}).get("agent_session") or {}).get("value") == session}
    return hits.pop() if len(hits) == 1 else None


def workspace_named(label, workspaces=None):
    if workspaces is None:
        workspaces = (call("workspace", "list") or {}).get("workspaces", [])
    return next((w for w in workspaces if w.get("label") == label), None)


def place(home, name, cwd, layout=None):
    """Open a place for agent <name>. Returns {workspace_id, tab_id, pane_id, home} or None."""
    layout = layout or os.environ.get("AGENT_LAYOUT") or "tabs"
    if layout == "workspaces" or not home:
        r = call("workspace", "create", "--cwd", cwd, "--label", name, "--no-focus")
        if r is None:
            return None
        return {"workspace_id": (r.get("workspace") or {}).get("workspace_id"),
                "tab_id": (r.get("tab") or {}).get("tab_id"),
                "pane_id": (r.get("root_pane") or {}).get("pane_id"), "home": None}
    w = workspace_named(home)
    if w:
        r = call("tab", "create", "--workspace", w["workspace_id"], "--cwd", cwd, "--label", name, "--no-focus")
        if r is None:
            return None
        return {"workspace_id": w["workspace_id"], "tab_id": (r.get("tab") or {}).get("tab_id"),
                "pane_id": (r.get("root_pane") or {}).get("pane_id"), "home": home}
    r = call("workspace", "create", "--cwd", cwd, "--label", home, "--no-focus")
    if r is None:
        return None
    tab = (r.get("tab") or {}).get("tab_id")
    if tab:
        call("tab", "rename", tab, name)
    return {"workspace_id": (r.get("workspace") or {}).get("workspace_id"), "tab_id": tab,
            "pane_id": (r.get("root_pane") or {}).get("pane_id"), "home": home}


QUESTION_MARKERS = ("Enter to select", "Do you want to proceed")
PROMPT = "\u276f"  # the ❯ at the start of Claude Code's input box
SGR = re.compile(r"\x1b\[([0-9;]*)m")
CSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def _split_dim(line):
    """(plain, dim) text of one ANSI line: SGR 2 starts dim, 0 / 22 / an empty SGR ends it."""
    plain, dim, faint, pos = [], [], False, 0
    for m in SGR.finditer(line):
        (dim if faint else plain).append(CSI.sub("", line[pos:m.start()]))
        codes = m.group(1).split(";") if m.group(1) else ["0"]
        i = 0
        while i < len(codes):
            c = codes[i]
            if c in ("38", "48", "58"):  # extended colour: 5;n or 2;r;g;b, not attributes
                i += 3 if i + 1 < len(codes) and codes[i + 1] == "5" else 5
                continue
            if c == "2":
                faint = True
            elif c in ("0", "22", ""):
                faint = False
            i += 1
        pos = m.end()
    (dim if faint else plain).append(CSI.sub("", line[pos:]))
    return "".join(plain), "".join(dim)


def read_input(pane):
    """{"draft": text, "suggestion": text} in a Claude Code pane's input box, from the last ❯ line
    (earlier ❯ lines are sent messages in the scrollback) to the box's bottom rule. Dim text is
    Claude Code's prompt suggestion; anything else is a person's unsent draft. A ❯ on a numbered option
    is a question menu's cursor, not the prompt: with a menu up there is no input box to read."""
    if not pane:
        return {"draft": "", "suggestion": ""}
    try:
        r = subprocess.run(["herdr", "pane", "read", pane, "--format", "ansi"], capture_output=True,
                           text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return {"draft": "", "suggestion": ""}
    return _input_of(r.stdout)


def _input_of(screen):
    """read_input for a screen that was read already (with its colors)."""
    lines = screen.replace("\r", "").splitlines()[-60:]
    start = next((i for i in range(len(lines) - 1, -1, -1)
                  if CSI.sub("", lines[i]).lstrip().startswith(PROMPT)), None)
    menu = start is not None and re.match(r"\d+\.\s", CSI.sub("", lines[start]).lstrip()[len(PROMPT):].lstrip()) \
        and any("Enter to select" in CSI.sub("", l) for l in lines[start:])
    if start is None or menu:
        return {"draft": "", "suggestion": ""}
    plain, dim = [], []
    for i, line in enumerate(lines[start:]):
        p, d = _split_dim(line)
        text = p.replace("\xa0", " ")
        if i == 0:
            text = text.lstrip()[len(PROMPT):]
        elif set(text.strip()) <= set("\u2500\u2501\u2550-") and text.strip():
            break  # the input box's bottom rule
        plain.append(text.strip())
        dim.append(d.replace("\xa0", " ").strip())
    return {"draft": "\n".join(x for x in plain if x).strip(), "suggestion": " ".join(x for x in dim if x).strip()}


def draft_pending(slot):
    """A person's unsent text sits in the agent's input box (Claude Code's dim suggestion doesn't count)."""
    return bool(slot and read_input(slot.get("pane_id"))["draft"])


def typing_hold(slot):
    """Why nothing may be typed into this agent's tab now, or None. Ask with a fresh slot, right before typing. One look at the screen decides:
    the input box must be there, empty, and without a question. A screen that can't be read is a reason, unlike in question_pending."""
    if not slot or not slot.get("pane_id") or (slot.get("agent") or {}).get("agent") != "claude":
        return "it isn't running"
    if slot.get("status") not in ("idle", "done"):
        return f"it is {slot.get('status') or 'in an unknown state'}"
    try:
        r = subprocess.run(["herdr", "pane", "read", slot["pane_id"], "--format", "ansi"], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return "its screen can't be read"
    lines = [CSI.sub("", x).replace("\xa0", " ").strip() for x in r.stdout.replace("\r", "").splitlines()[-60:]]
    start = next((i for i in range(len(lines) - 1, -1, -1) if lines[i].startswith(PROMPT)), None)
    if any(q in x for q in QUESTION_MARKERS for x in lines[-40:]):
        return "a question is on its screen"
    if r.returncode or start is None or not any(len(x) > 9 and set(x) <= set("\u2500\u2501\u2550") for x in lines[start + 1:]):
        return "its input box can't be seen"
    return "unsent text is in its input box" if _input_of(r.stdout)["draft"] else None


def question_pending(slot):
    """A question or menu waits on the agent's screen (or herdr reports it blocked), or a person's
    unsent draft sits in its input box: typing into the pane would answer or mangle either."""
    if not slot:
        return False
    if slot.get("status") == "blocked":
        return True
    pane = slot.get("pane_id")
    if not pane:
        return False
    try:
        r = subprocess.run(["herdr", "pane", "read", pane], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return False
    tail = "\n".join(r.stdout.splitlines()[-40:])
    return any(q in tail for q in QUESTION_MARKERS) or draft_pending(slot)


# A loop's session that can't reach the API: its /loop ticks fail at once while the tab looks idle.
AUTH_FAIL = re.compile(r"Login expired|Please run /login|OAuth token (?:has )?expired|authentication_error|"
                       r"Invalid API key|API Error: 401|401 Unauthorized|Not logged in|Invalid bearer token", re.I)
LOOP_MARGIN_MIN = 60  # on top of a loop's longest normal gap between ticks


def screen_tail(pane, n=40):
    if not pane:
        return ""
    try:
        r = subprocess.run(["herdr", "pane", "read", pane], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return "\n".join(r.stdout.splitlines()[-n:])


def mtime(path):
    try:
        return os.path.getmtime(path) if path else None
    except OSError:
        return None


def transcript_of(slot):
    """The Claude Code transcript of a slot's session (CLAUDE_CONFIG_DIR, else ~/.claude), or None."""
    import glob
    sid = ((slot.get("agent") or {}).get("agent_session") or {}).get("value")
    if not sid:
        return None
    root = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    files = glob.glob(os.path.join(root, "projects", "*", f"{sid}.jsonl"))
    return max(files, key=os.path.getmtime) if files else None


def last_reply(tail):
    """The latest response on a Claude Code screen: from its last "●" line to the next prompt or status
    line. An auth error higher up is old scrollback from before someone ran /login."""
    lines = tail.splitlines()
    i = next((k for k in range(len(lines) - 1, -1, -1) if lines[k].lstrip().startswith("●")), None)
    if i is None:
        return ""
    end = next((k for k in range(i + 1, len(lines)) if lines[k].lstrip().startswith(("❯", "✻", "─"))), len(lines))
    return "\n".join(lines[i:end])


def standing_loops(cfg):
    """A project's standing tabs: {name: (tick file or None, minutes allowed without a tick, how to
    restart its loop)}. Tick signals: the orchestrator's watcher snapshot (the watcher writes it each
    poll and ends within its hourly heartbeat, so a loop that stopped re-arming leaves it stale), the
    QC Agent's heartbeat (`agent-qc next`) and the Design Lead's (`design-lead status`), each taken
    with the loop's own transcript, whichever is newer. The manager and Human Review tabs have no
    tick: only their screen is checked."""
    import pdo_config
    p, st = cfg["project"], cfg["state_dir"]
    out = {f"Orchestrator ({p})": (os.path.join(st, f"{p}-watch.json"), 60 + LOOP_MARGIN_MIN,
                                   f"type `/loop {cfg.get('orchestrate_skill') or 'project-orchestrate'} project={p}` in its tab")}
    if cfg.get("agent_qc_ports"):
        busy = os.path.exists(os.path.join(pdo_config.agent_qc_dir(cfg), "in-progress.json"))
        out[f"QC Agent ({p})"] = (os.path.join(pdo_config.agent_qc_dir(cfg), "heartbeat"), (120 if busy else 30) + LOOP_MARGIN_MIN,
                                  f"`pdo start-agent-qc --project {p}` (restarts its /loop)")
    dl = cfg.get("design_lead")
    if dl:
        out[dl["name"]] = (os.path.join(st, "design-lead", f"{p}.heartbeat"), 30 + LOOP_MARGIN_MIN,
                           f"type `/loop {dl.get('skill') or 'project-design-lead'} project={p}` in its tab")
    for name in (cfg.get("manager"), f"Human Review ({p})"):
        if name:
            out.setdefault(name, (None, None, None))
    return out


def loops_down(cfgs, snap=None, now=None, read=screen_tail, rows=None):
    """Standing loops that are down, as [{project, workspace, reason, fix}]. Read-only: screens are
    read, never typed into. Down: a login or API auth failure in its latest reply (every tick then fails
    in 0 s while the tab looks idle or done), or, for a loop with a tick signal, no tick for longer
    than its interval plus LOOP_MARGIN_MIN while it isn't working. A missing tick file (never ticked
    yet) and a closed tab aren't flagged. The intake tab ("intake") is checked once, on its screen.
    A session with a /loop in its own record is judged by that instead (pdo_loops.survey, rows)."""
    import pdo_loops
    now = now or __import__("time").time()
    snap = slots() if snap is None else snap
    by_name = {s.get("name"): s for s in snap if s.get("name")}
    out, seen = [], set()
    known = {x["workspace"]: x for x in (pdo_loops.survey(cfgs, snap, now) if rows is None else rows) if x["state"] != "unknown"}
    tabs = [(c["project"], name, spec) for c in cfgs for name, spec in standing_loops(c).items()]
    tabs.append(("", "intake", (None, None, None)))
    named = {t[1] for t in tabs}
    tabs += [(x["project"] or "", n, (None, None, None)) for n, x in known.items() if n not in named]
    for project, name, (tick, allowed, restart) in tabs:
        s = by_name.get(name)
        if not s or name in seen:
            continue
        seen.add(name)
        m = AUTH_FAIL.match(last_reply(read(s.get("pane_id")) or "").lstrip(" ●").strip())
        if m:
            out.append({"project": project, "workspace": name, "reason": f"login or API auth failure on screen (\"{m.group(0)}\")",
                        "fix": "run /login in its tab, then restart its loop" + (f": {restart}" if restart else "")})
            continue
        if name in known:
            if known[name]["state"] == "overdue":
                out.append({"project": project, "workspace": name, "reason": known[name]["reason"],
                            "fix": f"read its tab; if nothing waits there, `pdo loops rearm \"{name}\"`"})
            continue
        if not tick or s.get("status") == "working":
            continue
        # the newest of its tick file and its own transcript (every tick, even one that skips the
        # tick command, writes to it)
        stamps = [x for x in (mtime(tick), mtime(transcript_of(s))) if x]
        if not stamps:
            continue
        age = (now - max(stamps)) / 60
        if age > allowed:
            out.append({"project": project, "workspace": name, "reason": f"no tick for {age / 60:.1f}h (expected every {allowed - LOOP_MARGIN_MIN} min)",
                        "fix": f"read its tab; if its /loop has ended, {restart}"})
    return out


def exit_agent(pane, wait=30):
    """/exit a Claude agent in <pane> and wait until herdr no longer lists it. True when it's gone."""
    import time
    call("agent", "prompt", pane, "/exit")
    for _ in range(wait):
        time.sleep(1)
        got = (call("agent", "list") or {}).get("agents")
        if got is not None and not any(a.get("pane_id") == pane for a in got):  # no answer isn't "gone"
            return True
        if exit_dialog(pane):  # a /loop wakeup is pending; it can take a while to draw, so look each pass
            call("pane", "send-keys", pane, "enter")
    if exit_dialog(pane):  # never leave it stuck at the dialog: Esc is "Stay"
        call("pane", "send-keys", pane, "esc")
    return False


def exit_dialog(pane):
    """True when <pane> shows Claude Code's /exit dialog ("Exit and stop tasks" is option 1)."""
    try:
        r = subprocess.run(["herdr", "pane", "read", pane], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return "Exit and stop tasks" in "\n".join(r.stdout.splitlines()[-15:])


def close(slot):
    """Close an agent's tab (the workspace goes only if this was its last tab)."""
    if not slot or not slot.get("tab_id"):
        return False
    return call("tab", "close", slot["tab_id"]) is not None


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    if cmd == "find" and len(rest) == 1:
        s = find(rest[0])
        if not s:
            return 1
        print(json.dumps(s))
    elif cmd == "names":
        for s in slots():
            if s["name"]:
                print(s["name"])
    elif cmd == "slots":
        print(json.dumps(slots()))
    elif cmd == "place" and len(rest) == 3:
        p = place(*rest)
        if not p or not p.get("pane_id"):
            print("herdr-agent: could not open a place for the agent", file=sys.stderr)
            return 1
        print(json.dumps(p))
    elif cmd == "draft" and len(rest) in (1, 2):
        pane = rest[1] if rest[0] == "--pane" and len(rest) == 2 else None
        if pane is None:
            snap = slots() if len(rest) == 1 else []
            # the tab label, else herdr's agent name (e.g. orchestrator-acme, review-acme)
            s = find(rest[0], snap) or next((x for x in snap if (x.get("agent") or {}).get("name") in
                                             (rest[0], agent_name(rest[0]))), None)
            if not s:
                return 2
            pane = s.get("pane_id")
        got = read_input(pane)
        if got["draft"]:
            print("draft: " + got["draft"])
        if got["suggestion"]:
            print("suggestion: " + got["suggestion"])
        return 0 if got["draft"] else 1
    elif cmd == "loops" and (not rest or (len(rest) == 2 and rest[0] == "--project")):
        sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
        import pdo_config
        if rest:
            cfgs = [pdo_config.load(rest[1], "herdr-agent")]
        else:
            cfgs = [c for c in (pdo_config.try_load(p)[0] for p in pdo_config.projects()) if c]
        print(json.dumps(loops_down(cfgs)))
    elif cmd == "agent-name" and len(rest) == 1:
        print(agent_name(rest[0]))
    elif cmd == "agent-name" and len(rest) == 3 and rest[0] == "--issue":
        print(issue_agent_name(rest[1], rest[2]))
    elif cmd == "name-agent" and len(rest) == 2:
        why = name_agent(*rest)
        if why:
            print(f"warning: herdr didn't take the agent name {agent_name(rest[1])} for {rest[0]}: {why}", file=sys.stderr)
            return 1
    elif cmd == "close" and len(rest) == 1:
        return 0 if close(find(rest[0])) else 1
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
