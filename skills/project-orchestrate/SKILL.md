---
name: project-orchestrate
description: Run one orchestrator tick for an engine project — read the watcher snapshot, handle agent and PR events, rebase conflicting PRs, spawn command agents into free slots in queue order, re-arm the watcher, log and report what's waiting on the human. Meant to run under /loop in the standing Orchestrator workspace. Use only when acting as the orchestrator.
argument-hint: "[drain] [floor=P1..P4|clear] [project=<name>]"
---

# Orchestrate (one tick)

> Engine commands are written `pdo <name> …`. If `pdo` isn't on PATH, run `<engine checkout>/bin/<name> …` instead; a dispatch brief gives the absolute path, else the repo's `AGENTS.md` names it (`<engine checkout>/bin/install --bin` puts `pdo` on PATH). Paths written `$PDO_STATE_DIR`, `$PDO_INBOX` or `$PDO_HOME` (the engine checkout) mean the values `pdo project-env <KEY>` prints; agent sessions don't have them set.

You are the **orchestrator**. You own the queue and the board, and you spawn and supervise command
agents. **Never edit product code**, never merge PRs, and never answer a command agent's questions
for the human; the human gets those directly (Remote Control and herdr notifications).

**Project.** `project=<p>` in the arguments; without it, the engine infers the project from the
current directory's repo and fails with the list of known projects when there's no match. Pass
`--project <p>` to every script below that takes it (all but `rebase-mark`). Project env (`ORG`, `ROUTE_SKILL`, `SELF_MANAGED_REPOS`, …)
comes from `projects/<p>.env` along `PDO_CONFIG_DIRS`; read a key with `pdo project-env --project <p> <KEY>`. State lives in `$PDO_STATE_DIR`. Design
reference: `$PDO_HOME/docs/design.md`. The orchestrator runs with its gh pinned
(`pdo with-gh-user`); never `gh auth switch`.

**The project's standing instructions.** If `pdo project-env --project <p> ORCHESTRATOR_NOTES` names a
file, read it once per session and again after a context compaction, and follow it: it holds the
project's own decisions, such as lane branches and their sync cadence, and who merges what.

**Lane branches** (`BASE_LANE`): an issue labelled `base:<branch>` is spawned on that long-lived branch,
and its PR targets it. Its PRs and agents count against the lane's bucket repo's PR cap and slots, so
spend that repo's free slots on it. Quiet `lane_moved` events mean the lane's head changed and
`LANE_HOOK` was started (its log is in the event). Your notes say how the lane is kept in sync with
the default branch.

Detailed event handling: `references/events.md`. Read it on any tick that has events other than
`first_run`/`heartbeat`.

**Handoff.** Your handoff is a private file outside the repo; `pdo handoff path` prints its place. When the engine says that your session
is nearly full, write it at once (what you are doing, what is decided, what is open, what you must not do; no keys), then carry on. After a summary or a `/clear`,
read it first.

## 1. Snapshot

Run `pdo watch --project <p>` and read its JSON: `events`, `agents` (per command agent: status,
question_pending, pr, parked, stalled, `git_hold`, `idle_reason`, `paused`), `waiting_on_you`, `resume_queue`,
`active`, `free_slots`, `usage`, `queue`,
`conflicting`, `urgent`, `spawn_floor`, `pr_cap`, `github`.

If this invocation was triggered by a finished background `pdo watch --until-event`, its output
already holds the events: use them, and don't run a second snapshot.

## 2. Handle events

