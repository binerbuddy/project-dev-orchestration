"""Tests of bin/pdo_handoff.py: handoff.py <engine> <new folder>. Prints ok or FAIL for each, and ends with 1 when one failed."""
import datetime, json, os, sys, tempfile, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1] + "/bin")
T = tempfile.mkdtemp(dir=sys.argv[2])
os.environ["PDO_FLEET_DIR"] = T + "/fleet"
import pdo_handoff as h
bad = 0
def ok(n, w, g):
    global bad
    print("ok  " if w == g else "FAIL", n, "" if w == g else f"wanted {w!r}, got {g!r}"); bad |= w != g
def why(f, *a):
    try: f(*a)
    except ValueError as e: return str(e)
    return None
P = "## Open promises\n| id | to | what | who has it | due | waits id |\n|---|---|---|---|---|---|\n"
J = "## Session jobs\n| what | when | until | prompt |\n|---|---|---|---|\n"
ok("path", T + "/fleet/handoffs/repo-manager-acme.md", h.path("Repo Manager (acme)")); ok("path stays inside", T + "/fleet/handoffs/etc-x.md", h.path("../../etc/x"))
ok("path: no name", "a lead without a name", why(h.path, "../")); ok("folder is private", "0o700", oct(os.stat(h.folder()).st_mode & 0o777))
ok("no promises", [], h.promises(P + "\ntext\n")); g = h.promises(P + "| p1 | Ann | say \\| when | me | 2026-01-31 | - |\n| p2 | Bo | x | me | none | w1 |\n## Next\n| a |\n")
ok("two promises, and a | in a cell", [("p1", "say | when"), ("p2", "x")], [(r["id"], r["what"]) for r in g]); ok("a date ends with its day", datetime.datetime(2026, 2, 1).timestamp(), g[0]["due_at"]); ok("none", None, g[1]["due_at"])
for n, t, w in (("no section", "x", "exactly one"), ("two sections", P + P, "exactly one"), ("no header", "## Open promises\nnone\n", "needs the header"), ("a missing cell", P + "| p1 | Ann | x | me | none |\n", "needs 6 cells"),
                ("a bad date", P + "| p1 | A | x | me | soon | - |\n", "not a due date"), ("an id twice", P + "| p1 | A | x | me | none | - |\n" * 2, "its own short id"), ("an empty promise", P + "| p1 | A |  | me | none | - |\n", "says nothing")):
    ok(n, True, w in str(why(h.promises, t)))
D = lambda *a: datetime.datetime(*a).timestamp()
ok("cron: a day's time", [D(2026, 1, 5, 9, 3)], h.fires("3 9 * * *", D(2026, 1, 5), 86400)); ok("cron: steps", 4, len(h.fires("*/15 * * * *", D(2026, 1, 5), 3600)))
ok("cron: Sunday is 0 and 7", h.fires("0 9 * * 0", D(2026, 1, 1), 7 * 86400), h.fires("0 9 * * 7", D(2026, 1, 1), 7 * 86400)); ok("cron: lists and ranges", 5, len(h.fires("3 3,8,13-14,18 * * *", D(2026, 1, 5), 86400)))
# a session's record: made-up jobs, over a /clear
now = time.time(); iso = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
A, B = "a" * 8 + "-0000-0000-0000-" + "a" * 12, "b" * 8 + "-0000-0000-0000-" + "b" * 12
def use(n, name, i, t): return json.dumps({"type": "assistant", "timestamp": iso(t), "message": {"content": [{"type": "tool_use", "id": n, "name": name, "input": i}]}}) + "\n"
def res(n, r, t, err=False): return json.dumps({"type": "user", "timestamp": iso(t), "toolUseResult": r, "message": {"content": [{"type": "tool_result", "tool_use_id": n, "is_error": err}]}}) + "\n"
def make(n, id, cron, prompt, t, nxt=None): return use(n, "CronCreate", {"cron": cron, "prompt": prompt, "recurring": nxt is None}, t) + res(n, {"id": id, "recurring": nxt is None, "nextFireAt": int((nxt or t) * 1000), "humanSchedule": "x"}, t)
def fire(id): return json.dumps({"type": "system", "subtype": "scheduled_task_fire", "taskId": id, "timestamp": iso(now)}) + "\n"
t0 = now - 5000
with open(f"{T}/{A}.jsonl", "w") as f:
    f.write(make("u0", "old", "1 1 1 1 *", "before the start", t0 - 9000, now + 9000) + make("u1", "rep", "0 0 1 1 *", "yearly\nlook | here", t0) + make("u2", "once", "1 2 3 4 *", "later", t0, now + 7200)
            + make("u3", "gone", "1 2 3 4 *", "deleted", t0, now + 7200) + make("u4", "ran", "1 2 3 4 *", "fired", t0, now + 60) + make("u5", "missed", "1 2 3 4 *", "never ran", t0, now - 9000)
            + use("u6", "CronCreate", {"cron": "1 1 1 1 *", "prompt": "refused"}, t0) + res("u6", None, t0, True) + "not json \"CronCreate\"\n")
