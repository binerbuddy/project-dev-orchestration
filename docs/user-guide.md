# Running the dev team: user guide

The human's guide to an agent team run by project-dev-orchestration. You talk to one session, the
**CEO**; it starts each project's Repo Manager, which runs that project's team. The same guide, illustrated:
[pdo User Guide](https://claude.ai/artifact/VRfq3L15X4LTrgKwGHiCZM). Examples use a made-up project, `acme`, whose main repo is
`widget`.

## The 30-second version

0. First time on this machine: install the plugin, open your agent in the repo and run `/project-setup repo+team`.
   It installs the engine (`pdo`) from the plugin and registers the repo.
1. Open an agent session in herdr, anywhere, named CEO (`claude -n CEO`, workspace "CEO").
2. Type: `/ceo fire up acme`
3. It checks every project, starts anything of acme's team that isn't running (intake, QC, the
   orchestrator, and any extras your `TEAM_UP_HOOK` adds), then gives you one "waiting on you" list.

Use the same command after `/clear`, or in a brand-new session, to get the CEO back up to speed.
(With the Claude Code plugin the skill shows as `/pdo:ceo`.) The CEO runs the teams; the **System
Manager** (`/project-system-manager`, workspace "System Manager") changes and repairs the system
itself, and takes the CEO's hand-offs.

## Who's who

Each manager has one herdr workspace, its **home**, and every agent it runs is a tab in it, labelled
with the agent's name: the project's home is labelled `acme`, with its lead, `Repo Manager (acme)`, as
tab 1, then the orchestrator, the QC tabs and one tab per command agent. To stop a whole team, keeping
every agent resumable: `pdo shutdown --project acme` (a dry run), then add `--apply`; `--all` stops
every project's team and intake, never the CEO, the System Manager or your own sessions. A self-managed repo's home is labelled with the repo's name
(`dnd3yond`), with its `Repo Manager (dnd3yond)` as tab 1. The CEO, System Manager and intake have
workspaces of their own. herdr's sidebar shows every tab's agent, and a home with a question in any tab
shows as blocked.

| Agent | herdr tab (workspace) | What it does | You talk to it when… |
|---|---|---|---|
| **CEO** | CEO | Runs the teams: starts and pauses them on your direction, one "waiting on you" list across projects, brokers between projects. | Always first: tell it what to work on. |
| **System Manager** | System Manager | Builds and maintains the system itself; fixes the machinery. Takes change requests from the CEO. | Something's broken, or you want to change how the system works. |
| **Repo Manager** | Repo Manager (acme), tab 1 of `acme` | The project's lead: starts and stops its orchestrator, QC and QC Agent, pauses and resumes work, "work #N now", QC requests. Opened by `pdo start-manager`; the CEO asks it to start its team. | You want something done in this project. |
| **Orchestrator** | Orchestrator (acme), a tab in `acme` | Picks issues from the board in priority order, starts command agents, watches them, and closes them out. Runs by itself. | Rarely. Its status reports land in its tab. |
| **Command agents** | `widget-<issue#> <brief>`, a tab in `acme` | Each takes one issue from start to a PR labelled `ready for QC`, asks you its questions directly, then hibernates until QC. | They ask you something (Remote Control and herdr notify you). |
| **Human review** | Human Review (acme), a tab in `acme` | Serves a PR on your local QC ports for your own hands-on QC or UX review (`/project-human-review`), and relays your feedback. Not the QC Agent, which tests PRs by itself first. | You're QC'ing on your own machine. |
| **Design Lead** | Design Lead (acme), a tab in `acme` (optional) | Answers the agents' product and design questions for you, from an intent doc you approved by merging it; escalates the rest. See the [pdo User Guide](https://claude.ai/artifact/VRfq3L15X4LTrgKwGHiCZM). | You review its decision log, or it hands a question back. |
| **Intake** | intake | Turns bug reports and ideas into proper GitHub issues. Other agents queue reports in its inbox. | You have something to file, or the inbox needs a pass. |

## Everyday things to say to the CEO

| Say | What happens |
|---|---|
| `status` | Health, who's working or hibernated, what's waiting on you, queue top, spawn floor, usage. |
| `fire up acme` / `work acme issues` | Starts whatever of acme's team isn't running (safe to repeat), then gives the status. |
| `work acme and beta` | Starts those teams and pauses the others' new work (floor P1). |
| `what's waiting on me` | Questions, UX sign-offs, PRs ready for QC, and the intake inbox, by agent name. |
| `pause acme` / `resume acme` | Sets acme's spawn floor to P1, or back. Running agents keep going. |
| `set the floor to P2` / `clear the floor` | Changes which priorities may start automatically. |
| `work #123 now` | Puts the issue on **Claude Work This**; the orchestrator starts it within about 5 minutes. |
| `QC PR #264` | Has the QC agent serve that PR locally. |
| `show me the screenshots for #374` | Opens that PR's screenshot folder (`pdo shots 374`). |

You can also type into any agent's tab directly, or reach it through Remote Control.

## How work flows

1. **An issue is ranked** by P-level: Claude Work This first, then P1 → P4. Security items and bugs come
   first within a level.
   - **Spawn floor:** nothing below the floor starts, not even CWT.
   - **Urgent bypass:** P1 **and** on Claude Work This starts even when every slot is full.
2. **The orchestrator starts a command agent** in its own tab and worktree, with up to 3 active at a
   time. Agents waiting on you at a UX sign-off, or parked at QC, don't count. New work stops when weekly
   usage reaches 90%, keeping 10% in reserve for you.
3. **The agent explores, plans, builds, gets a review, and opens a PR.** The PR gets the P-label of its
   issue. If the issue turns out to be already fixed, it says so, labels it `likely-fixed`, and stops.
4. **It labels the PR `ready for QC`** and posts a QC checklist, with test data when needed (published
   with `qc-fixture-push`) and how to give feedback and pass. About 5 minutes later the agent **hibernates**: its
   tab closes, its memory is freed, and its session is saved.
5. **You (or a remote reviewer) QC it.** Feedback wakes the same agent with its full context; it fixes,
   pushes and re-labels.
6. **On a QC pass, the agent wraps the PR up.** You merge it by hand. Finished agents close on their own.

**Big features** go design → build: a design agent writes the design doc and asks you the key decisions,
then the orchestrator starts a build agent that works through every phase. You review the
finished PR, never design docs. UX questions on the way go to the Design Lead or the Product/UX lead.

## QC

**On your machine:** in the **Human Review (acme)** tab, run `/project-human-review <PR#>`. It serves the PR from
the shared QC worktree through your project's `QC_HOOK`. Type your findings in plain words; they go to the
PR's agent and get posted on the PR. Say `pass` when it's good.

**From a browser:** a reviewer submits a PR review with **Request changes**. The watcher hands it to the
PR's agent, which replies on the PR. To pass, add the `Ready for Merge` label (and remove
`ready for QC` / `QC complete - ready to review`): the watcher sees the label and the agent wraps up (once per
pass: after agent QC already passed it, nobody is prompted again). GitHub won't let a PR's author request
changes on their own PR, so as the author give feedback in the agent's session or through `/project-human-review`.

