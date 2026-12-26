"""pdo_team — start and shut down a project's team from a dashboard: its standing tabs (Repo Manager, Design Lead, orchestrator, QC Agent, Human Review)
and, for a shutdown, its builders. A shutdown waits for every turn to end, and never commits, stashes, or deletes anything.

In <fleet folder>/team/, per project:
  <p>.hold.json      while it is there, no builder starts or resumes for this team (bin/spawn and bin/resume-agent). Set by `down`, lifted only by `up` and `keep`.
                     One that can't be read holds too
  <p>.run            locked by that process for as long as it lives: so nobody takes it for dead, or another one for it
  <p>.op.json        the start or shutdown that goes on, or the last one: a process of its own does it, and writes each step here
  <p>.keep           "stop the stopping", for one request: the shutdown reads it before every step. No lock holds it up
  <p>.starting/      a file for each builder that is past the hold's check, and not yet in agents/: a shutdown counts it as a builder
  <p>.on-request.json  the tabs that a start of the team leaves out, {part: {by, why, at}}. It says nothing about a tab that runs, or about who is the lead
  tabs/<name>.json   which tab and which program the engine started under this name. Without it, a tab isn't the engine's to close
"""
import contextlib
import fcntl
import glob
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import uuid

sys.dont_write_bytecode = True  # keep the engine checkout free of __pycache__
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import pdo_config  # noqa: E402
import pdo_handoff  # noqa: E402
import pdo_herdr  # noqa: E402
from pdo_card import CHANGED, FAILED, NOT_ALLOWED, REFUSED, USAGE, Stop, mod, sha, trial  # noqa: E402

BUSY = 5
PART_MB = 700  # a standing tab, roughly
PASS, CALM = 10, 2  # seconds between two looks, and how many looks in a row must find a tab idle
PARTS = ("manager", "design_lead", "orchestrator", "qc_agent", "human_review")  # the order of a start
STARTERS = {"manager": "start-manager", "design_lead": "start-design-lead", "orchestrator": "start-orchestrator", "qc_agent": "start-agent-qc", "human_review": "start-qc"}
OPEN_START = 120  # seconds in which a program that starts in a tab is still the one that the engine started there


class Unread(Exception):
    """Something isn't known, so nothing is stopped or shown as down because of it."""


# ---------- files ----------

def folder():
    return os.path.join(pdo_config.fleet_dir(), "team")


def file_of(project, what):
    if not re.fullmatch(r"[\w.-]{1,100}", project):
        raise Stop(USAGE, "no such team")
    return os.path.join(folder(), f"{project}.{what}")


def read(path):
    """The JSON in it, or None when it isn't there. Not readable: an error."""
    try:
        with open(path, encoding="utf-8") as f:
            d = json.load(f)
    except FileNotFoundError:
        return None
    if not isinstance(d, dict):
        raise ValueError(f"{os.path.basename(path)} has an unknown form")
    return d


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    pdo_config.write_atomic(path, data)


@contextlib.contextmanager
def lock(project):
    """Short: for the hold, a builder's start, and the beginning of `up` and `down`. Never held while something stops."""
    os.makedirs(folder(), exist_ok=True)
    with open(file_of(project, "lock") if project else os.path.join(folder(), "+all.lock"), "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def log(what, **more):
    """What happened stays so when the line can't be written."""
    try:
        os.makedirs(folder(), exist_ok=True)
        with open(os.path.join(folder(), "log.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": int(time.time()), "what": what, **more}, ensure_ascii=False) + "\n")
    except OSError:
        print("pdo team: the log can't be written", file=sys.stderr)


def born(pid):
    """The start time of a process, in the kernel's ticks, so that a reused number isn't taken for it. None when it's gone."""
    try:
        with open(f"/proc/{int(pid)}/stat", encoding="utf-8", errors="replace") as f:
            return int(f.read().rsplit(")", 1)[1].split()[19])
    except (OSError, ValueError, IndexError, TypeError):
        return None


def alive(d):
    return bool(d) and d.get("born") is not None and born(d.get("pid")) == d["born"]


def drop(path):
    with contextlib.suppress(FileNotFoundError):
        os.unlink(path)


# ---------- the hold ----------

def hold(project):
    """{by, at, request} while no builder may start for this team, else None. Not readable: held."""
    try:
        d = read(file_of(project, "hold.json"))
        return d and {"by": str(d["by"]), "at": int(d["at"]), "request": str(d["request"]), "over": d.get("over") is True, "before": d.get("before")}
    except (OSError, ValueError, KeyError, TypeError):
        return {"by": "unknown (its file can't be read)", "at": None, "request": None, "over": False, "before": None}


def why_held(project):
    h = hold(project)
    return f"the team of {project} is shut down, or is shutting down (by {h['by']}): `pdo team up` or `pdo team keep` ends that" if h else None


def begin(project, key, pid):
    """A builder's start passes the hold here, and is seen by a shutdown from now on. Returns why not, or None."""
    with lock(project):
        why = why_held(project)
        if not why:
            write(os.path.join(file_of(project, "starting"), urllib.parse.quote(key, safe="") + ".json"), {"key": key, "pid": pid, "born": born(pid), "at": int(time.time())})
        return why


def starting(project):
    """The keys (<Repo>-<n>) of the builders whose start goes on now."""
    out = []
    for f in glob.glob(os.path.join(glob.escape(file_of(project, "starting")), "*.json")):
        try:
            d = read(f)
        except (OSError, ValueError):
            raise Unread("a builder's start can't be read") from None
        if alive(d):
            out.append(str(d["key"]))
        elif d:
            with contextlib.suppress(OSError):
                os.unlink(f)
    return sorted(out)


# ---------- which tab is the engine's ----------

def tab_file(name):
    return os.path.join(folder(), "tabs", urllib.parse.quote(name, safe=" ()") + ".json")


def launched(name, pane, since, until=None):
    """The engine starts <name> in this pane: once right away, so that a slow start has a record too, and once when it runs, with the narrower time. The
    program is known by its start time, so a /clear changes nothing, and one that a person starts there later is another one."""
    for last in (False, False, True):
        try:
            slot = next((s for s in slots() if s.get("pane_id") == pane), None)
            if not slot or not slot.get("tab_id"):
                raise Unread(f"the tab of {name} isn't found, so `pdo team down` won't close it")
            return write(tab_file(name), {"name": name, "tab_id": slot["tab_id"], "from": since - 2, "to": (until or time.time()) + 2})
        except Unread:
            if last:
                raise
            time.sleep(1)


def ours(slot):
    """Is this standing tab the one that the engine started? Same tab, same program. None: that can't be told now."""
    try:
        d = read(tab_file(slot["name"]))
        if not d or d["tab_id"] != slot["tab_id"]:
            return False
        p = pdo_handoff.process(slot)
        return d["from"] <= p["startedAt"] <= d["to"] if p else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def slots():
    """Every tab. An error, never an empty list, when herdr doesn't answer."""
    got = [(pdo_herdr.call(k, "list") or {}).get(f"{k}s") for k in ("workspace", "tab", "agent")]
    if any(g is None for g in got):
        raise Unread("herdr doesn't answer")
    return pdo_herdr.slots(*got)


