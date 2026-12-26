"""pdo_config — project configuration for the python engine scripts.

Resolution lives in one place, bin/lib.sh: this module runs bin/pdo-config and reads its JSON, so
bash and python always agree (config dirs, project detection, state dir, inbox, hooks).
"""
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

ENGINE_HOME = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
BIN = os.path.join(ENGINE_HOME, "bin")


def state_dir():
    """The state dir, without needing a project (PDO_STATE_DIR or the XDG default)."""
    return os.environ.get("PDO_STATE_DIR") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "project-dev-orchestration")


def load(project=None, prog=None):
    """The resolved project config (a dict, see pdo_config_json in lib.sh). Exits with the
    resolver's message when the project can't be resolved."""
    cmd = [os.path.join(BIN, "pdo-config"), "--json"] + (["--project", project] if project else [])
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        msg = r.stderr.strip() or "cannot resolve the project"
        sys.exit(f"{prog}: {msg}" if prog and not msg.startswith(prog) else msg)
    cfg = json.loads(r.stdout)
    # child scripts and hooks see the same state dir and inbox as this process
    os.environ["PDO_STATE_DIR"] = cfg["state_dir"]
    os.environ["PDO_INBOX"] = cfg["inbox"]
    pin_gh(cfg.get("gh_user"), prog)
    return cfg


def pin_gh(user, prog=None):
    """Run this process's gh (and git over HTTPS) as the project's GH_USER, as pdo_pin_project_gh in
    lib.sh does for the bash scripts: a token a person set wins; another project's engine pin doesn't."""
    if not user:
        return
    env = os.environ
    if (env.get("GH_TOKEN") or env.get("GITHUB_TOKEN")) and (not env.get("PDO_GH_PIN") or env["PDO_GH_PIN"] == user):
        return
    warn = f"{prog or 'pdo'}: warning: no gh token for GH_USER={user}; using gh's active account"
    try:
        r = subprocess.run(["gh", "auth", "token", "-u", user], capture_output=True, text=True)
    except OSError:
        print(warn, file=sys.stderr)
        return
    tok = r.stdout.strip()
    n = env.get("GIT_CONFIG_COUNT", "0")
    if r.returncode != 0 or not tok or not n.isdigit():
        print(warn, file=sys.stderr)
        return
    env["GH_TOKEN"], env["PDO_GH_PIN"] = tok, user
    n = int(n)
    keys = [env.get(f"GIT_CONFIG_KEY_{i}", "") for i in range(n)]
    if any(k == "credential.helper" or (k.startswith("credential.https://github.com") and k.endswith(".helper")) for k in keys):
        return  # an outer wrapper's helper chain stays in charge (it reads GH_TOKEN)
    gh = shutil.which("gh") or "gh"
    env[f"GIT_CONFIG_KEY_{n}"], env[f"GIT_CONFIG_VALUE_{n}"] = "credential.https://github.com.helper", ""
    env[f"GIT_CONFIG_KEY_{n + 1}"] = "credential.https://github.com.helper"
    env[f"GIT_CONFIG_VALUE_{n + 1}"] = f"!{shlex.quote(gh)} auth git-credential"
    env["GIT_CONFIG_COUNT"] = str(n + 2)


def ref(cfg, repo, number):
    """'#n' for the primary repo, '<repo>#n' otherwise."""
    return f"#{number}" if repo == cfg.get("primary_repo") else f"{repo}#{number}"