**Agent QC** (when the project env sets `AGENT_QC_PORTS`): `team-up` also starts the **QC Agent (acme)**
tab (`pdo start-agent-qc`). It takes `ready for QC` PRs one at a time, highest priority first, and tests them
on its own ports and database clone: the checklist, the touched areas and their neighbours in a browser, the API
directly, and two users at once. A fail posts "Agent QC findings (round N)" and resumes the PR's agent; two failed
rounds add `QC escalated` for you. A pass posts a short UX call by the visible-change rule: `QC complete - ready to
review` means your UX review is next, `Ready for Merge` + `UX testing skipped` means no visible change. Add
`needs UX review` to an issue or PR to force the review. `pdo agent-qc queue` lists what it will take next.

**Your project's extras:** comment commands, a hosted preview service or other conventions of your own go in
the repo profile's "Project extras" section. A `WATCH_EVENT_HOOK` in the project env can turn them into
watcher events (see [design.md](design.md#hooks)).

**A repo with no UI** (an engine, a library): the checklist names fixture inputs and their expected outputs, with
the command that checks each; you QC by running them or by reading the evidence the agent put in the PR.

## Questions and gates

A question or gate stays live in the agent's tab for an hour (`QUESTION_GRACE_MIN`, default 60). After that
the agent is paused and its slot freed; your answer resumes it first. While it waits, the agent keeps going
on whatever every option would keep, in separate commits, and stops only when it is truly blocked.

`pdo questions` lists every waiting question across projects, and the CEO relays it. Each entry shows the
project and repo, the issue link, what the other link points to (a PR, a comment, a doc), how long it has
waited, whether it is live or paused, each question in full with its options and one recommended option, and
the command that answers it. With several questions that command comes prefilled with the recommendations,
such as `--note "Q1=1; Q2=?"`: replace each `?` with an option number or your own words.

- **On a dashboard** that uses `pdo answer-card`: any card, also a review or an entry of `pdo waits`. A question that is open in a tab is still
  answered there. `pdo answered list` shows who got each answer. It needs `pdo answered timer install` once.
- **A live question:** answer in the agent's tab.
- **A paused question:** `pdo answer <repo> <n> "<text>"`.
- **A gate** (`awaiting-decision`, on the issue and its PR): its comment names what
  is being decided, links what to look at and lists its questions. Clear it with
  `pdo gate clear <repo> <n> --note "Q1=2; Q2=1"`, by a comment on the issue or PR, or in the tab. A label alone (`decision-answered`, `ux-answered`, or removing the waiting label) carries no answer, so the agent asks again. While its agent
  is live, answer in the tab: a `--note` would not reach it, so `gate clear` refuses one. Agents can't open a
  gate without its questions (`gate enter --question`) and a decision brief: a few sentences of context, two or
  more options with what each leads to, a recommendation, and a link to the exact comment or doc section. `gate ask` adds questions, and `--replace` swaps them; `pdo gate brief`
  adds or fixes a brief without re-entering the gate, also on a paused question with no gate or a gate that has
  only its label (fleet's `ux_gates` rows carry it). `pdo questions`
  shows the brief and names what a brief lacks, and flags a paused agent whose saved session is gone
  ("saved session gone"): clearing it can't resume it, so restart that work instead. It also says when a gate
  may be out of date (a manager or lead commented after its last update), with a link to that comment.
  `gate clear --no-resume` closes a gate and leaves its agent paused for good, for one already answered or no longer
  needed. `--if-revision <rev>` (also on `pdo answer`) makes an answer count only if the question is still the one
  you were shown; tools that answer for you should pass it.
- **A desk gate** (`gate enter --desk`, or `pdo gate desk <repo> <n>` on an open one) needs you at the tab,
  approving each step there. It is never paused; `pdo questions` shows "answer at the desk".
- **Pause everything:** `pdo new-work pause` lets no agent start or resume in any project, P1 included, until `pdo
  new-work restore`. Running agents go on, and no limit is changed. `pdo fleet` says so in its first lines.
- **Stop one agent:** `pdo agent list`, then `pdo agent stop <repo> <n> --project <p>`. Its session and uncommitted work
  stay, and it stays stopped until `pdo agent start <repo> <n> --project <p>`.
- **Answers from a phone** (through a dashboard that offers it) are taken only for a question marked `--answer phone`,
  by the agent when it asks or by a lead with `pdo gate where <repo> <n> --answer phone|desk`. Everything else is for the
  desk, which includes any answer that leads to a merge, a release, a deletion, spending money, or a change to
  credentials, permissions, or the network. The agent is told that the answer came from your phone and approves none of those.

## Filing bugs and ideas

- **Yourself:** in the **intake** workspace, type `/project-intake <what you saw or want>`. It checks for
  duplicates, drafts, and files after one OK from you.
- **Agents** queue reports with `intake-submit`. Run `/project-intake inbox` in the intake workspace to
  triage the queue in one batch. Nothing else starts the triage: a bare `/project-intake` (including the
  one `team-up` launches) only reports how many are waiting.

## Labels you'll see

| Label | Meaning |
|---|---|
| `P1-urgent` … `P4-low` | Priority, on issues and PRs. A PR never gets downgraded. |
| `Security` | Ranks first within its P-level. |
| `ready for QC` | Waiting for QC (the QC Agent first, where it runs). |
| `QC complete - ready to review` | Agent QC passed; your UX review is next. |
| `Ready for Merge` / `UX testing skipped` | All QC done; awaiting code review and merge (UX skipped: no visible change). |
| `QC escalated` | Agent QC failed twice; you decide. |
| `needs UX review` | Always gets a human UX review. Intake sets it on issues; it's carried onto their PRs. |
| `awaiting-ux-gate` | Retired: only on gates from before December 25, 2026. |
| `awaiting-decision` | On an issue and its PR: the agent is waiting for your design decision. |
| `likely-fixed` | The agent thinks it's already done; you confirm and close. |
| `has-follow-ups` | The PR body lists follow-ups the agent didn't file; `/project-intake follow-ups` lists them to promote. |
| `on-hold` | Parked by you; never started. |
| `needs-triage` | Filed but not yet triaged; not started unless on Claude Work This. |
| `epic-phase` | Part of an epic; worked by the epic's build agent. |
| `route:small` / `route:design` / `route:build` | Which lifecycle the orchestrator uses. |
| `orchestrator-system` | Work on the system itself, for the System Manager. |
| `managed-by:<manager>` | Claimed by that manager's agents (set and removed by the engine). Another manager's label means: ask that manager first. |

Colors: yellow (`fbca04`) is only for labels where a person must act now (`QC complete - ready to review`,
`QC escalated`, `awaiting-ux-gate`, `awaiting-decision`); green (`0e8a16`) is only `Ready for Merge`; gray
is information (`needs UX review`, `needs-triage`, `likely-fixed`, `invalid`); area labels share `bfdadc`.
Each label has one color in every repo.

The P-labels, the CWT status and the QC labels can be renamed per project (`P_LABELS`, `CWT_STATUS`,
`LABEL_QC_READY`, `LABEL_QC_DONE`, `LABEL_MERGE_READY`, `LABEL_UX_SKIPPED`, `LABEL_NEEDS_UX`, `LABEL_QC_ESCALATED`).

## The engine's commands

With `bin/install --bin`, every script runs as `pdo <script>`; from a checkout, as `bin/<script>`. A session you
start yourself (not dispatched) finds the engine through `pdo` on PATH, else through the engine path the repo's
`AGENTS.md` names in "How work flows here" (filled in by `/project-setup`).

| Command | Does |
|---|---|
| `team-up` | start intake, QC and the orchestrator if missing, then `sysreport` |
| `sysreport` | one-call live status (read-only) |
| `queue [--all]` | the ranked queue (and exclusions with reasons) |
| `floor [P1..P4\|clear]` | show or set the spawn floor |
| `merge-plan [--json] [--refresh]` | what to merge next, in order, with each PR's live state and the one-line command for the next safe batch; it never merges, you paste the command |
| `waits [--urgent] [--project P]` | everything that waits on you, in one list: what blocks a team first, then PRs to merge, reading, and the rest |
| `waits pin\|unpin <id>` | you, the CEO, or the System Manager: show a request first |
| `waits add\|edit\|done\|drop` | Repo Managers and leads: put a request to you in that list, change it, or end it |
| `merge-plan set\|export\|passed` | Repo Managers: store the plan, print it to edit, and mark the combined check after a group as passed |
| `loops [rearm]` | every `/loop` session, with those that stopped; `rearm` sends each stopped one its `/loop` command again, once (run it after a restart) |
| `loops pause\|resume "<tab>"` | a loop stopped on purpose: not reported, and not re-armed |
| `fleet --teams` | every open agent with its role and loop: the list for a shutdown or all-clear message |
| `slots [N [--repo R]\|clear]` | show or set a temporary agent-slot limit; `slots clear --all` undoes them all |
| `spawn <repo> <n> [--dry-run]` | start a command agent for an issue |
| `resume-agent <repo> <n> --prompt …` | prompt an agent, bringing it back if hibernated |
| `hibernate <repo> <n>` | release a parked agent's memory |
| `watch --peek` | the watcher's snapshot, without consuming events |
| `questions [--json]` | every question and gate waiting on you, across projects, with the command to answer each |
| `answer <repo> <n> "<text>"` | answer a paused agent (the orchestrator resumes it first) |
| `answered list` / `answered show <id>` | answers given on a dashboard: who got them, and what was said |
| `gate clear <repo> <n> --note "Q1=..; Q2=.."` / `gate desk <repo> <n>` | clear a gate / mark it as needing you at the tab |
| `start-design-lead` / `design-lead status` | open the project's Design Lead tab / whether it runs, is approved, and answers live |
| `mem-gate status` | the machine-wide memory gate: what is free and reserved (external jobs: `reserve --mb N --agent LABEL --wait S`, then `release --agent LABEL`) |
| `qc start <pr#>` / `qc stop` / `qc status` | local QC servers |
| `qc-fixture-push <pr#> <file>` | publish QC test data |
| `inbox list` | intake reports with what was decided on each, and what the pickup waits for |
| `inbox limit [<n>\|off]` | how many more decided reports the intake agent may be given; one until you set it |
| `intake-submit [--checked <#n\|none>] "<ws>" "<report>"` | queue a defect report for intake (only what clears the reporting bar) |
| `file-issue`, `claim`, `board-status` | board and issue helpers |
| `claim --release <repo> <n> [--unassign]` | take a claim's `managed-by:` label off by hand (finished agents release on their own) |
| `agent-meta keep-open <repo> <n> --reason "…"` | never pause, hibernate, or close out this agent (one session that makes several PRs); it holds a slot until `--off` |
| `pr-agent <pr#>`, `pr-priority`, `shots <pr#>`, `agent-meta backfill` | PR helpers |
| `project-env [KEY]` / `project-env --board` | the current project's resolved settings / the board's ids (live) |
| `with-gh-user --user <login> <cmd>` | run one command (`gh …`, `git push …`) as that GitHub login, without switching the account |
| `install --gh-identities [--check\|--uninstall]` | one gh login per repo owner for every shell and agent (see [Multiple GitHub accounts](#multiple-github-accounts)) |
| `fleet [--json] [--write-advice]` | every project at once, the machine's constraints, allocation advice (read-only by default) |
| `fleet deps add\|list\|done …` | cross-project dependencies (also GitHub's native "blocked by") |
| `fleet note <org/repo#n> "<text>" [--as NAME]` | log a cross-manager agreement as an issue comment |

## CEO (several projects)

When one machine runs several projects, open the CEO first (`claude -n CEO`) and type `/ceo`.
Tell it what matters now ("work acme issues", "fire up acme to intake and work #412", "work
dnd3yond and ti4"): it starts those teams (`pdo team-up`) and pauses the others (`pdo floor P1`). It runs `pdo fleet` and gives you **one** "Waiting on you" list for
every project, ranked by impact (PRs ready to merge, questions, gates, then QC and the intake
inbox), plus the constraint that binds most right now (memory, usage, disk, GitHub calls).

| Say | What happens |
|---|---|
| `status` | The unified list, plus each project's manager, agents, queue and PRs. |
| `which project should get resources?` | It explains the go / slow / hold advice and the trade-off. |
| `apply the advice` | After your yes, `pdo fleet --write-advice`; projects with `FLEET_ADVICE=honour` follow it. |
| `team A needs a change in team B's repo` | It asks B's manager and brings the answer back. |
| `loop` | An hourly check that reports only changes and escalations. |

It never does project work and never stops another project's agents; it asks that project's
manager. Projects opt in to its advice with `FLEET_ADVICE=honour` in their env file, and set
`PORTFOLIO_PRIORITY` (1 = highest), `RESOURCE_PROFILE` (`light`, `medium`, `heavy`), `MANAGER`
(the manager's name, its tab 1 label) and, for self-managed repos, `REPO_MANAGER`. Cross-project
dependencies: `pdo fleet deps add "<org/repo#n>" blocks "<org/repo#m>"`.

## Claims and coordination between managers

When your engine claims an issue it adds a label, `managed-by:<slug>`, and a short comment naming the
agent and its manager. Other managers' engines and people's agents skip issues with someone else's
label, so two teams never work the same issue. The **assignee** is yours: an assigned issue is a
human lock that the engine never touches or starts.

| Env key | Default | Meaning |
|---|---|---|
| `MANAGER_SLUG` | a slug of `MANAGER`, e.g. `orchestrator-acme` | the claim label is `managed-by:<slug>` |
| `CLAIM_ASSIGNS` | `0` | `1` = claim also assigns the gh login (the old lock); keep it only until older claims are relabelled |

- The label comes off when the agent finishes (merged, QC passed and wrapped up, or the issue closed).
  A hibernated agent that is still in progress keeps it. To release one by hand:
  `pdo claim --release <repo> <n>`.
- `pdo fleet` counts each manager's claims and flags **stale claims**: a label whose agent is gone.
- `pdo fleet deps add A blocks B` also sets GitHub's "blocked by" on B, and the queue holds B
  (`blocked-by:<ref>`) until A closes. `deps done` removes it.
- Agreements between managers (who goes first, a hand-off, who owns what) are logged on every issue
  involved with `pdo fleet note`, so a collaborator's agent sees them too.

## Multiple GitHub accounts

If you work a work org and your own repos from one machine, with agents in both, don't let anything
run `gh auth switch`: gh has one active account for the whole machine, so a switch breaks every
other session. Instead, list which login works which owner and install the gh identities shim:

```
$EDITOR ~/.config/project-dev-orchestration/gh-identities
#   acme-corp  alice-work  alice@acme-corp.example  Alice Example
#   alice      alice       alice@example.com
#   default    alice
pdo install --gh-identities
# add the printed `export PATH=...shims:$PATH` line to your shell profile, open a new shell
pdo install --gh-identities --check
```

From then on every `gh` call, from you or any agent, runs as the login that owns the repo it
touches, and git pushes and commits in a repo use that owner's login and email. The shim refuses
`gh auth switch` (set `PDO_GH_ALLOW_SWITCH=1` when you really mean it, such as adding an account).
A project's `GH_USER` pin still wins for the agents the engine launches. `sysreport` shows a
`gh identities:` line (shim active or not, and the owners). Details: the README's "Multiple
GitHub accounts"; undo with `pdo install --gh-identities --uninstall`.

## When something looks wrong

- Ask the CEO: `status`, then describe what you see. If the engine itself misbehaves, tell the System Manager.
- If an agent shows "blocked", it's waiting on you: open its tab, or use Remote Control.
- A standing agent that stopped (a login or API auth error as its latest reply, or no tick for its interval
  plus an hour) is listed first in `status` and `pdo fleet` as `loop down: <name>: <reason>`, with the fix.
- A project whose queue can't be read shows the reason (its last error or a timeout).
- If an agent was closed by accident, resuming it is safe; ask the project's Repo Manager to bring #N back.
- Design: [design.md](design.md). Traps already found: [lessons-learned.md](lessons-learned.md).