# ---------- the team ----------

def configs():
    out = {}
    for t in pdo_config.team_index():
        cfg = pdo_config.cached_load(t["project"])
        if cfg and (cfg.get("team_kind") or "full") == "full" and not cfg.get("team_keep_up") and cfg.get("manager") not in never(cfg):
            out[t["project"]] = cfg
    return out


def never(cfg):
    return {"CEO", "intake", "System Manager", cfg.get("system_manager_workspace") or "System Manager"}


def names_of(cfg):
    """{part: its tab's name} for the parts that this project has."""
    p, out = cfg["project"], {}
    if cfg.get("manager") and cfg["manager"] != f"Orchestrator ({p})":
        out["manager"] = cfg["manager"]
    if (cfg.get("design_lead") or {}).get("name"):
        out["design_lead"] = cfg["design_lead"]["name"]
    out["orchestrator"] = f"Orchestrator ({p})"
    if cfg.get("agent_qc_ports"):
        out["qc_agent"] = f"QC Agent ({p})"
    out["human_review"] = f"Human Review ({p})"
    return {k: v for k, v in out.items() if v not in never(cfg)}


def is_claude(slot):
    return bool(slot) and (slot.get("agent") or {}).get("agent") == "claude"


def parts_of(cfg, snap):
    """[(part, name, slot or None)]. Human Review may still have its old name."""
    out = []
    for part, name in names_of(cfg).items():
        slot = pdo_herdr.find(name, snap)
        if part == "human_review" and not is_claude(slot) and is_claude(pdo_herdr.find(f"QC ({cfg['project']})", snap)):
            name = f"QC ({cfg['project']})"
            slot = pdo_herdr.find(name, snap)
        out.append((part, name, slot if is_claude(slot) else None))
    return out


def repos_of(cfg):
    return set(cfg["repo_root"]) - set(cfg.get("self_managed_repos") or []) - set(pdo_config.managed_elsewhere(cfg))


def session_of(slot):
    return ((slot.get("agent") or {}).get("agent_session") or {}).get("value")


def builders_of(cfg, snap):
    """([(key, record, slot)] of the builders whose tab and session fit the engine's record, [name] of tabs that only look like one)."""
    known, repos, by_tab = [], repos_of(cfg), {s["tab_id"]: s for s in snap if s.get("tab_id")}
    for f in sorted(glob.glob(os.path.join(glob.escape(cfg["state_dir"]), "agents", "*.json"))):
        try:
            m = read(f)
        except (OSError, ValueError):
            raise Unread(f"the record {os.path.basename(f)} can't be read") from None
        if not m or m.get("repo") not in repos or m.get("hibernated_at") or not m.get("tab_id"):
            continue
        slot = by_tab.get(m["tab_id"])
        if is_claude(slot) and m.get("session_id") and (session_of(slot) == m["session_id"] or pdo_handoff.cleared_from(slot, m["session_id"])):
            known.append((f"{m['repo']}-{m['number']}", m, slot))
    tabs = [s["tab_id"] for _, _, s in known]
    known = [k for k in known if tabs.count(k[2]["tab_id"]) == 1]  # two records of one tab: at least one is wrong
    tabs = {s["tab_id"] for _, _, s in known}
    alike = [s["name"] for s in snap if s.get("tab_id") not in tabs and is_claude(s) and (x := re.match(r"(\S+)-(\d+) ", s["name"] or "")) and x[1] in repos]
    return known, alike


# ---------- has a turn ended ----------

def asks(slot):
    """Why this tab mustn't be closed or typed into now, by its screen, or None: a question, a permission prompt, unsent text, or a screen that can't be read."""
    why = pdo_herdr.typing_hold(slot)
    if why and slot.get("status") == "blocked":
        return "a question is open in its tab"
    return why


def busy(slot, loops=False, waits=False):
    """Why its turn hasn't ended, or None. loops: a tab that always has a background command or a session job of its own (its /loop and watcher).
    waits: a tab whose background command may be one that only waits for another agent."""
    if slot.get("status") not in ("idle", "done", "blocked"):
        return "it is working"
    import pdo_refresh
    path, p = pdo_herdr.transcript_of(slot), pdo_handoff.process(slot)
    if not path or not p:
        return "its session can't be read"
    if p["status"] != "idle" and not (p["status"] == "shell" and (loops or waits and only_waits(p["pid"]))):
        return "a background command is still running" if p["status"] == "shell" else "it is working"
    return "a helper agent is running, or has just ended" if pdo_refresh.helpers(path) else None


def session_jobs(slot):
    """The number of its session jobs (reminders, a /loop) that are still to come. An error when that can't be read."""
    path, p = pdo_herdr.transcript_of(slot), pdo_handoff.process(slot)
    if not path or not p:
        raise Unread("its session can't be read")
    return len(pdo_handoff.jobs(path, p["startedAt"]))


# A builder's own tools and dev servers end with it. They are known by the program and its first words, never by a path: a folder may be called anything.
# Whatever else runs may be a test run, a build, or a job, also with an open port, and a shutdown waits for it.
MCP = re.compile(r"(^|[-/@_])mcp([-_]server)?$|^(mcp[-_])?server[-_][\w-]*mcp$|^mcp[-_]server[-_][\w-]+$|^@modelcontextprotocol/server-", re.I)
MCP_START = re.compile(r"-.*|.*[/.:].*|serve|server|start|run|stdio|http|sse|mcp", re.I)  # its first word, if it has one: any other word may be a job of it
MCP_FILES = {"index", "cli", "main", "server", "stdio"}
LANGUAGE = re.compile(r"language[-_]?server|langserver|^tsserver$", re.I)
BROWSER = re.compile(r"^(chrome|chromium|google-chrome|headless_shell|chrome-headless-shell|chrome_crashpad(_handler)?)$")
BROWSER_JOB = re.compile(r"--(print-to-pdf|screenshot|dump-dom)")
SHELL = re.compile(r"^(ba|z|da)?sh$")
SESSION_SHELL = re.compile(r"source \S*/snapshot-\S+ .* && eval '(herdr agent wait [\w .:/-]+)'( 2>&1)?( < /dev/null)? && pwd -P >\| \S+", re.S)  # how a session starts a command
SCRIPT = re.compile(r"[\w.-]{1,60}\.([cm]?[jt]s|py|sh|dll)")
VERBS = {"run", "exec", "x", "test", "t", "build", "watch", "compose", "up", "start", "dev", "serve", "install", "ci", "restore", "publish"}


def simple(argv):
    """Is it a shell for one single command, with nothing that comes after it, and nothing that is read from elsewhere?"""
    if not argv or not SHELL.search(os.path.basename(argv[0])) or argv[1:2] != ["-c"] or len(argv) < 3:
        return False
    return bool(SESSION_SHELL.fullmatch(argv[2])) or not re.search(r"[;&|\n`<>(){}]|^\s*(\.|source|eval)\s", argv[2])