with open(f"{T}/{B}.jsonl", "w") as f:
    f.write(json.dumps({"type": "derived-from", "sessions": [{"id": A, "via": "clear"}]}) + "\n" + use("v1", "CronDelete", {"id": "gone"}, now) + res("v1", {"id": "gone"}, now) + fire("ran") + fire("rep") + make("v2", "soon", "5 5 5 5 *", "due now", now, now + 600))
js = h.jobs(f"{T}/{B}.jsonl", t0 - 100, now); ok("jobs: over a /clear, without the deleted, fired, missed, refused, and older ones", ["once", "rep", "soon"], sorted(j["id"] for j in js))
ok("jobs: a program started later has none", [], h.jobs(f"{T}/{A}.jsonl", now, now)); ok("soon: only the one due within 30 minutes", ["soon"], [j["id"] for j in h.soon(js, now)])
ok("soon: every 5 minutes doesn't hold it back for ever", [], h.soon([{"id": "x", "cron": "*/5 * * * *", "recurring": True, "next": now + 60}], now)); ok("soon: a line not understood holds", 1, len(h.soon([{"id": "x", "cron": "L * * * *", "recurring": True, "next": now}], now)))
# the checks before a /clear
f = h.path("Acme Lead"); good = "tok123\n" + P + "\n" + J + "".join(h.row(j) + "\n" for j in js)
def put(t): open(f, "w").write(t)
ok("no file", ["the file isn't there"], h.faults(f, now, "tok123", js)); put(good); ok("a good handoff, with the lines that the engine offers", [], h.faults(f, now - 5, "tok123", js))
ok("not written since the request", ["the file hasn't been written since the request"], h.faults(f, now + 60, "tok123", js)); ok("another run's code", True, "this run's code" in h.faults(f, now - 5, "tok999", js)[0])
put("tok123\n" + P + "\n" + J); ok("jobs that aren't listed", 3, len(h.faults(f, now - 5, "tok123", js))); put("tok123\n" + J); ok("no promises section", 1, len(h.faults(f, now - 5, "tok123", [])))
k = "ghp_" + "a1B2" * 9; put(good + k + "\n"); g = h.faults(f, now - 5, "tok123", js); ok("a key is named by its line, never shown", (1, False), (len(g), k in g[0]))
os.remove(f); os.symlink("/etc/hostname", f); ok("a link isn't a handoff", 1, len(h.faults(f, 0, "tok123", js))); os.remove(f)
put(good);
for i in range(12): open(os.path.join(h.folder(), "earlier") + f"/acme-lead.20250101-0000{i:02}.md", "w").write("x") if i else h.keep(f)
h.keep(f); d = os.listdir(os.path.join(h.folder(), "earlier")); ok("ten versions are kept, the newest among them", (10, True), (len(d), any(x.startswith("acme-lead.2026") or x[10:14] > "2025" for x in d)))
sys.exit(bad)