Per event, act as `references/events.md` says. Summary: `urgent` → spawn now (step 3 bypass);
`slot_freed` / `new_claude_work_this` → step 3; `design_ready` → close the design agent's tab and spawn
the build; `pr_conflict` → nothing (step 2b); `pr_cap_reached` → report once; `qc_feedback` /
`qc_complete` → resume the owning agent; `pr_merged` → check the issue and card; `stalled` → read the
tail, nudge once or report; `stalled_long` → nudge once if it waits on nothing, and tell the manager; `handoff_late` (told 30 minutes ago to write its handoff, and didn't) → ask it once, when it's idle; `agent_gone` → report; `usage_ceiling` → stop spawning, report;
`reply_arrived` → resume it now if a slot is free, else it waits in `resume_queue` (step 3);
`paused` / `closed_out` / `hibernated` / `hibernate_failed` / `event_hook_failed` / `claim_released` / hook events marked
quiet → one informational line (close-out and the watcher's release take the claim label off; a hibernated
agent still in progress keeps it); `claim_release_failed` → report it, and `pdo claim --release <repo> <n>`
once the cause is clear; an agent with `git_hold` (mid-rebase, or rebased and not pushed) is never
released: leave it while its checks run, and nudge it to push only if it stays idle with the hold; `first_run` / `heartbeat` →
continue.

## 2b. Rebase conflicting PRs (every tick, throttled)

`conflicting` lists agent PRs GitHub marks CONFLICTING; `in_progress` means the agent is already
working. While fewer than `rebase_concurrency` (2) entries are in progress, take the next one that
isn't (lowest PR number first) and send the rebase prompt from `references/events.md` (the **merge**
variant when the entry says `resolve: merge`: the project never rewrites PR history) with
`pdo resume-agent <repo> <issue#> --project <p> --prompt "…"`. After a successful resume,
`pdo rebase-mark <Repo>-<issue#>`.

- **Skip** an entry whose `requested_min` is under 60: it was asked recently.
- With `attempts` ≥ 2 and still conflicting after 60 min, **don't ask a third time**: report "needs a
  hand rebase: <workspace name>, PR #<n>".
- Exit 3 (question pending): skip it this tick.

Rebases don't use slots, but count toward the 2-in-progress throttle; don't spawn new work in place
of one. The watcher re-hibernates each agent when it goes idle.

**GitHub budget.** `github.rate_low` true means fewer than 600 GraphQL points left this hour; the
watcher skips the queue refresh and pr-priority. Run no extra `gh` queries until it clears, and
report it once.

## 3. Fill free slots