def argv_of(pid):
    """Its words. A program that wrote a title of its own (npm, a browser) has them in one piece."""
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            words = f.read().decode(errors="replace").rstrip("\0 ").split("\0")
    except OSError:
        return []
    return words[0].split() if len(words) == 1 else words


def program(argv):
    """(names, the words after it): the package and command for something from node_modules, else the file's name."""
    base = os.path.basename
    if not argv:
        return set(), []
    name, rest = argv[0], argv[1:]
    if re.fullmatch(r"node(js)?|bun|python[\d.]*", base(name)):
        while rest and rest[0].startswith("-"):
            if rest[0] == "-m" and len(rest) > 1:
                return {rest[1]}, rest[2:]
            if rest[0] in ("-c", "-e", "-p", "--eval", "--print"):
                return {base(name)}, rest
            rest = rest[2 if rest[0] in ("-r", "--require", "--import", "--loader", "-X", "-W") else 1:]
        if not rest:
            return {base(name)}, []
        name, rest = rest[0], rest[1:]
    if "node_modules/" in name:
        part = name.rsplit("node_modules/", 1)[1].split("/")
        file = re.sub(r"\.[cm]?js$", "", part[-1])
        return ({file} if part[0] == ".bin" else {"/".join(part[:2]) if part[0].startswith("@") else part[0], file}), rest
    return {re.sub(r"^(npm-cli|npx-cli|yarn|pnpm)\.[cm]?js$", r"\1", base(name))}, rest


def is_tool(names, rest, listens=False):
    """Is this one of the known tools and dev servers? listens: something of it has an open port."""
    if names & {"npx", "npx-cli", "uvx"} or names & {"npm", "npm-cli"} and rest[:1] in (["exec"], ["x"]):
        rest = rest if names & {"npx", "npx-cli", "uvx"} else rest[1:]
        while rest and rest[0] in ("-y", "--yes", "-q", "--quiet", "--"):
            rest = rest[1:]
        return bool(rest) and not rest[0].startswith("-") and is_tool({re.sub(r"(?<=.)@[^/@]*$", "", rest[0])}, rest[1:])
    first = rest[0] if rest else ""
    if "vite" in names:
        return not {"build", "optimize"} & set(rest)
    if "dotnet" in names:  # a console job is started with the same words, so only one that serves something is known
        return listens and (first == "run" or first == "watch" and not {"test", "vstest", "build", "msbuild", "publish", "pack"} & set(rest)) or first.endswith("LanguageServer.dll")
    if any(BROWSER.search(n) for n in names):  # one that prints a page, for instance, does a job
        return not any(BROWSER_JOB.match(w) for w in rest)
    if any(MCP.search(n) for n in names):
        return all(MCP.search(n) or n in MCP_FILES for n in names) and (not first or bool(MCP_START.fullmatch(first)))
    return bool("ng" in names and first in ("serve", "s") or "webpack" in names and first == "serve" or "next" in names and first == "dev" or names & {"webpack-dev-server", "next-server"}
                or "esbuild" in names and re.match(r"--serv(e|ice)\b", first)
                or any(LANGUAGE.search(n) and not re.search(r"\.\w{1,4}$", n) for n in names))


def said(argv):
    """A program in a few words: its name, and for a few known ones the script or the subcommand. Nothing else, since any other word may be a password."""
    name = os.path.basename(argv[0]) if argv else ""
    if not re.fullmatch(r"[\w.+-]{1,40}", name):
        return "a program without a clear name"
    if re.fullmatch(r"node(js)?|bun|python[\d.]*|(ba|z|da)?sh", name):
        more = [os.path.basename(w) for w in argv[1:2]]
        return " ".join([name, *(w for w in more if SCRIPT.fullmatch(w))])
    if name in ("npm", "npx", "yarn", "pnpm", "dotnet", "docker", "ng", "vite", "next", "make", "cargo", "go"):
        for w in argv[1:3]:
            if w not in VERBS:
                break
            name += " " + w
    return name


def listening():
    r = subprocess.run(["ss", "-ltnpH"], capture_output=True, text=True, timeout=20)
    return {int(x) for x in re.findall(r"pid=(\d+)", r.stdout)}


def programs(cfg, m):
    """(what runs for this builder and isn't known as one of its tools or servers, in a few words, or None; the first program of all; the known ones)."""
    h = mod("hibernate")
    h.QC_PORTS = set(cfg["qc_ports"]) | set(cfg.get("agent_qc_ports") or [])
    procs = h.side_processes(tree_of(cfg, m), m["session_id"], os.path.join(cfg["worktree_parent"].get(m["repo"], "/nonexistent"), cfg["qc_worktree"]), keep_mcp=False)
    words = {p["pid"]: argv_of(p["pid"]) for p in procs}
    words = {k: v for k, v in words.items() if v}  # it has ended meanwhile
    kids = {k: [p["pid"] for p in procs if p["ppid"] == k and p["pid"] in words] for k in words}
    ports = listening() if words else set()

    def below(k):
        return {k}.union(*(below(c) for c in kids[k]))
    fine = {k for k, v in words.items() if is_tool(*program(v), listens=bool(below(k) & ports))}
    for _ in words:  # what a tool started belongs to it, and a shell or npm that only runs one such tool too
        fine |= {c for k in fine for c in kids[k]}
        for k, v in words.items():
            if kids[k] and set(kids[k]) <= fine and (simple(v) or program(v)[0] & {"npm", "npm-cli", "npx", "npx-cli", "yarn", "pnpm"}):
                fine.add(k)
    return (next((said(v) for k, v in words.items() if k not in fine), None), next((said(v) for v in words.values() if not SHELL.search(os.path.basename(v[0]))), None),
            [p for p in procs if p["pid"] in fine])


def only_waits(pid):
    """Does everything that runs in this session's background only wait for another agent (`herdr agent wait`)? Then nothing is lost when it ends."""
    up = {}
    for d in os.listdir("/proc"):
        if d.isdigit():
            with contextlib.suppress(OSError, ValueError, IndexError):
                with open(f"/proc/{d}/stat", encoding="utf-8", errors="replace") as f:
                    up.setdefault(int(f.read().rsplit(")", 1)[1].split()[1]), []).append(int(d))
    ends, todo = [], [pid]
    while todo:
        k = todo.pop()
        v = argv_of(k)
        if k != pid and is_tool(*program(v)):
            continue
        if k != pid and v and os.path.basename(v[0]) == "herdr" and v[1:3] == ["agent", "wait"]:
            ends.append(k)
        elif k != pid and not (simple(v) and up.get(k)):  # something else, or a shell that has more to do after it
            return False
        else:
            todo += up.get(k, [])
    return bool(ends)


def tree_of(cfg, m):
    t = m.get("worktree") or m.get("cwd") or ""
    return "" if t in cfg["repo_root"].values() else t


