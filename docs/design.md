# project-dev-orchestration: design

How the engine works, and why. Living document. The day-to-day guide is [user-guide.md](user-guide.md).

Script names below are written `bin/<name>` (paths in this repo). Run them as `pdo <name> …` once
`bin/install --bin` has put the `pdo` dispatcher on PATH, or by absolute path from an engine checkout.

## Roles

- **System Manager.** The lead session that builds and maintains an install: the engine, its config dirs,
  hooks and skills. Reload it after a context clear with the `project-system-manager` skill; it reads
  [lessons-learned.md](lessons-learned.md) and runs `bin/sysreport`. Its workspace name is the project's
  `SYSTEM_MANAGER_WORKSPACE`.
- **Repo Manager.** Each project's lead, `Repo Manager (<project>)` (the project's `MANAGER`): tab 1 of
  the project's home (see "herdr layout"), opened by `pdo start-manager`, running the
  `project-repo-manager` skill. It runs that project's team on the human's and the CEO's direction:
  status, start and stop of its orchestrator, QC, QC Agent and intake (`pdo start-*`, `pdo team-up`),
  the floor, "work #N now", QC, agent QC, screenshots, and `pdo shutdown --project`. It hands engine
  changes to the System Manager. Hierarchy: CEO → Repo Manager → orchestrator, QC, QC Agent, command
  agents. A self-managed repo has its own (`REPO_MANAGER[<repo>]`, `start-manager --repo`). Without a
  Repo Manager (the default `MANAGER`), the orchestrator is the manager and tab 1.
- **Orchestrator.** One long-lived agent session, `Orchestrator (<project>)`: a tab in the project's
  home, started by its Repo Manager when told, running `/loop` over the `project-orchestrate` skill. It ranks the queue, claims issues, spawns command
  agents, routes events and moves board cards. It never edits product code.
- **Command agent.** One per issue or epic, in its own herdr tab of its home (`<Repo>-<issue#> <2-3 word brief>`)
  and its own git worktree. It runs a lifecycle skill and orchestrates its own sub-agents.
- **Human review.** The standing `Human Review (<project>)` tab, agent `review-<project>`
  (`project-human-review`; the tab was `QC (<project>)` before 0.15, the skill `project-qc-review` before 0.14). It serves a PR on the project's QC servers for a person's hands-on QC or UX review, and
  relays feedback to the PR's command agent. Distinct from agent QC (`project-agent-qc`, the
  `QC Agent (<project>)` tab), which tests every `ready for QC` PR first, unattended.
- **Intake agent.** The standing `intake` workspace (`project-intake`). It turns reports into typed,
  prioritised issues. Other agents queue reports with `bin/intake-submit`; the human drains the queue.
- **CEO.** The first session the human opens, one level above the per-project managers (`ceo`
  skill). It turns the human's direction ("work acme", "pause ti4") into team operations
  (`team-up`, `floor`), observes every project and the machine they share, gives the human one ranked
  "waiting on you" list, brokers cross-project requests and dependencies, and advises how resources
  are split. It never does project work. See [CEO](#ceo).
- **Special team lead.** A project with `TEAM_KIND=special` has no pipeline: one lead (`MANAGER`, e.g.
  `<Team> Lead`) works its one repo's issues, with `STATUS.md` as its memory. See [Special teams](#special-teams).
- **Human.** Answers questions directly in a command agent's workspace, does UX and QC review, and merges
  by hand.

## herdr layout (engine 0.12+)

One herdr workspace per manager, one tab per agent (`AGENT_LAYOUT=tabs`, the default):

- **Homes.** An orchestrated project's home is labelled with the project's name (`acme`): tab 1 its
  manager (`MANAGER`: `Repo Manager (acme)`, or `Orchestrator (acme)` in a project without one), then
  the orchestrator, `QC (acme)`, `QC Agent (acme)` and one tab per command agent
  (`<Repo>-<n> <brief>`) for every repo the orchestrator manages. A self-managed repo's home is labelled
  with the repo's name (`dnd3yond`): tab 1 `Repo Manager (dnd3yond)`, then its agents. When every repo of a
  project is self-managed, its standing QC tabs live in the primary repo's home (`pdo_team_home`;
  `TEAM_HOME` overrides). The CEO, `System Manager` and `intake` keep their own workspaces.
- **Names are labels.** The tab label is the agent's name everywhere the engine used a workspace label
  before. `bin/pdo_herdr.py` (`pdo herdr-agent`) is the one place that maps names to herdr places: it
  matches a tab label first, then a workspace label, so agents of the old layout (one workspace per
  agent, labelled with its name) keep working during the switch. watch, queue, fleet, sysreport,
  agent-meta, pr-agent, hibernate, resume-agent, spawn and the start-* scripts all go through it.
- **Placing.** `pdo_place <home> <name> <cwd>` (lib.sh) opens a tab in the home. Only the home's manager
  (`pdo_home_manager`) may create a missing home, so it is always tab 1; anyone else is refused with
  the command to run first (`pdo start-manager`, or `pdo start-orchestrator` when the orchestrator is the
  manager). team-up never starts a Repo Manager and refuses while it isn't running; when the
  orchestrator is the manager, team-up starts it first. A resumed old-layout agent reopens as a tab in
  its home.
- **Shutdown.** `pdo shutdown (--project P | --all) [--apply]` (a dry run by default) stops a team in
  order: orchestrators and their watchers, command agents (side processes stopped, tab closed,
  `hibernated_at` with `hibernate_reason: shutdown`; session id and claims kept, so `resume-agent`
  brings each back), served QC stacks, QC Agent and QC, intake (`--all` only), Repo Managers last. It
  never touches the CEO, the System Manager or any tab outside the fleet, and refuses (and lists) a tab
  with a question or menu pending.
- **Closing.** Always `herdr tab close`, never `herdr workspace close`: herdr closes a workspace with its
  last tab, so an old-layout agent's own workspace still goes, and a home with other agents never does.
  hibernate, spawn's rollback, the human-review wrap-up and the orchestrator's `design_ready` step close tabs.
- **Status.** herdr reports `agent_status` per tab, and a blocked tab marks its whole home blocked in the
  sidebar. fleet and sysreport list status per tab, so a question in tab N reaches the CEO's list.
- **Migration.** `pdo relayout` (dry run unless `--apply`) renames each idle manager's old workspace to
  its home and its tab 1 to the manager's name, and restarts idle standing QC sessions as tabs there
  (nothing served, no agent-QC PR in progress). Live command agents are never moved; each moves into its
  home the next time it is hibernated and resumed. `AGENT_LAYOUT=workspaces` restores the old layout.

## Spawning

