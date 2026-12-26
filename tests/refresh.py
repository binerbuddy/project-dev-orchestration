"""Tests of bin/pdo_refresh.py with a made-up lead: refresh.py <engine> <new folder>. No herdr, no real tab. Prints ok or FAIL for each."""
import contextlib, datetime, io, json, os, re, subprocess, sys, tempfile, time, types
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1] + "/bin")
T = tempfile.mkdtemp(dir=sys.argv[2])
os.environ.update(PDO_FLEET_DIR=T + "/fleet", PDO_STATE_DIR=T + "/state", TEAM_REFRESH_POLL_SEC="0.01", TEAM_REFRESH_SETTLE_SEC="0.01", TEAM_REFRESH_TOKEN="tok123")
import pdo_handoff as h, pdo_herdr, pdo_refresh as r
r.REPLY, r.TYPE = 0.3, 0.3
BOX = "● done\n" + "─" * 40 + "\n❯ %s\n" + "─" * 40
code = lambda t: re.search(r"tok123(-\d)?", t)[0]
bad = 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
iso = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
TABLES = ("tok123\n## Open promises\n| id | to | what | who has it | due | waits id |\n|---|---|---|---|---|---|\n", "\n## Session jobs\n| what | when | until | prompt |\n|---|---|---|---|\n")
N, TELL = 0, r.tell_ceo
class Lead:
    """Hears what the engine types, and does what its script says."""
    def __init__(self, script, full=80, jobs=()):
        global N
        N += 1
        self.name, self.script, self.heard, self.status, self.asks, self.screen, self.cc, self.told, self.on = f"Lead {N}", script, [], "idle", False, BOX % "", "idle", [], True
        self.sessions, self.started = 0, time.time() - 7200
        self.new(None)
        for i, (cron, prompt) in enumerate(jobs):
            t = time.time() - 60
            self.put({"type": "assistant", "timestamp": iso(t), "message": {"content": [{"type": "tool_use", "id": f"u{i}", "name": "CronCreate", "input": {"cron": cron, "prompt": prompt, "recurring": True}}]}})
            self.put({"type": "user", "timestamp": iso(t), "toolUseResult": {"id": f"j{i}", "recurring": True, "nextFireAt": 0, "humanSchedule": ""}, "message": {"content": [{"type": "tool_result", "tool_use_id": f"u{i}"}]}})
        self.put({"type": "assistant", "timestamp": iso(time.time() - 50), "message": {"model": "m", "usage": {"input_tokens": 368000 * full // 100}, "content": []}})
    def new(self, old):
        self.sessions += 1
        self.path = f"{T}/{N:08}-0000-0000-0000-{self.sessions:012}.jsonl"
        open(self.path, "w").close()
        if old:
            self.put({"type": "derived-from", "sessions": [{"id": os.path.basename(old)[:-6], "via": "clear"}]})
    def put(self, d):
        with open(self.path, "a") as f:
            f.write(json.dumps(d) + "\n")
    def answer(self, text):
        self.put({"type": "assistant", "timestamp": iso(time.time() + 0.001), "message": {"content": [{"type": "text", "text": text}]}})
    def write(self, text):
        with open(h.path(self.name), "w") as f:
            f.write(text)
        os.utime(h.path(self.name), (time.time() + 1, time.time() + 1))
    def slot(self):
        return {"name": self.name, "pane_id": "p1", "status": self.status, "agent": {"agent": "claude"}}
    def hear(self, slot, text):
        self.heard.append(text)
        return self.script(self, text) is not False
    def run(self, wait=0.02, **k):
        r.slot_of = lambda n: self.slot() if self.status else None
        pdo_herdr.transcript_of = lambda s: self.path
        pdo_herdr.subprocess = types.SimpleNamespace(TimeoutExpired=subprocess.TimeoutExpired, run=lambda *a, **k: self.look())  # typing_hold itself is the real one
        if self.on: r.switch(self.name, True)
        h.process = lambda s: {"status": self.cc, "startedAt": self.started} if self.cc else None
        r.say, r.tell_ceo = self.hear, lambda n, t: self.told.append(t)
        with contextlib.redirect_stdout(io.StringIO()) as self.out:
            self.rc = r.refresh(self.name, "/role project=acme", wait, **k)
        return self
    def look(self):
        return types.SimpleNamespace(returncode=0, stdout="  1. this\nEnter to select" if self.asks else self.screen)
    def kinds(self):
        return ["clear" if t == "/clear" else "ask" if t.startswith("Fresh start") else "fix" if t.startswith("The handoff isn't") else "more" if t.startswith("Something came in") else "reload" if t.startswith("/role") else "again" for t in self.heard]
    def result(self):
        return (r.state()["leads"].get(self.name) or {}).get("result")
def good(jobs=""):
    def f(me, text):
        if text.startswith(("Fresh start", "The handoff isn't", "Something came in")):
            c = code(text); me.write(TABLES[0].replace("tok123", c) + TABLES[1] + jobs); me.answer(f"Done.\nHANDOFF-READY {c}")
        elif text == "/clear":
            me.new(me.path)
        elif text.startswith("/role"):
            me.answer(f"REFRESHED {code(text[-12:])}")
    return f
x = Lead(good()).run(); ok("a good handoff: asked, cleared, reloaded, answered", (0, ["ask", "clear", "reload"], "done", []), (x.rc, x.kinds(), x.result(), x.told))
ok("the reload names the role and the handoff first", True, x.heard[2].startswith("/role project=acme This is a fresh start. Read your handoff first") and h.path(x.name) in x.heard[2])
ok("a version is kept", 1, len([f for f in os.listdir(h.folder() + "/earlier") if f.startswith("lead-1.")])); n = len(x.heard); x.run(); ok("not again right away", n, len(x.heard))
x = Lead(good(), full=60).run(); ok("60 percent full: nothing", (0, []), (x.rc, x.heard)); x = Lead(good(), full=60); x.started -= 21 * 3600; x.run(); ok("21 hours: due", ["ask", "clear", "reload"], x.kinds())
x = Lead(good(), full=10).run(force=True); ok("by hand: also when it isn't due", ["ask", "clear", "reload"], x.kinds())
# never while ...
for n, k, v in (("working", "status", "working"), ("in a state that herdr doesn't know", "status", "unknown"), ("a question is open", "asks", True), ("its screen can't be read", "screen", ""),
                ("a background command runs", "cc", "shell"), ("Claude Code says busy", "cc", "busy"), ("its process can't be found", "cc", None)):
    x = Lead(good()); setattr(x, k, v); x.run(); ok(f"never while {n}", (0, []), (x.rc, x.heard)); x.run(force=True); ok("... and by hand it's refused", (4, []), (x.rc, x.heard))
x = Lead(good()); x.status = None; x.run(); ok("not running", (0, []), (x.rc, x.heard))
def helper(me, last, age=60):
    d = me.path[:-6] + "/subagents"; os.makedirs(d, exist_ok=True); q = d + "/agent-1.jsonl"; open(q, "w").write(json.dumps(last) + "\n"); os.utime(q, (time.time() - age,) * 2)
TOOL = {"type": "assistant", "message": {"stop_reason": "tool_use", "content": [{"type": "tool_use"}]}}; END = {"type": "assistant", "message": {"stop_reason": "end_turn", "content": [{"type": "text"}]}}
x = Lead(good()); helper(x, TOOL, 3000); x.run(); ok("never while a helper waits for a long command", [], x.heard); helper(x, END); x.run(); ok("a helper that has ended doesn't hold it back", 3, len(x.heard))
x = Lead(good()); helper(x, TOOL, 7 * 3600); x.run(); ok("nor one that was cut off long ago", 3, len(x.heard))
os.makedirs(T + "/fleet", exist_ok=True); open(T + "/fleet/quiet.json", "w").write(json.dumps({"from": time.time() - 9, "until": time.time() + 99, "by": "x"})); x = Lead(good()).run(); ok("never in a quiet window", [], x.heard)
open(T + "/fleet/quiet.json", "w").write("{"); x = Lead(good()).run(); ok("a quiet window that can't be read counts", [], x.heard); os.remove(T + "/fleet/quiet.json")
soon = datetime.datetime.fromtimestamp(time.time() + 900); x = Lead(good(), jobs=[(f"{soon.minute} {soon.hour} * * *", "look")]).run(); ok("never when a session job is due within 30 minutes", [], x.heard)
# the answers
x = Lead(lambda me, t: me.answer("NOT-NOW 14:30 a merge is under way")); x.run(); ok("NOT-NOW: nothing is cleared", (0, ["ask"], "put off", []), (x.rc, x.kinds(), x.result(), x.told))
x.run(); ok("... and it isn't asked again before that time", 1, len(x.heard))
for i in (2, 3):
    r.note(x.name, not_now=0); x.run()
ok("... the third time the CEO hears it, without the reason", (3, 1, False), (len(x.heard), len(x.told), "merge" in str(x.told)))
now = datetime.datetime(2026, 1, 5, 23, 0).timestamp(); ok("NOT-NOW: a time after midnight", now + 5400, r.later("NOT-NOW 00:30 x", now)[0]); ok("... at most 12 hours", now + 12 * 3600, r.later("NOT-NOW 22:00 x", now)[0]); ok("... no time: an hour", now + 3600, r.later("NOT-NOW later", now)[0])
x = Lead(lambda me, t: None).run(0.003); ok("no answer: stopped before /clear, and told", (1, ["ask"], 1), (x.rc, x.kinds(), len(x.told)))
x = Lead(lambda me, t: me.put({"type": "user", "timestamp": iso(time.time() + 1), "message": {"content": "HANDOFF-READY tok123"}})).run(0.003); ok("the engine's own words don't count as the answer", (1, ["ask"]), (x.rc, x.kinds()))
x = Lead(lambda me, t: me.answer("HANDOFF-READY tok123")).run(); ok("ready, but no file: told what is wrong twice, never cleared", (1, ["ask", "fix", "fix"], 1), (x.rc, x.kinds(), len(x.told)))
def once(me, t):
    me.n = getattr(me, "n", 0) + 1
    if me.n == 1: me.write("tok123\nno tables"); me.answer("HANDOFF-READY tok123")
    else: good()(me, t)
x = Lead(once).run(); ok("a mistake that is corrected", ["ask", "fix", "clear", "reload"], x.kinds())
J = [("0 0 1 1 *", "the yearly look")]; x = Lead(good(), jobs=J).run(); ok("a session job that isn't in the handoff: never cleared", (1, False), (x.rc, "clear" in x.kinds()))
x = Lead(good("| y | 0 0 1 1 * | - | the yearly look |\n"), jobs=J).run(); ok("a listed job: done, and still there", (0, "done", []), (x.rc, x.result(), x.told)); ok("the request offers its line", True, "| repeats | 0 0 1 1 * | - | the yearly look |" in x.heard[0])
def late(me, t):
    good()(me, t)
    if t.startswith("Fresh start"): me.asks = True
x = Lead(late).run(0.005); ok("a question that comes up after the handoff: not cleared", (1, ["ask"]), (x.rc, x.kinds()))
def moved(me, t): me.new(None)
x = Lead(moved).run(); ok("another session in the tab: stopped", (1, ["ask"]), (x.rc, x.kinds()))
def mute(me, t):
    if not t.startswith(("/role", "Please read")): good()(me, t)
x = Lead(mute).run(); ok("no answer after the reload: asked once more, then the CEO", (1, ["ask", "clear", "reload", "again"], 1), (x.rc, x.kinds(), len(x.told)))
# what comes in after the handoff
def news(always):
    def f(me, t):
        good()(me, t)
        if t.startswith("Fresh start") or (always and t.startswith("Something")):
            me.put({"type": "user", "timestamp": iso(time.time()), "message": {"content": "please do it at 9"}}); me.answer("I will.")
    return f
x = Lead(news(False)).run(); ok("a message after the handoff: asked again, and only then cleared", (0, ["ask", "more", "clear", "reload"], "done"), (x.rc, x.kinds(), x.result())); ok("... with a new code, in the file, too", (True, True), ("HANDOFF-READY tok123-1" in x.heard[1], "tok123-1" in open(h.path(x.name)).read()))
x = Lead(news(True)).run(0.05); ok("... each time again: never cleared", (1, ["ask", "more", "more", "more"], 1), (x.rc, x.kinds(), len(x.told))); n = len(x.heard); x.run(); ok("... and the timer leaves it alone for a while", n, len(x.heard))
def after(d):
    x = Lead(good()); x.answer("HANDOFF-READY tok123"); x.put(d) if isinstance(d, dict) else open(x.path, "a").write(d); return r.came_after(x.path, "HANDOFF-READY tok123")
ok("after the reply: what Claude Code writes itself doesn't count", [False] * 3, [after(d) for d in ({"type": "system", "subtype": "turn_duration"}, {"type": "attachment", "attachment": {"type": "hook_success"}}, {"type": "last-prompt"})])
ok("... a queued message, a loop's tick, a tool, an unknown kind, and a half line do", [True] * 5, [after(d) for d in ({"type": "queue-operation", "operation": "enqueue"}, {"type": "system", "subtype": "scheduled_task_fire"}, {"type": "assistant", "message": {"content": [{"type": "tool_use"}]}}, {"type": "something-new"}, '{"type": "us')])
ok("... and so does a record that isn't there", True, r.came_after(T + "/none.jsonl", "x"))
def during(change, wait=0.005):
    """Something changes while the engine reads the jobs for the last time."""
    x, jobs = Lead(good()), h.jobs
    def slow(*a):
        out = jobs(*a)
        if x.heard: change(x)
        return out
    h.jobs = slow; x.run(wait); h.jobs = jobs; return x
def write(x): x.screen = BOX % "wait, not yet"
x = during(write); ok("unsent text that appears during the last check: not cleared", (1, ["ask"]), (x.rc, x.kinds()))
x = during(lambda x: setattr(x, "screen", "")); ok("a screen that can't be read during the last check: not cleared", (1, ["ask"]), (x.rc, x.kinds()))
x = Lead(good()); seen = x.look
def look():
    if len(x.heard) == 1: x.look = seen; x.put({"type": "user", "message": {"content": "one more thing"}})
    return seen()
x.look = look; x.run(); ok("a message in the very last moment: not cleared without a new handoff", ["ask", "more", "clear", "reload"], x.kinds())
def blind(back):
    def f(me, t):
        good()(me, t)
        if t == "/clear":
            me.screen, n = BOX % "my text" if back else "", [0]; look = me.look
            def later():
                n[0] += 1
                if back and n[0] > 3: me.screen = BOX % ""
                return look()
            me.look = later
    return f
x = Lead(blind(False)).run(); ok("a screen that can't be read before the reload: nothing is typed, and the CEO hears it", (1, ["ask", "clear"], 1, True), (x.rc, x.kinds(), len(x.told), "/role project=acme" in x.told[0]))
x = Lead(blind(True)).run(); ok("somebody writes in the tab before the reload: typed when they are done", (0, ["ask", "clear", "reload"]), (x.rc, x.kinds()))
def turned(me, t): good()(me, t); r.switch(me.name, False)
x = Lead(turned).run(); ok("switched off during the handoff: never cleared", (1, ["ask"], []), (x.rc, x.kinds(), x.told)); ok("... and it stays off", False, x.name in r.state()["on"])
x = Lead(turned); x.on = False; x.run(force=True); ok("... a run by hand doesn't need the switch", ["ask", "clear", "reload"], x.kinds())
def hush(me, t): good()(me, t); json.dump({"from": time.time() - 9, "until": time.time() + 99, "by": "x"}, open(T + "/fleet/quiet.json", "w"))
x = Lead(hush).run(0.005, force=True); os.remove(T + "/fleet/quiet.json"); ok("a quiet window that begins during a run by hand: not cleared", (1, ["ask"]), (x.rc, x.kinds()))
# the CEO's own tab
x = Lead(good()); r.slot_of = lambda n: x.slot(); r.say = x.hear; r.shutil = types.SimpleNamespace(which=lambda n: None); x.script = lambda me, t: None; pdo_herdr.subprocess.run = lambda *a, **k: x.look()
with contextlib.redirect_stdout(io.StringIO()):
    x.screen = BOX % "half a sen"; TELL("Lead 1", "one"); x.screen = ""; TELL("Lead 1", "two"); x.screen = BOX % ""; TELL("Lead 1", "three"); TELL("CEO", "four")
ok("the CEO is told only when its tab can take it", ["From the engine: three"], x.heard)
real = time.time
class Clock:
    def __getattr__(self, k): return getattr(time, k)
off = [0]; c = Clock(); c.__dict__["time"] = lambda: real() + off[0]
def noclear(me, t):
    if t == "/clear": r.time.sleep = lambda s: off.__setitem__(0, off[0] + 30)
    else: good()(me, t)
r.time = c; x = Lead(noclear).run(); ok("/clear without a new session: nothing more is typed", (1, ["ask", "clear"], 1), (x.rc, x.kinds(), len(x.told)))
sys.exit(bad)