def unsaved(cfg, m):
    """{uncommitted, unpushed}: numbers, or None when it can't be read. It doesn't disturb the builder: git takes no lock for it."""
    def git(*a):
        try:
            r = subprocess.run(["git", "--no-optional-locks", "-C", tree, *a], capture_output=True, text=True, timeout=10)
            return r.stdout if r.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            return None
    tree = tree_of(cfg, m)
    files = git("status", "--porcelain") if tree else None
    ahead = git("rev-list", "--count", "@{upstream}..HEAD") if tree else None
    if tree and ahead is None:  # never pushed: what no branch on the remote has
        ahead = git("rev-list", "--count", "HEAD", "--not", "--remotes")
    return {"uncommitted": None if files is None else len(files.splitlines()), "unpushed": int(ahead) if ahead and ahead.strip().isdigit() else None}


def in_git_step(cfg, m):
    """A rebase, merge, or the like that has begun in its worktree, or None."""
    why = pdo_config.git_hold(tree_of(cfg, m))
    return why if why and "in progress" in why else None


# ---------- the plan ----------

def op_of(project):
    """The last start or shutdown: {dir, state, request, pid, born, at, steps}, or None."""
    try:
        return read(file_of(project, "op.json"))
    except (OSError, ValueError):
        return {"dir": None, "state": "unknown", "steps": []}


def running(project):
    """Does a process start or stop this team now? By the lock that it holds while it lives, not by what is written in a file."""
    try:
        with open(file_of(project, "run"), encoding="utf-8") as f:
            fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except FileNotFoundError:
        return False
    except OSError:  # held, or not readable
        return True
    return False


def unfinished(cfg):
    """A shutdown that died, or herdr's lost answer, can leave a builder's record at "closing". Its tab is gone: finish the record. Its tab is there, or the
    builder has another session now: take the mark away. Returns {key: its tab's name} of the finished ones."""
    out = {}
    for f in glob.glob(os.path.join(glob.escape(cfg["state_dir"]), "agents", "*.json")):
        with contextlib.suppress(OSError, ValueError, KeyError, TypeError):
            m = read(f)
            if not m or not m.get("closing") or m.get("repo") not in cfg["repo_root"] or f"{m['repo']}-{m['number']}" in starting(cfg["project"]):
                continue
            with contextlib.closing(pdo_config.meta_lock(cfg["state_dir"], m["repo"], m["number"])):
                m = read(f)  # as it is under the lock, and the tabs as they are now
                c = m.get("closing")
                if c and c["tab_id"] == m.get("tab_id") and c.get("of") == m.get("session_id") and not any(s.get("tab_id") == c["tab_id"] for s in slots()):
                    asleep(f, m)
                    out[f"{m['repo']}-{m['number']}"] = m.get("name")
                elif c:
                    del m["closing"]
                    write(f, m)
    return out


def asleep(f, m):
    c = m.pop("closing")
    write(f, {**m, "session_id": c["session"], "hibernated_at": c["at"], "hibernate_reason": "shutdown", "workspace_id": None, "pane_id": None, "tab_id": None})


def on_request(project):
    """{part: why, with who said it} for the tabs that only start by hand. An error when it can't be read: then no team start may guess."""
    try:
        d = read(file_of(project, "on-request.json")) or {}
        return {str(k): f"Only on request, set by {v['by']}: {v['why']}" for k, v in d.items()}
    except (OSError, ValueError, KeyError, TypeError):
        raise Unread("which tabs start only on request can't be read") from None


def set_on_request(teams, tab, by, why=None, clear=False, remote=None):
    """Mark one tab of a team, or take its mark away. An agent may do it on the word of the human or the CEO: it stops nothing, and starts nothing."""
    if remote is not None:
        raise Stop(NOT_ALLOWED, "not from a remote device")
    for what, text in (("--by", by), ("--why", why)):
        if text is None and what == "--why":
            continue
        if not text.strip() or len(text) > 200 or not text.isprintable():
            raise Stop(USAGE, f"{what} is one line of plain text, up to 200 characters")
    p, cfgs = next(iter(asked_for(teams, False))), configs()
    if len(teams) != 1 or p not in cfgs:
        raise Stop(USAGE, "one team of this command: --team <team>")
    part = next((k for k, n in names_of(cfgs[p]).items() if tab in (k, n)), None)
    if not part or part == "manager":
        raise Stop(USAGE, f"--tab is one of these: {', '.join(n for k, n in names_of(cfgs[p]).items() if k != 'manager')}")
    with lock(p):
        try:
            d = read(file_of(p, "on-request.json")) or {}
        except (OSError, ValueError):
            raise Stop(FAILED, "the marks can't be read; nothing was changed") from None
        old, new = d.get(part), None if clear else {"by": by.strip(), "why": why.strip(), "at": int(time.time())}
        if (old is None) == clear and (clear or [old.get("by"), old.get("why")] == [new["by"], new["why"]]):
            return {"result": "already", "teams": status([p])["teams"]}
        d.pop(part, None)
        write(file_of(p, "on-request.json"), {**d, part: new} if new else d)
    log("on-request", team=p, part=part, name=names_of(cfgs[p])[part], cleared=clear, by=by.strip(), why=(why or "").strip() or None)
    return {"result": "done", "teams": status([p])["teams"]}


def follows(cfg):
    """What comes after a start: the orchestrator starts builders by itself, from this floor on, and so many."""
    import pdo_issue
    import pdo_p4
    floor = pdo_issue.World.floor(None, cfg)
    slots_now = most(cfg)
    return {"floor": f"P{floor}" if floor < 5 else None, "max_builders": slots_now, "p4": pdo_p4.mode(cfg["project"])}


def most(cfg):
    """How many builders at a time: its own number, or the sum of its repos' numbers, as `pdo slots` changed them. None: no limit is set."""
    by = dict(cfg.get("max_active_by_repo") or {})
    all_ = cfg.get("max_active")
    with contextlib.suppress(OSError):
        with open(os.path.join(cfg["state_dir"], f"{cfg['project']}-slots"), encoding="utf-8") as f:
            for k, v in re.findall(r"(?m)^([^=\n]+)=(\d+)$", f.read()):
                if k == "*":
                    all_ = int(v)
                else:
                    by[k] = int(v)
    return all_ if all_ is not None else sum(int(v) for v in by.values()) if by else None


