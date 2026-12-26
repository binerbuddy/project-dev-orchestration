"""Tests of bin/team-refresh for a special team's lead: teamrefresh.py <engine> <new folder>. A made-up lead, a real git repo, no herdr. Prints ok or FAIL for each."""
import argparse, contextlib, datetime, importlib.machinery, importlib.util, io, json, os, re, subprocess, sys, tempfile, time, types
sys.dont_write_bytecode = True
BIN = os.path.realpath(sys.argv[1]) + "/bin"; sys.path.insert(0, BIN)
T = tempfile.mkdtemp(dir=sys.argv[2])
os.environ.update(PDO_FLEET_DIR=T + "/fleet", PDO_STATE_DIR=T + "/state", TEAM_REFRESH_POLL_SEC="0.01", TEAM_REFRESH_SETTLE_SEC="0.01", TEAM_REFRESH_TOKEN="tok123",
                  GIT_AUTHOR_NAME="a", GIT_AUTHOR_EMAIL="a@example.com", GIT_COMMITTER_NAME="a", GIT_COMMITTER_EMAIL="a@example.com")
for d in ("fleet", "state", "repo"): os.mkdir(f"{T}/{d}")
ld = importlib.machinery.SourceFileLoader("tr", BIN + "/team-refresh"); t = importlib.util.module_from_spec(importlib.util.spec_from_loader("tr", ld)); ld.exec_module(t)
r, herdr, handoff = t.pdo_refresh, t.pdo_herdr, t.pdo_handoff
r.TYPE = 0.3; r.helpers = lambda p: False
real_run = subprocess.run
herdr.subprocess = types.SimpleNamespace(TimeoutExpired=subprocess.TimeoutExpired, run=lambda *a, **k: types.SimpleNamespace(returncode=0, stdout=L.screen))
bad, N = 0, 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
def git(*a, **k): return real_run(["git", "-C", T + "/repo", *a], capture_output=True, text=True, **k).stdout.strip()
git("init", "-q"); BOX = "● x\n" + "─" * 40 + "\n❯ %s\n" + "─" * 40
def commit(ago=0):
    global N
    N += 1; open(T + "/repo/STATUS.md", "w").write(f"{N}\n"); git("add", "STATUS.md")
    at = f"@{int(time.time()) - ago} +0000"; git("commit", "-qm", "x", env={**os.environ, "GIT_AUTHOR_DATE": at, "GIT_COMMITTER_DATE": at})
class Lead:
    def __init__(self, script): self.script, self.heard, self.told, self.screen, self.status, self.n = script, [], [], BOX % "", "idle", 0; self.new(None)
    def new(self, old):
        global N
        N += 1; self.path = f"{T}/{N:08}-0000-0000-0000-000000000000.jsonl"; open(self.path, "w").close()
        if old: self.put({"type": "derived-from", "sessions": [{"id": os.path.basename(old)[:-6], "via": "clear"}]})
    def put(self, d):
        with open(self.path, "a") as f: f.write(json.dumps({"timestamp": datetime.datetime.fromtimestamp(time.time() + 0.001, datetime.timezone.utc).isoformat(), **d}) + "\n")
    def answer(self, x): self.put({"type": "assistant", "message": {"content": [{"type": "text", "text": x}]}})
    def ready(self, x): self.answer("HANDOFF-READY " + re.search(r"tok123(-\d)?", x)[0])
    def hear(self, slot, x): self.heard.append(x); self.script(self, x); return True
    def run(self, wait=0.02, **k):
        global L
        L = self; r.slot_of = lambda n: {"name": n, "pane_id": "p", "status": self.status, "agent": {"agent": "claude"}} if self.status else None
        herdr.transcript_of, r.say = (lambda s: self.path), self.hear; r.tell_ceo = lambda n, x: self.told.append(x)
        handoff.process = lambda s: {"status": "idle", "startedAt": time.time() - 60}
        cfg = {"project": "zeta", "manager": "Zeta Lead", "state_dir": T + "/state", "repo_root": {"notes": T + "/repo"}, "special_team_skill": "/lead"}
        with contextlib.redirect_stdout(io.StringIO()) as out: self.rc = t.refresh(cfg, argparse.Namespace(**{"if_idle": False, "min_hours": None, "wait_min": wait, **k}))
        self.out = out.getvalue(); return self
    def kinds(self): return ["ask" if x.startswith("Context refresh") else "again" if x.startswith("Nothing is cleared") else "clear" if x == "/clear" else "reload" if x == "/lead project=zeta refreshed" else x for x in self.heard]
L = None; commit(ago=900)
def good(me, x):
    if x.startswith(("Context refresh", "Nothing is cleared")): commit(); me.ready(x)
    elif x == "/clear": me.new(me.path)