- `bin/spawn <repo> <n>` re-reads the issue live, picks the route, creates a worktree and branch (the worktree in
  `WORKTREE_PARENT[<repo>]`: the bare root, or `<clone>-worktrees/` next to a plain clone), writes
  the dispatch brief, opens a herdr workspace and launches the agent there with the route's lifecycle skill as its
  first prompt. Command agents start without Remote Control (2026-12-23: their questions go through the leads;
  `COMMAND_AGENT_REMOTE_CONTROL=1` turns it back on, for spawn and resume-agent); the standing tabs (CEO, Repo
  Managers, leads, Human Review) keep it unless `PDO_REMOTE_CONTROL=0`. Then it records metadata in
  `$PDO_STATE_DIR/agents/<Repo>-<n>.json` and claims the issue (`bin/claim`: the `managed-by:`
  label, a claim comment and the board status; see [Coordination between managers](#coordination-between-managers)).
  A failed claim is retried twice (`CLAIM_RETRY_SECS`, default `3 10`), except a refusal (claim's exit 3). If it
  still fails, spawn exits 6 with the agent running and tracked (2026-12-15: one bad GitHub response at
  the claim left a running agent with no label and no metadata).
  An issue with open native "blocked by" issues exits 5 before anything is created (2026-11-11: a
  design → build handoff spawned a build on a blocked epic; `bin/queue` filters blockers, but the
  handoff bypasses the queue). It isn't a logged failure, so the queue offers the issue again once the
  blockers close; `--ignore-blockers` is the human's override.
- It refuses duplicates (an open workspace, an existing worktree or branch), closed issues, pull requests,
  issues with an assignee (the human lock; with `CLAIM_ASSIGNS=1` the gh login's own assignment is a legacy
  claim and doesn't count), and issues carrying another manager's `managed-by:` label. It rolls back on failure. Every
  failure except `--dry-run` is logged, and `bin/queue` skips that issue for 24 h.
- Launching goes through `launch_agent` in `bin/lib.sh`, the one seam for other agent CLIs (`AGENT_CLI`;
  only `claude` today). It runs the CLI through `herdr pane run`, accepts the "trust this folder?" dialog
  only when it names the worktree it just created, and returns 2 when the agent is blocked on anything else.
- **External workers (`bin/ext-worker`).** Codex (and later agy) workers are started on purpose, not from the
  queue: `ext-worker launch <tool> --repo <path> --brief <file> --name <name> --role build|review|research`.
  Off unless `ext-workers.allow` in a config dir has `allow <repo root> <tools>` lines (`deny-origin <regex>` and
  `role <role> <tools>` lines too). The target's git top level, or a bare-root clone's common dir, must equal an
  allowed root exactly, so a parent folder never qualifies, and a matching `deny-origin` refuses an allowed repo.
  A build gets a fresh worktree on `ext/<tool>/<slug>` (gitignored files such as `.env` aren't in it), a review a
  detached worktree, research an empty scratch dir. Before anything starts it refuses a worktree with a
  secret-looking file (names only are printed), a brief with a key pattern, a denied origin or a path outside the
  repo, and a tool not on its subscription (`codex login status` must say ChatGPT). The tab, `<name> (Codex)` in
  "External workers" (`--home`), runs a launcher script under `env -i` with an allowlisted environment, an empty
  gh config, no git credential helper and ssh off: the worker commits locally and never pushes; Claude pushes,
  opens the PR and reviews. Metadata is `$PDO_STATE_DIR/ext-workers/<slug>.json` (not `agents/`, so the watcher
  leaves them alone). `ext-worker pick --role <r> [--repo <path>]` reads `usage-limits --json`
  (`USAGE_LIMITS_CMD`) and skips a tool at `EXT_WEEKLY_MAX_PCT` (80) of its weekly window or `EXT_5H_MAX_PCT` (90)
  of its 5-hour one, then takes the most 5-hour headroom. Limits, tested 2026-12-22 with a dummy file: Codex's
  sandbox limits writes and network but not reads, and agy's file tools read outside the workspace even with
  `--sandbox`. So the allowlist decides where a worker starts, not what it could read, and agy is refused until
  a filesystem sandbox that keeps its login is agreed (a bubblewrap jail hid its login).
- Every launch is prefixed by `identity_wrapper`: `bin/with-gh-user --user $GH_USER` when the project sets
  `GH_USER` (gh's active account is machine-wide and other sessions switch it), plus whatever words the
  project's `IDENTITY_HOOK` prints for that checkout (e.g. a bot identity for one repo).
- The engine's own scripts pin themselves the same way: `pdo_finalize` (bash) and `pdo_config.load` (python) set
  `GH_TOKEN` and the git helper for `GH_USER` (`pdo_gh_pin`, `bin/gh-pin.sh`), so `pdo spawn` can read a private
  repo the machine's active account can't see. A token a person set (`GH_TOKEN` or `GITHUB_TOKEN`) wins; one an
  engine pin set for another login (`PDO_GH_PIN`, e.g. another project's script calling this one) is replaced.
- `with-gh-user` pins both gh (`GH_TOKEN`) and git over HTTPS: it appends two `GIT_CONFIG_KEY_<i>`/`VALUE_<i>`
  entries after the existing `GIT_CONFIG_COUNT` (reset the github.com credential helpers, then
  `!gh auth git-credential`, which answers with `GH_TOKEN`), so `git push` and `fetch` use the same login and no
  config file changes. If entries already in the environment set a github.com helper, it adds none and the outer
  chain stays in charge. An `IDENTITY_HOOK` wrapper runs inside it, so it should append the same way rather than
  set `GIT_CONFIG_COUNT` outright. A person-started session pins one call with
  `pdo with-gh-user --user <login> git push …`.
- **Shared `node_modules`.** Right after the worktree is made (and on every `resume-agent` relaunch),
  `bin/deps-link` runs in the background: each npm package dir's `node_modules` becomes an absolute symlink to
  `$DEPS_CACHE_DIR/<project>/<repo>-<dir>/<key>/node_modules`, keyed by the lockfile, `package.json`, the install
  command and `node --version`. A missing entry is built once (`npm ci` in a temp dir beside it, under an
  exclusive flock per key, then renamed into place), and an existing entry is never changed. An agent that changes
  the lockfile runs `pdo deps-link` again and gets a new entry; nobody installs into a shared dir, and the main
  worktree is never touched. An old link to the main worktree's `node_modules` is replaced on the next relaunch; a
  worktree's own real `node_modules` is kept unless `--replace-dir` (the QC hooks use it). npm workspace roots and
  lockfiles with `file:`/`link:` dependencies are skipped (their `node_modules` point back into the worktree). The
  watcher's hourly sweep and `/project-cleanup-worktrees` run `deps-link --prune`: entries no live worktree links to
  and unused for `DEPS_CACHE_DAYS` go, and the freed space is reported (quiet event `deps_pruned`).
- Every launch also sets `PDO_DISPATCHED=1` in the agent's environment (`agent_command` in `bin/lib.sh`),
  so the agent knows it was started by the engine and skips the collaborator's one-time guide check.
- The dispatch brief is `BRIEF_TEMPLATE`, else the first `prompts/dispatch-brief.md` in the config dirs,
  else the engine's `prompts/dispatch-brief.md`. Its placeholders (upper-case names in double braces) are
  filled in: REF, URL, NAME, WORKTREE, BRANCH, BASE, ROUTE, SKILL, TITLE, TYPE, LABELS, BODY, DIRECTIVES, NUMBER, ENGINE.
- **Human directives.** Issue comments that start with "Claude" or "@claude", from OWNER, MEMBER or
  COLLABORATOR authors only, go into the brief with the same authority as the issue body.

## Routing

| Signal | Route |
|---|---|
| `route:small` / `route:design` / `route:build` label | that route |
| `needs-design` label | design |
| Epic whose body links a READY `docs/design/*.md` | build (base: the epic's `docs/*-design` branch) |
| Other Epic | design |
| Bug, Task, single Feature | small |

`ROUTE_SKILL` maps a route to its skill. A command agent may push back: a "small" issue that turns out to
need a migration or a cross-cutting UX decision stops and asks to be re-routed.

**Epic phases.** Phase sub-issues carry `epic-phase`. The queue excludes them and `spawn` refuses them
without `--allow-phase`: the epic's build agent works every phase. Independent follow-ups carry no
`epic-phase` label and dispatch normally.

## Queue (deterministic, no model judgement)

`bin/queue` ranks open issues in the managed repos (`REPO_ROOT` minus `SELF_MANAGED_REPOS`):

1. Board Status = Claude Work This (`CWT_STATUS`) first, then P-level (`P_LABELS`, best first;
   unlabelled sorts last as `P-`).
2. Within a level: `Security`-labelled, then Bugs, then issues whose parent epic is In Progress, then
   oldest first (a "created YYYY-MM-DD by" footer in the body wins over `created_at`, for migrated issues).

- **Board-less mode** (no `PROJECT_NUMBER`): the queue is the open issues labelled `QUEUE_LABEL` (default
  `queue:work`, matched without case), ranked as above with no CWT and no board-status exclusions (the
  `managed-by:` claim label marks work in progress). The usual exclusions and priority inheritance apply, and a
  blocker of queued work joins the queue even without the label. `claim` still applies the label and the claim
  comment and skips only the board move.
- **Auto-spawn:** CWT and P1–P3. P4 and unprioritised wait for `drain`.
- **Spawn floor:** `bin/floor P2` (persisted per project) stops anything below it from auto-spawning,
  CWT included.
- **Urgent bypass:** P1 AND on CWT starts even with no free slot and over the usage ceiling.
- **Fleet advice (opt-in):** with `FLEET_ADVICE=honour` and a fresh `fleet-advice.json`, a `hold`
  makes everything but the urgent bypass `auto_spawn: false`, and `suggested_max_active` caps
  `max_active` (see [CEO](#ceo)).
- **Priority inheritance:** an issue that blocks others runs at the best P-level (and CWT) among the
  issues it transitively holds up, when being blocked is their only exclusion. A P4 blocking a P2 runs
  as P2; otherwise it would deadlock behind `drain`.
- **Excluded** (listed with `--all`): assigned, another manager's `managed-by:<slug>` label (reason
  `managed-by:<slug>`; this project's own label shows as `claimed`), `on-hold`, `likely-fixed`, `epic-phase`,
  a spawn failure in the last 24 h, `needs-triage` (unless on CWT), GitHub's native "blocked by" an open issue
  (reason `blocked-by:<ref>[,<ref>]`; see below), already In Progress / In
  Review / Done, an open workspace, Epics without a `route:*` label, and `orchestrator-system` work (the
  System Manager owns it).
- **Native blockers.** The REST issue list carries `issue_dependencies_summary.blocked_by` (open blockers
  only). For the issues where it is non-zero, one GraphQL query per repo (aliases, 50 issues each, about one
  point) reads `blockedBy` to name them. If that read fails the reason falls back to the count
  (`blocked-by:2`). GitHub updates the summary a few seconds after a dependency is added, so a brand-new
  link can take one queue refresh to show.
- The board fetch passes an explicit `--limit` and fails when the count equals it (silent truncation).

## Concurrency and the usage budget

- At most `MAX_ACTIVE` (default 3) **active** command agents. Parked agents (PR at `ready for QC` or QC
  complete, `likely-fixed`, `on-hold`, a design handed to build, idle at `awaiting-ux-gate`) don't count.
- Spawning stops at `WEEKLY_CEILING` % of the weekly usage budget (default 90, keeping 10% for manual and
  hot work), and pauses at `FIVE_HOUR_CEILING` % of the 5-hour window (default 90). Usage comes from a
  cache file (`USAGE_CACHE`; the oh-my-claudecode HUD's cache by default). Missing data never blocks
  silently: it is reported as unknown.
- **PR cap (per repo):** when `<project>-pr-cap` (default 10) open PRs in one repo are waiting on the human,
  that repo's issues stop spawning, so each repo's pace follows the human's merge rate there. Other repos
  carry on; one repo's QC backlog doesn't hold up another (Matt, 2026-10-22).

## The watcher

Claude only acts when a turn is triggered, so the orchestrator isn't self-sustaining. `bin/watch` is a
token-free probe; the model only reads what changed.

- One snapshot covers every command-agent workspace: herdr status, whether a question or menu is on
  screen, the branch and its PR (one GraphQL query per repo for all open and recently closed PRs), parked
  and stalled state, plus `waiting_on_you`, usage, the PR cap, conflicting PRs, the queue top (refreshed
  every 5 min) and the intake inbox count.
- Events are transitions against the saved snapshot, so each fires once and a restarted orchestrator
  still sees what changed while it was down: `slot_freed`, `urgent`, `qc_feedback`, `pr_conflict`,
  `pr_cap_reached`, `design_ready`, `qc_complete`, `pr_merged`, `agent_gone`, `stalled`,
  `new_claude_work_this`, `usage_ceiling`, `heartbeat`. Quiet events (`hibernated`, `closed_out`,
  `hibernate_failed`, `event_hook_failed`, `tmp_swept`, and hook events marked `"quiet": true`) ride along with the
  next wake.
- **Project events.** `WATCH_EVENT_HOOK` adds project-specific events to each snapshot (contract under
  Hooks, "Watcher event hook").
- `--until-event` polls (default every 300 s) until an event, or emits `heartbeat` at `--max`. The
  orchestrator runs it in the background with `--max 21600`, and an hourly scheduled wakeup is the
  fallback heartbeat, so the two don't both wake it every hour.
- **Ownership.** A watcher belongs to the session that started it (a lock file with the session id).
  `--arm-status` reports whether this session owns a live watcher and kills every other one, so a
  restarted orchestrator replaces an orphan instead of trusting it. For a read-only check use
  `pgrep -f '[b]in/watch --project'`; `--peek` takes a snapshot without saving it.
- **GitHub budget.** Below 600 GraphQL points left, the queue refresh and pr-priority are skipped. When a
  fetch fails, the last known PR facts are kept rather than concluding every PR vanished.
- **Agent names.** herdr agent names don't survive a restart. `bin/restore-names` puts the standard ones back
  for every project, matching tabs by label: `intake`, `orchestrator-<project>`, `review-<project>`
  (`qc-<project>` before 0.15), `qc-agent-<project>`, `design-lead-<project>`, `manager-<project>` (a Repo Manager,
  special-team or epic lead; `manager-<repo>` for a self-managed repo) and `<repo>-<n>`. A starting watcher and
  `team-up` run it, and every watcher pass restores its own project's. An agent that has a name keeps it.
  herdr allows 32 characters: a longer name becomes its first 23 plus a hash of the whole name
  (`agent_name` in `bin/pdo_herdr.py`, used wherever a name is set or looked up; `pdo herdr-agent agent-name
  <name>` prints it). A refused rename is a warning, and two agents that would share a name are both left unnamed.

## Hibernation and close-out

A parked agent holds several hundred MB (the agent CLI, browser automation, MCP servers), and enough of
them push the machine into swap, where low-memory reapers start killing background shells (including the
watcher).

- `bin/hibernate <repo> <n>` requires idle, no question pending, `ready for QC` or `QC escalated` on the
  PR (or `awaiting-ux-gate` with `--ux-gate`) and a resumable session on disk. It stops the processes whose cwd or
  command line lies in the agent's worktree or session scratchpad (plus descendants), closes the workspace
  and records `hibernated_at`. It never touches the agent CLI's ancestors (the pane shell), the QC worktree
  or anything on `QC_PORTS` / `AGENT_QC_PORTS`. `--servers-only` keeps the session and stops just the dev stack and browser.
- **Paused for the human.** `bin/hibernate --pause question|ux-gate|decision|blocked|parked` (`--blocked`,
  `--ux-gate`) hibernates an agent that waits on the human: the session and worktree stay, the dev stack
  stops, the slot frees, NOTIFY_CMD runs, and metadata `paused` records the reason, the question text or the
  gate (`bin/gate enter`) and the blockers. The watcher pauses agents after `QUESTION_GRACE_MIN` (project setting, default 60) at a
  question menu or a gate label (gates wait for a push), or `PAUSE_GRACE_MIN` (10) idle at `likely-fixed` / `on-hold` or open
  native blockers,
  then watches for the reply: the gate or parked label removed, the last blocker closed, a trusted comment
  on the issue or PR, or `bin/answer`. That fires `reply_arrived` and lists the agent in `resume_queue`,
  which the orchestrator serves before any queue item; `bin/resume-agent` clears `paused`.
  Questions (2026-11-12, replacing 2026-11-09's "a plain question never pauses"): a question menu stays live an
  hour, so quick answers land in the tab, then pauses like a gate; Remote Control push notifications are the only
  alert (and command agents have none unless `COMMAND_AGENT_REMOTE_CONTROL=1`), and a paused agent sends none, so `bin/questions` is where paused questions surface: every live and paused
  question across projects with its age, text, options and `recommended` option (the transcript's unanswered
  AskUserQuestion) and how to answer it. A desk gate (`bin/gate enter --desk`, or `gate desk` on an open gate) needs
  the human live at the tab and never pauses; the list says "answer at the desk". Agents proceed until truly
  blocked: while a question waits they keep to work every listed option keeps, in their own commits (the brief).
  Gates carry their questions (2026-11-12): `gate enter` requires `--question "<q> | <option> | <option
  (Recommended)>"` per decision and a name that says what is decided, so the digest can be answered on its own
  (`gate clear --note "Q1=2; Q2=1"`, prefilled with the recommended options; `gate ask` adds questions to an open
  gate, `--replace` swaps them); a bare "reviewed it? / Not yet" is
  dropped from the digest. Each row names its repo, issue and issue_url, and what its url points at (url_kind).
  Gates carry a decision brief (2026-12-22): of 23 pending questions, most linked only the bare issue and many had
  no options or recommendation, so the human couldn't tell what was asked. `gate enter` (and `gate ask` on a gate
  without one) requires `--context`, two or more `--option "<label>::<consequence>"`, `--recommend
  "<label>::<why>"` naming one of them, and a deep `--link` (a bare issue or PR URL is refused); a UX gate needs
  only context and link; `--brief-file` takes the same as JSON. It is metadata gate.brief, shown in the gate
  comment. `gate brief` backfills it without re-entering (no label, comment or notification), on a gate, or with
  none on the pending question (paused.brief, else question_brief) or a label-only gate (gate-briefs/<repo>-<n>.json,
  carried on fleet's ux_gates rows with brief_missing).
  Replies (2026-12-22): agents post with the human's own GitHub account, so a comment's author can't tell the
  human's reply from an agent's. The watcher skips comments marked `<!-- pdo:agent -->` (gate comments carry it;
  the orchestrate skill has every engine-side comment carry it) or in the engine's own wording, never infers a
  removed label from a failed issue lookup, and re-checks a recorded comment or label reply each poll, dropping a
  false one (`paused.false_reply`). `resume_queue` gets `resume_slots` (the PR cap doesn't hold a resume back); an
  answered agent whose saved session is gone goes to `restart_needed` (event `restart_needed`) for its Repo
  Manager, and `resume-agent` refuses it (exit 5) unless `--fresh`. `questions --json` gives each row `brief`
  (or null), `brief_missing` and `transcript_missing` (a paused agent whose saved session is gone can't be resumed
  by clearing its gate).
  Stale gates (2026-12-23): a human answered an outdated card, because a manager had corrected the question in a
  comment only, and answered gates stayed listed, because their label was removed but the saved gate stayed open.
  `bin/questions` now drops a paused gate that has its reply, and any gate whose label the last poll found gone
  (`gate_label` on the snapshot's agent rows; unknown keeps it listed). `maybe_stale`, `maybe_stale_url` and
  `maybe_stale_at` (questions rows, fleet's ux_gates) mark an open gate a manager or lead commented on after
  `gate.updated_at`. The watcher goes by the first line (`lead_comment`:
  a signature, or "Gate correction"), and reads comments only when the issue's or PR's `updated_at` moved.
  `revision` hashes what the human is asked (`pdo_config.question_revision`); `gate clear --if-revision` and
  `answer --if-revision` refuse (exit 6) when it changed or the question is already answered. Reads and writes of an
  agent's metadata in gate, answer and the watcher's replies hold a lock (`<state dir>/locks/`). `gate clear
  --no-resume` closes a gate and leaves its agent hibernated (`paused` moves to `paused_closed`). `gate clear
  --note` refuses (exit 3) unless a paused agent will receive the note: on a live agent it used to be dropped. A
  label-only gate gets its name and questions from `gate brief --name --question`, never guessed from comments
  (fleet falls back to the issue's title), and clearing one closes its gate-briefs record (`cleared_at`).
  Answers from a remote device (2026-12-25): `--remote <device>` on `answer` and `gate clear --note` records where the
  answer came from (`answered.remote`), and `resume-agent` adds `pdo_config.REMOTE_LINE` to what the agent gets. It is
  taken only when "phone" was stated for the question's exact revision (metadata `answer_at`, `gate enter --answer`,
  `gate where`), its agent is paused, and no lead holds it; checked under the metadata lock as the answer is written.
  Nothing stated, unreadable, or changed since means desk. The asking agent may say phone, because the human reads the
  whole question; what desk was said for, only a lead changes (`lead_names`), and rewording doesn't undo a "desk" that
  someone else said. `pdo_herdr.caller` finds the session through the parent processes and Claude Code's own session
  file, not through an argument or the environment. `--desk` is something else: it stops the pause.
- **Answers from a dashboard (2026-12-25).** `bin/answer-card` takes the human's answer to any card: a question, a gate, a finished PR's review,
  or an entry of `pdo waits`. The record in `<fleet dir>/answers/` is what counts. The comment is only a copy, because a comment can be edited, or
  written by somebody who copied its mark; so the watcher skips a marked comment only when a record has exactly that comment (repo, id, and
  checksum), and treats any other as an ordinary one. `bin/pdo_card.py` builds each card in one place, so `questions`, `fleet`, `waits`,
  and `answer-card` count the same questions in the same order. `answer_card.revision` covers everything that is shown, and changes with each
  part that is answered. One lock covers the check and the record, and `answer`, `gate clear`, and a lead's answer give way to
  a recorded one (exit 6), so the first answer wins. An answer that GitHub refuses before anybody has it is taken back; after that it always counts. Whoever waits gets one
  fixed line that names the record, never the text itself, and never over a question or unsent text. A paused agent resumes when every
  question is answered. `pdo-answers.timer` (`pdo answered timer install`) hands out what had to wait, finishes comments, and after 30 minutes tells
  the Repo Manager once. `tests/card-trial` sets up made-up cards without GitHub or herdr.
- **Issues for a dashboard (2026-12-26).** `bin/triage list` and `bin/issue show|repos` only read (`bin/pdo_issue.py`), with about one GraphQL point per
  repo. What GitHub doesn't tell completely is an error for that repo, never a shorter list. `starts` uses `exclusions()` of `bin/queue`, so the page and
  the queue can't disagree about what holds an issue. A blocker takes the level of the issues it directly holds up, not of the ones behind those. A label
  that the engine doesn't know has the kind `unknown`, because it could lift a check.
- **Changing issues from a dashboard (2026-12-26).** `bin/issue change|new` (`bin/pdo_issue_write.py`) are the human's: never inside an agent's session, never
  from a remote device. Everything is checked before the first write: the revision, the visibility that the human saw, the text, and each warning. A
  warning is a code with a whole checksum over the issue, its revision, and the change, so a yes counts for exactly that. The question "could a builder start
  after this, and not before?" is asked of `exclusions()` in every world that fits what could be read; what ends by itself never counts as a hold. The
  order is text, blockers, comment, labels that hold, labels that go, other labels, state. A record (checksums, no texts) in `issue-requests/` lets the same
  request go on where it stopped; a comment and a new issue are found again by a mark. `issue wrote` tells whether the human wrote a comment through the
  engine, by the record and never by the mark. `tests/issue-trial` sets up a made-up GitHub to try it all.
- **The P4 switch (2026-12-26).** `bin/p4 set flush|normal`, the human's, at the desk. `p4-flush` lets `bin/queue` start P4 too, after P1 to P3; nothing else
  changes, and it stays on until somebody switches back. The modes of all projects are in one file, so a flush is all or nothing. It takes a revision
  per project, over the mode, the floor, and the lists that the human saw; `normal` is the brake and takes none. A mode that can't be read is normal.
  The watcher writes down which P4 issues wait only for the mode, so `p4 status` costs no GitHub calls. What a stranger wrote or changed, or commented on, never starts
  because of the flush. `bin/spawn` reads the mode and the authors again, and the mode once more right before it opens the tab.
- **A team up and down (2026-12-26).** `bin/team status|up|down|keep`, the human's, from the dashboard; `team-up` and `shutdown` stay as they are for a terminal.
  A shutdown first sets a hold for the team (`<fleet>/team/<project>.hold.json`), then reads the plan again and compares its revision, so no builder can start
  in between. `bin/spawn` and `bin/resume-agent` pass the hold in `pdo_team.begin()` and look again right before the tab and the agent; one that can't be
  read holds, and only `up` and `keep` lift it. A process of its own then stops the parts one by one and looks at each tab again right before it does. A tab
  counts as the engine's by its record only (a builder's in `agents/`, a standing tab's in `team/tabs/`, written by `launch_agent`), never by its name.
  A turn has ended when herdr, the screen, the session's own file, its helpers, and the programs in its worktree all say so, twice in a row; what can't be
  read counts as working. `keep` is the brake: a mark that is read before every step, so no lock holds it up; a hold that is gone counts the same. The process
  holds `<project>.run` locked while it lives, which is how anybody else knows. If it dies, the hold stays and `status`
  says `stalled`. `team on-request` marks a tab that a start leaves out; it is kept in `<project>.on-request.json`, not in the project's env, because it changes from day
  to day, and nothing else reads it: who is the lead stays a setting. `tests/team-trial` sets up made-up teams with a stand-in for herdr.
- **Pause all and stop one (2026-12-25).** Repairs for a terminal, over SSH too. Neither takes text, and only the human and
  leads may use them, except that anyone may pause (`pdo_config.operator`). `bin/new-work` is a switch of its own rather than saved and restored
  limits: nothing is overwritten, so nothing can be restored wrongly. It acts in `mem-gate reserve`, which every spawn and
  resume passes, so watchers with older code are held too. `bin/agent stop` works from the engine's record of an agent it
  spawned (`spawned_at`), so a manager's or a person's tab can't be named, and sets `stopped`, which `resume-agent` honors.
- **Loops that are down (2026-11-12).** A standing loop can look healthy (`[done]`) while every tick fails: an
  expired login makes each /loop wakeup print "Login expired" in 0 s (a QC Agent sat that way for 2 days with 13
  PRs waiting). `pdo_herdr.loops_down` flags a standing tab (orchestrator, QC Agent, Design Lead, intake, manager,
  Human Review) whose latest reply is a login or API auth error, or a loop with a tick signal that hasn't ticked
  for its interval plus an hour while not working (the orchestrator's watcher snapshot, the QC Agent's and Design
  Lead's heartbeat files, each against the loop's own transcript, whichever is newer). `pdo fleet` puts each first
  in the waiting list as `loop down: <workspace>: <reason>` with the fix; sysreport prints them. Read-only.
- **Keep-open agents (2026-12-23).** The watcher takes a PR's `ready for QC`, pass, or merge as the end of its agent's work,
  which is wrong for one session that makes several PRs in a row. `pdo agent-meta keep-open` marks its record: `bin/watch`
  then never pauses, hibernates, or closes it out, `bin/hibernate` refuses it (a shutdown's `--force` still works), and it
  counts as active, never parked, because it holds memory and keeps working. PR events still fire. `pdo fleet` names it.
- **No UX gates (2026-12-25).** The human's look at the UX is the review of the finished PR (`QC complete - ready to review`). `gate enter --kind ux` is refused and
  says what to do instead; old ones can still be answered and cleared. UX questions on the way go to a lead (`design-lead ask --type ux`).
- **What waits on the human (2026-12-25).** `bin/waits` keeps the requests of Repo Managers and leads (`waits.json` in the fleet folder) and joins them
  with fleet's waiting list (`waiting.json`, written by each full `fleet` run) and the merge plans. Entries about one PR or issue become one, in which the
  team's own words win; a gate keeps its kind and its link. One request can answer several (`--covers`, or `part_of` in a plan): those stay in the list, marked
  `covered_by`, and lend it their date and what they block; a gate, a question, or a merge is never covered, and one whose card isn't in the output is printed with the card's name. A PR of a team that merges its own (`merged_by`) isn't listed for
  its review label alone when the plan has it; the number is shown. Urgent is what blocks a team, is due within 48 hours, or is overdue. It exists because a hold in a merge plan is free text that no tool could tell from any other: a plan's PR now has
  `needs_human` (also with a due date, what it blocks, and `read` for something only to read), and `set` warns when a hold speaks of the human without it. A source that can't be read is named, so a short list never looks complete.
  `waits daily` (a user timer, from 8:00) sends the CEO one fixed line with a number, never an entry's text.
- **A repo without CI (2026-12-25).** `merge-plan ci <repo> none` (off by default; the CEO, the System Manager, or the human) lets a PR be ready without
  checks, but only with the plan's `tested` record for exactly its latest commit: what ran, who tested, and who reviewed. A check that does exist and
  failed or still runs always counts. The list says "Tested locally, no CI".
- **Merge plan (2026-12-23).** `bin/merge-plan` keeps one ordered plan per project (`$PDO_STATE_DIR/<project>-merge-plan.json`,
  written only by `set` and `passed`) and the last GitHub check beside it. A PR is `ready` only when GitHub was read and it is
  open, not a draft, at the reviewed commit, merging into the planned branch, free of conflicts, with its required checks
  passed (with none required: every check, and at least one), reviewed where the plan asks, and with its `waits_on` merged;
  otherwise `waiting`, `hold` or `unknown`, with the reason. A failed read is stored, so no old command comes back.
  Nothing in the engine merges: the human pastes the printed line, which calls `gh pr merge --match-head-commit` itself and
  runs `merge-plan check` before each PR, because one merge changes the next. That recheck waits up to 2 minutes while
  GitHub works mergeability out or checks run, then stops. Only names, numbers, commit ids and the method, each matched
  against a strict pattern, reach the command; titles and plan text never do. `after_previous` needs the group before it
  merged and marked `passed`. `needs_label` names a check that fails by design until the human adds a label, so the
  reason asks for the label instead of reporting a failure.
- **Loop records (2026-12-23).** Wakeups live only in the session, so a restart drops every loop, and Claude Code ends a
  loop at its maximum duration; two leads sat silent for hours after a reboot. `bin/pdo_loops.py` reads each open session's
  own `ScheduleWakeup` calls (incrementally; `loops.json` in the install-wide state dir), which hold the last tick, the
  next one due and the `/loop` command, so agents report nothing. Overdue: no tick for twice the interval and at least
  15 minutes past the expected one, or its session restarted 15 minutes ago; while a tick runs,
  only once it is still working 2 hours after it was due. A standing loop that
  ended itself is overdue too, unless `pdo loops pause` says it is on purpose. `pdo fleet --json` has every loop under
  `loops`. `pdo loops rearm` sends a stopped loop its own command, only to an idle tab with no question or unsent text,
  and records it before sending, so it is never sent twice. A session that was just `/clear`ed keeps its wakeup and is
  left alone. `pdo fleet --teams` lists every open agent, so a shutdown or all-clear message misses nobody.
- **Slots per repo and the memory gate (2026-11-10).** `MAX_ACTIVE_PER_REPO` / `MAX_ACTIVE_BY_REPO` give each
  repo its own agent slots (snapshot `repo_slots`; queue rows of a full repo carry `repo_full`). Slots are no
  longer the memory limit: every agent start (`bin/spawn`, `bin/resume-agent`'s relaunch) passes `bin/mem-gate`,
  one lock for the whole machine. It refuses (exit 4) when MemAvailable minus the MB of every start of the last
  `SPAWN_MEM_RESERVE_MIN` (10) minutes minus this agent's MB (`AGENT_MB_BY_REPO`, `AGENT_MB`, the
  `RESOURCE_PROFILE`) is below `SPAWN_MEM_FLOOR_MB` (3072). Counting recent starts matters: a new agent takes
  minutes to grow, so a lock alone would let several watchers read the same free memory.
  - **Temporary limits.** `pdo slots N [--repo R]` lays another limit over the env's `MAX_ACTIVE` or
    `MAX_ACTIVE_BY_REPO` (`$PDO_STATE_DIR/<project>-slots`); a running watcher follows it at its next poll.
    `pdo slots clear --all` returns every project to its env. Lowering stops new starts only; running agents finish.
  - **The machine's own floor.** `pdo mem-gate floor <MB>` replaces every project's `SPAWN_MEM_FLOOR_MB` on this
    machine (a job's explicit `--floor-mb` still wins) and survives a reboot; `pdo mem-gate floor clear` undoes it.
  - **External jobs (2026-11-11).** A process outside the engine, e.g. a CI runner's job-started hook running as
    its own Unix user, reserves through the same gate: `mem-gate reserve --mb N --agent <label> [--hold-min M]
    [--wait S]`, and `release --agent <label>` when the job ends. That mode needs only python3's stdlib, so a copy
    (`/usr/local/bin/pdo-mem-gate`) runs where the engine checkout is hidden. Both sides share
    `/var/lib/pdo-gate` when it exists (owner the engine's user, a group for the job's user, setgid 2770). Writes
    replace files by rename and the lock is taken on a read-only descriptor, so neither side needs write access
    to the other's files. A job's floor defaults to the one the engine last used.
  - **Heavy jobs (2026-12-03).** `mem-gate run --mb N [--slot NAME] [--wait S] -- <cmd>` wraps a heavy command an
    agent runs (a memory-hungry verify harness): it waits up to S seconds (default 3600) for room under the same
    formula, runs the command, and releases when it ends; refused, it exits 4 without running it. While the job
    runs, its reservation shrinks to N minus its process tree's RSS, so its memory is never counted twice, and a
    runner that died holds nothing. `--slot` lets one job of that name run at a time, machine-wide. It prints the
    job's peak RSS at the end, so one run measures what N should be. A repo's profile names the command to use.
  - **Orphaned browsers (2026-12-03).** `bin/browser-sweep` (every 15 minutes, from each watcher) stops
    automation browsers (Playwright's, or `--enable-automation` with a debugging pipe or port) whose driver is
    gone: no node, claude, codex, python or other driver among their ancestors, and older than 10 minutes. A
    live session's MCP browser and a person's own browser are never touched.
- **Design Lead (2026-11-11).** `DESIGN_LEAD=1` gives a project one standing tab (`DESIGN_LEAD_NAME`, default
  "Design Lead (<project>)"; `bin/start-design-lead`, skill project-design-lead, `DESIGN_LEAD_MODEL`) that answers
  the product and design questions and gates of the agents in its scope (`DESIGN_LEAD_REPOS`, default every repo)
  in the human's place. It sits beside the project's manager: the manager runs workers and slots, and on product
  and design the Design Lead's word wins. Its authority comes from an intent doc the human approves by merging it
  (`DESIGN_LEAD_INTENT` on the home repo's origin/main: `bin/design-lead` reports `active`); before that it only
  drafts and interviews, and the engine refuses its answers.
  - Questions travel agent to agent, so nothing waits on a menu: the dispatch brief tells a worker in scope to
    run `design-lead ask` (it holds the question and prints the Design Lead's peer address, its Claude Code
    socket found from its pane), send the question by SendMessage and end its turn. The watcher shows that
    agent as `design lead question` (no stall nudge, no pause). The Design Lead replies by message and records
    `design-lead reply … answered|escalated`; an escalated question goes to the human through the worker's own
    question menu, with the recommendation.
  - `bin/questions` lists held questions, menus and paused gates, and routes them (`route`) to the Design Lead,
    except escalated ones and any older than `DESIGN_LEAD_ESCALATE_HOURS` (2): those are the human's.
  - With `DESIGN_LEAD_LIVE_ANSWER=1` it may also answer a menu still on a worker's screen (`answer
    --design-lead`: Esc, then the answer; only a transcript-confirmed AskUserQuestion, never a permission
    prompt or a person's draft). This is the one exception to "never type into a pane with a question
    pending", so it is the human's switch.
  - Each repo's `AGENTS.md` must say its Design Lead's answers count as the human's; nothing in the engine
    can say it for them.
  - Security stays the human's by default (2026-11-11, for every Design Lead): security, delegated agent keys,
    permissions and audit logging are the human's unless the approved intent doc says otherwise; the skill's
    escalation list and the AGENTS.md template's Design Lead paragraph both say so.
- **Lane branches (2026-11-11).** `BASE_LANE[<repo>:<branch>]=<bucket repo>` declares a long-lived branch that collects
  one effort's PRs and reaches the default branch later as one PR the human approves. An issue labelled
  `base:<branch>` is spawned on it (`bin/spawn`; the brief says to target it and never retarget), and its open PRs and
  agents count against the bucket repo's PR cap and slots (`pdo_config.lane_bucket`), so a busy repo's cap doesn't stall
  the effort. The watcher reads each lane's head with `git ls-remote` (no API cost) and, when it moves, starts
  `LANE_HOOK <repo> <branch> <sha>` in the background (e.g. redeploying a shared stack on the lane) and reports a quiet
  `lane_moved`. `bin/lane-merge` merges a PR only into a lane, never the default branch, and only after agent QC passed
  and with GitHub saying it's mergeable (pinned to the checked head), so a Design Lead's permission rule can name that
  one command. Keeping the lane in sync with the default branch is a project decision: `ORCHESTRATOR_NOTES` holds the
  project's standing instructions for its orchestrator, read every session.
- **Automatic.** The watcher (not under `--peek`) hibernates agents idle at `ready for QC` for 5+ min,
  and closes out finished ones (`--closed-out`): PR merged, or `QC complete` / `Ready for Merge` plus
  "wrap-up done" on screen,
  or the issue closed with no open PR.
- Hibernated agents stay in the snapshot with status `hibernated`, so `qc_complete` and `pr_merged` still
  fire. `bin/resume-agent` brings one back with the same session (`--resume <id>`), recreating the
  worktree from the branch if needed; it prompts a live agent in place, and refuses (exit 3) while a
  question is pending on its screen.
- herdr reuses workspace ids after a close, so a stored id is trusted only while that workspace still
  carries the agent's name, and hibernation clears the ids.
- **/tmp cleanup (2026-10-25).** /tmp is often a RAM-backed tmpfs, and agents failed on a full one. Most
  of it was headless browser profiles (200-300 MB each) left in agents' Claude scratchpads
  (`/tmp/claude-<uid>/<slug>/<session>/`). `bin/tmp-sweep` removes what nothing uses (no process has
  its cwd there or names it on its command line):
  - browser profiles older than 30 min;
  - the whole scratchpad of a finished agent (`done_tracking`);
  - scratchpads untouched for 7 days;
  - files older than a day in shared tool caches (jest, node/v8 compile caches, tsx, playwright).

  Hibernation removes the stopped session's profiles at once; the watcher runs the full sweep at most
  hourly. Sessions started in the home directory (a personal assistant, not an agent) are skipped.
  A closed-out agent keeps the rest of its scratchpad, since a UX review may resume it.
  Owner decision (same day): an agent with an open PR (or still running) never loses its scratchpad,
  not even to the 7-day rule, since it may be resumed; only its idle browser profiles go, because they
  are what filled /tmp and the browser makes a fresh one. A gh failure keeps all of that repo's
  agents. The QC Agent is never resumed: `recycle-agent-qc` removes the ended session's whole
  scratchpad (`tmp-sweep --session ID --whole`).

## QC

- **Local QC.** `bin/qc start <pr#>` (or `--ref <branch>`) checks out the PR in one shared, reused
  worktree (`<worktree parent>/$QC_WORKTREE`, detached at the head), so dependency installs and builds stay
  incremental and agents' worktrees are never touched. The project's `QC_HOOK` owns the servers.
- **Port ownership.** Before the hook's `stop` (on `start` and `stop`), `bin/qc` checks the instance's ports. A
  listener it didn't start (not recorded in `$PDO_QC_STATE/listeners` at its last start, not a descendant of one,
  not running in the QC worktree) is probably the human's own dev server: `qc` exits 1 and names it, unless
  `--force` or `QC_PORTS_SHARED=1` (QC uses the human's dev ports on purpose and may stop whatever is there).
- **Feedback** is posted on the PR as "QC feedback (round N)" and delivered to the agent with
  `bin/resume-agent`; `ready for QC` comes off, and the agent re-applies it after fixing.
- **Pass** flips the label to `Ready for Merge` (`LABEL_MERGE_READY`); the agent wraps up and says
  "wrap-up done", and the watcher closes it out.
- **The handoff is labels and reviews.** `ready for QC` (`LABEL_QC_READY`) means the PR waits for QC.
  A pass label is `QC complete - ready to review` (`LABEL_QC_DONE`: agent QC passed, a human UX review
  follows) or `Ready for Merge` (`LABEL_MERGE_READY`). The watcher's `qc_complete` fires once per pass, on
  whichever appears first, whoever added it; the UX pass (QC complete → Ready for Merge) fires nothing,
  so the agent is told to wrap up exactly once, at the first pass. Feedback on a PR at QC complete
  removes that label, so the next pass fires again. A PR carrying `ready for QC` and a pass label
  counts as passed.
- **Whether a project runs a QC Agent** is recorded, never assumed (`bin/qc-agent yes|no`, with a name, and a reason for
  "no"). `team-up` and `start-manager` name every expected agent that isn't running. `bin/qc-agent tell` (run it from a
  timer: a watcher only exists where an orchestrator runs) tells the Repo Manager about a PR that waits at `ready for QC`
  with nobody to check it, after 30 minutes, or 4 hours when a QC Agent runs, and prints it after 2 more hours for the CEO.
  Where none runs, `bin/qc-agent pass` records the check by a session that didn't build the PR.
- **Agent QC** (on when `AGENT_QC_PORTS` is set). A standing "QC Agent (<project>)" workspace
  (`bin/start-agent-qc`, started by `team-up`, `/loop` over the `project-agent-qc` skill) QCs every
  `ready for QC` PR in `AGENT_QC_REPOS` before a human sees it, one at a time, highest P-label first
  (`bin/agent-qc next`), with an in-progress marker under `$PDO_STATE_DIR/agent-qc`. It doesn't use a
  command-agent slot.
  - After each verdict the skill runs `bin/recycle-agent-qc` (detached). Once the turn ends, with no PR
    in progress and no question on screen, it sends `/exit` (choosing "Exit and stop tasks", which ends
    the pending `/loop` wakeup) and `start-agent-qc` relaunches the loop in the same workspace. A
    restart, not `/clear`: a running session keeps the plugin version it started with, and `/clear`
    doesn't restart the process (the /exit + relaunch was tested 2026-10-22; a /loop wakeup survives
    `/clear`, so `/clear` alone would also have worked for the context). A long-lived QC Agent had filled its context in ~2 days.
    `AGENT_QC_RECYCLE=0` turns it off. One run per project at a time (a lock under
    `$PDO_STATE_DIR/agent-qc`): two verdicts in one turn used to start two runs, and the second `/exit`
    stranded the agent at the dialog. The dialog is looked for on every pass of the
    `RECYCLE_EXIT_WAIT`-second wait (default 30), and an agent that still hasn't exited is backed out with
    Esc ("Stay"), so its loop keeps running. `shutdown` and `relayout` share the same exit
    (`pdo_herdr.exit_agent`).
  - `bin/qc --agent` is a second QC instance: worktree `<worktree parent>/$AGENT_QC_WORKTREE` (default
    `qc-agent`), state `$PDO_STATE_DIR/agent-qc`, ports `AGENT_QC_PORTS`; the hook sees
    `PDO_QC_INSTANCE=agent` and must use its own data store, never the human's.
  - It tests the checklist, the touched areas and their neighbours (browser, direct API calls,
    two-user concurrency). A fail posts "Agent QC findings (round N)" (marker
    `<!-- agent-qc:findings round=N -->`), removes `ready for QC` and resumes the agent; round
    `AGENT_QC_MAX_ROUNDS` (default 2) adds `QC escalated` instead and stops. A pass posts a short
    classification (`<!-- agent-qc:pass -->`) by the visible-change rule, then `bin/agent-qc verdict`
    flips the labels: `QC complete - ready to review` (UX review) or `Ready for Merge` +
    `UX testing skipped`. A PR or linked issue labelled `needs UX review` (`LABEL_NEEDS_UX`; intake sets
    it, `CARRY_LABELS` copies it onto PRs) always gets UX review; when unsure, review.
  - Project know-how (login, seed users, browser notes) lives in the file `AGENT_QC_NOTES` names, or per
    repo in `AGENT_QC_NOTES_BY_REPO[<repo>]` (`bin/agent-qc notes <repo>`). A repo's notes may define its
    own `## Pass rule`, which replaces the visible-change rule for that repo. A headless repo (no UI) skips
    the browser checks; its checklist runs through commands, and concurrency means parallel API calls. A
    review-path extra (e.g. requesting a hosted preview) is `AGENT_QC_REVIEW_HOOK <repo> <pr#>`, run by
    `bin/agent-qc verdict … pass-ux` itself, so the agent never posts trigger comments.
- **Awaiting the human** (the PR cap, parking, the waiting lists): `ready for QC`, `QC complete - ready to
  review`, `Ready for Merge` and `QC escalated`. The snapshot's `human_queue` lists open PRs by stage
  (`agent_qc`, `ux_review`, `ready_for_merge`, `qc_escalated`); where agent QC runs, `ready for QC` PRs
  leave `waiting_on_you`.
- **Remote QC feedback** is a standard GitHub PR review with state *Request changes* (`CHANGES_REQUESTED`)
  from a trusted author (association OWNER, MEMBER or COLLABORATOR). The watcher reads the newest reviews
  of each open PR in its existing PR query (no extra call), and raises each new one once as `qc_feedback`
  (`source: "review"`), which the orchestrator routes to the PR's agent. A reviewer who only uses a browser
  can therefore drive the whole loop. Agents answer remote reviewers on the PR, never only in their
  session. GitHub doesn't let a PR's author request changes on it, so the author gives feedback in the
  agent's session (or with local QC) instead.
- **Project conventions on top** (PR-comment triggers, a hosted preview service, chat commands) belong to
  the project: its `WATCH_EVENT_HOOK` turns them into the same events, and the profile's
  `## Project extras` tells humans and agents how to use them.
- **Headless repos** (no UI): QC cases are fixture inputs with expected outputs and the command that checks them
  (profile "QC data"); the same checklist, fixture branch and handoff apply.
- **Fixtures.** GitHub's API can't attach files to comments. `bin/qc-fixture-push <pr#> <file>` stores test
  data on a never-merged branch (`FIXTURE_BRANCH`, default `qc-fixtures`) with git plumbing (no checkout),
  and prints the link for the checklist. Fixtures never go on the PR branch, or they merge with it.
- **Screenshots.** `bin/shots <pr#>` opens the PR's newest screenshot folder under
  `<worktree>/$SCREENSHOT_DIR`.
- **Ports.** Command agents never bind `QC_PORTS` or `AGENT_QC_PORTS`; their own headless QC uses
  per-issue ports from the profile.

## PR priority labels

`bin/pr-priority` gives each open PR the best P-label among the issues it closes
(`closingIssuesReferences`, or the body's `Closes/Fixes/Resolves/Part of #N` for stacked and epic PRs,
which GitHub doesn't link). It also copies `CARRY_LABELS` (default `client-requested`), add-only. It never
downgrades: a higher P-label already on the PR stays. It runs after `gh pr create` and on every queue
refresh.

## Intake

The intake skill classifies each report, runs one bounded, fact-only look (duplicates, related docs and
memories, candidate files and entry points) into a "Starting points (unverified)" section with no
root-cause guesses, asks at most one clarification round, and files through `bin/file-issue` (typed,
labels validated, parent sub-issue attached, board status set). Agents never prompt it directly; they
queue reports with `bin/intake-submit`, and only an explicit "inbox" run triages the queue.

**Decided on the dashboard (2026-12-25).** `bin/inbox` lets the human decide one report at a time: file it as drafted, or
with instructions, a repo, and a priority. A decision holds for the report's exact bytes (its sha256) and for the repos and visibility
that were shown. `pickup` (a user timer, every 5 minutes) sends the idle intake agent one fixed line, and `next` hands it the
decided report. `file` and `comment` check again right before GitHub is changed: the report's text, the repo's visibility now, security, and,
for a public repo, private names, addresses, and the human's own words. What doesn't fit becomes a question to the human (`finish`). Before
each creation a record is written and its ID goes into the text as an HTML comment, so a run that stopped halfway finds what it had created.
The repo comes from the report's own "Repo:" line, else from the sender's tab. When the two differ, both are shown, the human has to
pick one (`pick_needed`), and the pick binds: no other repo without their word. With several known names, only those are allowed, and
a defect with its own line goes only to that repo. A decision made before the right repo was shown comes back
to them, with their text and priority kept.
Records and the log are in `<inbox>/.decisions/`. `limit` holds back further reports until the last results are checked.

**Spec-first repos (`SPEC_REPO`, 2026-10-30).** Some code repos implement a spec kept in another repo
(conformance cases, a rules corpus). For a code repo with `SPEC_REPO[<repo>]`, intake files a change to
the governed behaviour (`SPEC_SCOPE[<repo>]`) as two issues: the spec issue first, then the code issue,
linked by `fleet deps add <spec> blocks <code>` (GitHub's native "blocked by"). An urgent fix still
goes through the spec repo, by the urgent path `SPEC_SCOPE` names. Agent QC for that repo follows its
notes' spec gate: a result change without a spec pin bump or a deviation is a finding, and governed code
that changed with no result change is a coverage gap, which QC posts and queues for intake as a spec
issue.

**The review guard (`GH_REVIEW_GUARD`, 2026-10-30).** Agents run as the human's login, so a repo
where a review is a human sign-off lists itself in `GH_REVIEW_GUARD`. `install --gh-identities` (or
`--review-guard`) writes every project's entries, with that project's `GH_USER`, to
`gh-review-guard` next to the map. In an agent session (`CLAUDECODE=1`, `PDO_DISPATCHED=1`, Codex's
sandbox variables) the shim refuses (exit 5) a review write that would run as the guarded login:
`gh pr review`; POST/PUT to `pulls/*/reviews`, `reviews/*/events`, `reviews/*/dismissals`,
`pulls/*/comments`; the GraphQL review mutations (a GraphQL call names no repo, so any guarded rule for
that login applies). It compares tokens, not names, so a bot token on the same repo passes. It runs
before the `PDO_GH_SHIM=off` and preset-`GH_TOKEN` pass-throughs. It has no override: the person reviews
in the browser or their own terminal. Limits: a process that runs the real gh by path or sends the
token itself isn't stopped. `/project-pr-review` falls back to a PR comment when its review is refused.

## Configuration

### Resolution (one place: `bin/lib.sh`)

- `PDO_CONFIG_DIRS`: colon-separated config dirs, default `${XDG_CONFIG_HOME:-~/.config}/project-dev-orchestration`.
  Each may hold `projects/<name>.env`, `prompts/`, `hooks/` and `config.env`. The first match wins.
- `config.env` files are sourced when `lib.sh` loads (the first dir wins); write `: "${KEY:=value}"` so a
  real environment variable still wins. A project env, sourced later, overrides plain assignments.
- `PDO_STATE_DIR`: default `${XDG_STATE_HOME:-~/.local/state}/project-dev-orchestration`.
- `PDO_INBOX`: the intake inbox, default `$PDO_STATE_DIR/intake-inbox`; `INTAKE_INBOX` is still honoured.
- Project: `--project`, else `$PDO_PROJECT`, else the project whose `REPO_ROOT` holds the cwd's repo
  (matched on the git common dir, so every worktree of a bare root matches; else by path prefix). No match
  fails with the list of known projects. There is no built-in default.
- While an env file is sourced, `$HERE` is the config dir that holds it. Relative hook, template and
  `CONTROL_DIR` paths resolve against that dir.
- Python scripts read the same resolution through `bin/pdo-config --json` (`bin/pdo_config.py`), and
  `bin/project-env [--project P] [KEY]` prints it for skills and humans. `project-env --board` looks up the
  board's node id, Status field id and column option ids live, so the profiles of several repos sharing one
  board cite it instead of copying ids.

### Project env keys

| Key | Default | Meaning |
|---|---|---|
| `ORG` | (required) | GitHub owner of the repos and the board |
| `PROJECT_NUMBER` | (none) | org project board number; without one the queue is board-less (`QUEUE_LABEL`) and claim skips the board move |
| `QUEUE_LABEL` | `queue:work` | board-less projects only: the issue label that puts an issue in the queue; empty = no queue |
| `REPO_ROOT` | (required) | `declare -A`: repo name → local clone root |
| `SELF_MANAGED_REPOS` | `()` | repos another manager owns; queue and watch skip them |
| `SPEC_REPO[<repo>]` | `()` | `declare -A`: code repo → the repo holding its spec. Intake files a change to governed behaviour as a spec issue that blocks the code issue (`fleet deps`); agent QC treats an unbacked result change or a coverage gap as a finding |
| `SPEC_SCOPE[<repo>]` | `()` | `declare -A`: what the spec governs in that code repo (plain text for intake and QC), plus the spec repo's urgent-fix path |
| `GH_REVIEW_GUARD` | `()` | `OWNER/REPO` globs, each optionally `=verdicts` (default `=all`): in an agent session, the gh shim refuses PR review writes as this project's `GH_USER` on them (see "The review guard") |
| `DEPS_CACHE_DIR` | `~/.cache/pdo/node_modules` | the shared `node_modules` cache (`bin/deps-link`): one `npm ci` per lockfile, linked into every worktree |
| `DEPS_CACHE_DAYS` | `14` | `deps-link --prune` (hourly from the watcher, and from `/project-cleanup-worktrees`) removes an entry no worktree links to after this many days |
| `DEPS_LINK_DIRS[<repo>]` | every tracked `package-lock.json` | the repo's npm package dirs (`.` = root), or `none`; npm workspace roots are always skipped |
| `DEPS_NPM_CMD[<repo>/<dir>]`, `DEPS_NPM_CMD[<repo>]` | `npm ci --no-audit --no-fund` | the install command for a cache entry; words before `npm` (e.g. `mise exec node@22 --`) also pick the `node` the key records |
| `ORCHESTRATOR_NO_REAP` | `1` | launch the orchestrator with `CLAUDE_CODE_DISABLE_BG_SHELL_PRESSURE_REAP=1`, so Claude Code's low-memory reaper never stops its watcher (`0`: allow it) |
| `AGENT_ENV` | | space-separated `NAME=VALUE` words added to the env of every agent the engine launches (spawn, resume and the standing agents), e.g. a plugin's kill switch; the human's own sessions don't get them, and agents already running get them only at their next launch |
| `AGENT_LAYOUT` | `tabs` | `tabs`: one herdr workspace per manager, one tab per agent; `workspaces`: one workspace per agent (pre-0.12) |
| `REPO_MANAGER_SKILL` | `${PDO_SKILL_PREFIX}project-repo-manager` | the skill `start-manager` runs |
| `TEAM_KIND` | `full` | `special`: a [special team](#special-teams) (one lead, its issues and `STATUS_FILE` in its one repo); `category`: a [category lead](#intent-routing) (one cross-project lead running the Design Lead loop from its one home repo); `epic`: an [epic lead](#epic-leads) (a special team for one cross-repo epic); queue, watch, spawn, team-up, the standing-agent starters and fleet advice skip all three |
| `EPIC_ISSUE` / `EPIC_LABEL` / `EPIC_REPOS` | (none) | epic leads: the epic issue (`<org>/<repo>#<n>`, set once the lead opens it), the label on its issues and PRs, and the repos (`<org>/<repo> …`) it spans |
| `TEAM_PARENT` | (none) | the lead project a team reports to (e.g. a category lead such as `security-lead`); `fleet --json` shows each project's `parent` and `children`, so a lead and its teams show as one group |
| `STATUS_FILE` / `LABEL_NEEDS_HUMAN` | `STATUS.md` / `needs-human` | special teams: the lead's memory file at the repo root; the issue label for what waits on the human (`fleet` lists those issues) |
| `SPECIAL_TEAM_SKILL` / `TEAM_REFRESH_WAIT_MIN` | `${PDO_SKILL_PREFIX}project-special-team` / `30` | special teams: the lead's skill (`start-manager`, `team-refresh`); how long `team-refresh` waits for the handoff before giving up without a /clear |
| `TEAM_HOME` | | the standing agents' home workspace (default: the project's name, or the primary repo's when every repo is self-managed) |
| `REPO_MANAGER` | `()` | `declare -A`: self-managed repo → its manager's workspace/session name (`fleet`) |
| `MANAGER` | `Orchestrator (<p>)` with a board, else empty | the project manager's workspace/session name; empty = the human |
| `MANAGER_SLUG` | a slug of `MANAGER` (else of the project name), e.g. `orchestrator-acme` | the claim label is `managed-by:<slug>`; cut to 39 characters |
| `CLAIM_ASSIGNS` | `0` | `1` = `claim` also assigns the gh login (the pre-0.6 lock); `0` leaves assignees to humans |
| `PORTFOLIO_PRIORITY` | `3` | rank across projects, 1 = highest (`fleet` advice) |
| `RESOURCE_PROFILE` | `medium` | `light` / `medium` / `heavy`: MB and usage weight per active agent |
| `AGENT_MB` / `AGENT_USAGE_WEIGHT` | from the profile | override the profile's per-agent MB / usage weight |
| `FLEET_ADVICE` | `ignore` | `honour`: queue and watch apply fresh `fleet-advice.json` |
| `ROUTE_SKILL` | (required for spawn) | `declare -A`: route → first-prompt skill |
| `DEFAULT_MODEL` | `opus` | model alias for launched agents |
| `COMMAND_AGENT_REMOTE_CONTROL` | `0` | `1` starts command agents (spawn, resume-agent) with Remote Control; the standing tabs have it regardless, unless `PDO_REMOTE_CONTROL=0` |
| `LOOP_MODEL` | `claude-sonnet-5-5` | model for the standing loops (Orchestrator and QC Agent), to save weekly usage; to revert, set it to `opus` |
| `BRIEF_TEMPLATE` | see Spawning | dispatch brief template |
| `PRIMARY_REPO` | (none) | bare `#n` means this repo; default `--repo` for qc, shots, pr-agent, fixtures |
| `GH_USER` | (none) | pin gh and git to this login: launched agents (`with-gh-user`) and every engine script (`pdo_finalize`, `pdo_config.load`), unless `GH_TOKEN`/`GITHUB_TOKEN` is already set; unset = no pin |
| `IDENTITY_HOOK` | (none) | `hook <dir>` prints extra wrapper words for an agent in that checkout |
| `TEAM_KEEP_UP` | `0` | `1`: `pdo team` leaves this team out |
| `TEAM_PAUSED` | (none) | why the team is paused on purpose: `pdo team --everyone` leaves it out |
| `TEAM_UP_HOOK` | (none) | extra `team-up` steps; gets the options after `--` |
| `SYSREPORT_HOOK` | (none) | extra `sysreport` lines |
| `QC_HOOK` | (none) | the QC servers (contract below) |
| `BRANCH_PREFIX` | `bug=fix default=feat` | `spawn`'s small-route branch prefix, `<key>=<prefix>` pairs matched without case against the issue type, or for an issue without a type (user-owned repos) its labels in order, else `default`; e.g. `bug=fix task=chore docs=docs default=feat` |
| `QC_REPO` | `PRIMARY_REPO` | repo `bin/qc` serves |
| `WORKTREE_PARENT` | bare root, or `<clone>-worktrees` | `declare -A`: repo → the dir that holds its agent, QC and agent-QC worktrees (`spawn`, `qc`, `resume-agent`); the default keeps worktrees out of a plain clone's checkout. Upgrading from 0.7: a plain clone's existing `qc` worktree stays registered inside the clone (remove it with `git worktree remove`), or set the entry to the clone to keep the old place |
| `QC_WORKTREE` | `qc` | QC worktree dir name under the worktree parent |
| `QC_PORTS` | (none) | ports hibernation never stops |
| `QC_PORTS_SHARED` | `0` | `1`: `QC_PORTS` are the human's dev ports on purpose, so `qc` may stop a listener it didn't start (otherwise it refuses without `--force`) |
| `FIXTURE_EXT` | (none) | the project's fixture extension (a mismatch warns) |
| `FIXTURE_EXT_BY_REPO` | `()` | `declare -A`: repo → its fixture extension, for repos whose format differs; `qc-fixture-push --repo` uses it before `FIXTURE_EXT` |
| `WATCH_EVENT_HOOK` | (none) | executable the watcher runs each snapshot for project-specific events (contract below) |
| `WATCH_EVENT_HOOK_TIMEOUT` | `120` | seconds before the watcher abandons a hook run |
| `CONFLICT_RESOLUTION` | `rebase` | how a conflicting PR is brought up to date: `rebase` (force-with-lease) or `merge` (merge the base in, plain push; for projects that never rewrite PR history) |
| `SELF_MANAGED_REPOS` that another project runs | | a repo another project lists in `REPO_ROOT` (not self-managed there) is left to that project: this project's watcher and fleet skip its agents; it stays in `REPO_ROOT` only for reading (spec repo, cross-repo work) |
| `NOTIFY_CMD` | (none) | executable run with `<title> <body> [<url>]` when an agent pauses for the human or enters a gate (a push notification) |
| `FIXTURE_BRANCH` | `qc-fixtures` | never-merged fixture branch |
| `SCREENSHOT_DIR` | `.omc/qa` | screenshot root inside a worktree |
| `CARRY_LABELS` | `client-requested` | issue labels copied onto PRs (comma-separated when a name has spaces) |
| `CWT_STATUS` | `Claude Work This` | board status that jumps the queue |
| `P_LABELS` | `P1-urgent P2-high P3-medium P4-low` | priority labels, best first |
| `LABEL_QC_READY` / `LABEL_QC_DONE` | `ready for QC` / `QC complete - ready to review` | QC state labels (QC done = agent QC passed, UX review next) |
| `LABEL_MERGE_READY` / `LABEL_UX_SKIPPED` | `Ready for Merge` / `UX testing skipped` | all QC passed; agent QC judged no visible change |
| `LABEL_NEEDS_UX` / `LABEL_QC_ESCALATED` | `needs UX review` / `QC escalated` | force a UX review; agent QC failed `AGENT_QC_MAX_ROUNDS` times |
| `AGENT_QC_PORTS` | (none: agent QC off) | the QC Agent's reserved ports; hibernation never stops them |
| `AGENT_QC_REPOS` / `AGENT_QC_WORKTREE` | `QC_REPO` / `qc-agent` | repos agent QC takes; its worktree under each worktree parent |
| `AGENT_QC_REVIEW_HOOK` | (none) | run with `<repo> <pr#>` after a UX-review pass |
| `AGENT_QC_MAX_ROUNDS` / `AGENT_QC_NOTES` / `AGENT_QC_SKILL` | `2` / (none) / `<prefix>project-agent-qc` | failed rounds before escalation; the project's agent-QC know-how file; the skill |
| `AGENT_QC_NOTES_BY_REPO` | `()` | `declare -A`: repo → its own agent-QC notes file (recipe, optional `## Pass rule`); repos without an entry use `AGENT_QC_NOTES` |
| `SYSTEM_MANAGER_WORKSPACE` | `System Manager` | named in the queue's `orchestrator-system` reason |
| `CONTROL_DIR` | the env's config dir | cwd of the standing orchestrator, QC and intake agents |
| `ORCHESTRATE_SKILL` / `QC_SKILL` / `INTAKE_SKILL` | `${PDO_SKILL_PREFIX}project-orchestrate` / `…project-human-review` / `…project-intake` | standing agents' skills |
| `AGENT_CLI` | `claude` | agent CLI (only `claude` today; Codex workers go through `ext-worker`) |
| `USAGE_LIMITS_CMD` | `usage-limits` | the command `ext-worker pick` runs with `--json` for tool usage |
| `EXT_WEEKLY_MAX_PCT`, `EXT_5H_MAX_PCT` | `80`, `90` | `ext-worker pick` skips a tool at or past these |
| `EXT_WORKER_HOME` | `External workers` | the herdr workspace for `ext-worker` tabs |
| `MAX_ACTIVE`, `WEEKLY_CEILING`, `FIVE_HOUR_CEILING` | 3, 90, 90 | concurrency and usage limits |

`PDO_SKILL_PREFIX` (environment or `config.env`) defaults to `/pdo:`, the Claude
Code plugin namespace. Set it to `/` when the skills are linked un-namespaced (`bin/install --link`).

Example project env (`<config dir>/projects/acme.env`, plain bash):

```bash
ORG=acme-co
PROJECT_NUMBER=3
declare -A REPO_ROOT=([acme-app]="$HOME/src/acme-app.git" [acme-engine]="$HOME/src/acme-engine")
PRIMARY_REPO=acme-app
declare -A ROUTE_SKILL=(
  [small]="${PDO_SKILL_PREFIX}project-small-feature-or-bug-fix"
  [design]="${PDO_SKILL_PREFIX}project-feature-design"
  [build]="${PDO_SKILL_PREFIX}project-feature-build"
)
QC_HOOK=hooks/acme-qc-hook        # relative: resolved against this config dir
QC_PORTS="3000 8080"
```

### Hooks

Hooks are executables. They get `PDO_HOME`, `PDO_PROJECT`, `PDO_ENV_DIR`, `PDO_STATE_DIR`, `ORG` and
`PRIMARY_REPO` in the environment, and may `source "$PDO_HOME/bin/lib.sh"` for helpers such as
`pdo_free_port`.

**`QC_HOOK <stop|start|wait|status> [options]`.** `bin/qc start` runs: `stop`, then fetch + checkout +
clean, then `start`, then writes `$PDO_QC_STATE/current.json` (merging `$PDO_QC_STATE/hook-current.json`
if `start` wrote one), then `wait`. `bin/qc` passes on the known hook options (`--fresh-db`, `--restore-db`, `--drop-db`, `--db-url`, `--web-editor`) and what stands after `--`, and refuses any other.
Environment: `PDO_QC_STATE`, `PDO_QC_REPO`, `PDO_QC_ROOT`, `PDO_QC_WORKTREE`, `PDO_QC_PR`, `PDO_QC_REF`,
`PDO_QC_SHA`, `PDO_QC_BASE`, `PDO_QC_PREV_SHA` (the worktree's previous head, to skip an unchanged
dependency install) and `PDO_QC_KEY` (`pr:<n>` or `ref:<branch>`, e.g. to decide when to reseed a QC
database). The hook should never use a database that command agents start and stop, and should clone a
seed per served PR rather than roll migrations back.

**Watcher event hook (`WATCH_EVENT_HOOK`).** The extension point for project-specific signals (PR-comment
commands, another service's state). `bin/watch` runs it once per snapshot, after the PR index is read,
with no arguments and a JSON context on stdin:

```json
{"version": 1, "project": "acme", "org": "acme", "repos": ["widget"],
 "since": "2026-10-16T18:00:00Z", "now": "2026-10-16T18:05:00Z", "peek": false,
 "trusted_associations": ["COLLABORATOR", "MEMBER", "OWNER"], "state_dir": "/home/u/.local/state/pdo",
 "labels": {"qc_ready": "ready for QC", "qc_done": "QC complete - ready to review", "merge_ready": "Ready for Merge",
            "qc_escalated": "QC escalated", "ux_skipped": "UX testing skipped", "needs_ux": "needs UX review"},
 "prs": [{"repo": "widget", "number": 5, "url": "https://github.com/acme/widget/pull/5", "head": "feat/5",
          "head_sha": "abc123", "base": "main", "labels": ["ready for QC"], "draft": false,
          "mergeable": "MERGEABLE"}]}
```

- `repos` are the managed repos (`REPO_ROOT` minus `SELF_MANAGED_REPOS`); `prs` are their open PRs.
- `since` is where the previous successful run's `now` left off (10 minutes ago on a first run, never more
  than 7 days back). It advances only after a clean run, so a failed run is retried over the same window:
  the hook must dedupe by its own ids (kept under `state_dir`, in a file named after the hook).
- `peek: true` (also `PDO_WATCH_PEEK=1`) is `watch --peek`: report what you find, but change nothing (no
  labels, comments or state writes).
- Only `trusted_associations` authors should count, the same rule the watcher applies to reviews.
- The usual hook environment applies (`PDO_STATE_DIR`, `PDO_PROJECT`, …) and the watcher's `gh` login.

It prints a JSON array of events on stdout, in the watcher's own shapes, e.g.
`{"type": "qc_feedback", "repo": "widget", "number": 5, "id": 901, "author": "boss", "url": "…", "body": "…"}`.
The watcher merges them as if it had found them: a wake event ends `--until-event`, and an event with
`"quiet": true` (or a quiet type) rides along with the next wake. Hook events skip the snapshot diff,
so each must be emitted once. Items that aren't objects with a string `type` are dropped with a warning;
at most 200 are taken per run.

Robustness: a run is killed after `WATCH_EVENT_HOOK_TIMEOUT` seconds (default 120). A timeout, a non-zero
exit, output that isn't a JSON array, a missing file, or a GitHub outage (the hook is skipped when the PR
index can't be read) prints a warning on stderr and adds the quiet event `event_hook_failed`; the watcher
carries on. The hook's last few stderr lines are echoed with a `watch: hook:` prefix.

## The project profile

The engine env above is for scripts. What agents need to know about a product repo lives in that repo,
in **`.agents/project-profile.md`** on the default branch; the skills cite its sections as `§<Section>`.

- **Location.** The worktree's top level (`git rev-parse --show-toplevel`); for a bare-root layout, the
  default branch's copy (`git show origin/HEAD:.agents/project-profile.md` against
  `git rev-parse --git-common-dir`). With no profile, a skill detects the obvious build tooling
  (package.json scripts, `*.sln`, pyproject, Cargo, go.mod), carries on with that, and offers to write one
  from [`templates/project-profile.md`](https://github.com/binerbuddy/project-dev-orchestration/blob/main/templates/project-profile.md).
- **Sections** (exact `##` headings): `Identity`, `Layout`, `Build & checks`, `Tests`, `Dev servers`,
  `QC data`, `Changelog`, `Review roles`, `Docs`, `Conventions`, `Project extras` (optional), `Do not`. What each holds is
  in [profile.md](profile.md) and the template.
- The repo's `AGENTS.md` gets a short "How work flows here" section from
  [`templates/AGENTS-workflow-section.md`](https://github.com/binerbuddy/project-dev-orchestration/blob/main/templates/AGENTS-workflow-section.md); `CLAUDE.md` can be
  `@AGENTS.md` plus any Claude-only notes.

## CEO

One level above the per-project managers, and the first session the human opens. "Observe and
coordinate, observe the system's constraints, and prioritise the managers' allocations; not a strict
slot queue, since projects need different amounts of resources." The human's current direction
decides which teams run: the CEO starts them (`team-up`) and pauses the rest (`floor P1`); the advice
below is the safety rail, not the plan. It never does project work.

Standing sessions are named `<Role> (<scope>)`: `CEO`, `System Manager`, `intake`,
`Orchestrator (<project>)` (the project's `MANAGER`), `QC (<project>)`, `QC Agent (<project>)`,
`Repo Manager (<repo>)` (a self-managed repo's `REPO_MANAGER`); command agents are `<Repo>-<n> <slug>`.

- **`bin/fleet`** (read-only) enumerates every project env along `PDO_CONFIG_DIRS` and reports, per
  project: its manager (`MANAGER`; `REPO_MANAGER` for `SELF_MANAGED_REPOS`) and how to reach it
  (peer messaging, else the herdr agent, else the human); active, parked, hibernated (split by
  whether an open PR remains), stalled and standing agents (agents in a `SELF_MANAGED_REPOS` repo on a
  separate "self-managed (owner: <REPO_MANAGER>)" line: out of active/MAX and the advice, in the memory
  estimate), from the agent metadata, herdr's
  workspace/agent lists and the watcher's last saved snapshot; what waits on the human (QC-passed
  PRs, `awaiting-ux-gate` issues, pending questions, `ready for QC` PRs, the intake inbox); the
  queue's eligible and auto-spawn counts; open PRs awaiting the human against the PR cap. System
  constraints: weekly and 5-hour usage (`USAGE_CACHE`), free memory and swap, disk free on the
  state dir and repo roots (one line per filesystem), GraphQL and core rate limits per distinct
  `GH_USER` (a token from `gh auth token -u`, never a switch), and the herdr agent count.
- **Allocation advice:** per project `go`, `slow` or `hold`, a reason and a soft
  `suggested_max_active`. Hard limits first (disk under 5 GB, weekly usage over the ceiling = only
  `PORTFOLIO_PRIORITY` 1, 5-hour ceiling, memory under 3 GB available = hold heavy projects, swap
  half full, fewer than 600 GraphQL points); then the spare memory (available minus a 2 GB reserve)
  is shared out in priority order, each new agent costing its `RESOURCE_PROFILE` MB (light 400,
  medium 900, heavy 1800; usage weights 0.5 / 1 / 2). The full rules and thresholds are in
  `skills/ceo/references/allocation.md`.
- **Advice file.** Only `fleet --write-advice` writes `fleet-advice.json` (into each project's state
  dir). A project with `FLEET_ADVICE=honour` and advice under 2 h old: `queue` makes `hold` rows
  `auto_spawn: false` (`fleet_hold`) except the urgent bypass, and bounds `max_active` by
  `suggested_max_active`; `watch` computes `free_slots` with that bound. The default, `ignore`,
  changes nothing; `queue` shows the advice in its summary line either way. Stale advice is ignored.
- **Cross-project dependencies:** `fleet deps add|list|done "<org/repo#n>" blocks "<org/repo#m>"`
  in `$PDO_STATE_DIR/fleet-deps.json`, mirrored as GitHub's native dependency (below). `fleet` lists
  the open ones, flags any whose blocker has closed or merged, and also lists native cross-repo
  dependencies that exist only on GitHub.
- **Claims:** per manager, the open issues carrying its `managed-by:<slug>` label, and **stale
  claims**: an issue labelled by one of this install's managers with no live workspace and no
  hibernated agent still in progress (needs herdr; without it, stale claims are unknown).
- **Degrades gracefully.** No herdr (metadata only), no board (queue depth unknown), a gh failure
  or no usage data: each is a warning in the report, never a crash and never "fine".
- **Escalation.** The other-repos rule escalates through it: an agent asks its manager; when another
  project's manager owns the repo, that manager asks the CEO, which brokers with the
  owner. Peers never grant approvals; holding a project needs the human's yes, and it asks a
  project's manager rather than hibernating that project's agents itself.

## Coordination between managers

Several managers (project orchestrators, leads that self-manage a repo, people's own agents) can work
the same repos. Three GitHub-side mechanisms keep them from colliding; anyone's agent can read them
without the engine.

- **Claim labels.** `bin/claim` adds `managed-by:<MANAGER_SLUG>` (it creates the label, colour `c5def5`,
  description "Worked by agents of <MANAGER>", when the repo lacks it: the one label it may create), posts
  one comment ("Claimed by <agent> (manager: <MANAGER>). Coordinate through that manager before working on
  this issue.") and records the label and the comment id in the agent metadata (`claim_label`,
  `claim_comment_id`). It refuses an issue with another manager's label, and one with an assignee.
- **The assignee is a human lock again.** With `CLAIM_ASSIGNS=0` (the default) claim never assigns, and any
  assignee blocks claim, spawn and the queue. `CLAIM_ASSIGNS=1` keeps the pre-0.6 behaviour (claim assigns
  the gh login, whose own assignment then doesn't block) for installs whose live issues are still assigned
  that way; switch it off after relabelling them.
- **Release.** `bin/hibernate --closed-out` (merged, QC passed and wrapped up, or closed) removes the label;
  plain hibernation keeps it (still in progress). The watcher (not under `--peek`) also releases finished
  agents whose metadata still records the label: merged or closed after they hibernated, or a release that
  failed. `pdo claim --release <repo> <n> [--unassign]` releases by hand.
- **Native dependencies.** `pdo fleet deps add A blocks B` adds GitHub's "B is blocked by A":
  `POST /repos/{o}/{r}/issues/{B}/dependencies/blocked_by` with `issue_id` = A's numeric issue id (the REST
  `id`, not its number); an existing link (HTTP 422 "already been taken") counts as added. `deps done`
  calls `DELETE …/dependencies/blocked_by/{A's id}`. GitHub refuses a pull request as blocker ("Target issue
  may only be an issue"), and a repo or blocker the login can't read is a 404: then the pair stays local, a
  coordination comment on B says so, and `deps add` warns; `deps done` posts the matching "no longer
  blocked" comment. The queue holds natively blocked issues (`blocked-by:<ref>`).
- **Coordination log.** `pdo fleet note <org/repo#n> "<text>" [--as NAME]` posts a comment headed
  `**Coordination (<NAME>):**` (NAME defaults to `$PDO_COORDINATOR`, else `CEO`) and appends it to
  `$PDO_STATE_DIR/coordination-log.jsonl`. The CEO logs every cross-manager agreement
  (ordering, hand-off, ownership) this way on each issue involved.

gh calls for another org run as the `GH_USER` of a project whose `ORG` owns the repo (`gh auth token -u`;
never a switch).

## Special teams

A standing initiative that isn't a software product (an inventory, a template library, a consultancy role)
doesn't need the pipeline. `TEAM_KIND=special` in its project env makes it one lead session plus GitHub as
its memory:

- **Env.** `TEAM_KIND=special`, `REPO_ROOT` with exactly one repo, `MANAGER="<Team> Lead"`, `ORG` and
  `GH_USER`; `TEAM_HOME` names its herdr workspace. `CONTROL_DIR` defaults to the repo root, so the lead
  works in the repo.
- **Skipped.** `queue`, `watch`, `spawn`, `team-up`, `start-orchestrator`, `start-qc`, `start-agent-qc` and
  `start-design-lead` refuse it (exit 3, naming the lead), and `fleet` gives it no advice.
- **Lead.** `pdo start-manager --project <team>` opens `MANAGER` in tab 1 of its home, in the repo, running
  `SPECIAL_TEAM_SKILL` (`project-special-team`): reload from `STATUS_FILE` and the open issues; one issue
  per real piece of work; update and commit `STATUS_FILE` after every milestone or decision; label
  `LABEL_NEEDS_HUMAN` instead of waiting silently; answer other agents' consults and log each as a dated
  decision.
- **Refresh.** `pdo team-refresh <team> [--if-idle] [--min-hours H]` prompts the lead for its handoff
  (update, commit and push `STATUS_FILE`, reply `HANDOFF-READY <token>`), waits for that reply in its
  transcript (`TEAM_REFRESH_WAIT_MIN`; `TEAM_REFRESH=0` keeps the timer away from a team), sends `/clear`, and reloads it with the skill. No reply,
  a question on screen, or a person's unsent draft: no `/clear`, nothing lost. After a run that stopped, the timer waits
  four hours, and the CEO hears of the second one in a row. `--install-timer` adds a
  systemd user timer that runs `--all --if-idle --min-hours 20` hourly, so each lead is refreshed about once
  a day at its first idle moment; `--remove-timer` takes it out.
- **The CEO and the Repo Managers** get the same with `--leads`, once `--on NAME` has named them: at 70 percent of the size at which the session is summarized, or
  after 20 hours, one at a time. The handoff is `<fleet folder>/handoffs/<lead>.md` (10 versions kept), with the tables "Open promises" and
  "Session jobs"; the engine checks it before `/clear`. A lead that works, has a question, unsent text, a helper, a background command, or a job
  due within 30 minutes is left alone, and so is everyone in a quiet window (`pdo quiet`). `--install-timer --leads` is a timer of its own.
- **The reminder** (`pdo reminder`, and the plugin's hook in `hooks/`) tells an agent once, at 85 percent, to write its handoff, and to read it after a summary. It
  names nobody at first. Its percentage and that of `pdo fleet --teams` are of the size at which the session is summarized, so they are higher than the
  one in Claude Code's status line: 100 there is the model's usable window, and a summary comes at about 92. If no handoff follows in 30 minutes,
  the watcher reports `handoff_late` to the agent's lead, and the daily check gives the CEO the number.
- **`/clear` and a builder's record.** The watcher follows a builder's session over a `/clear` (`session_id`, and the older ones in `earlier_sessions`), so pausing,
  resuming, and its questions keep working.
- **Fleet.** Every project has `kind` (`full` or `special`). A special team's `special` holds its repo, its
  open `LABEL_NEEDS_HUMAN` issues (count and list; also in "waiting on you") and `status_file` (`updated_at`,
  `age_hours` from its last commit, else its mtime, and `uncommitted_changes`).
- **Workers.** The lead's own subagents; `ext-worker` only where its allowlist names the repo.
- **Dashboards.** Every special, category and epic project in `fleet --json` also carries `lead` {name,
  address, live}, `home` {path, repo, issue, url}, `needs_human` {label, count, items} (a category lead's:
  its escalated questions) and `status_file`, so a dashboard shows any new team without code of its own.

### Epic leads

`TEAM_KIND=epic` is a temporary special team for an epic that spans two or more repos or needs a contract
between them. Its lead (`MANAGER`, started by `start-manager`, running `project-epic-lead`) owns the epic's
plan, the cross-repo contracts and integration; its home is the epic issue (`EPIC_ISSUE`) and its memory
`STATUS_FILE` in its one `REPO_ROOT`. It asks each repo's Repo Manager for repo work (they keep their queues
and builders), may run its own design, planning and research agents, and never spawns builders in other
repos (`spawn` refuses it). `fleet` lists the open items in `EPIC_REPOS` carrying both `EPIC_LABEL` and
`LABEL_NEEDS_HUMAN` under "waiting on you". `pdo epic status <p>` shows it; `pdo epic disband <p>` ends it
once the epic issue is closed and `STATUS_FILE` is committed (`--force` skips both): the env file moves to
`projects/disbanded/` and `$PDO_STATE_DIR/epics/<p>.json` records it; `--close-tab` closes the lead's tab
unless a question or unsent text is on it; `pdo epic restore <p>` undoes it. Nothing on GitHub changes.

## Intent routing

Questions go to the lead that owns their intent, never straight to the human (2026-12-22, replacing a list of
question categories). Two layers of intent owners:
- **Category leads** (`TEAM_KIND=category`): one management-level lead per category (Security, Product/UX, ...),
  across every project. A category lead is a project env with one repo, its home, where its intent doc and
  decision log live (`DESIGN_LEAD_INTENT`, `DESIGN_LEAD_LOG`); `DESIGN_LEAD` is forced on, its name defaults to
  `MANAGER`, and its scope is every repo. `pdo start-design-lead` starts it; queue, watch, spawn and the other
  standing-agent starters refuse it.
- **Project Design Leads** (`DESIGN_LEAD=1`), whose intent docs sit under the category docs: where they
  conflict, the category doc wins.

**The routing map** is `routing.json` in the first config dir that has one (the overlay): `types` maps a
question type (security, ux, product, branding, ...) to a lead project, `projects` maps a project to the
project whose Design Lead answers it (default: its own), and `fallback` names the tab that takes the rest
(default `CEO`). `pdo route <project> <repo> [--type T]` prints the chain: the project's Design Lead, then the
category lead for the type, then the fallback. `pdo design-lead ask … --type T` holds the question with the first
lead in the chain that is active (intent doc on `origin/main`) and running, or exits 3 naming the fallback;
`--after LEAD` skips past a lead (one passing an escalation on). `reply escalated` and `escalate` print the
next hop. `pdo questions` routes each row along the chain (route, route_to, route_why; each lead gets its own
`DESIGN_LEAD_ESCALATE_HOURS`) and lists questions held by category leads; `gate enter --type T` names the gate's
owner. A lead's address is its tab's Claude socket, or the first Claude pane of a workspace of that name.

**Escalation** (the design-lead skill, §3): a lead escalates only when (a) its intent doc doesn't cover the
question or the docs conflict, (b) it can't be undone from git or a backup (file edits, refactors, and schema
changes on test data never count), (c) someone outside the team would see it before the human, or (d) it costs
money. Permission prompts, credentials, and default-branch merges are never a lead's. Every escalation the human
answers goes back into the lead's intent doc (Principles or Overrules) in a PR, linked from its log. UX is
build-then-review: agents make UX calls and the human reacts in UX review; only direction the issue didn't
settle, or a change to what the issue asks for, is asked first.

## Overlays

A private overlay is a config dir that sits first on `PDO_CONFIG_DIRS`: its project envs, prompts, hooks,
`config.env` and any project-only scripts. An overlay can keep old script paths working with a shim per
name that sets `PDO_CONFIG_DIRS` (and, if it wants the old default, `PDO_PROJECT`) and `exec`s the engine's
script, so prompts, briefs and memories that name the old paths still work.

## Lifecycle end state

A command agent runs until its PR is labelled `ready for QC`, then idles. After QC it wraps the PR up:
fixes, final push and comment. Merging stays manual.

## Borrowed ideas

- An atomic claim that rechecks the issue live, self-heals a stale card and sets the claim marker and
  the board status.
- A stop-guard hook that blocks "done" while the branch has no PR, or a PR that is neither `ready for QC`
  nor merged (fails open; gives up after 3 blocks).
- Lean dispatch briefs with pre-digested context.
- Board helpers that pass an explicit `--limit` and fail when the result count equals it.