def row(cfg, snap, deep):
    """The team as `pdo team status` shows it. deep: with the plans and their revisions, which looks into worktrees and sessions."""
    p, op, held = cfg["project"], op_of(cfg["project"]), hold(cfg["project"])
    paused = cfg.get("team_paused") or None
    out = {"team": p, "state": None, "since": None, "error": None, "stalled": False, "held": bool(held), "everyone": not paused, "everyone_why_not": paused and f"paused on purpose: {paused}",
           "parts": [], "waits": [], "last": None, "up": {"can": False, "why_not": None, "revision": None, "starts": [], "not_run": [], "then": None, "memory_mb": None, "paused_why": paused},
           "down": {"can": False, "why_not": None, "revision": None, "stops": [], "builders": [], "stays": []}}
    try:
        if snap is None:
            raise Unread("herdr doesn't answer")
        parts, (builders, alike), begun = parts_of(cfg, snap), builders_of(cfg, snap), starting(p)
    except Unread as e:
        out["error"] = out["up"]["why_not"] = out["down"]["why_not"] = str(e)
        return out
    try:
        left_out, unread = on_request(p), None
    except Unread as e:  # a shutdown doesn't need it
        left_out, unread = {}, f"{str(e)[0].upper()}{str(e)[1:]}."
    left_out = {k: left_out[k] for k, _, s in parts if k in left_out and not s}
    out["parts"] = [{"part": k, "name": n, "state": "up" if s else "down", "why": left_out.get(k)} for k, n, s in parts]
    if op:
        out["since"], out["last"] = op.get("at"), {"direction": op.get("dir"), "state": op.get("state"), "at": op.get("at"), "steps": op.get("steps") or []}
    ups, goes = sum(bool(s) for _, _, s in parts), running(p)
    out["state"] = (op["state"] if op and op.get("state") in ("starting", "stopping") else "stopping" if held else "starting") if goes else "up" if ups and ups + len(left_out) == len(parts) else "down" if not ups and not builders and not begun else "partly"
    if op and op.get("state") in ("starting", "stopping", "unknown") and not goes:
        out["stalled"] = True
        out["state"] = op["state"] if op["state"] == "stopping" else out["state"]
    if goes or out["stalled"]:
        out["waits"] = [s for s in (op or {}).get("steps") or [] if s.get("state") == "waits"]
    pause = pdo_config.new_work_paused()
    missing = [n for k, n, s in parts if not s and k not in left_out]
    up, down = out["up"], out["down"]
    up["why_not"] = "It is being started or shut down now." if goes else "All new work is paused." if pause else unread if unread else "Everything runs already." if not missing and not held else None
    down["why_not"] = "It is being started or shut down now." if goes else "Nothing runs." if not ups and not builders and not begun else None
    up["can"], down["can"] = not up["why_not"], not down["why_not"]
    if not deep:
        return out
    # up
    up.update(starts=missing, memory_mb=PART_MB * len(missing), then=follows(cfg),
              not_run=[{"name": n, "why": left_out[k]} for k, n, _ in parts if k in left_out]
              + ([{"name": "the project's own start script", "why": "It only runs from a terminal."}] if cfg.get("team_up_hook") else []))
    if up["can"]:
        up["revision"] = sha([p, "up", missing, up["then"], paused, bool(held), *([sorted(left_out.items())] if left_out else [])])
    # down
    for part, name, slot in parts:
        if not slot:
            continue
        if not (mine := ours(slot)):
            down["stays"].append({"name": name, "why": "For now: its session can't be read." if mine is None else "The engine has no record that it started this tab.", "for_good": mine is False})
        elif (why := asks(slot)) and slot["status"] in ("idle", "done", "blocked"):
            down["stays"].append({"name": name, "why": f"For now: {why}.", "for_good": False})
        else:
            down["stops"].append({"name": name, "how": "after its turn", "why": about(part, slot)})
    down["stops"] += [{"name": s["name"], "how": "after the builders", "why": s["why"]} for s in stacks(cfg)]
    for key, m, slot in builders:
        ref, title = f"{cfg['org']}/{m['repo']}#{m['number']}", re.sub(r"^\S+-\d+ ", "", slot["name"])
        jobs = None
        with contextlib.suppress(Unread, OSError, ValueError):
            jobs = session_jobs(slot)
        if jobs:
            down["stays"].append({"name": slot["name"], "why": f"It has {jobs} session job{'s' if jobs > 1 else ''} of its own still to come, which would be lost.", "for_good": True})
            continue
        why = asks(slot) if slot["status"] in ("idle", "done", "blocked") else None
        down["builders"].append({"ref": ref, "title": title, "how": "now" if not why and not busy(slot) else "after its turn", "why": why, **unsaved(cfg, m), "at": int(time.time())})
    have = {k for k, _, _ in builders}
    for key in begun:
        if key not in have:
            repo, n = key.rsplit("-", 1)
            down["builders"].append({"ref": f"{cfg['org']}/{repo}#{n}", "title": "", "how": "after its turn", "why": "It is starting now.", "uncommitted": None, "unpushed": None, "at": int(time.time())})
    down["stays"] += [{"name": n, "why": "Its name looks like a builder's, but the engine's record has another tab or session, or none.", "for_good": True} for n in alike]
    if down["can"]:
        some = lambda n: None if n is None else n > 0  # noqa: E731
        down["revision"] = sha([p, "down", sorted(s["name"] for s in down["stops"]), sorted([b["ref"], b["how"], some(b["uncommitted"]), some(b["unpushed"])] for b in down["builders"]),
                                sorted(s["name"] for s in down["stays"])])
    return out


def about(part, slot):
    if part != "manager":
        return None
    try:
        n = session_jobs(slot)
    except (Unread, OSError, ValueError):
        return "Its handoff isn't checked, and its reminders can't be read."
    return "Its handoff isn't checked." + (f" It has {n} reminder{'s' if n > 1 else ''} of its own, which end{'' if n > 1 else 's'} with it." if n else "")


def stacks(cfg):
    """The QC servers that run for this project."""
    s = mod("shutdown")
    return [{"name": f"{'agent' if agent else 'human'} QC servers ({cfg['project']})", "agent": agent, "why": f"They serve PR #{pr}."}
            for agent in (True, False) if (not agent or cfg.get("agent_qc_ports")) and (pr := s.qc_served(cfg, agent))]


def status(teams=None, deep=False):
    cfgs = configs()
    if teams and set(teams) - set(cfgs):
        raise Stop(USAGE, f"no such team for this command: {', '.join(sorted(set(teams) - set(cfgs)))}")
    try:
        snap = slots()
    except Unread:
        snap = None
    pause = pdo_config.new_work_paused()
    return {"at": int(time.time()), "paused": pause and f"All new work is paused, by {pause['by']}.", "teams": [row(c, snap, deep) for p, c in sorted(cfgs.items()) if not teams or p in teams]}


# ---------- up, down, keep ----------

def allowed(remote):
    t = trial()
    if remote is not None or not (t is not None and t.get("allow_agents") is True) and mod("priority").in_agent():
        raise Stop(NOT_ALLOWED, "only the human does this, at the desk: not from a remote device, and not inside an agent's session")


def asked_for(teams, with_revision):
    out = {}
    for t in teams:
        m = re.fullmatch(r"([\w.-]{1,100})(?:=([0-9a-f]{64}))?", t)
        if not m or bool(m[2]) != with_revision or m[1] in out:
            raise Stop(USAGE, "each team once: --team <team>=<revision> for up and down, --team <team> for keep")
        out[m[1]] = m[2]
    return out


def seen_before(request, digest):
    """Was this request ID used already? With other content it is refused."""
    f = os.path.join(folder(), "requests.json")
    try:
        old = (read(f) or {}).get(request)
    except (OSError, ValueError):
        raise Stop(FAILED, "the list of requests can't be read, so nothing was started or stopped") from None
    if old and old != digest:
        raise Stop(REFUSED, "this request ID was used for something else; nothing was started or stopped", reason="request")
    return bool(old)


def remember(request, digest):
    f = os.path.join(folder(), "requests.json")
    write(f, dict([*(read(f) or {}).items(), (request, digest)][-200:]))