def try_load(project):
    """(cfg, None) or (None, error) for one project, without exiting and without changing this
    process's environment (bin/fleet reads every project, and one project's state dir must not
    leak into the next one's resolution)."""
    r = subprocess.run([os.path.join(BIN, "pdo-config"), "--json", "--project", project],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None, (r.stderr.strip() or f"cannot resolve project {project}")
    try:
        return json.loads(r.stdout), None
    except ValueError as e:
        return None, f"bad config JSON for {project}: {e}"


def projects():
    """Every known project name along PDO_CONFIG_DIRS (first config dir wins per name)."""
    r = subprocess.run([os.path.join(BIN, "pdo-config"), "--list"], capture_output=True, text=True)
    return [ln.split(" ", 1)[0] for ln in r.stdout.splitlines() if ln.strip()]


def global_state_dir():
    """The install-wide state dir, as lib.sh resolves it (config.env included)."""
    r = subprocess.run([os.path.join(BIN, "pdo-config"), "--state-dir"], capture_output=True, text=True)
    return r.stdout.strip() or state_dir()


FLEET_ADVICE_MAX_AGE_SEC = 2 * 3600


def fleet_advice(cfg, now=None):
    """The CEO's advice for this project, from $PDO_STATE_DIR/fleet-advice.json
    (written by `fleet --write-advice`), or None when absent, stale (2 h+) or unreadable.
    The dict carries advice (go|slow|hold), reason, suggested_max_active, age_min, and
    honoured: whether the project opted in with FLEET_ADVICE=honour."""
    path = os.path.join(cfg.get("state_dir") or state_dir(), "fleet-advice.json")
    try:
        d = json.load(open(path, encoding="utf-8"))
        at = float(d["generated_at"])
        entry = dict(d["projects"][cfg["project"]])
    except (OSError, ValueError, KeyError, TypeError):
        return None
    age = (now if now is not None else time.time()) - at
    if age < 0 or age >= FLEET_ADVICE_MAX_AGE_SEC:
        return None
    entry["age_min"] = int(age / 60)
    entry["honoured"] = (cfg.get("fleet_advice") or "ignore").lower() in ("honour", "honor")
    return entry


GIT_OPS = (("rebase-merge", "a rebase"), ("rebase-apply", "a rebase"), ("MERGE_HEAD", "a merge"),
           ("CHERRY_PICK_HEAD", "a cherry-pick"), ("REVERT_HEAD", "a revert"))


def git_hold(worktree, pr_head=None):
    """Why an agent's worktree must not be released yet, or None: a rebase, merge, cherry-pick or
    revert in progress, or commits on HEAD that the PR's head (pr_head; the upstream branch when
    it isn't known locally) doesn't have. Hibernating then kills the agent's background checks
    before it pushes, and the PR keeps its conflict."""
    if not worktree or not os.path.isdir(worktree):
        return None

    def git(*a):
        r = subprocess.run(["git", "-C", worktree, *a], capture_output=True, text=True)
        return r.stdout.strip() if r.returncode == 0 else None

    for name, what in GIT_OPS:
        p = git("rev-parse", "--git-path", name)
        if p and os.path.exists(os.path.join(worktree, p)):
            return f"{what} is in progress"
    if git("rev-parse", "--verify", "-q", "HEAD") is None:
        return None
    if pr_head and git("cat-file", "-e", f"{pr_head}^{{commit}}") is not None:
        n = git("rev-list", "--count", f"{pr_head}..HEAD")
    else:
        n = git("rev-list", "--count", "@{upstream}..HEAD")
    if n and n != "0":
        return f"{n} commit{'s' if n != '1' else ''} not pushed to the PR branch"
    return None


def notify(cfg, title, body, url=None):
    """Run the project's NOTIFY_CMD with <title> <body> [<url>] (a push notification to the human).
    Never raises: a missing or failing command is ignored (the waiting lists still show the item)."""
    cmd = (cfg or {}).get("notify_cmd")
    if not cmd:
        return False
    try:
        r = subprocess.run([cmd, title, body] + ([url] if url else []), capture_output=True, text=True, timeout=30)
        return r.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def open_blockers(org, repo, number):
    """Open issues blocking <repo>#<number> (GitHub's native "blocked by"), as ["owner/repo#n", ...];
    None when GitHub can't say."""
    r = subprocess.run(["gh", "api", f"repos/{org}/{repo}/issues/{number}/dependencies/blocked_by", "--jq",
                        '[.[] | select(.state == "open") | (.repository_url | sub(".*/repos/"; "")) + "#" + (.number | tostring)]'],
                       capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        return None
    try:
        return json.loads(r.stdout or "[]")
    except ValueError:
        return None


_ELSEWHERE = {}


def managed_elsewhere(cfg):
    """This project's SELF_MANAGED_REPOS that another project runs with its own orchestrator (in its
    REPO_ROOT and not self-managed there). Kept in REPO_ROOT here only for reading (a spec repo,
    cross-repo work); this project's watcher and fleet leave their agents to that project."""
    p = cfg["project"]
    if p not in _ELSEWHERE:
        mine, out = set(cfg.get("self_managed_repos") or []), set()
        for other in projects() if mine else []:
            if other == p:
                continue
            o, _ = try_load(other)
            if o and o.get("org") == cfg.get("org"):
                out |= (set(o.get("repo_root") or {}) - set(o.get("self_managed_repos") or [])) & mine
        _ELSEWHERE[p] = out
    return _ELSEWHERE[p]


def pending_question(session_id, config_dir=None):
    """The agent's unanswered AskUserQuestion, read from its Claude Code transcript
    (<config dir>/projects/*/<session>.jsonl; CLAUDE_CONFIG_DIR, else ~/.claude): the last call with
    no tool_result yet, as {"questions": [{question, header, options: [{label, description}],
    multiSelect}], "asked_at": epoch or None}. None when there is no transcript or nothing pending
    (another agent CLI, or the question was answered or dismissed)."""
    import calendar
    import glob
    if not session_id:
        return None
    root = config_dir or os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    files = glob.glob(os.path.join(root, "projects", "*", f"{session_id}.jsonl"))
    if not files:
        return None
    last, answered = None, set()
    with open(max(files, key=os.path.getmtime), encoding="utf-8", errors="replace") as f:
        for line in f:
            if "AskUserQuestion" not in line and "tool_result" not in line:
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            content = (rec.get("message") or {}).get("content")
            for c in content if isinstance(content, list) else []:
                if c.get("type") == "tool_use" and c.get("name") == "AskUserQuestion":
                    last = (c.get("id"), c.get("input") or {}, rec.get("timestamp"))
                elif c.get("type") == "tool_result":
                    answered.add(c.get("tool_use_id"))
    if not last or last[0] in answered:
        return None
    asked = None
    if last[2]:
        try:
            asked = calendar.timegm(time.strptime(last[2][:19], "%Y-%m-%dT%H:%M:%S"))  # transcript times are UTC
        except ValueError:
            pass
    qs = [{"question": q.get("question", ""), "header": q.get("header", ""), "multiSelect": bool(q.get("multiSelect")),
           "options": [{"label": o.get("label", ""), "description": o.get("description", "")} for o in q.get("options") or []]}
          for q in last[1].get("questions") or []]
    return {"questions": qs, "asked_at": asked} if qs else None


def agent_qc_dir(cfg, claim=False):
    """The project's agent-QC state folder. Projects can share a state dir, so each has its own:
    <state>/agent-qc-<project>. The folder every project used before 0.46.5, <state>/agent-qc, stays with the one
    project named in its file "project"; claim=True (what writes there) puts this project's name in when none is.
    bin/lib.sh pdo_agent_qc_dir is the same rule."""
    own, old = (os.path.join(cfg["state_dir"], d) for d in (f"agent-qc-{cfg['project']}", "agent-qc"))
    if os.path.isdir(own) or not os.path.isdir(old):
        return own
    mark = os.path.join(old, "project")
    if claim and not os.path.exists(mark):
        try:
            tmp = f"{mark}.{os.getpid()}"
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(cfg["project"] + "\n")
            try:
                os.link(tmp, mark)  # whole or not at all, and never over another project's name
            finally:
                os.unlink(tmp)
        except FileExistsError:
            pass
    try:
        owner = open(mark, encoding="utf-8").read().strip()
    except OSError:
        owner = ""
    return old if owner in ("", cfg["project"]) else own


def last_question(session_id, config_dir=None):
    """What the agent's transcript says about its newest AskUserQuestion: {"found": a transcript exists, "id",
    "state": "pending" | "answered" (a person chose in its tab) | "dismissed" (closed without a choice) | None (never
    asked), "at": when it was answered or dismissed, "answer": the choice as text, "typed_at": the last text typed or
    sent into the tab}. Times are epochs, None when unknown. Copies of earlier turns (other record types) don't count."""
    import calendar
    import glob
    out = {"found": False, "id": None, "state": None, "at": None, "answer": None, "typed_at": None}
    root = config_dir or os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    files = glob.glob(os.path.join(root, "projects", "*", f"{session_id}.jsonl")) if session_id else []
    if not files:
        return out
    out["found"] = True
    with open(max(files, key=os.path.getmtime), encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            if not isinstance(rec, dict) or rec.get("type") not in ("user", "assistant") or rec.get("isSidechain"):
                continue
            try:
                at = calendar.timegm(time.strptime((rec.get("timestamp") or "")[:19], "%Y-%m-%dT%H:%M:%S"))
            except ValueError:
                at = None
            content = (rec.get("message") or {}).get("content")
            blocks = [{"type": "text", "text": content}] if isinstance(content, str) else content if isinstance(content, list) else []
            for c in blocks:
                if not isinstance(c, dict):
                    continue
                if c.get("type") == "tool_use" and c.get("name") == "AskUserQuestion":
                    out.update(id=c.get("id"), state="pending", at=None, answer=None)
                elif c.get("type") == "tool_result" and out["id"] and c.get("tool_use_id") == out["id"]:
                    said = c.get("content")
                    said = said if isinstance(said, str) else " ".join(x.get("text", "") for x in said or [] if isinstance(x, dict))
                    picked = (rec.get("toolUseResult") or {}).get("answers") if isinstance(rec.get("toolUseResult"), dict) else None
                    out.update(state="dismissed" if c.get("is_error") else "answered", at=at, answer=None if c.get("is_error") else
                               ("; ".join(map(str, picked.values())) if isinstance(picked, dict) and picked else said)[:300])
                elif c.get("type") == "text" and rec["type"] == "user" and not rec.get("isMeta") and not rec.get("isCompactSummary") \
                        and not (c.get("text") or "").lstrip().startswith(("<", "[Request interrupted", "Another Claude session")):
                    out["typed_at"] = at or out["typed_at"]
    return out


def human_answered(meta, held_at=None):
    """Why a lead may not answer for the human here, as {"why", "at", "answer"}, or None when it may. The human's
    answer always stands: a lead answers only what is certainly still open. The gate record alone can't tell, since
    the agent clears its gate some seconds after the human chose, so the agent's transcript decides; when that
    can't tell either, the answer is no. held_at: when the agent put its question to the lead itself."""
    def no(why, at=None, answer=None):
        return {"why": why, "at": at, "answer": answer}
    g, pz = meta.get("gate") or {}, meta.get("paused") or {}
    if meta.get("hibernated_at") and (pz.get("answer") or pz.get("reply")) and not pz.get("answered_by_lead"):
        return no("the human already replied", pz.get("answered_at") or (pz.get("reply") or {}).get("at"),
                  pz.get("answer") or (pz.get("reply") or {}).get("detail"))
    q = last_question(meta.get("session_id"))
    if q["state"] == "pending":
        return None
    since = max(g.get("since") or 0, held_at or 0)
    if q["state"] == "answered" and (not q["at"] or q["at"] >= since):
        return no("the human already answered in its tab", q["at"], q["answer"])
    if held_at and held_at >= (g.get("since") or 0):
        return None
    if g.get("cleared_at"):
        return no("its gate is already closed", g["cleared_at"], (g.get("answered_by") or {}).get("answer"))
    if not q["found"]:
        return no("its session record is gone, so nothing shows whether the human answered")
    if q["state"] == "dismissed" and (not q["at"] or q["at"] >= since):
        return no("its question menu was closed without a choice, and the human may have answered in words", q["at"])
    if g.get("since") and (q["typed_at"] or 0) >= g["since"]:
        return no("something was typed in its tab after the gate opened, which may be the human's answer", q["typed_at"])
    return None


ANSWERED_LABELS = {"ux": "ux-answered", "decision": "decision-answered"}
ANSWERED_KEEP = 3600  # an entry stays this long after the agent picked the answer up
NO_TEXT = ("marked as answered, but with no answer text, and nothing shows who did it. Don't guess: ask the human what "
           "they decided, with the gate's questions")
UNSURE = ("It couldn't be checked that the human wrote this (agents post with the same GitHub account). "
          "Ask the human to confirm it before you act on it.")


REMOTE_LINE = ("Sent from the human's phone. This doesn't approve merging, releasing, deleting, spending money, or changing "
               "credentials, permissions, or the network. If you need one of those, ask again for an answer at the desk.")


def device_name(text):
    """argparse type for --remote: a short plain label, since it is shown to agents and dashboards."""
    import argparse
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 -]{0,39}", text or ""):
        raise argparse.ArgumentTypeError("a device name is 1 to 40 letters, digits, spaces, and hyphens")
    return text.strip()


def answer_at(meta):
    """What was stated about where the question open now may be answered (bin/gate where): {at: "phone" or "desk", by, why},
    or None: nothing was stated for exactly this question, which counts as the desk. A changed question starts over."""
    m = (meta or {}).get("answer_at")
    if not isinstance(m, dict) or m.get("at") not in ("phone", "desk") or not m.get("revision") or m["revision"] != question_revision(meta):
        return None
    return {k: m.get(k) for k in ("at", "by", "why")}


def lead_holds_desk(meta):
    """Someone other than the asking agent said "desk" since the last answer: the agent can't undo that by rewording."""
    m, done = (meta or {}).get("answer_at") or {}, (meta or {}).get("answered") or {}
    return bool(isinstance(m, dict) and m.get("at") == "desk" and m.get("held")
                and not (done.get("by") in ("human", "lead") and (done.get("answered_at") or 0) > (m.get("stated_at") or 0)))


def remote_block(cfg, meta):
    """Why an answer from a remote device isn't taken for what this agent asks, or None. Anything unclear is a reason."""
    meta = meta or {}
    g, pz, said = gate_open(meta) or {}, meta.get("paused") or {}, answer_at(meta)
    if g.get("desk"):
        return "it needs the human at the desk (a desk gate)"
    if not said:
        return "nobody stated that this question may be answered from a phone"
    if said["at"] != "phone":
        return "it is desk-only" + (f": {said['why']}" if said.get("why") else "")
    if not meta.get("hibernated_at") or pz.get("reason") not in ("decision", "ux-gate", "question"):
        return "its agent isn't paused on it, so it is answered in its tab"
    if pz.get("answer") or pz.get("reply"):
        return "it is already answered"
    if transcript_missing(meta):
        return "its agent's saved session is gone"
    since = g.get("since") or pz.get("since") or meta["hibernated_at"]
    repo, number = meta.get("repo"), meta.get("number")
    qtype = g.get("type") or (held_entry(repo, number, cfg["project"])[1] or {}).get("type")
    route, _, lead = question_route(cfg, repo, number, (time.time() - since) / 3600, qtype)
    return f"{lead} still holds it" if route == "design-lead" else None


def remote_state(cfg, meta):
    """For a dashboard: what was stated, whether a remote answer is taken and why not, and the line the agent gets."""
    try:
        no, said = remote_block(cfg, meta) if cfg else "its project can't be read", answer_at(meta)
    except Exception as e:  # noqa: BLE001 - unreadable means desk only, never a broken list
        no, said = f"it can't be checked ({type(e).__name__})", None
    return {"answer_at": said, "remote": {"allowed": no is None, "why": no, "line": REMOTE_LINE}}


def mark_answered(meta, kind, by, text=None, at=None, revision=None, picked=False, remote=None):
    """Record in the agent's metadata ("answered") that what it asked has its answer, for pdo answered. by: "human",
    "lead", or "label" (only a label says so). revision: question_revision() while it was still being asked.
    remote: the device's name when the human answered from a remote one."""
    now = int(time.time())
    meta["answered"] = {"kind": {"ux-gate": "ux"}.get(kind, kind), "answered_at": int(at or now), "revision": revision, "by": by,
                        "text": text, "picked_up_at": now if picked else None, "remote": {"device": remote, "at": int(at or now)} if remote else None}


def posted_by_agent(body, created, config_dir=None, timeout=60):
    """Did an agent session on this machine post this comment? True, False, or None when that can't be told. Agents
    post with the human's GitHub account, but the text is first in one of their tool calls, in their own transcript.
    created: when the comment was posted (epoch)."""
    import calendar
    import glob
    root = config_dir or os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    files = [f for f in glob.glob(os.path.join(root, "projects", "**", "*.jsonl"), recursive=True)
             if os.path.getmtime(f) >= created - 60]
    words = max(re.split(r"[^\w ,.()-]+", body or ""), key=len, default="").strip()[:80]  # the same text however it is quoted
    if not words or not files:
        return None
    short = len(words) < 25  # "Option 2" is in many calls: only one that posts a comment about then counts
    try:
        r = subprocess.run(["grep", "-hF", "-e", words, *files], capture_output=True, text=True, errors="replace", timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode > 1:
        return None
    for line in r.stdout.splitlines():
        if '"tool_use"' not in line:
            continue
        try:
            rec = json.loads(line)
            at = calendar.timegm(time.strptime(rec["timestamp"][:19], "%Y-%m-%dT%H:%M:%S"))
        except (ValueError, KeyError, TypeError):
            continue
        content = (rec.get("message") or {}).get("content")
        calls = [json.dumps(c.get("input"), ensure_ascii=False) for c in content if isinstance(c, dict) and c.get("type") == "tool_use"] \
            if rec.get("type") == "assistant" and isinstance(content, list) else []
        for c in calls:
            if words in c and at <= created + 5 and (not short or (at >= created - 600 and "comment" in c)):
                return True
    return False


def add_conflict(meta, lead, text, no):
    """Keep a lead's refused answer next to what the human answered (metadata answer_conflicts, the last 5)."""
    meta["answer_conflicts"] = ((meta.get("answer_conflicts") or []) + [
        {"at": int(time.time()), "lead": lead, "lead_answer": text[:500], "why": no["why"], "human_at": no["at"],
         "human_answer": no["answer"]}])[-5:]


def conflict_text(key, no):
    when = time.strftime(" at %H:%M on %B %-d", time.localtime(no["at"])) if no["at"] else ""
    return (f"{key}: {no['why']}{when}" + (f" (\"{no['answer']}\")" if no["answer"] else "") + ". The human's answer stands and "
            "nothing was sent. If yours differs, send both to the Repo Manager; a new question comes back to you by itself")


# RESOURCE_PROFILE defaults: RAM one active agent holds (agent CLI, MCP servers, dev servers,
# browser) and its relative draw on the shared usage budget. AGENT_MB / AGENT_USAGE_WEIGHT override.
PROFILES = {"light": (400, 0.5), "medium": (900, 1.0), "heavy": (1800, 2.0)}


def agent_mb(cfg, repo=None):
    """MB one active agent holds: AGENT_MB_BY_REPO[repo], else AGENT_MB, else the project's
    RESOURCE_PROFILE's (medium if unknown)."""
    by = cfg.get("agent_mb_by_repo") or {}
    if repo in by:
        return int(by[repo])
    return int(cfg.get("agent_mb") or PROFILES.get((cfg.get("resource_profile") or "medium").lower(), PROFILES["medium"])[0])



def design_lead_state_file(cfg):
    return os.path.join(cfg["state_dir"], "design-lead", f"{cfg['project']}.json")


def design_lead_state(cfg):
    """The project's Design Lead state: {"held": {"<repo>#<n>": {question, asked_at}},
    "escalated": {"<repo>#<n>": {reason, at}}}; {} when none."""
    try:
        return json.load(open(design_lead_state_file(cfg), encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def design_lead_write_state(cfg, st):
    p = design_lead_state_file(cfg)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p + ".tmp", "w", encoding="utf-8") as f:
        json.dump(st, f, indent=1)
    os.replace(p + ".tmp", p)


def design_lead_in_scope(cfg, repo):
    """A category lead (TEAM_KIND=category) covers every repo; a Design Lead covers its DESIGN_LEAD_REPOS."""
    dl = cfg.get("design_lead") or {}
    return bool(dl) and (cfg.get("team_kind") == "category" or repo in (dl.get("repos") or []))


def design_lead_active(cfg):
    """True when the project has a Design Lead (DESIGN_LEAD=1) and its intent doc is on its home repo's
    local origin/main: the human approves the doc by merging it (bin/design-lead)."""
    dl = cfg.get("design_lead") or {}
    root = (cfg.get("repo_root") or {}).get(dl.get("home_repo") or "")
    if not dl or not root:
        return False
    return subprocess.run(["git", "-C", root, "cat-file", "-e", f"refs/remotes/origin/main:{dl.get('intent') or 'docs/intent.md'}"],
                          capture_output=True).returncode == 0


def design_lead_route(cfg, repo, number, hours):
    """Who answers a question from <repo>#<number> that has waited <hours>: ("design-lead", None), or
    ("human", why), where why is None when no active Design Lead covers <repo>."""
    if not design_lead_in_scope(cfg, repo) or not design_lead_active(cfg):
        return "human", None
    esc = (design_lead_state(cfg).get("escalated") or {}).get(f"{repo}#{number}")
    if esc:
        return "human", f"the Design Lead escalated it: {esc.get('reason')}"
    limit = cfg["design_lead"].get("escalate_hours") or 2
    if hours is not None and hours >= limit:
        return "human", f"the Design Lead hasn't answered it in {limit:g}h"
    return "design-lead", None


def lane_bucket(cfg, repo, base):
    """The repo whose PR cap and slots a PR or agent counts against: BASE_LANE[<repo>:<base>] for a
    lane branch, else <repo>."""
    return (cfg.get("base_lane") or {}).get(f"{repo}:{(base or '').removeprefix('origin/')}") or repo


def lane_label(labels):
    """The lane branch an issue targets (its `base:<branch>` label), or None."""
    return next((l.split(":", 1)[1] for l in labels or [] if l.lower().startswith("base:")), None)


BRIEF_FIELDS = {"decision": ("context", "options", "recommendation", "link"), "ux": ("context", "link")}


def brief_label(label):
    """An option label as a recommendation names it: case and a trailing "(Recommended)" ignored."""
    return re.sub(r"\s*\(recommended\)\s*$", "", (label or "").strip(), flags=re.I).lower()


def bare_link(url):
    """A link to a whole GitHub issue or PR, with no comment or section: it doesn't say where to look."""
    return bool(re.match(r"^https?://github\.com/[^/]+/[^/]+/(issues|pull)/\d+/?$", (url or "").strip()))


def brief_missing(brief, kind="decision"):
    """The fields a decision brief (bin/gate) still lacks: a decision needs context, 2+ options each with its
    consequence, a recommendation naming one of them with a why, and a deep link; a UX gate needs context and a link."""
    b = brief if isinstance(brief, dict) else {}
    opts = [o for o in b.get("options") or [] if isinstance(o, dict)
            and str(o.get("label") or "").strip() and str(o.get("consequence") or "").strip()]
    rec = b.get("recommendation") if isinstance(b.get("recommendation"), dict) else {}
    link = str(b.get("link") or "").strip()
    have = {"context": bool(str(b.get("context") or "").strip()),
            "options": len(opts) >= 2,
            "recommendation": bool(str(rec.get("why") or "").strip())
            and brief_label(rec.get("label")) in {brief_label(o["label"]) for o in opts},
            "link": bool(re.match(r"^https?://\S+$", link)) and not bare_link(link)}
    return [f for f in BRIEF_FIELDS.get(kind, BRIEF_FIELDS["decision"]) if not have[f]]


def transcript_missing(meta, config_dir=None):
    """A paused (hibernated) agent whose saved Claude Code session is gone: no session id, or no
    <config dir>/projects/*/<session>.jsonl. Resuming it (gate clear, answer, resume-agent) can't work."""
    import glob
    if not (meta or {}).get("hibernated_at"):
        return False
    sid = meta.get("session_id")
    root = config_dir or os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    return not (sid and glob.glob(os.path.join(root, "projects", "*", f"{sid}.jsonl")))


def scratch_names(session_id):
    """The names Claude Code gives a session's folder under /tmp/claude-<uid>/<group>/: the session id, and since
    2.1.35x also s/<12 digits>, taken from the id's SHA-256 (checked against 87 sessions, 2026-12-23)."""
    if not session_id:
        return set()
    return {session_id, f"{int(hashlib.sha256(session_id.encode()).hexdigest()[:16], 16) % 10**12:012d}"}


CHANGED = 6  # exit code of `gate clear` / `answer` --if-revision: the question changed, or is already answered


def meta_lock(state_dir, repo, number):
    """Hold the agent's metadata lock (<state dir>/locks/) until the returned file is closed: a read, a check
    and a write of agents/<repo>-<n>.json as one step (bin/gate, bin/answer, bin/watch's own writes)."""
    import fcntl
    d = os.path.join(state_dir, "locks")
    os.makedirs(d, exist_ok=True)
    f = open(os.path.join(d, f"agent-{repo}-{number}.lock"), "w", encoding="utf-8")
    fcntl.flock(f, fcntl.LOCK_EX)
    return f


def gate_open(meta):
    """The agent's recorded gate (bin/gate enter) while nothing has cleared it, else None."""
    g = (meta or {}).get("gate") or {}
    return g if g.get("since") and not g.get("cleared_at") else None


def _revision(*parts):
    """The whole SHA-256: a yes depends on it, and a shortened one could be met on purpose with a second text."""
    import hashlib
    return hashlib.sha256(json.dumps(parts, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def label_gate(state_dir, repo, number):
    """What `gate brief` recorded for a label-only gate ({kind, name, questions, brief}), or {} without a record
    or once `gate clear` closed it (a label added again later starts with no brief)."""
    try:
        rec = json.load(open(os.path.join(state_dir, "gate-briefs", f"{repo}-{number}.json"), encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return rec if isinstance(rec, dict) and not rec.get("cleared_at") else {}


def label_gate_revision(rec):
    """The revision of a label-only gate's record (label_gate), or None without a brief."""
    return _revision("label", rec.get("kind"), rec.get("name"), rec.get("questions") or [], rec["brief"]) \
        if (rec or {}).get("brief") else None


def question_revision(meta, pending=None):
    """What the human is being asked right now, as 64 hex characters that change when the questions, the brief
    or the link change (and when a new gate or question replaces it). The open gate's, else the paused or live
    question's; None when nothing is asked. pending: pending_question()'s result, when already read."""
    meta = meta or {}
    g = gate_open(meta)
    if g:
        return _revision("gate", g.get("since"), g.get("kind"), g.get("name"), g.get("link"),
                         g.get("questions") or [], g.get("brief"))
    q = pending or pending_question(meta.get("session_id")) or {}
    pz = meta.get("paused") or {}
    if pz.get("reason") == "question" and meta.get("hibernated_at"):
        return _revision("paused", pz.get("since"), q.get("questions") or pz.get("detail"), pz.get("brief"))
    if not q or meta.get("hibernated_at"):
        return None
    b = meta.get("question_brief") or None
    return _revision("live", q.get("asked_at"), q.get("questions"),
                     b if b and (b.get("at") or 0) >= (q.get("asked_at") or 0) else None)


def filler(q):
    """A bare "have you reviewed it? good to proceed?" with a "Not yet" option: it asks nothing to decide."""
    return bool(re.search(r"reviewed|good to proceed", q.get("question") or "", re.I)
                and any((o.get("label") or "").lower().startswith("not yet") for o in q.get("options") or []))


def asked(meta, held=None):
    """(the questions a card shows, the menu that its agent has open or None). The one list for `questions` and `answer-card`: both
    count in it, so a number means the same question in both. held: a lead's record of a question sent by peer message."""
    meta = meta or {}
    q = pending_question(meta.get("session_id"))
    g = gate_open(meta)
    rows = (g or {}).get("questions") or (q or {}).get("questions") or []
    if not g and not q and held and not (meta.get("paused") or {}).get("reason") == "question":
        rows = [{"question": held.get("question") or "", "multiSelect": False, "options": []}]
    return [x for x in rows if not filler(x)], q


def card_base(meta, held=None):
    """What is asked right now, whole, as a checksum; None when nothing is. Unlike question_revision, it stays the same while the
    agent is paused or resumed with the same question."""
    import hashlib
    meta = meta or {}
    g, pz = gate_open(meta), meta.get("paused") or {}
    rows, q = asked(meta, held)

    def brief(b):
        return {k: (b or {}).get(k) for k in ("context", "options", "recommendation", "link")}
    if g:
        parts = ["gate", g["since"], g.get("kind"), g.get("name"), g.get("link"), rows, brief(g.get("brief"))]
    elif q:
        parts = ["question", q.get("asked_at"), rows]
    elif pz.get("reason") == "question" and meta.get("hibernated_at"):
        parts = ["paused", pz.get("since"), pz.get("detail")]
    elif held:
        parts = ["held", held.get("asked_at"), rows]
    else:
        return None
    return hashlib.sha256(json.dumps(parts, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def card_answer(meta):
    """The human's answer from a dashboard (bin/answer-card) to exactly what this agent asks now: {ids, complete, picked_up_at}, or None.
    It stands: no lead, note, or second answer replaces it."""
    c = (meta or {}).get("card") or None
    a = (meta or {}).get("answered") or {}
    if c and a.get("id") in (c.get("ids") or []) and a.get("picked_up_at"):
        c = dict(c, picked_up_at=c.get("picked_up_at") or a["picked_up_at"])  # its agent was resumed with it
    return c if c and c.get("ids") and c.get("base") == card_base(meta, held_entry(meta.get("repo"), meta.get("number"))[1]) else None


def gate_answered(meta, seen=None, polled_at=0):
    """Its open gate no longer waits on the human: a paused agent has its reply (an answer, a comment, or the
    label removed), or the watcher's last poll (seen: its snapshot row; polled_at) found the gate label gone."""
    g, pz = gate_open(meta), (meta or {}).get("paused") or {}
    if not g:
        return False
    if meta.get("hibernated_at") and (pz.get("reply") or pz.get("answer")):
        return True
    return (seen or {}).get("gate_label") is False and (polled_at or 0) > g["since"]


def accepts_note(meta):
    """`gate clear --note` will reach its agent: paused with its session saved, and not answered yet. Holds for
    a gate that has only its label too."""
    pz = (meta or {}).get("paused") or {}
    return bool(pz and meta.get("hibernated_at") and not (pz.get("answer") or pz.get("reply")) and not transcript_missing(meta))


def gate_stale(meta, seen=None):
    """{maybe_stale, maybe_stale_url, maybe_stale_at}: a manager or lead commented (the watcher's gate_note)
    after the open gate's questions or brief last changed, so the card may not show the latest wording."""
    g, n = gate_open(meta), (seen or {}).get("gate_note") or {}
    late = bool(g and n.get("url") and (n.get("at") or 0) > (g.get("updated_at") or g["since"]))
    return {"maybe_stale": late, "maybe_stale_url": n["url"] if late else None, "maybe_stale_at": n["at"] if late else None}


_CFG_CACHE = {}


def fleet_dir():
    """Files about every team, whatever project's state dir a process runs with (PDO_FLEET_DIR moves it)."""
    d = os.environ.get("PDO_FLEET_DIR") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "pdo-fleet")
    os.makedirs(d, exist_ok=True)
    return d


def write_atomic(path, data):
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=1, ensure_ascii=False)
    os.replace(tmp, path)


INDEX_MAX_AGE = 900
INDEX_KEYS = ("project", "team_kind", "org", "gh_user", "manager", "repo_manager", "self_managed_repos", "state_dir")


def _config_stamp(dirs):
    """What the projects' settings depend on: the size and time of every env file, and of lib.sh."""
    out = []
    for d in [BIN] + dirs:
        for f in [os.path.join(d, "lib.sh")] if d == BIN else \
                [os.path.join(d, "config.env")] + sorted(os.path.join(r, n) for r, _, ns in os.walk(os.path.join(d, "projects")) for n in ns):
            try:
                st = os.stat(f)
                out.append([f, st.st_mtime_ns, st.st_size])
            except OSError:
                continue
    return out


def team_index():
    """A few settings of every project (INDEX_KEYS, repos and the Design Lead's name), from a cache that any
    changed env file ends: loading them all takes seconds, and a dashboard asks every few seconds."""
    import hashlib
    env = sorted((k, v) for k, v in os.environ.items() if k.startswith("PDO_") and "TOKEN" not in k and k not in ("PDO_GH_PIN", "PDO_PROJECT"))
    path = os.path.join(fleet_dir(), "team-index-" + hashlib.sha1(json.dumps([BIN, env]).encode()).hexdigest()[:10] + ".json")
    try:
        with open(path, encoding="utf-8") as fh:
            c = json.load(fh)
        if time.time() - c["at"] < INDEX_MAX_AGE and c["stamp"] == _config_stamp(c["dirs"]):
            return c["teams"]
    except (OSError, ValueError, KeyError):
        pass
    dirs, teams = config_dirs(), []
    stamp = _config_stamp(dirs)
    for p in projects():
        cfg, err = try_load(p)
        if not cfg:
            print(f"team index: {err}", file=sys.stderr)
            continue
        teams.append(dict({k: cfg.get(k) for k in INDEX_KEYS}, repos=sorted(cfg.get("repo_root") or {}),
                          lead=cfg.get("manager") or (cfg.get("design_lead") or {}).get("name")))
    write_atomic(path, {"at": time.time(), "dirs": dirs, "stamp": stamp, "teams": teams})
    return teams


def priorities():
    """The fleet's priorities file (bin/priority), {} when there is none. A damaged one is an error, never empty."""
    path = os.path.join(fleet_dir(), "priorities.json")
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


ISSUE_URL = re.compile(r"https://github\.com/([\w.-]+)/([\w.-]+)/(?:issues|pull)/(\d+)")


def priority_issues():
    """({"org/repo#n"} linked by the plans the human confirmed and hasn't closed, the queue rule)."""
    data = priorities()
    urls = [x.get("url") for p in data.get("priorities") or [] if p.get("state") == "active"
            for k in ("exists", "missing", "waiting") for x in (p.get("plan") or {}).get(k) or []]
    found = [ISSUE_URL.match(u or "") for u in urls]
    return {f"{m[1]}/{m[2]}#{m[3]}".lower() for m in found if m}, (data.get("settings") or {}).get("queue_rule") or "ahead"


def cached_load(project):
    """try_load, once per process per project (routing reads the same leads' configs for every row)."""
    if project not in _CFG_CACHE:
        _CFG_CACHE[project] = try_load(project)[0]
    return _CFG_CACHE[project]


def config_dirs():
    r = subprocess.run([os.path.join(BIN, "pdo-config"), "--dirs"], capture_output=True, text=True)
    return [d for d in r.stdout.splitlines() if d.strip()]


def routing_map():
    """The routing map: routing.json in the first config dir that has one, as {"types": {<question type>:
    <lead project>}, "projects": {<project>: <project whose Design Lead answers>}, "fallback": {"name":
    <tab name>}}; {} when there is none. A bad file is an error on stderr and counts as none."""
    for d in config_dirs():
        f = os.path.join(d, "routing.json")
        if os.path.exists(f):
            try:
                m = json.load(open(f, encoding="utf-8"))
                return m if isinstance(m, dict) else {}
            except (OSError, ValueError) as e:
                print(f"routing: {f}: {e}", file=sys.stderr)
                return {}
    return {}


def lead_address(name):
    """A lead's peer-message address: its Claude Code process's socket, found from its herdr pane (a tab
    named <name>, else the first Claude pane of a workspace named <name>), as uds:<runtime dir>/cc-socks/<pid>.sock,
    or None when it isn't running."""
    import pdo_herdr
    try:
        snap = pdo_herdr.slots()
        slot = pdo_herdr.find(name, snap)
        if not slot:  # a workspace of that name (e.g. "CEO") whose tab has another label: its first Claude pane
            ws = pdo_herdr.workspace_named(name)
            slot = next((x for x in snap if ws and x.get("workspace_id") == ws.get("workspace_id")
                         and (x.get("agent") or {}).get("agent") == "claude"), None)
    except Exception:  # noqa: BLE001 - no herdr: not running, as far as we can tell
        return None
    if not slot or (slot.get("agent") or {}).get("agent") != "claude":
        return None
    r = subprocess.run(["herdr", "pane", "process-info", "--pane", slot["pane_id"]], capture_output=True, text=True, timeout=15)
    try:
        procs = json.loads(r.stdout)["result"]["process_info"]["foreground_processes"]
    except (ValueError, KeyError, TypeError):
        return None
    run = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    for p in procs:
        sock = os.path.join(run, "cc-socks", f"{p.get('pid')}.sock")
        if p.get("name") == "claude" and os.path.exists(sock):
            return f"uds:{sock}"
    return None


def route_chain(project, repo, qtype=None, rmap=None, addresses=True):
    """Who owns a question from <project>'s <repo> (of type <qtype>), in order: the project's Design Lead
    (routing.json "projects", else the project's own when it covers <repo>), then the category lead for
    the type ("types"), then the fallback (default the "CEO" tab; never the human directly). Each hop:
    {kind: design-lead|category|fallback, project, name, active, address}."""
    rmap = routing_map() if rmap is None else rmap
    hops, seen = [], set()

    def add(kind, lp, need_scope):
        lc = cached_load(lp) if lp else None
        dl = (lc or {}).get("design_lead")
        if not dl or lp in seen or (need_scope and not design_lead_in_scope(lc, repo)):
            return
        seen.add(lp)
        hops.append({"kind": "category" if lc.get("team_kind") == "category" else kind, "project": lp, "name": dl["name"],
                     "active": design_lead_active(lc), "address": lead_address(dl["name"]) if addresses else None})

    mapped = (rmap.get("projects") or {}).get(project)
    add("design-lead", mapped or project, not mapped)
    if qtype:
        add("category", (rmap.get("types") or {}).get(qtype), False)
    fb = rmap.get("fallback") if isinstance(rmap.get("fallback"), dict) else {}
    name = fb.get("name") or "CEO"
    hops.append({"kind": "fallback", "project": None, "name": name, "active": True,
                 "address": lead_address(name) if addresses else None})
    return hops


def lead_names(cfg, repo):
    """The tabs that may turn a desk-only question of <repo> into one for the phone: its Repo Manager, its Design Lead, every category lead, and
    the routing map's fallback (the CEO)."""
    names = {cfg.get("manager"), (cfg.get("repo_manager") or {}).get(repo)}
    names |= {h["name"] for h in route_chain(cfg["project"], repo, addresses=False)}
    for p in projects():
        c = cached_load(p) or {}
        if c.get("team_kind") == "category":
            names.add((c.get("design_lead") or {}).get("name"))
    return names - {None, ""}


def operator(leads):
    """Who runs a command that is the human's or a lead's: (True, name) for a lead's own tab (leads, or the System
    Manager) and for a command outside any Claude Code session, which is the human or a tool of theirs; else (False, name)."""
    import pdo_herdr
    top = pdo_herdr.claude_above()
    if top == 0:
        return True, "outside any agent"
    who = pdo_herdr.caller() if top else None
    return bool(who) and who in set(leads) | {"System Manager"}, who or "a session the engine can't identify"


def log_repair(what, by, result, ref=None):
    """One line in the fleet folder's repairs.log for each use of bin/new-work and bin/agent, refusals and failures included."""
    try:
        with open(os.path.join(fleet_dir(), "repairs.log"), "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"at": int(time.time()), "what": what, "ref": ref, "by": by, "result": result}) + "\n")
    except OSError as e:
        print(f"warning: not logged: {e}", file=sys.stderr)


def pause_file():
    return os.path.join(fleet_dir(), "new-work-paused.json")


def new_work_paused():
    """{at, by} while `pdo new-work pause` holds every start, else None. A file that can't be read counts as paused."""
    try:
        with open(pause_file(), encoding="utf-8") as fh:
            d = json.load(fh)
        return {"at": int(d["at"]), "by": str(d["by"])}
    except FileNotFoundError:
        return None
    except (OSError, ValueError, KeyError, TypeError):
        return {"at": None, "by": "unknown (its file can't be read)"}


def held_entry(repo, number, project=None):
    """(lead project, entry) of a question held or escalated by any lead for <repo>#<number>, else (None, None)."""
    key = f"{repo}#{number}"
    for lp in projects():
        lc = cached_load(lp)
        if not (lc or {}).get("design_lead"):
            continue
        st = design_lead_state(lc)
        for bucket in ("held", "escalated"):
            e = (st.get(bucket) or {}).get(key)
            if e and (not project or e.get("project") in (None, project)):
                return lp, e
    return None, None


def question_route(cfg, repo, number, hours, qtype=None, chain=None):
    """(route, why, lead name) for a question from <repo>#<number> that has waited <hours>: route
    "design-lead" when an active lead in the chain still owns it (not escalated by it, not past its
    DESIGN_LEAD_ESCALATE_HOURS), else "human" (via the fallback) with why (None when no lead covers it)."""
    chain = chain or route_chain(cfg["project"], repo, qtype, addresses=False)
    why, key = None, f"{repo}#{number}"
    for hop in chain:
        if hop["kind"] == "fallback" or not hop["active"]:
            continue
        lc = cached_load(hop["project"])
        esc = (design_lead_state(lc).get("escalated") or {}).get(key)
        if esc:
            why = f"{hop['name']} escalated it: {esc.get('reason')}"
            continue
        limit = lc["design_lead"].get("escalate_hours") or 2
        if hours is not None and hours >= limit * (1 + sum(1 for h in chain[:chain.index(hop)] if h["kind"] != "fallback" and h["active"])):
            why = f"{hop['name']} hasn't answered it in {limit:g}h"
            continue
        return "design-lead", None, hop["name"]
    return "human", why, None