ALL = ["ask", "clear", "reload"]
x = Lead(good).run(); ok("handoff, /clear, reload", (0, ALL), (x.rc, x.kinds())); ok("... recorded", "Zeta Lead", json.load(open(T + "/state/zeta-team-refresh.json"))["lead"])
x = Lead(good).run(min_hours=20); ok("not again within 20 hours", (0, []), (x.rc, x.heard)); x = Lead(lambda me, x: None).run(0.003); ok("no answer: no /clear", (1, ["ask"]), (x.rc, x.kinds()))
for n, k, v in (("works", "status", "working"), ("has unsent text", "screen", BOX % "wait"), ("has a question", "screen", "1. a\nEnter to select"), ("can't be seen", "screen", "")):
    x = Lead(good); setattr(x, k, v); x.run(); ok(f"a lead that {n}: refused", (4, []), (x.rc, x.heard)); x.run(if_idle=True); ok("... and skipped by the timer", (0, []), (x.rc, x.heard))
json.dump({"from": time.time() - 9, "until": time.time() + 99, "by": "x"}, open(T + "/fleet/quiet.json", "w")); x = Lead(good).run(); ok("a quiet window", (4, []), (x.rc, x.heard)); os.remove(T + "/fleet/quiet.json")
def news(me, x):
    good(me, x)
    if x.startswith("Context"): me.put({"type": "user", "message": {"content": "one more thing"}}); me.answer("I will.")
x = Lead(news).run(); ok("a message after the handoff: asked again, then cleared", (0, ["ask", "again", "clear", "reload"]), (x.rc, x.kinds()))
def always(me, x): good(me, x); me.put({"type": "user", "message": {"content": "more"}}); me.answer("I will.")
x = Lead(always).run(0.05); ok("... each time again: never cleared", (1, ["ask", "again", "again", "again"]), (x.rc, x.kinds()))
def lazy(me, x):
    me.n += 1; me.ready(x) if me.n == 1 else good(me, x)
time.sleep(1.1); x = Lead(lazy).run(0.05); ok("the status file wasn't committed: asked again, then cleared", ["ask", "again", "clear", "reload"], x.kinds()); ok("... and told why", True, "STATUS.md wasn't committed after the request" in x.heard[1])
def dirty(me, x): commit(); open(T + "/repo/STATUS.md", "a").write("later\n"); me.ready(x)
x = Lead(dirty).run(0.05); ok("changes that aren't committed: never cleared", (1, False), (x.rc, "clear" in x.kinds())); commit()
def typing(me, x): good(me, x); me.screen = BOX % "half a sentence"
x = Lead(typing).run(0.005); ok("unsent text after the handoff: not cleared", (1, ["ask"]), (x.rc, x.kinds()))
def moved(me, x): me.new(None)
x = Lead(moved).run(); ok("another session in the tab: stopped", (1, ["ask"]), (x.rc, x.kinds()))
def stuck(me, x):
    if x != "/clear": good(me, x)
x = Lead(stuck).run(); ok("/clear without a new session: no reload, and the CEO hears it", (1, ["ask", "clear"], 1), (x.rc, x.kinds(), len(x.told)))
def blind(me, x):
    good(me, x)
    if x == "/clear": me.screen = ""
x = Lead(blind).run(); ok("a screen that can't be read before the reload: the CEO hears it, with the command", (1, ["ask", "clear"], True), (x.rc, x.kinds(), "/lead project=zeta refreshed" in x.told[0]))
# the timer rests after a stopped run
F = T + "/state/zeta-team-refresh-stopped.json"; silent = lambda me, x: None
def rest(hours):
    d = json.load(open(F)); d["at"] = int(time.time() - hours * 3600); json.dump(d, open(F, "w"))
def fresh():
    for f in (F, T + "/state/zeta-team-refresh.json"):
        if os.path.exists(f): os.remove(f)
fresh(); x = Lead(silent).run(0.003, min_hours=20); y = Lead(good).run(min_hours=20); ok("after a stopped run the timer doesn't ask again", (1, 0, [], True), (x.rc, y.rc, y.heard, "the last run stopped" in y.out)); ok("... and the CEO hears nothing yet", [], x.told + y.told)
rest(3.9); ok("... not after 3.9 hours", [], Lead(good).run(min_hours=20).heard); rest(4.1); x = Lead(silent).run(0.003, min_hours=20); ok("... after 4.1 hours it asks; the second stop in a row goes to the CEO", (1, ["ask"], 1), (x.rc, x.kinds(), len(x.told)))
rest(4.1); x = Lead(silent).run(0.003, min_hours=20); ok("... the third one doesn't", (1, 0), (x.rc, len(x.told))); x = Lead(good).run(); ok("by hand it goes on at once, and a good run ends the count", (0, ALL, False), (x.rc, x.kinds(), os.path.exists(F)))
fresh(); Lead(silent).run(0.003, min_hours=20); rest(5); x = Lead(good); x.status = None; x.run(min_hours=20); ok("a lead that isn't running doesn't end the count", (0, 1), (x.rc, json.load(open(F))["count"]))
open(F, "w").write("{"); ok("a record that can't be read counts as stopped when it was written", [], Lead(good).run(min_hours=20).heard); os.utime(F, (1, 1)); ok("... an old one doesn't hold anything up", ALL, Lead(good).run(min_hours=20).kinds())
fresh(); json.dump({"at": time.time() + 9e5, "count": 1}, open(F, "w")); ok("a time in the future doesn't stop it forever", ALL, Lead(good).run(min_hours=20).kinds())
sys.exit(bad)