def change(what, teams, request, everyone=False, remote=None):
    """`up` and `down`: check every plan again, then hand each team to a process of its own, and return at once."""
    try:
        request = str(uuid.UUID(request))
    except ValueError:
        raise Stop(USAGE, "--request must be a UUID") from None
    asked = asked_for(teams, True)
    try:
        allowed(remote)
        cfgs = configs()
        if set(asked) - set(cfgs):
            raise Stop(USAGE, f"no such team for this command: {', '.join(sorted(set(asked) - set(cfgs)))}")
        digest = sha([what, sorted(asked.items()), everyone])
        with contextlib.ExitStack() as stack:
            for p in [None, *sorted(asked)]:
                stack.enter_context(lock(p))
            if seen_before(request, digest):
                return {"result": "already", "teams": status(asked)["teams"]}
            going = [p for p in asked if running(p)]
            if going:
                raise Stop(BUSY, f"{', '.join(going)}: a start or shutdown goes on already; nothing else was started or stopped", reason="busy", teams=status(asked)["teams"])
            before = {}
            for p in asked:
                for what_ in ("hold.json", "op.json"):
                    with contextlib.suppress(FileNotFoundError), open(file_of(p, what_), "rb") as f:
                        before[(p, what_)] = f.read()
            try:
                for p in asked:
                    drop(file_of(p, "keep"))
                    if what == "down":  # the hold first, then the plan: so no builder can start in between. It remembers the one of a finished shutdown for `keep`
                        old = hold(p)
                        write(file_of(p, "hold.json"), {"by": "the human", "at": int(time.time()), "request": request, "before": finished(p, old) or None})
                with contextlib.suppress(Unread):
                    for p in asked:
                        unfinished(cfgs[p])
                rows = status(None if everyone else asked, deep=True)["teams"]
                if everyone and set(asked) != {r["team"] for r in rows if r["everyone"] and r[what]["can"]}:
                    raise Stop(CHANGED, "these aren't all the teams for this any more; nothing was started or stopped", reason="everyone", teams=rows)
                rows = [r for r in rows if r["team"] in asked]
                bad = [r["team"] for r in rows if not r[what]["can"] or r[what]["revision"] != asked[r["team"]]]
                if bad:
                    raise Stop(CHANGED, f"{', '.join(bad)}: something changed since it was shown; nothing was started or stopped", reason="revision", teams=rows)
                if what == "down" and (braked := [p for p in asked if (hold(p) or {}).get("request") != request]):
                    raise Stop(CHANGED, f"{', '.join(braked)}: `keep` ended this at once; nothing was stopped", reason="keep", teams=rows)
                for r in rows:
                    write(file_of(r["team"], "op.json"), {"dir": what, "state": "starting" if what == "up" else "stopping", "request": request, "pid": None, "at": int(time.time()), "steps": [],
                                                          "expect": [s["name"] for s in r["down"]["stops"]] + [b["ref"].split("/", 1)[1].replace("#", "-") for b in r["down"]["builders"]]})
                remember(request, digest)
            except BaseException:  # also a signal: this call leaves everything as it was, except what `keep` has changed meanwhile
                for p in asked:
                    mine = (op_of(p) or {}).get("request") == request
                    for what_ in ("op.json", "hold.json"):
                        f = file_of(p, what_)
                        with contextlib.suppress(OSError):
                            if what_ == "op.json" and not mine or what_ == "hold.json" and (what == "up" or (hold(p) or {}).get("request") != request):
                                continue
                            if (p, what_) not in before:
                                drop(f)
                            elif open(f, "rb").read() != before[(p, what_)]:
                                with open(f + ".back", "wb") as fh:
                                    fh.write(before[(p, what_)])
                                os.replace(f + ".back", f)
                    with contextlib.suppress(OSError):
                        if os.path.exists(file_of(p, "keep")) and (op_of(p) or {}).get("state") == "stopping":
                            write(file_of(p, "op.json"), {**op_of(p), "state": "kept"})
                raise
            if what == "up":
                for p in asked:
                    drop(file_of(p, "hold.json"))
            failed = [p for p in asked if not hand_over(p, request)]
    except Stop as e:
        log("refused", direction=what, teams=sorted(asked), request=request, code=e.code, reason=e.out.get("reason"))
        raise
    log(what, teams=sorted(asked), request=request, by="the human", everyone=everyone, failed=failed)
    return {"result": "started" if not failed else "partial", "teams": status(asked)["teams"]}


def hand_over(p, request):
    """Start the process that does it. It is no child of the caller's service, so a restart there doesn't end it."""
    args = [sys.executable, "-B", os.path.realpath(__file__), "run", p, request]
    keep = [k for k in os.environ if k.startswith(("PDO_", "HERDR", "XDG_")) and "TOKEN" not in k or k in ("PATH", "HOME", "CLAUDE_CONFIG_DIR", "LANG", "USER")]
    try:
        if trial() is None:
            r = subprocess.run(["systemd-run", "--user", "--collect", "--quiet", f"--unit=pdo-team-{p}-{request[:8]}", *(f"--setenv={k}" for k in keep), *args], capture_output=True, text=True, timeout=30)
            if r.returncode == 0:
                return wait_for(p)
        with open(file_of(p, "run.log"), "a", encoding="utf-8") as out:
            subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=out, stderr=out, start_new_session=True)
        return wait_for(p)
    except (OSError, subprocess.TimeoutExpired):
        return False


def wait_for(p):
    for _ in range(100):
        if (op_of(p) or {}).get("pid"):  # it has begun; it may even have ended
            return True
        time.sleep(0.1)
    return False


def finished(p, held):
    """The hold of a shutdown that has ended as planned: `up` lifts it, and `keep` leaves it. Else None."""
    if not held or not held["request"]:
        return None
    op = op_of(p) or {}
    if held["over"] or op.get("dir") == "down" and op.get("state") == "done" and op.get("request") == held["request"]:
        return {"by": held["by"], "at": held["at"], "request": held["request"], "over": True}
    return None


def keep(teams, request, remote=None):
    """The brake: end a shutdown that goes on, or that nobody works on any more, and lift its hold. No lock, no revision."""
    try:
        request = str(uuid.UUID(request))
    except ValueError:
        raise Stop(USAGE, "--request must be a UUID") from None
    asked = asked_for(teams, False)
    allowed(remote)
    if set(asked) - set(configs()):
        raise Stop(USAGE, "no such team for this command")
    did = []
    for p in asked:
        op, held = op_of(p) or {}, hold(p)
        stopping = op.get("dir") == "down" and op.get("state") == "stopping"
        # a hold that belongs to no finished shutdown is one that goes on, or that something left behind
        if not stopping and (not held or finished(p, held)):
            continue
        with contextlib.suppress(OSError):
            write(file_of(p, "keep"), {"request": op.get("request") if stopping else held["request"], "at": int(time.time())})
        try:  # another shutdown of a team that is down was only being checked: the hold from before stays
            if not (held and held["before"]) or held["request"] == op.get("request"):
                raise OSError
            write(file_of(p, "hold.json"), held["before"])
        except OSError:
            drop(file_of(p, "hold.json"))  # this alone is the brake too, and it works on a full disk
        if stopping and not running(p):
            with contextlib.suppress(OSError):
                write(file_of(p, "op.json"), {**op, "state": "kept"})
        did.append(p)
        with contextlib.suppress(Unread, OSError):
            if not running(p):
                unfinished(configs()[p])
    log("keep", teams=sorted(asked), request=request, by="the human", did=did)
    return {"result": "done" if did else "already", "teams": status(asked)["teams"]}


