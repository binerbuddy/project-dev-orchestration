"""Tests of bin/reminder and bin/handoff-hook: reminder.py <engine> <new folder>. No herdr and no real session. Prints ok or FAIL for each."""
import importlib.machinery, importlib.util, json, os, subprocess, sys, tempfile, time
sys.dont_write_bytecode = True
BIN = os.path.realpath(sys.argv[1]) + "/bin"; sys.path.insert(0, BIN)
T = tempfile.mkdtemp(dir=sys.argv[2]); F = T + "/fleet"; os.mkdir(F)
os.environ.update(PDO_FLEET_DIR=F, XDG_STATE_HOME=T + "/state", CLAUDE_CONFIG_DIR=T + "/claude")
ld = importlib.machinery.SourceFileLoader("reminder", BIN + "/reminder"); r = importlib.util.module_from_spec(importlib.util.spec_from_loader("reminder", ld)); ld.exec_module(r)
import pdo_handoff as h
bad = 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
S = "00000001-0000-0000-0000-000000000001"; P = f"{T}/{S}.jsonl"; ME = f"{os.getpid()}-{r.started(os.getpid())}"; name = ["Lead (x)"]
r.who = lambda: (name[0], ME)
def full(pct, *before): open(P, "w").write("".join(json.dumps(x) + "\n" for x in (*before, {"type": "assistant", "message": {"model": "m", "usage": {"input_tokens": 368000 * pct // 100}, "content": [{"type": "text", "text": "SECRET-WORDS"}]}})))
def on(**k): open(F + "/reminder.json", "w").write(json.dumps({"on": ["Lead (x)", "builders"], **k}))
def ask(event="UserPromptSubmit", **k): return r.hook(json.dumps({"session_id": S, "transcript_path": P, "hook_event_name": event, **k}))
def files(): return {f: open(f"{F}/reminder/{f}").read() for f in os.listdir(F + "/reminder")}
def forget(): [os.unlink(f"{F}/reminder/{f}") for f in os.listdir(F + "/reminder")]
full(90); ok("nobody is switched on: nothing, and nothing is written", (None, False), (ask(), os.path.exists(F + "/reminder")))
on(); full(84); ok("84 percent: nothing", None, ask()); full(86); x = ask() or ""; ok("86 percent: told, with the place", True, "86 percent" in x and h.path("Lead (x)") in x and "Session jobs" in x)
ok("only once", None, ask("PostToolUse")); ok("no text of the session is stored", False, "SECRET" in str(files())); ok("what is stored", ["at", "name", "percent", "proc"], sorted(json.loads(files()[S + ".json"])))
open(h.path("Lead (x)"), "w").write("x"); ok("after a summary: read it first", True, h.path("Lead (x)") in (ask("SessionStart", source="compact") or "")); ok("... and the next fill-up is told again", True, bool(ask()))
ok("after a /clear, too", True, bool(ask("SessionStart", source="clear"))); ok("a new start or a resume: nothing", (None, None), (ask("SessionStart", source="startup"), ask("SessionStart", source="resume")))
ask(); full(30); ask(); full(90); ok("a summary that nobody reported: told again", True, bool(ask()))
os.unlink(h.path("Lead (x)")); ok("no handoff there: nothing to read", None, ask("SessionStart", source="compact"))
forget(); name[0] = "widget-92 a long brief"; x = ask() or ""; ok("a builder: its own file, without the tables", True, "/handoffs/widget-92.md" in x and "Session jobs" not in x)
forget(); name[0] = "Someone else"; ok("another tab: nothing", None, ask()); name[0] = None; ok("a tab that isn't known: nothing", None, ask()); name[0] = "Lead (x)"
ok("a helper agent: nothing", None, ask(agent_id="a1")); ok("a record that isn't this session's", None, ask(transcript_path="/etc/passwd")); ok("a session id with a path in it", None, r.hook(json.dumps({"session_id": "../../x", "transcript_path": "../../x.jsonl", "hook_event_name": "UserPromptSubmit"})))
open(T + "/other-" + S, "w").close(); on(skip=T + "/other-{session}"); ok("another hook covers this session", None, ask()); on(skip=T + "/none-{session}"); ok("... and when it doesn't", True, bool(ask()))
forget(); on(percent=60); full(65); ok("another percentage", True, bool(ask())); forget(); on(percent="no"); ok("a percentage that isn't one: 85", (None, 85), (ask(), r.settings()["percent"])); open(F + "/reminder.json", "w").write("{"); ok("settings that can't be read: nobody", None, ask())
forget(); full(65, {"type": "system", "subtype": "compact_boundary", "compactMetadata": {"trigger": "auto", "preTokens": 250000, "postTokens": 9}}); on(); ok("it goes by the size at which this session was summarized", True, "96 percent" in (ask() or ""))
# who wrote nothing
m = f"{F}/reminder/{S}.json"
def mark(**k): open(m, "w").write(json.dumps({"at": int(time.time()) - 1900, "percent": 86, "name": "Lead (x)", "proc": ME, **k}))
mark(); ok("30 minutes without a handoff", ["Lead (x)"], [x["name"] for x in r.late()]); open(h.path("Lead (x)"), "w").write("x"); ok("... written since: fine", [], r.late()); os.utime(h.path("Lead (x)"), (1, 1)); ok("... an older one doesn't count", 1, len(r.late()))
mark(at=int(time.time()) - 600); ok("10 minutes: not yet", [], r.late()); mark(proc="1-5"); ok("the session has ended", [], r.late()); mark(at="x"); ok("a mark that can't be read", [], r.late())
# the hook itself
def sh(text, **env): q = subprocess.run(["bash", BIN + "/handoff-hook"], input=text, capture_output=True, text=True, timeout=20, env={**os.environ, **env}); return q.returncode, q.stdout, q.stderr
E = json.dumps({"session_id": S, "transcript_path": P, "hook_event_name": "PostToolUse", "tool_response": "y" * 300000}, separators=(",", ":"))
ok("hook: switched off", (0, "", ""), sh(E, PDO_FLEET_DIR=T + "/none")); ok("hook: rubbish", (0, "", ""), sh("rubbish")); ok("hook: nothing on stdin", (0, "", ""), sh("")); forget()
ok("hook: outside a tab it says nothing", (0, "", ""), sh(E)); ok("... but it did look", True, os.path.exists(f"{F}/reminder/{S}.look"))
look = f"{F}/reminder/{S}.look"; open(look, "w").write(f"{int(time.time()) - 60}\n"); a = open(look).read(); sh(E); ok("hook: not again within 2 minutes after a tool", a, open(look).read()); sh(E.replace("PostToolUse", "UserPromptSubmit")); ok("... but at each prompt", False, a == open(look).read())
open(look, "w").write("1\n"); sh(E.replace('"hook_event', '"agent_id":"a1","hook_event')); ok("hook: a helper's call isn't looked at", "1\n", open(look).read())
j = json.load(open(BIN + "/../hooks/hooks.json"))["hooks"]; ok("the plugin's hook: at most 2 seconds each", {2}, {y["timeout"] for v in j.values() for g in v for y in g["hooks"]})
# a builder's session after a /clear
N = S[:-1] + "2"; d = T + "/claude/projects/p"; os.makedirs(d); open(f"{d}/{S}.jsonl", "w").close(); slot = {"agent": {"agent_session": {"value": N}}}
open(f"{d}/{N}.jsonl", "w").write(json.dumps({"type": "derived-from", "sessions": [{"id": S, "via": "clear"}]}) + "\n"); ok("a /clear is followed", N, h.cleared_from(slot, S)); ok("... not from another session", None, h.cleared_from(slot, S[:-1] + "3")); ok("... nor without a change", None, h.cleared_from(slot, N))
open(f"{d}/{N}.jsonl", "w").write(json.dumps({"type": "derived-from", "sessions": [{"id": S, "via": "fork"}]}) + "\n"); ok("... nor over a fork", None, h.cleared_from(slot, S))
sys.exit(bad)