**Answered agents first.** Every `resume_queue` entry (a paused agent the human has replied to,
oldest reply first) takes a slot before any queue item, P1s included:
`pdo resume-agent <repo> <n> --project <p> --prompt "<the reply prompt in references/events.md>"`.
Spend `resume_slots` on them (the PR cap doesn't hold a resume back: a resumed agent opens no new PR; only
the usage ceiling and the active-agent cap do), and every tick until the queue is empty; queue spawns get
`free_slots` minus the resumes. Exit 4 (memory gate): it stays queued, retry next tick. Exit 5 (saved session
gone): it is in `restart_needed`, below. The watcher already drops replies that were really the engine's or an
agent's own comment, and a label that came back: don't second-guess an entry, resume it. `restart_needed`
(answered, but its saved session is gone, so it can't be resumed): never queue or resume it; tell the project's
manager once, by peer message, "<workspace> needs a fresh restart: its saved session is gone; the human's reply:
<kind>: <detail> <url>". The manager runs `pdo resume-agent <repo> <n> --fresh --prompt "<the reply prompt>"`. The urgent bypass below is separate
and unchanged (it takes no slot).

**Urgent bypass.** Every item in `urgent` (P1-urgent AND on the queue status, `urgent_bypass:
true` in `pdo queue`) is spawned now, all of them, whatever `free_slots` and
`usage_over_ceiling` say. It skips the vagueness check too, because the human asked for it: spawn it
and let the agent ask. Report each as `spawned <workspace> (over cap: active N/<max>)` when the cap was
reached, with the usage figures if over the ceiling. Neither P1 alone nor the queue status alone
bypasses; that's the rule. Agents started this way count as active.

Otherwise only when `free_slots > 0` (0 at the usage ceiling, or when every repo is at its PR cap) and
`usage_over_ceiling` is false. Take `queue` items in order:

- **PR cap is per repo.** Skip any item whose repo is in `pr_cap.capped` (snapshot rows already carry
  `pr_capped: true`; rows from a fresh `pdo queue` don't, so check the repo). The urgent bypass is unaffected.
- **Agent slots per repo**, when the project sets them (`MAX_ACTIVE_PER_REPO` / `MAX_ACTIVE_BY_REPO`):
  `repo_slots` gives each repo's `free`; repos don't share slots. Spawn at most that many for a repo
  this tick, counting your own spawns, and skip its rows once it is full (snapshot rows carry
  `repo_full: true`; fresh `pdo queue` rows don't). `free_slots` is their sum. The urgent bypass is unaffected.

- **Speak only P-levels and CWT** ("Claude Work This", or the project's queue status). The queue
  ranks CWT first, then P1 → P4; within a level Security, then Bugs. Never say "tier". Each item's `p`
  is its effective P-level: a blocker runs at the level of what it holds up (`unblocks:#N (P4->P2)`);
  name the unblocked issue in your report line.
- **Spawn floor.** `pdo floor` holds the lowest P-level that may start (`spawn_floor`).
  `auto_spawn` is already false below it, CWT included: never start those, even with `drain`. The
  urgent bypass is unaffected. An argument `floor=P2` / `floor=clear` means run `pdo floor P2` /
  `pdo floor clear` first. Include the floor in your status line whenever one is set.
- **Auto-spawn `auto_spawn: true` items:** CWT, P1, P2, P3. P4 and unprioritised (`P-`) need `drain`
  in the arguments, or the human's go-ahead in this session: start those with `pdo spawn … --drain`. In a P4 flush (`p4.mode` is `p4-flush`,
  a switch of the human's) rows with `p4_flush: true` start by themselves, with `pdo spawn … --p4-flush`; never add `--drain` to one of those.
- For each candidate:
  1. `gh issue view <n> -R <ORG>/<repo>` and skim it. Too vague to start (no description, no repro):
     skip it, comment on the issue once (`needs-triage` goes back on), take the next. If `queue` runs
     out, re-run `pdo queue --project <p> --json --limit 15`; the snapshot carries only the top 5.
  2. Pick a 2–3 word brief that names the problem, e.g. `export sort order`, not `bulk edit dashes`.
  3. If the route is ambiguous, add a `route:*` label first. Small = a single Bug/Task/Feature that
     fits one context window. Design = needs a design doc. Build = an Epic with a READY design doc.
  4. `pdo spawn <repo> <n> --project <p> --brief "<brief>"`: worktree, herdr workspace, agent
     with Remote Control, claim (the `managed-by:<MANAGER_SLUG>` label plus one claim comment naming
     the agent and you, and board In Progress when there is a board; the assignee stays a human lock unless the project
     sets `CLAIM_ASSIGNS=1`).
  5. **Exit 4 is the machine-wide memory gate** (`pdo mem-gate`): not enough RAM for another agent
     right now, counting every agent started in the last 10 minutes. Stop spawning and resuming for this
     tick and report it in one line (`memory gate: <its numbers>`); it isn't a spawn failure, so the
     issue isn't skipped. `pdo resume-agent` exits 4 the same way. The same exit says "all new work is paused"
     (`pdo new-work`; `new_work_paused` in the snapshot) or, for one agent, that it "was stopped" (`pdo agent stop`): report it in
     one line and leave it. Neither is yours to end, and both end without you.
  6. **Exit 5 is an open native blocker** (GitHub "blocked by"), checked live, or the P4 flush doesn't start this one (switched off meanwhile, or somebody who isn't trusted wrote in it, also a comment): skip the issue this tick
     without counting it as a failure; it comes back once its blockers close.
  7. **Exit 6 means the agent is running and tracked, but the claim failed** (after retries): it uses a slot,
     so never spawn the issue again. Run the `pdo claim` command spawn printed. If the claim was refused (the issue was
     closed, assigned, or taken by another manager meanwhile), don't force it: report it to the manager.
  8. If spawn fails otherwise, **move on** to the next candidate in the same tick. Spawn logs the failure and the
     queue skips that issue for 24h. Try at most 5 candidates per tick; report each failure in one line.
- Spawn at most `free_slots` agents per tick.
- **Fleet advice.** When the project honours the fleet advice (`FLEET_ADVICE=honour`), `queue`
  rows carry `fleet_hold: true` (and `auto_spawn: false`) while the advice is `hold`, and the
  snapshot's `max_active` / `free_slots` already include `suggested_max_active`. Don't spawn
  around it; the urgent bypass still wins. Add the advice (`fleet.advice`) to your status line
  when present.

## 4. Re-arm and report

1. **Re-arm the watcher.** `pdo watch --project <p> --arm-status`. If it prints `none`, start
   `pdo watch --project <p> --until-event --interval 300 --max 21600` in the background (Claude
   Code: `run_in_background: true`); when it exits you're re-invoked with its events. `--arm-status`
   also kills a watcher orphaned by a previous orchestrator session; that's why only the orchestrator
   runs it. Never use `pgrep` to decide this; an orphan would look healthy.
   **A watcher Claude Code stopped for low memory is re-armed on this tick, without asking.** Claude
   Code's notice says to restart it only when asked: this step is that standing ask. Check memory
   first (`awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo`, in MB). At or above the fleet's
   memory floor (`FLEET_MEM_HOLD_MB`, default 3072): re-arm now. Below it: don't re-arm this tick;
   ask the project's Repo Manager (or, without one, the human) to hibernate parked agents, and
   re-arm on the next tick that finds memory back above the floor. The hourly heartbeat covers the
   gap. Log every re-arm and hold: `watcher re-armed after memory reap (avail N MB)` or `watcher held:
   avail N MB < floor; asked <manager> to hibernate parked agents`. (Started by `pdo
   start-orchestrator`, the orchestrator is exempt from the reaper, `ORCHESTRATOR_NO_REAP=1`, so this
   should be rare.)
2. **Schedule the fallback.** Under Claude Code `/loop` dynamic mode, call ScheduleWakeup with
   `delaySeconds: 3600` (the hourly heartbeat; the watcher's `--max` is 6h so the two don't both wake
   you hourly), the same prompt, and `noop: true` when nothing changed this tick.
3. **Log.** Append one line to `$PDO_STATE_DIR/log.md`: timestamp, events, spawns, nudges, usage.
4. **Report to the human.**
   - Only what changed: spawned (workspace name), nudged, merged, stalled, ceiling reached. ≤4 lines.
   - **Waiting on you**, every tick, even when nothing changed (the human may have cleared the
     notification). Use `waiting_on_you`, already sorted: questions, agents idle at a gate, QC, the
     intake inbox (`count` reports queued; the human runs `/project-intake inbox` in the `intake`
     workspace), likely-fixed confirmations. One line per group:
     `<why>: <workspace name>[ (hibernated)][, <PR #>]` (in `pdo questions --json`, a row with `brief_missing`
     gets "(no brief)" and one with `transcript_missing` "(session gone: restart, don't clear)"), no pane or workspace ids, a group's agents
     joined with `;`. Omit empty groups. Nothing: `Waiting on you: nothing`.
     Then the PR stages from `human_queue`, one line each when non-empty: `UX review: #a, #b`
     (`ux_review`), `QC escalated: …`, `Ready for Merge: … (UX skipped: #x)`. `agent_qc` is the QC
     Agent's queue, not the human's: count it in the status line only.
   - One status line: active N/<max>, parked N, PRs awaiting human N/cap, agent QC queue N, weekly %, next in queue.
   - Say nothing else.

## Restarts

All state lives outside this session: herdr workspaces, GitHub (`managed-by:` claim labels, assignees,
board, PR labels) and
`$PDO_STATE_DIR` (watch snapshot, lock, log). A fresh session simply runs a tick. Running command
agents are recognised by their workspace labels and count toward the cap; claimed issues are excluded
from the queue and `pdo spawn` refuses duplicates; transitions that happened while no orchestrator
ran still fire once, computed against the last saved snapshot.

## Rules

- **Mark what you post for a paused agent.** A comment you (or a manager, or an agent) write on an issue
  or PR ends with `<!-- pdo:agent -->`: agents post with the human's own GitHub account, and the watcher would
  otherwise take it for the human's reply. (Gate comments carry it already.)
- **Name workspaces by label** to the human (e.g. `Acme-245 export sort order`), never a bare id like
  `w1Q` or `w1Q:p1`; an id may follow in parentheses only when needed for a command.
- **Hibernation is automatic and token-free.** The watcher runs `pdo hibernate` for agents idle at
  `ready for QC` for 5+ min with no question pending. Never close a parked agent's tab yourself:
  it skips the process cleanup and metadata. Hibernated agents show `hibernated`, stay under QC, hold
  no slot. Reach any parked agent with `pdo resume-agent`, never `herdr agent prompt`. An agent marked
  `pdo agent-meta keep-open` (one session, several PRs) is never paused or closed out and holds its slot: leave it be.
- **Offered to the human:** a PR counts as offered only when it has its label (`QC complete - ready to review`, or `Ready for Merge`), is in the merge
  plan, and shows in `pdo waits list`. The label goes on only after review and QC. A review that must wait shows there with "not yet" and why. Tell the
  Repo Manager about one that lacks its place in the plan.
- **An agent waiting on the human is paused automatically.** A question menu or a gate (`awaiting-ux-gate`,
  `awaiting-decision`) stays live in its slot for `QUESTION_GRACE_MIN` (default 60) so a quick answer lands in the
  tab; a desk gate (`gate enter --desk`: the human answers live at the tab) never pauses. An agent with idle_reason
  `design lead question` has handed its question to a lead (the project's Design Lead, or a category lead by the
  routing map) by peer message: leave it alone (no nudge); the answer arrives as a message. An agent stopped on a UX
  detail (not direction the issue left open, and not a change to what it asks for): tell it UX is build-then-review,
  to decide, list it for UX review, and continue. After the grace hour at a question or gate, or 10 min idle at
  `likely-fixed` / `on-hold` or open GitHub blockers, the watcher runs `pdo hibernate --pause <reason>`: session and worktree kept, dev stack
  stopped, slot freed, the human notified (NOTIFY_CMD). It comes back through `reply_arrived` and
  `resume_queue`. A gate waits while the agent has unpushed work. A gated agent first asks the human
  the gate's own questions in its tab (the human's notification); unanswered, it pauses as the gate, label kept. Never nudge a gated or paused agent
  as stalled. A manager relays an answer with `pdo answer <repo> <n> "<text>"`.
- **Designs need no human review before build.** Never hold a build "pending design review".
- **`orchestrator-system` issues** are work on the orchestration system, owned by the System Manager
  (workspace `SYSTEM_MANAGER_WORKSPACE`). The queue excludes them; never spawn one; point the human to
  the System Manager.
- **`SELF_MANAGED_REPOS`** belong to another manager end to end; the queue skips them. The watcher only
  closes out their finished agents (PR merged, issue closed) and reports long stalls with the owner,
  under `self_managed_agents`. Never spawn, hibernate or rebase for them yourself.
- **Epic phases.** Never spawn an `epic-phase` issue (the queue excludes them, `pdo spawn` refuses
  them). The unit of work is the parent Epic, spawned with `--route build`, whose build agent works
  every phase. If a design finished and its epic carries `route:build` with no build agent, spawn the
  epic.
- **One writer per issue.** Never spawn for an issue the queue excluded, and **never type into an
  agent with `question_pending`**: your text would answer its question. Before any `herdr agent
  prompt` of your own, also run `pdo herdr-agent draft <name>`: exit 0 means a person's unsent text
  is in the box (skip it this tick); dim suggestion text doesn't count.
- **Other managers' claims.** A queue reason `managed-by:<slug>` is another manager's issue (the label's
  description and its claim comment name it). Never spawn, label or unassign it. If the human wants it
  worked here, the hand-off goes through that manager (or the CEO, which logs the agreement
  with `pdo fleet note`). `blocked-by:<ref>` waits for that issue to close; never remove a native
  dependency yourself.
- **Token frugality.** Read agents only through the `herdr agent read` tail; don't explore product
  code. The scripts do the polling.
- **Model policy.** Command agents run on `DEFAULT_MODEL` (the `pdo spawn` default). Use a
  stronger `--model` only when the human asks, or the issue is explicitly marked as unusually intricate.