def confirm(teams, remote=None):
    """The human says, in a terminal, that the standing tabs that run now under these teams' names are the engine's: for tabs from before it kept a record."""
    asked = asked_for(teams, False)
    allowed(remote)
    cfgs = configs()
    if set(asked) - set(cfgs):
        raise Stop(USAGE, "no such team for this command")
    try:
        snap, did = slots(), []
    except Unread as e:
        raise Stop(FAILED, f"{e}; nothing was recorded") from None
    for p in asked:
        for _, name, slot in parts_of(cfgs[p], snap):
            q = slot and slot.get("tab_id") and pdo_handoff.process(slot)
            if q and not ours(slot):
                write(tab_file(name), {"name": name, "tab_id": slot["tab_id"], "from": q["startedAt"] - 2, "to": q["startedAt"] + 2})
                did.append(name)
    log("confirm", teams=sorted(asked), by="the human", did=did)
    return {"result": "done" if did else "already", "recorded": did, "teams": status(asked)["teams"]}


# ---------- the process that does it ----------

class Run:
    """One start or shutdown. Every step is written down before and after it."""
    def __init__(self, cfg, op):
        self.cfg, self.op, self.p, self.calm = cfg, op, cfg["project"], {}
        self.op["pid"] = os.getpid()
        self.save()

    def save(self):
        write(file_of(self.p, "op.json"), self.op)

    def step(self, name, state, why=None):
        """state: waits, stopped, started, stays, failed."""
        old = next((s for s in self.op["steps"] if s["name"] == name), None)
        if old and (old["state"], old["why"]) == (state, why):
            return
        if not old or old["state"] != state:
            log("step", team=self.p, request=self.op["request"], name=name, state=state, why=why)
        new = {"name": name, "state": state, "why": why, "at": int(time.time())}
        self.op["steps"] = [s for s in self.op["steps"] if s["name"] != name] + [new]
        self.save()

    def kept(self):
        """The brake: its mark, or that this shutdown's hold is gone. What can't be read: stop rather than go on."""
        try:
            return (read(file_of(self.p, "keep")) or {}).get("request") == self.op["request"] or (read(file_of(self.p, "hold.json")) or {}).get("request") != self.op["request"]
        except (OSError, ValueError):
            return True

    def end(self, state):
        if state == "done" and self.op["dir"] == "down":
            for s in [s for s in self.op["steps"] if s["state"] in ("waits", "stopping")]:  # nothing is left, so it ended by itself
                self.step(s["name"], "stopped", "it had ended by itself")
            with contextlib.suppress(OSError):
                write(file_of(self.p, "hold.json"), {"by": "the human", "at": self.op["at"], "request": self.op["request"], "over": True})
            if (read(file_of(self.p, "keep")) or {}).get("request") == self.op["request"]:  # pulled in this very moment
                drop(file_of(self.p, "hold.json"))
                state = "kept"
        self.op["state"], self.op["ended"] = state, int(time.time())
        self.save()
        log("ended", team=self.p, request=self.op["request"], state=state)

    # --- down

    def quiet(self, key, why):
        """Has it been idle in enough looks in a row?"""
        self.calm[key] = 0 if why else self.calm.get(key, 0) + 1
        return self.calm[key] >= CALM

    def same(self, slot):
        """The tab as it is at this moment, if it is still the same tab, name, and program, else None."""
        now = next((s for s in slots() if s.get("tab_id") == slot["tab_id"]), None)
        return now if is_claude(now) and now["pane_id"] == slot["pane_id"] and now["name"] == slot["name"] and session_of(now) == session_of(slot) else None

    def not_ours(self, name, why):
        """A tab that this shutdown was to stop, and that isn't sure any more, holds it up; any other one stays. True: done with it."""
        expected = name in self.op["expect"] or name.split(" ", 1)[0] in self.op["expect"]
        self.step(name, "waits" if expected else "stays", why)
        return not expected

    def stop_part(self, part, name, slot):
        """True when it's done with, False when it has to wait."""
        def hold_up(s):
            return (None if ours(s) else "its session can't be read, or isn't the engine's") or busy(s, loops=part == "orchestrator", waits=part == "human_review") or asks(s)
        if ours(slot) is False:
            return self.not_ours(name, "the engine has no record that it started this tab")
        why = hold_up(slot)
        if not self.quiet(name, why):
            self.step(name, "waits", why or "it has only just finished")
            return False
        now = self.same(slot)
        if self.kept() or not now or (why := hold_up(now)):
            self.step(name, "waits", why or "its tab has just changed")
            return False
        if not pdo_herdr.exit_agent(now["pane_id"]):
            self.step(name, "waits", "it didn't end when it was asked to")
            self.calm[name] = 0
            return False
        now = next((s for s in slots() if s.get("tab_id") == slot["tab_id"]), None)
        if is_claude(now):
            self.step(name, "waits", "something runs in its tab again")
            self.calm[name] = 0
            return False
        self.step(name, "stopped", None if not now or pdo_herdr.close(now) else "its empty tab is still there")
        return True

    def builder_works(self, m, slot):
        """Why this builder can't be stopped now, or None. What can't be read is a reason."""
        try:
            if why := busy(slot) or asks(slot) or in_git_step(self.cfg, m):
                x = programs(self.cfg, m)[1] if why.startswith("a background command") else None
                return f"{why}: {x[:80]}" if x else why
            x, _, self.known = programs(self.cfg, m)
            return f"a program is still running: {x[:80]}" if x else None
        except (Unread, OSError, ValueError, subprocess.TimeoutExpired) as e:
            return str(e) if isinstance(e, Unread) else "it can't be told whether it's finished"

    def stop_builder(self, key, m, slot):
        """True when it's done with, False when it has to wait. Everything is looked at again before its servers end, and once more before its tab closes."""
        name, now = slot["name"], slot
        for look in ("first", "servers", "tab"):
            if look != "first":
                now = self.same(slot)
            why = self.builder_works(m, now) if now else "its tab has just changed"
            if not why:
                try:
                    if session_jobs(now):
                        self.step(name, "stays", "it has session jobs of its own still to come")
                        return True
                except (Unread, OSError, ValueError):
                    why = "its session jobs can't be read"
            if look == "first" and not self.quiet(key, why):
                why = why or "it has only just finished"
            if why or self.kept():
                self.step(name, "waits", why or "it is kept running")
                return False
            if look == "servers":  # its servers and browsers go first, as for every hibernation: exactly those that were just looked at. Its MCP servers go with the tab
                left = unsaved(self.cfg, m)
                self.step(name, "stopping")
                h = mod("hibernate")
                h.stop([p for p in self.known if not h.MCP_RE.search(p["cmd"])])
                subprocess.run([os.path.join(pdo_config.BIN, "tmp-sweep"), "--session", session_of(now), "--json"], capture_output=True, text=True, timeout=300)  # the ended browsers' profiles
        with contextlib.closing(pdo_config.meta_lock(self.cfg["state_dir"], m["repo"], m["number"])):
            f = os.path.join(self.cfg["state_dir"], "agents", f"{m['repo']}-{m['number']}.json")
            rec = read(f)
            if not rec or rec.get("tab_id") != slot["tab_id"]:
                self.step(name, "waits", "its record has just changed")
                return False
            rec["closing"] = {"tab_id": slot["tab_id"], "session": session_of(now), "of": rec.get("session_id"), "at": int(time.time())}  # first, so that unfinished() can end it if this process dies
            write(f, rec)
            if not pdo_herdr.close(now) and any(s.get("tab_id") == slot["tab_id"] for s in slots()):  # its answer may only be lost. No list of tabs: unfinished() ends it later
                rec.pop("closing")
                write(f, rec)
                self.step(name, "waits", "herdr didn't close its tab")
                return False
            asleep(f, rec)
        words = [f"{n if n is not None else 'unknown'} {w}" for n, w in ((left["uncommitted"], "uncommitted files"), (left["unpushed"], "commits not pushed")) if n != 0]
        self.step(name, "stopped", ("in its worktree: " + ", ".join(words)) if words else None)
        return True

    def pause(self):
        time.sleep((trial() or {}).get("team_pass") or PASS)

    def down(self):
        done = set()
        while not self.kept():
            try:
                if self.round(done):
                    return self.end("kept" if self.kept() else "done")
                self.op["steps"] = [s for s in self.op["steps"] if s["name"] != "the team"]
            except (Unread, OSError, ValueError, subprocess.TimeoutExpired) as e:
                self.calm = {}
                with contextlib.suppress(OSError):  # a full disk, for instance: it goes on when that ends, or the brake is pulled
                    self.step("the team", "waits", str(e) if isinstance(e, Unread) else "something can't be read or written")
            self.pause()
        self.end("kept")

    def round(self, done):
        """One look at everything, in the order of a shutdown. True when nothing is left to stop."""
        for key, name in unfinished(self.cfg).items():
            done.add(key)
            for s in [s for s in self.op["steps"] if s["name"] in (key, name) or s["name"].startswith(key + " ")]:
                self.step(s["name"], "stopped")
        snap = slots()
        parts = {k: (n, s) for k, n, s in parts_of(self.cfg, snap)}
        builders, alike = builders_of(self.cfg, snap)
        begun = starting(self.p)

        def part(k):
            n, s = parts.get(k, (None, None))
            if s and k not in done and not self.kept() and self.stop_part(k, n, s):
                done.add(k)
            return not s or k in done
        unsure = [n for n in alike if not self.not_ours(n, "the engine's record has another tab or session for it, or none")]
        first = part("orchestrator")
        if first and not self.kept() and trial() is None:
            for pid in mod("shutdown").watcher_pids(self.p):
                with contextlib.suppress(OSError):
                    os.kill(pid, 15)
        open_ = [k for k, m, s in builders if k not in done and k not in begun and not (not self.kept() and self.stop_builder(k, m, s) and (done.add(k) or True))]
        for k in begun:
            self.step(k, "waits", "it is starting now")
        if not first or open_ or begun or unsure:
            return False
        for s in stacks(self.cfg):
            if not self.kept():
                r = subprocess.run([os.path.join(pdo_config.BIN, "qc"), "stop", "--project", self.p, *(["--agent"] if s["agent"] else [])], capture_output=True, text=True, timeout=300)
                self.step(s["name"], "failed" if r.returncode else "stopped")
        return all([part(k) for k in ("qc_agent", "human_review", "design_lead")]) and part("manager")

    # --- up

    def room(self):
        """Why the next tab can't start now, or None."""
        if pdo_config.new_work_paused():
            return "all new work is paused"
        r = subprocess.run([os.path.join(pdo_config.BIN, "mem-gate"), "status", "--json"], capture_output=True, text=True, timeout=60)
        try:
            d = json.loads(r.stdout)
            free = d["avail_mb"] - d["reserved_mb"] - (d.get("set_floor_mb") or self.cfg.get("spawn_mem_floor_mb") or 3072)
        except (ValueError, KeyError, TypeError):
            return "the free memory can't be read"
        return None if free >= PART_MB else f"not enough free memory: {max(free, 0)} MB above the floor, and a tab needs about {PART_MB}"

    def start_part(self, part):
        r = subprocess.run([os.path.join(pdo_config.BIN, STARTERS[part]), "--project", self.p], capture_output=True, text=True, timeout=600)
        return r.returncode == 0

    def up(self):
        stuck = None
        for part, name, slot in parts_of(self.cfg, slots()):
            if slot:
                continue
            try:
                if part in on_request(self.p):  # as it is now: a mark may have come after the click
                    continue
            except Unread as e:
                stuck = str(e)
            stuck = stuck or self.room()
            if stuck:
                self.step(name, "failed", stuck)
                continue
            self.step(name, "waits", "it is starting now")
            if self.start_part(part):
                self.step(name, "started")
                self.pause()
            else:
                self.step(name, "failed", "it didn't start cleanly: look at its tab")
                stuck = "the one before it didn't start" if part == "manager" else None
        return self.end("done" if not any(s["state"] == "failed" for s in self.op["steps"]) else "partly")


def run(project, request):
    with open(file_of(project, "run"), "a", encoding="utf-8") as f:
        for _ in range(50):  # somebody may just look whether it is held
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(0.1)
        else:
            return 1
        cfg, op = configs().get(project), op_of(project)
        if not cfg or not op or op.get("request") != request or op.get("pid"):
            return 1
        try:
            r = Run(cfg, op)
            (r.up if op["dir"] == "up" else r.down)()
        except BaseException as e:  # it says so, and the hold stays
            log("crashed", team=project, request=request, error=type(e).__name__)
            raise
    return 0


def main(argv):
    """For the engine's own scripts: begin <project> <key> <pid> | held <project> | on-request <project> <part> | launched <name> <pane> <since> [open] | run <project> <request>"""
    try:
        if argv[0] in ("begin", "held"):
            why = begin(argv[1], argv[2], int(argv[3])) if argv[0] == "begin" else why_held(argv[1])
            print(why or "free")
            return 4 if why else 0
        if argv[0] == "on-request":  # 0 and the reason: a team start leaves it out. 1: it may start
            why = on_request(argv[1]).get(argv[2])
            print(why or "")
            return 0 if why else 1
        if argv[0] == "launched":
            launched(argv[1], argv[2], float(argv[3]), float(argv[3]) + OPEN_START if argv[4:] == ["open"] else None)
            return 0
        return run(argv[1], argv[2])
    except (Unread, Stop) as e:
        print(f"pdo_team: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
