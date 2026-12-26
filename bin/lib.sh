# shellcheck shell=bash
# Shared helpers for the project-dev-orchestration engine scripts (bin/*).
#
# Config contract (see docs/design.md, "Configuration"):
#   PDO_CONFIG_DIRS  colon-separated config dirs, first match wins
#                    (default ${XDG_CONFIG_HOME:-~/.config}/project-dev-orchestration).
#                    Each may hold projects/<name>.env, prompts/ and hooks/.
#   PDO_STATE_DIR    runtime state (default ${XDG_STATE_HOME:-~/.local/state}/project-dev-orchestration)
#   PDO_INBOX        intake inbox (default $PDO_STATE_DIR/intake-inbox; INTAKE_INBOX is still honoured)
#   PDO_PROJECT      project to use when --project is omitted (before cwd detection)
#   PDO_SKILL_PREFIX the slash prefix for skill names (default "/pdo:", the
#                    Claude Code plugin namespace; set "/" when the skills are linked bare, e.g. by
#                    `bin/install --claude --link`, or for Codex/Grok skill dirs)
# Each config dir may also hold config.env: install-wide defaults, sourced when lib.sh loads (the
# first config dir wins). Write `: "${KEY:=value}"` there so a real environment variable still wins;
# a project env sourced later overrides plain assignments.
#
# A script loads its project like this (top level, so the env file's `declare -A` stays global):
#   pdo_resolve_project "$PROJECT"                      # --project value, may be empty
#   HERE="$PDO_ENV_DIR" source "$PDO_ENV_FILE"; pdo_finalize
# While the env file is sourced, $HERE is the config dir that holds it, so an env file can say
# BRIEF_TEMPLATE="$HERE/prompts/x.md". Relative hook and template paths resolve against that dir too.

PDO_HOME="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
export PDO_HOME
# shellcheck source=gh-pin.sh
source "$PDO_HOME/bin/gh-pin.sh"

pdo_die() { echo "${PDO_SCRIPT:-$(basename "$0")}: $*" >&2; exit 1; }

# pdo_config_dirs: one config dir per line, in priority order
pdo_config_dirs() {
  local dirs="${PDO_CONFIG_DIRS:-${XDG_CONFIG_HOME:-$HOME/.config}/project-dev-orchestration}" d
  local IFS=:
  for d in $dirs; do [[ -n "$d" ]] && printf '%s\n' "$d"; done
}

# install-wide config.env files: sourced last-dir-first, so the first config dir wins
_pdo_load_globals() {
  local d i dirs=()
  mapfile -t dirs < <(pdo_config_dirs)
  for (( i=${#dirs[@]}-1; i>=0; i-- )); do
    d="${dirs[$i]}"
    # shellcheck source=/dev/null
    [[ -f "$d/config.env" ]] && HERE="$d" source "$d/config.env"
  done
  return 0
}
_pdo_load_globals
: "${PDO_SKILL_PREFIX:=/pdo:}"
export PDO_SKILL_PREFIX

pdo_state_dir() { printf '%s' "${PDO_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/project-dev-orchestration}"; }
pdo_inbox() { printf '%s' "${PDO_INBOX:-${INTAKE_INBOX:-$(pdo_state_dir)/intake-inbox}}"; }

# pdo_project_files: "<name><TAB><env file>" for every project, first config dir wins per name
pdo_project_files() {
  local d f n seen=" "
  while IFS= read -r d; do
    for f in "$d"/projects/*.env; do
      [[ -f "$f" ]] || continue
      n="$(basename "$f" .env)"
      [[ "$seen" == *" $n "* ]] && continue
      seen+="$n "
      printf '%s\t%s\n' "$n" "$f"
    done
  done < <(pdo_config_dirs)
}

pdo_known_projects() { pdo_project_files | cut -f1 | paste -sd' '; }

# pdo_env_file <name>: the env file that defines a project (first config dir wins)
pdo_env_file() { pdo_project_files | awk -F'\t' -v n="$1" '$1 == n && !f {print $2; f = 1}'; }

# pdo_repo_roots_of <env file>: the REPO_ROOT values it declares, one per line
pdo_repo_roots_of() {
  (
    HERE="$(cd "$(dirname "$1")/.." && pwd)"
    # shellcheck source=/dev/null
    source "$1" >/dev/null 2>&1 || exit 0
    declare -p REPO_ROOT >/dev/null 2>&1 || exit 0
    for r in "${REPO_ROOT[@]}"; do printf '%s\n' "$r"; done
  )
}

_pdo_common_dir() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }

# pdo_detect_project [dir]: the project whose REPO_ROOT holds <dir>'s repo (matched on the git
# common dir, so any worktree of a bare root matches), else whose root contains <dir>.
pdo_detect_project() {
  local dir="${1:-$PWD}" want name file root common abs
  want="$(_pdo_common_dir "$dir" || true)"
  abs="$(cd "$dir" 2>/dev/null && pwd -P || printf '%s' "$dir")"
  while IFS=$'\t' read -r name file; do
    while IFS= read -r root; do
      [[ -n "$root" ]] || continue
      if [[ -n "$want" ]]; then
        common="$(_pdo_common_dir "$root" || true)"
        if [[ -n "$common" && "$common" == "$want" ]]; then printf '%s' "$name"; return 0; fi
      fi
      root="$(cd "$root" 2>/dev/null && pwd -P || printf '%s' "$root")"
      if [[ "$abs" == "$root" || "$abs" == "$root"/* ]]; then printf '%s' "$name"; return 0; fi
    done < <(pdo_repo_roots_of "$file")
  done < <(pdo_project_files)
  return 1
}

# pdo_resolve_project <name or empty>: sets PROJECT, PDO_ENV_FILE and PDO_ENV_DIR.
# Order: the argument (--project), then $PDO_PROJECT, then cwd detection. Never a built-in default.
pdo_resolve_project() {
  local name="${1:-${PDO_PROJECT:-}}"
  if [[ -z "$name" ]]; then
    name="$(pdo_detect_project "$PWD" || true)"
    [[ -n "$name" ]] || pdo_die "no project matches $PWD; pass --project <name>. Known projects: $(pdo_known_projects || true) (config dirs: $(pdo_config_dirs | paste -sd:))"
  fi
  PDO_ENV_FILE="$(pdo_env_file "$name")"
  [[ -n "$PDO_ENV_FILE" ]] || pdo_die "unknown project '$name'. Known projects: $(pdo_known_projects || true) (config dirs: $(pdo_config_dirs | paste -sd:))"
  PROJECT="$name"
  PDO_ENV_DIR="$(cd "$(dirname "$PDO_ENV_FILE")/.." && pwd)"
  export PDO_ENV_FILE PDO_ENV_DIR
}

# _pdo_abs <path>: a relative path resolved against the config dir that defined the env
_pdo_abs() {
  case "$1" in
    "") ;;
    /*) printf '%s' "$1" ;;
    "~/"*) printf '%s' "$HOME/${1#\~/}" ;;
    *) printf '%s' "$PDO_ENV_DIR/$1" ;;
  esac
}

# pdo_find_prompt <file>: first config dir holding prompts/<file>, else the engine's copy
pdo_find_prompt() {
  local d
  while IFS= read -r d; do
    [[ -f "$d/prompts/$1" ]] && { printf '%s' "$d/prompts/$1"; return 0; }
  done < <(pdo_config_dirs)
  printf '%s' "$PDO_HOME/prompts/$1"
}

# pdo_finalize: after sourcing the env file, fill defaults, resolve paths, and export what hooks need
pdo_finalize() {
  PDO_STATE_DIR="$(pdo_state_dir)"
  PDO_INBOX="$(pdo_inbox)"
  PDO_PROJECT="$PROJECT"
  export PDO_STATE_DIR PDO_INBOX PDO_PROJECT
  local k
  for k in IDENTITY_HOOK TEAM_UP_HOOK SYSREPORT_HOOK QC_HOOK WATCH_EVENT_HOOK NOTIFY_CMD BRIEF_TEMPLATE CONTROL_DIR AGENT_QC_NOTES AGENT_QC_REVIEW_HOOK DESIGN_LEAD_NOTES LANE_HOOK ORCHESTRATOR_NOTES; do
    [[ -n "${!k:-}" ]] && printf -v "$k" '%s' "$(_pdo_abs "${!k}")"
  done
  BRIEF_TEMPLATE="${BRIEF_TEMPLATE:-$(pdo_find_prompt dispatch-brief.md)}"
  # TEAM_KIND: full (queue, orchestrator, QC, command agents) or special (one lead, its issues and a
  # STATUS_FILE in its one repo; queue, watch, spawn, team-up and fleet advice skip it); epic is a special
  # team that leads one cross-repo epic (EPIC_ISSUE) until it ships, then disbands (pdo epic disband)
  TEAM_KIND="${TEAM_KIND:-full}"
  case "$TEAM_KIND" in
    full) ;;
    special|epic)
      declare -p REPO_ROOT >/dev/null 2>&1 && [[ ${#REPO_ROOT[@]} -eq 1 ]] \
        || pdo_die "project '$PROJECT' is a special team (TEAM_KIND=$TEAM_KIND): REPO_ROOT must name exactly one repo"
      [[ -n "${PRIMARY_REPO:-}" ]] || PRIMARY_REPO="${!REPO_ROOT[*]}"
      # its lead works in the repo, not the config dir
      [[ -n "${CONTROL_DIR:-}" ]] || CONTROL_DIR="${REPO_ROOT[$PRIMARY_REPO]:-}" ;;
    category)
      # a category lead: one cross-project lead (e.g. Security, Product/UX) running the Design Lead loop
      # from its home repo, where its intent doc and decision log live; routed to by routing.json
      declare -p REPO_ROOT >/dev/null 2>&1 && [[ ${#REPO_ROOT[@]} -eq 1 ]] \
        || pdo_die "project '$PROJECT' is a category lead (TEAM_KIND=category): REPO_ROOT must name exactly one repo (its home)"
      [[ -n "${PRIMARY_REPO:-}" ]] || PRIMARY_REPO="${!REPO_ROOT[*]}"
      DESIGN_LEAD=1
      DESIGN_LEAD_NAME="${DESIGN_LEAD_NAME:-${MANAGER:-${TEAM_HOME:-$PROJECT} Lead}}"
      [[ -n "${CONTROL_DIR:-}" ]] || CONTROL_DIR="${REPO_ROOT[$PRIMARY_REPO]:-}" ;;
    *) pdo_die "project '$PROJECT': TEAM_KIND must be full, special, category or epic (got '$TEAM_KIND')" ;;
  esac
  CONTROL_DIR="${CONTROL_DIR:-$PDO_ENV_DIR}"   # where the standing agents (orchestrator, QC, intake) run
  AGENT_CLI="${AGENT_CLI:-claude}"
  DEFAULT_MODEL="${DEFAULT_MODEL:-opus}"
  # the standing polling loops (Orchestrator, QC Agent); every other role stays on DEFAULT_MODEL
  LOOP_MODEL="${LOOP_MODEL:-claude-sonnet-5-5}"
  # command agents (spawn, resume-agent) start without Remote Control: their questions go through the leads;
  # 1 turns it back on. The standing tabs keep it unless PDO_REMOTE_CONTROL=0.
  COMMAND_AGENT_REMOTE_CONTROL="${COMMAND_AGENT_REMOTE_CONTROL:-0}"
  PRIMARY_REPO="${PRIMARY_REPO:-}"
  GH_USER="${GH_USER:-}"
  pdo_pin_project_gh
  FIXTURE_EXT="${FIXTURE_EXT:-}"
  FIXTURE_BRANCH="${FIXTURE_BRANCH:-qc-fixtures}"
  FIXTURE_RELEASE="${FIXTURE_RELEASE-qc-fixtures-assets}"  # set but empty: no release-asset download links
  QC_WORKTREE="${QC_WORKTREE:-qc}"
  pdo_fill_worktree_parents
  BRANCH_PREFIX="${BRANCH_PREFIX:-bug=fix default=feat}"   # spawn's small-route branch prefix: issue type, then labels
  QC_REPO="${QC_REPO:-$PRIMARY_REPO}"
  QC_PORTS="${QC_PORTS:-}"
  QC_PORTS_SHARED="${QC_PORTS_SHARED:-0}"   # 1 = QC_PORTS are the human's dev ports on purpose: qc may stop any listener there
  # agent QC (the standing "QC Agent (<project>)" workspace): off unless AGENT_QC_PORTS is set
  AGENT_QC_PORTS="${AGENT_QC_PORTS:-}"            # its reserved ports (e.g. "3200 4400"); hibernation never stops them
  AGENT_QC_REPOS="${AGENT_QC_REPOS:-$QC_REPO}"    # repos whose 'ready for QC' PRs it takes (space-separated)
  AGENT_QC_WORKTREE="${AGENT_QC_WORKTREE:-qc-agent}"  # its own worktree under each repo root
  AGENT_QC_MAX_ROUNDS="${AGENT_QC_MAX_ROUNDS:-2}" # failed rounds before 'QC escalated'
  AGENT_QC_NOTES="${AGENT_QC_NOTES:-}"            # optional: the project's agent-QC know-how (a markdown file)
  pdo_fill_agent_qc_notes                         # AGENT_QC_NOTES_BY_REPO[<repo>]: a repo's own notes (absolute paths)
  AGENT_QC_REVIEW_HOOK="${AGENT_QC_REVIEW_HOOK:-}" # optional: run by `agent-qc verdict … pass-ux` with <repo> <pr#> (e.g. request a hosted preview)
  WATCH_EVENT_HOOK="${WATCH_EVENT_HOOK:-}"   # optional: bin/watch runs it each snapshot for project-specific events
  WATCH_EVENT_HOOK_TIMEOUT="${WATCH_EVENT_HOOK_TIMEOUT:-120}"  # seconds before the watcher gives up on it
  # BASE_LANE[<repo>:<branch>]=<bucket repo>: a long-lived branch issues target with a `base:<branch>` label;
  # its PRs and agents count against <bucket repo>'s PR cap and slots. LANE_HOOK runs (in the background)
  # with <repo> <branch> <sha> when a lane's head moves; `pdo lane-merge` merges only into a lane.
  if ! declare -p BASE_LANE >/dev/null 2>&1; then declare -gA BASE_LANE=()
  elif [[ "$(declare -p BASE_LANE)" != "declare -A"* ]]; then
    pdo_die "BASE_LANE must be a map: declare -A BASE_LANE=([<repo>:<branch>]=\"<bucket repo>\")"
  fi
  LANE_HOOK="${LANE_HOOK:-}"
  ORCHESTRATOR_NOTES="${ORCHESTRATOR_NOTES:-}"   # optional: the project's standing instructions for its orchestrator (markdown)
  CONFLICT_RESOLUTION="${CONFLICT_RESOLUTION:-rebase}"   # rebase (force-with-lease) | merge (merge the base in; never force-push)
  NOTIFY_CMD="${NOTIFY_CMD:-}"   # optional: run with <title> <body> [<url>] when an agent pauses for the human or enters a gate
  SYSTEM_MANAGER_WORKSPACE="${SYSTEM_MANAGER_WORKSPACE:-System Manager}"
  ORCHESTRATE_SKILL="${ORCHESTRATE_SKILL:-${PDO_SKILL_PREFIX}project-orchestrate}"
  REPO_MANAGER_SKILL="${REPO_MANAGER_SKILL:-${PDO_SKILL_PREFIX}project-repo-manager}"
  QC_SKILL="${QC_SKILL:-${PDO_SKILL_PREFIX}project-human-review}"
  INTAKE_SKILL="${INTAKE_SKILL:-${PDO_SKILL_PREFIX}project-intake}"
  AGENT_QC_SKILL="${AGENT_QC_SKILL:-${PDO_SKILL_PREFIX}project-agent-qc}"
  DESIGN_LEAD_SKILL="${DESIGN_LEAD_SKILL:-${PDO_SKILL_PREFIX}project-design-lead}"
  # Design Lead (bin/start-design-lead, bin/design-lead): DESIGN_LEAD=1 gives the project one standing
  # tab that answers its agents' product and design questions for the human (asked by peer message),
  # from an intent doc the human approved
  DESIGN_LEAD="${DESIGN_LEAD:-0}"
  DESIGN_LEAD_NAME="${DESIGN_LEAD_NAME:-Design Lead ($PROJECT)}"
  DESIGN_LEAD_REPOS="${DESIGN_LEAD_REPOS:-}"          # its scope (default: every repo the project runs)
  DESIGN_LEAD_HOME_REPO="${DESIGN_LEAD_HOME_REPO:-}"  # holds its worktree, intent doc and log (default: PRIMARY_REPO if in scope, else the first)
  DESIGN_LEAD_MODEL="${DESIGN_LEAD_MODEL:-$DEFAULT_MODEL}"
  DESIGN_LEAD_WORKTREE="${DESIGN_LEAD_WORKTREE:-design-lead}"   # its worktree under the home repo's WORKTREE_PARENT
  DESIGN_LEAD_BRANCH="${DESIGN_LEAD_BRANCH:-docs/design-lead}"
  DESIGN_LEAD_INTENT="${DESIGN_LEAD_INTENT:-docs/intent.md}"   # approved = on the home repo's origin/main
  DESIGN_LEAD_LOG="${DESIGN_LEAD_LOG:-docs/decisions.md}"
  DESIGN_LEAD_NOTES="${DESIGN_LEAD_NOTES:-}"                   # optional: its start brief (a markdown file)
  DESIGN_LEAD_ESCALATE_HOURS="${DESIGN_LEAD_ESCALATE_HOURS:-2}" # held unanswered this long: the human's
  DESIGN_LEAD_LIVE_ANSWER="${DESIGN_LEAD_LIVE_ANSWER:-0}"       # 1 = it may also answer a question menu on screen (`answer --design-lead`)
  # special teams (TEAM_KIND=special): the lead's skill, its memory file, the label for what waits on
  # the human, and how long `team-refresh` waits for the lead's handoff before giving up (no /clear)
  if [[ "$TEAM_KIND" == epic ]]; then SPECIAL_TEAM_SKILL="${SPECIAL_TEAM_SKILL:-${PDO_SKILL_PREFIX}project-epic-lead}"
  else SPECIAL_TEAM_SKILL="${SPECIAL_TEAM_SKILL:-${PDO_SKILL_PREFIX}project-special-team}"; fi
  # epic leads (TEAM_KIND=epic): the epic issue ("<org>/<repo>#<n>", empty until the lead opens it), the label
  # on its issues and PRs, and the repos ("<org>/<repo> ...") it spans
  EPIC_ISSUE="${EPIC_ISSUE:-}"
  EPIC_LABEL="${EPIC_LABEL:-}"
  EPIC_REPOS="${EPIC_REPOS:-}"
  STATUS_FILE="${STATUS_FILE:-STATUS.md}"
  LABEL_NEEDS_HUMAN="${LABEL_NEEDS_HUMAN:-needs-human}"
  TEAM_REFRESH_WAIT_MIN="${TEAM_REFRESH_WAIT_MIN:-30}" TEAM_REFRESH="${TEAM_REFRESH:-1}"
  # the lead project this team reports to (e.g. a category lead such as security-lead): fleet groups them
  TEAM_PARENT="${TEAM_PARENT:-}"
  # board Status and label vocabulary (today's names are the defaults)
  CWT_STATUS="${CWT_STATUS:-Claude Work This}"
  QUEUE_LABEL="${QUEUE_LABEL-queue:work}"   # board-less projects (no PROJECT_NUMBER): the issue label that is the queue
  P_LABELS="${P_LABELS:-P1-urgent P2-high P3-medium P4-low}"   # best first
  LABEL_QC_READY="${LABEL_QC_READY:-ready for QC}"
  LABEL_QC_DONE="${LABEL_QC_DONE:-QC complete - ready to review}"   # agent QC passed, awaiting human UX review
  LABEL_MERGE_READY="${LABEL_MERGE_READY:-Ready for Merge}"         # all QC done, awaiting code review + merge
  LABEL_UX_SKIPPED="${LABEL_UX_SKIPPED:-UX testing skipped}"        # with LABEL_MERGE_READY: agent QC judged no visible change
  LABEL_NEEDS_UX="${LABEL_NEEDS_UX:-needs UX review}"               # on an issue or PR: always route through UX review
  LABEL_QC_ESCALATED="${LABEL_QC_ESCALATED:-QC escalated}"          # agent QC failed AGENT_QC_MAX_ROUNDS times
  CARRY_LABELS="${CARRY_LABELS:-client-requested}"   # separate with commas when a name has spaces
  SCREENSHOT_DIR="${SCREENSHOT_DIR:-.omc/qa}"
  # fleet (bin/fleet): who manages this project, its rank and resource weight across projects
  if [[ -z "${MANAGER+x}" ]]; then
    if [[ -n "${PROJECT_NUMBER:-}" ]]; then MANAGER="Orchestrator ($PROJECT)"; else MANAGER=""; fi
  fi
  # herdr layout: tabs = one workspace per manager (its home: the project's name, or a self-managed
  # repo's), one tab per agent labelled with its name; workspaces = one workspace per agent (pre-0.12)
  AGENT_LAYOUT="${AGENT_LAYOUT:-tabs}"
  ORCHESTRATOR_NO_REAP="${ORCHESTRATOR_NO_REAP:-1}"
  AGENT_ENV="${AGENT_ENV:-}"                      # NAME=VALUE words added to every launched agent's env
  # shared node_modules (bin/deps-link): one npm ci per lockfile, linked into every worktree
  DEPS_CACHE_DIR="${DEPS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/pdo/node_modules}"
  DEPS_CACHE_DAYS="${DEPS_CACHE_DAYS:-14}"         # an unlinked entry older than this is pruned
  TEAM_HOME="${TEAM_HOME:-}"                      # override the standing agents' home (pdo_team_home)
  export AGENT_LAYOUT
  # coordination: the claim label (managed-by:<slug>) and whether claim also self-assigns
  MANAGER_SLUG="$(pdo_slug "${MANAGER_SLUG:-${MANAGER:-$PROJECT}}")"
  MANAGER_SLUG="${MANAGER_SLUG:0:39}"             # GitHub label names stop at 50 characters
  CLAIM_ASSIGNS="${CLAIM_ASSIGNS:-0}"             # 1 = claim also assigns the gh login (legacy lock)
  PORTFOLIO_PRIORITY="${PORTFOLIO_PRIORITY:-3}"   # 1 = highest
  RESOURCE_PROFILE="${RESOURCE_PROFILE:-medium}"  # light | medium | heavy (bin/fleet has the weights)
  AGENT_MB="${AGENT_MB:-}"                        # override the profile's MB per active agent
  # AGENT_MB_BY_REPO[<repo>]: MB per agent of one repo (a project whose repos differ, e.g. one runs a
  # full app stack and the others don't); fleet's estimate and bin/mem-gate use it before AGENT_MB
  AGENT_USAGE_WEIGHT="${AGENT_USAGE_WEIGHT:-}"    # override the profile's usage weight
  FLEET_ADVICE="${FLEET_ADVICE:-ignore}"          # honour | ignore (fleet-advice.json in queue/watch)
  # slots per repo (bin/watch): MAX_ACTIVE_BY_REPO[<repo>], else MAX_ACTIVE_PER_REPO, else none (the
  # project's MAX_ACTIVE only). With per-repo caps an unset MAX_ACTIVE means no project-wide cap.
  MAX_ACTIVE_PER_REPO="${MAX_ACTIVE_PER_REPO:-}"
  # machine-wide spawn gate (bin/mem-gate): refuse a spawn or relaunch that would leave less than this
  # much MemAvailable once the new agent's RESOURCE_PROFILE MB (and recent spawns' MB) are counted
  SPAWN_MEM_FLOOR_MB="${SPAWN_MEM_FLOOR_MB:-3072}"
  SPAWN_MEM_RESERVE_MIN="${SPAWN_MEM_RESERVE_MIN:-10}"   # how long a spawn's MB stays reserved while it grows
  pdo_apply_slots
  export ORG PRIMARY_REPO
}

# pdo_apply_slots: lay the project's temporary slot limits (bin/slots, "<repo>=<n>" lines, "*" = the
# project) over MAX_ACTIVE and MAX_ACTIVE_BY_REPO, so every reader of the config sees them
pdo_apply_slots() {
  local f="$PDO_STATE_DIR/$PROJECT-slots" k v
  [[ -s "$f" ]] || return 0
  while IFS='=' read -r k v; do
    [[ -n "$k" && "$v" =~ ^[0-9]+$ ]] || continue
    if [[ "$k" == '*' ]]; then MAX_ACTIVE="$v"
    else
      declare -p MAX_ACTIVE_BY_REPO >/dev/null 2>&1 || declare -gA MAX_ACTIVE_BY_REPO=()
      MAX_ACTIVE_BY_REPO["$k"]="$v"
    fi
  done <"$f"
}

# pdo_require_full_team: refuse to run for a special team (TEAM_KIND=special) or a category lead
# (TEAM_KIND=category), which have no queue, orchestrator, QC or command agents: a special team's lead
# works from its issues (pdo start-manager), a category lead runs the Design Lead loop (pdo start-design-lead)
pdo_require_full_team() {
  [[ "${TEAM_KIND:-full}" == full ]] && return 0
  if [[ "$TEAM_KIND" == epic ]]; then
    echo "${PDO_SCRIPT:-$(basename "$0")}: $PROJECT is an epic lead (TEAM_KIND=epic): no queue, orchestrator, QC or command agents; its lead (${MANAGER:-MANAGER unset}) asks each repo's Repo Manager for repo work (pdo start-manager --project $PROJECT)" >&2
    exit 3
  fi
  if [[ "$TEAM_KIND" == category ]]; then
    echo "${PDO_SCRIPT:-$(basename "$0")}: $PROJECT is a category lead (TEAM_KIND=category): no queue, orchestrator, QC or command agents; start its lead with pdo start-design-lead --project $PROJECT" >&2
    exit 3
  fi
  echo "${PDO_SCRIPT:-$(basename "$0")}: $PROJECT is a special team (TEAM_KIND=special): no queue, orchestrator, QC or command agents; its lead (${MANAGER:-MANAGER unset}) works from its issues (pdo start-manager --project $PROJECT)" >&2
  exit 3
}

# pdo_home_of <repo>: the herdr workspace (its manager's "home") that holds a command agent for
# <repo>: the repo's own name when it is self-managed (SELF_MANAGED_REPOS), else the project's name
pdo_home_of() {
  local r
  for r in ${SELF_MANAGED_REPOS[@]+"${SELF_MANAGED_REPOS[@]}"}; do
    [[ "$r" == "$1" ]] && { printf '%s' "$1"; return; }
  done
  printf '%s' "$PROJECT"
}

# pdo_team_home: the home of the project's standing agents (orchestrator, QC, QC Agent): TEAM_HOME if
# set; the project's name while any repo is orchestrated; else (every repo self-managed) the primary
# repo's home, so its QC tabs sit next to its Repo Manager
pdo_team_home() {
  [[ -n "$TEAM_HOME" ]] && { printf '%s' "$TEAM_HOME"; return; }
  local r self
  for r in "${!REPO_ROOT[@]}"; do
    self="$(pdo_home_of "$r")"
    [[ "$self" == "$PROJECT" ]] && { printf '%s' "$PROJECT"; return; }
  done
  pdo_home_of "${PRIMARY_REPO:-$(printf '%s\n' "${!REPO_ROOT[@]}" | sort | head -1)}"
}

# pdo_home_manager <home>: who must be tab 1 of <home>: REPO_MANAGER[<home>] for a self-managed
# repo's home, else MANAGER for the team's home (empty: no rule)
pdo_home_manager() {
  if declare -p REPO_MANAGER >/dev/null 2>&1 && [[ -n "${REPO_MANAGER[$1]:-}" && "$(pdo_home_of "$1")" == "$1" ]]; then
    printf '%s' "${REPO_MANAGER[$1]}"; return
  fi
  [[ "$1" == "$(pdo_team_home)" ]] && printf '%s' "${MANAGER:-}"
  return 0
}

# pdo_new_work_held: succeeds and prints who holds it while `pdo new-work pause` is on. It doesn't rely on bin/mem-gate, whose own
# failure lets a start go on. A pause that can't be read holds too, for whatever reason.
pdo_new_work_held() {
  local by
  by="$(python3 -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config
h = pdo_config.new_work_paused(); print("held:" + h["by"] if h else "free")' "$PDO_HOME/bin" 2>/dev/null)" || by="held:unknown (it can't be read)"
  [[ "$by" != free ]] || return 1
  printf '%s\n' "${by#held:}"
}

# pdo_start_held <project>: succeeds and prints why no agent may start for this project now: `pdo new-work pause`, or its team is shut down
# (`pdo team down`). What can't be read holds too.
pdo_start_held() {
  local by why
  if by="$(pdo_new_work_held)"; then echo "all new work is paused (by $by; \`pdo new-work restore\` ends it)"; return 0; fi
  if why="$(python3 -B "$PDO_HOME/bin/pdo_team.py" held "$1" 2>/dev/null)"; then return 1; fi
  echo "${why:-it cannot be read whether its team is shut down}"
}

# pdo_place <home> <name> <cwd>: open a herdr place for agent <name> (a tab in <home>, or its own
# workspace under AGENT_LAYOUT=workspaces); sets PLACE_WS, PLACE_TAB and PLACE_PANE. A missing home
# is only ever created by its manager (tab 1): anyone else is refused (exit 3) until it runs.
pdo_place() {
  local out mgr
  if [[ -n "$1" && "${AGENT_LAYOUT:-tabs}" == tabs ]]; then
    mgr="$(pdo_home_manager "$1")"
    if [[ -n "$mgr" && "$2" != "$mgr" ]] && ! herdr workspace list 2>/dev/null \
         | jq -e --arg h "$1" '.result.workspaces[] | select(.label == $h)' >/dev/null; then
      echo "no home \"$1\" yet: its tab 1 is \"$mgr\", so start that first ($([[ "$mgr" == "Orchestrator ($PROJECT)" ]] \
        && echo "pdo start-orchestrator" || echo "pdo start-manager")$([[ "$1" != "$(pdo_team_home)" ]] && echo " --repo $1") --project $PROJECT)" >&2
      return 3
    fi
  fi
  out="$(AGENT_LAYOUT="$AGENT_LAYOUT" python3 "$PDO_HOME/bin/pdo_herdr.py" place "$1" "$2" "$3")" || return 1
  PLACE_WS="$(jq -r '.workspace_id // empty' <<<"$out")"
  PLACE_TAB="$(jq -r '.tab_id // empty' <<<"$out")"
  PLACE_PANE="$(jq -r '.pane_id // empty' <<<"$out")"
  [[ -n "$PLACE_PANE" ]]
}

# pdo_find <name>: the agent's slot as JSON (tab label first, then workspace label); exit 1 if none
pdo_find() { python3 "$PDO_HOME/bin/pdo_herdr.py" find "$1"; }

# pdo_agent_name <name>: the herdr agent name for it (a short form past herdr's 32 characters)
pdo_agent_name() { python3 "$PDO_HOME/bin/pdo_herdr.py" agent-name "$1"; }
# pdo_name_agent <pane> <name>: name the pane's agent (herdr forgets names when it restarts; bin/restore-names
# puts them back). A refusal is a warning, never a failure: the agent runs, but can't be addressed by name.
pdo_name_agent() { python3 "$PDO_HOME/bin/pdo_herdr.py" name-agent "$1" "$2" || true; }

# pdo_standing <name> <home>: find a standing agent by name (a tab or an old-layout workspace), or open
# its place: a tab in <home>, or its own workspace when <home> is empty (intake, the CEO). Sets
# STAND_ALIVE (1 = a Claude runs there), STAND_STATUS, STAND_PANE (the agent's pane, or the empty pane
# to launch into) and STAND_WHERE (for messages). A found place without a Claude is reused.
pdo_standing() {
  local slot ws tab
  STAND_ALIVE=0 STAND_STATUS="" STAND_PANE="" STAND_WHERE=""
  slot="$(pdo_find "$1" 2>/dev/null || true)"
  if [[ -n "$slot" ]]; then
    STAND_WHERE="$(jq -r 'if .layout == "tab" then "tab \"\(.name)\" in \"\(.workspace)\"" else "workspace \"\(.name)\"" end' <<<"$slot")"
    if jq -e '.agent.agent == "claude"' >/dev/null <<<"$slot"; then
      STAND_ALIVE=1 STAND_PANE="$(jq -r .pane_id <<<"$slot")" STAND_STATUS="$(jq -r '.agent.agent_status // .status' <<<"$slot")"
      return 0
    fi
    STAND_PANE="$(jq -r '.pane_id // empty' <<<"$slot")"
    if [[ -z "$STAND_PANE" ]]; then
      ws="$(jq -r .workspace_id <<<"$slot")" tab="$(jq -r '.tab_id // empty' <<<"$slot")"
      STAND_PANE="$(herdr pane list --workspace "$ws" | jq -r --arg t "$tab" \
        '[.result.panes[] | select($t == "" or .tab_id == $t) | .pane_id][0] // empty')"
    fi
    [[ -n "$STAND_PANE" ]] && return 0
  fi
  if [[ -n "$2" ]]; then
    pdo_place "$2" "$1" "$CONTROL_DIR" || return 1
    STAND_WHERE="tab \"$1\" in \"$2\""
  else
    AGENT_LAYOUT=workspaces pdo_place "" "$1" "$CONTROL_DIR" || return 1
    STAND_WHERE="workspace \"$1\""
  fi
  STAND_PANE="$PLACE_PANE"
}

# pdo_fill_agent_qc_notes: AGENT_QC_NOTES_BY_REPO[<repo>], a repo's own agent-QC notes (e.g. a headless
# repo with its own recipe and pass rule). Paths resolve like AGENT_QC_NOTES; a repo without an entry
# uses AGENT_QC_NOTES (pdo agent-qc notes <repo> prints the resolved file).
pdo_fill_agent_qc_notes() {
  if ! declare -p AGENT_QC_NOTES_BY_REPO >/dev/null 2>&1; then declare -gA AGENT_QC_NOTES_BY_REPO=()
  elif [[ "$(declare -p AGENT_QC_NOTES_BY_REPO)" != "declare -A"* ]]; then
    pdo_die "AGENT_QC_NOTES_BY_REPO must be a map: declare -A AGENT_QC_NOTES_BY_REPO=([<repo>]=\"<file>\")"
  fi
  local r
  for r in "${!AGENT_QC_NOTES_BY_REPO[@]}"; do
    [[ -n "${AGENT_QC_NOTES_BY_REPO[$r]}" ]] && AGENT_QC_NOTES_BY_REPO[$r]="$(_pdo_abs "${AGENT_QC_NOTES_BY_REPO[$r]}")"
  done
  return 0
}

# pdo_fill_worktree_parents: WORKTREE_PARENT[<repo>], the dir that holds a repo's worktrees (agents',
# qc, qc-agent), for every REPO_ROOT entry. Set in the env, else the bare root itself, else
# "<clone>-worktrees" next to a plain clone, so worktrees never land inside a person's checkout.
pdo_fill_worktree_parents() {
  if ! declare -p WORKTREE_PARENT >/dev/null 2>&1; then declare -gA WORKTREE_PARENT=()
  elif [[ "$(declare -p WORKTREE_PARENT)" != "declare -A"* ]]; then
    pdo_die "WORKTREE_PARENT must be a map: declare -A WORKTREE_PARENT=([<repo>]=\"<dir>\")"
  fi
  declare -p REPO_ROOT >/dev/null 2>&1 || return 0
  local r root
  for r in "${!REPO_ROOT[@]}"; do
    root="${REPO_ROOT[$r]}"
    if [[ -n "${WORKTREE_PARENT[$r]:-}" ]]; then WORKTREE_PARENT[$r]="$(_pdo_abs "${WORKTREE_PARENT[$r]}")"
    elif [[ "$(git -C "$root" rev-parse --is-bare-repository 2>/dev/null)" == true ]]; then WORKTREE_PARENT[$r]="$root"
    else WORKTREE_PARENT[$r]="${root%/}-worktrees"; fi
  done
}

# pdo_pin_project_gh: every engine script runs gh and git as the project's GH_USER, since other
# sessions can flip gh's machine-wide active account (and that account may not see a private repo).
# A token a person or wrapper set (GH_TOKEN or GITHUB_TOKEN without our PDO_GH_PIN marker) wins;
# an engine pin for another login (another project's script calling this one) is replaced.
pdo_pin_project_gh() {
  [[ -n "$GH_USER" ]] || return 0
  if [[ -n "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]]; then
    [[ -n "${PDO_GH_PIN:-}" && "$PDO_GH_PIN" != "$GH_USER" ]] || return 0
  fi
  pdo_gh_pin "$GH_USER" \
    || echo "${PDO_SCRIPT:-$(basename "$0")}: warning: no gh token for GH_USER=$GH_USER; using gh's active account" >&2
  return 0
}

# pdo_slug <text>: lower case, runs of anything but a-z0-9 become one "-", no leading/trailing "-"
# ("Orchestrator (acme)" -> "orchestrator-acme"); used for MANAGER_SLUG
pdo_slug() {
  local s="${1,,}"
  s="$(printf '%s' "$s" | tr -c 'a-z0-9' '-' | tr -s '-')"
  s="${s#-}"; printf '%s' "${s%-}"
}

# pdo_config_json: the loaded project's config as JSON (python scripts read this via bin/pdo-config)
pdo_config_json() {
  local k roots="{}" wt_parents="{}" routes="{}" managed="[]" repo_mgr="{}" fx_by_repo="{}" aqc_notes_by_repo="{}" deps_dirs="{}" deps_cmd="{}"
  local spec_repo="{}" spec_scope="{}" review_guard="[]" max_by_repo="{}" mb_by_repo="{}" lanes="{}"
  if declare -p BASE_LANE >/dev/null 2>&1; then
    for k in "${!BASE_LANE[@]}"; do lanes="$(jq -c --arg k "$k" --arg v "${BASE_LANE[$k]}" '. + {($k): $v}' <<<"$lanes")"; done
  fi
  if declare -p AGENT_MB_BY_REPO >/dev/null 2>&1; then
    for k in "${!AGENT_MB_BY_REPO[@]}"; do mb_by_repo="$(jq -c --arg k "$k" --arg v "${AGENT_MB_BY_REPO[$k]}" '. + {($k): ($v | tonumber)}' <<<"$mb_by_repo")"; done
  fi
  if declare -p MAX_ACTIVE_BY_REPO >/dev/null 2>&1; then
    for k in "${!MAX_ACTIVE_BY_REPO[@]}"; do max_by_repo="$(jq -c --arg k "$k" --arg v "${MAX_ACTIVE_BY_REPO[$k]}" '. + {($k): ($v | tonumber)}' <<<"$max_by_repo")"; done
  fi
  if declare -p REPO_ROOT >/dev/null 2>&1; then
    for k in "${!REPO_ROOT[@]}"; do roots="$(jq -c --arg k "$k" --arg v "${REPO_ROOT[$k]}" '. + {($k): $v}' <<<"$roots")"; done
  fi
  for k in "${!WORKTREE_PARENT[@]}"; do wt_parents="$(jq -c --arg k "$k" --arg v "${WORKTREE_PARENT[$k]}" '. + {($k): $v}' <<<"$wt_parents")"; done
  if declare -p ROUTE_SKILL >/dev/null 2>&1; then
    for k in "${!ROUTE_SKILL[@]}"; do routes="$(jq -c --arg k "$k" --arg v "${ROUTE_SKILL[$k]}" '. + {($k): $v}' <<<"$routes")"; done
  fi
  if declare -p REPO_MANAGER >/dev/null 2>&1; then
    for k in "${!REPO_MANAGER[@]}"; do repo_mgr="$(jq -c --arg k "$k" --arg v "${REPO_MANAGER[$k]}" '. + {($k): $v}' <<<"$repo_mgr")"; done
  fi
  if declare -p FIXTURE_EXT_BY_REPO >/dev/null 2>&1; then
    for k in "${!FIXTURE_EXT_BY_REPO[@]}"; do fx_by_repo="$(jq -c --arg k "$k" --arg v "${FIXTURE_EXT_BY_REPO[$k]}" '. + {($k): $v}' <<<"$fx_by_repo")"; done
  fi
  if declare -p AGENT_QC_NOTES_BY_REPO >/dev/null 2>&1; then
    for k in "${!AGENT_QC_NOTES_BY_REPO[@]}"; do aqc_notes_by_repo="$(jq -c --arg k "$k" --arg v "${AGENT_QC_NOTES_BY_REPO[$k]}" '. + {($k): $v}' <<<"$aqc_notes_by_repo")"; done
  fi
  if declare -p DEPS_LINK_DIRS >/dev/null 2>&1; then
    for k in "${!DEPS_LINK_DIRS[@]}"; do deps_dirs="$(jq -c --arg k "$k" --arg v "${DEPS_LINK_DIRS[$k]}" '. + {($k): $v}' <<<"$deps_dirs")"; done
  fi
  if declare -p DEPS_NPM_CMD >/dev/null 2>&1; then
    for k in "${!DEPS_NPM_CMD[@]}"; do deps_cmd="$(jq -c --arg k "$k" --arg v "${DEPS_NPM_CMD[$k]}" '. + {($k): $v}' <<<"$deps_cmd")"; done
  fi
  if declare -p SPEC_REPO >/dev/null 2>&1; then
    for k in "${!SPEC_REPO[@]}"; do spec_repo="$(jq -c --arg k "$k" --arg v "${SPEC_REPO[$k]}" '. + {($k): $v}' <<<"$spec_repo")"; done
  fi
  if declare -p SPEC_SCOPE >/dev/null 2>&1; then
    for k in "${!SPEC_SCOPE[@]}"; do spec_scope="$(jq -c --arg k "$k" --arg v "${SPEC_SCOPE[$k]}" '. + {($k): $v}' <<<"$spec_scope")"; done
  fi
  if declare -p GH_REVIEW_GUARD >/dev/null 2>&1; then
    review_guard="$(printf '%s\n' ${GH_REVIEW_GUARD[@]+"${GH_REVIEW_GUARD[@]}"} | jq -R . | jq -sc --arg login "${GH_USER:-}" \
      'map(select(length > 0) | split("=") | {repo: .[0], scope: (.[1] // "all"), login: $login})')"
  fi
  if declare -p SELF_MANAGED_REPOS >/dev/null 2>&1; then
    managed="$(printf '%s\n' ${SELF_MANAGED_REPOS[@]+"${SELF_MANAGED_REPOS[@]}"} | jq -R . | jq -sc 'map(select(length > 0))')"
  fi
  jq -n --arg project "$PROJECT" --arg env_file "$PDO_ENV_FILE" --arg env_dir "$PDO_ENV_DIR" \
    --arg home "$PDO_HOME" --arg state "$PDO_STATE_DIR" --arg inbox "$PDO_INBOX" \
    --arg org "${ORG:-}" --arg num "${PROJECT_NUMBER:-}" --argjson roots "$roots" --argjson wt_parents "$wt_parents" --argjson routes "$routes" \
    --argjson managed "$managed" --arg model "$DEFAULT_MODEL" --arg brief "$BRIEF_TEMPLATE" \
    --arg gh_user "$GH_USER" --arg primary "$PRIMARY_REPO" --arg identity "${IDENTITY_HOOK:-}" \
    --arg team_up "${TEAM_UP_HOOK:-}" --arg team_keep_up "${TEAM_KEEP_UP:-}" --arg team_paused "${TEAM_PAUSED:-}" --arg sysreport "${SYSREPORT_HOOK:-}" --arg qc "${QC_HOOK:-}" --arg watch_hook "${WATCH_EVENT_HOOK:-}" --arg watch_hook_timeout "${WATCH_EVENT_HOOK_TIMEOUT:-120}" --arg notify "${NOTIFY_CMD:-}" --arg conflict "${CONFLICT_RESOLUTION:-rebase}" \
    --arg fixture_ext "$FIXTURE_EXT" --argjson fx_by_repo "$fx_by_repo" --arg fixture_branch "$FIXTURE_BRANCH" --arg agent_cli "$AGENT_CLI" \
    --arg qc_worktree "$QC_WORKTREE" --arg branch_prefix "$BRANCH_PREFIX" --arg qc_repo "$QC_REPO" --arg qc_ports "$QC_PORTS" --arg qc_ports_shared "$QC_PORTS_SHARED" \
    --arg sm "$SYSTEM_MANAGER_WORKSPACE" --arg control "$CONTROL_DIR" \
    --arg layout "${AGENT_LAYOUT:-tabs}" --arg team_home "$(pdo_team_home)" \
    --arg carry "$CARRY_LABELS" --arg shots "$SCREENSHOT_DIR" \
    --arg cwt "$CWT_STATUS" --arg queue_label "$QUEUE_LABEL" --arg plabels "$P_LABELS" --arg qc_ready "$LABEL_QC_READY" --arg qc_done "$LABEL_QC_DONE" \
    --arg merge_ready "$LABEL_MERGE_READY" --arg ux_skipped "$LABEL_UX_SKIPPED" --arg needs_ux "$LABEL_NEEDS_UX" --arg qc_escalated "$LABEL_QC_ESCALATED" \
    --arg aqc_ports "$AGENT_QC_PORTS" --arg aqc_repos "$AGENT_QC_REPOS" --arg aqc_wt "$AGENT_QC_WORKTREE" \
    --arg aqc_rounds "$AGENT_QC_MAX_ROUNDS" --arg aqc_notes "$AGENT_QC_NOTES" --argjson aqc_notes_by_repo "$aqc_notes_by_repo" --arg aqc_skill "$AGENT_QC_SKILL" \
    --arg aqc_review_hook "$AGENT_QC_REVIEW_HOOK" \
    --argjson lanes "$lanes" --arg lane_hook "${LANE_HOOK:-}" --arg orch_notes "${ORCHESTRATOR_NOTES:-}" \
    --arg dl "$DESIGN_LEAD" --arg dl_name "$DESIGN_LEAD_NAME" --arg dl_repos "$DESIGN_LEAD_REPOS" --arg dl_home "$DESIGN_LEAD_HOME_REPO" \
    --arg dl_model "$DESIGN_LEAD_MODEL" --arg dl_skill "$DESIGN_LEAD_SKILL" --arg dl_wt "$DESIGN_LEAD_WORKTREE" \
    --arg dl_branch "$DESIGN_LEAD_BRANCH" --arg dl_intent "$DESIGN_LEAD_INTENT" --arg dl_log "$DESIGN_LEAD_LOG" \
    --arg dl_notes "$DESIGN_LEAD_NOTES" --arg dl_hours "$DESIGN_LEAD_ESCALATE_HOURS" --arg dl_live "$DESIGN_LEAD_LIVE_ANSWER" \
    --arg team_kind "$TEAM_KIND" --arg special_skill "$SPECIAL_TEAM_SKILL" --arg status_file "$STATUS_FILE" \
    --arg needs_human "$LABEL_NEEDS_HUMAN" --arg refresh_wait "$TEAM_REFRESH_WAIT_MIN" --arg refresh "$TEAM_REFRESH" --arg mgr_skill "$REPO_MANAGER_SKILL" \
    --arg team_parent "$TEAM_PARENT" --arg epic_issue "$EPIC_ISSUE" --arg epic_label "$EPIC_LABEL" --arg epic_repos "$EPIC_REPOS" \
    --arg orch "$ORCHESTRATE_SKILL" --arg qc_skill "$QC_SKILL" --arg intake "$INTAKE_SKILL" --arg prefix "$PDO_SKILL_PREFIX" \
    --arg max_active "${MAX_ACTIVE:-}" --arg max_per_repo "${MAX_ACTIVE_PER_REPO:-}" --argjson max_by_repo "$max_by_repo" \
    --arg mem_floor "${SPAWN_MEM_FLOOR_MB:-3072}" --arg mem_hold "${SPAWN_MEM_RESERVE_MIN:-10}" --arg q_grace "${QUESTION_GRACE_MIN:-60}" --arg weekly "${WEEKLY_CEILING:-}" --arg five "${FIVE_HOUR_CEILING:-}" \
    --arg manager "${MANAGER:-}" --arg manager_slug "${MANAGER_SLUG:-}" --arg claim_assigns "${CLAIM_ASSIGNS:-0}" --argjson repo_mgr "$repo_mgr" --arg prio "${PORTFOLIO_PRIORITY:-3}" \
    --arg profile "${RESOURCE_PROFILE:-medium}" --arg agent_mb "${AGENT_MB:-}" --argjson mb_by_repo "$mb_by_repo" --arg weight "${AGENT_USAGE_WEIGHT:-}" \
    --arg fleet "${FLEET_ADVICE:-ignore}" --arg usage_cache "${USAGE_CACHE:-}" \
    --arg deps_cache "${DEPS_CACHE_DIR:-}" --arg deps_days "${DEPS_CACHE_DAYS:-14}" --argjson deps_dirs "$deps_dirs" --argjson deps_cmd "$deps_cmd" \
    --argjson spec_repo "$spec_repo" --argjson spec_scope "$spec_scope" --argjson review_guard "$review_guard" \
    '{project: $project, env_file: $env_file, env_dir: $env_dir, engine_home: $home, state_dir: $state,
      inbox: $inbox, org: $org, project_number: $num, repo_root: $roots, worktree_parent: $wt_parents, route_skill: $routes,
      self_managed_repos: $managed, default_model: $model, brief_template: $brief, gh_user: $gh_user,
      primary_repo: $primary, identity_hook: $identity, team_up_hook: $team_up, team_keep_up: ($team_keep_up == "1"), team_paused: $team_paused, sysreport_hook: $sysreport,
      qc_hook: $qc, fixture_ext: $fixture_ext, fixture_ext_by_repo: $fx_by_repo, fixture_branch: $fixture_branch, agent_cli: $agent_cli,
      qc_worktree: $qc_worktree, qc_repo: $qc_repo,
      branch_prefix: ($branch_prefix | split(" ") | map(select(test("=")) | split("=") | {key: (.[0] | ascii_downcase), value: (.[1:] | join("="))}) | from_entries),
      watch_event_hook: $watch_hook, watch_event_hook_timeout: ($watch_hook_timeout | tonumber? // 120), notify_cmd: $notify, conflict_resolution: $conflict,
      qc_ports: ($qc_ports | split(" ") | map(select(length > 0) | tonumber)), qc_ports_shared: ($qc_ports_shared == "1"),
      agent_qc_ports: ($aqc_ports | split(" ") | map(select(length > 0) | tonumber)),
      agent_qc_repos: ($aqc_repos | split(" ") | map(select(length > 0))), agent_qc_worktree: $aqc_wt,
      agent_qc_max_rounds: ($aqc_rounds | tonumber? // 2), agent_qc_notes: $aqc_notes,
      agent_qc_notes_by_repo: $aqc_notes_by_repo, agent_qc_skill: $aqc_skill,
      agent_qc_review_hook: $aqc_review_hook,
      base_lane: $lanes, lane_hook: $lane_hook, orchestrator_notes: $orch_notes,
      design_lead: (if $dl != "1" then null else
        ($dl_repos | split(" ") | map(select(length > 0))) as $listed
        | (if ($listed | length) > 0 then $listed else ($roots | keys) - $managed end) as $scope
        | {name: $dl_name, repos: $scope,
           home_repo: (if $dl_home != "" then $dl_home elif ($scope | index($primary)) != null then $primary else $scope[0] end),
           model: $dl_model, skill: $dl_skill, worktree: $dl_wt, branch: $dl_branch, intent: $dl_intent, log: $dl_log,
           notes: $dl_notes, escalate_hours: ($dl_hours | tonumber? // 2), live_answer: ($dl_live == "1")} end),
      team_kind: $team_kind, team_parent: (if $team_parent == "" then null else $team_parent end),
      epic: (if $team_kind != "epic" then null else
        {issue: (if $epic_issue == "" then null else $epic_issue end), label: (if $epic_label == "" then null else $epic_label end),
         repos: ($epic_repos | split(" ") | map(select(length > 0)))} end),
      special_team_skill: $special_skill, status_file: $status_file,
      label_needs_human: $needs_human, team_refresh_wait_min: ($refresh_wait | tonumber? // 30), team_refresh: ($refresh != "0"), repo_manager_skill: $mgr_skill,
      system_manager_workspace: $sm, control_dir: $control, agent_layout: $layout, team_home: $team_home,
      cwt_status: $cwt, queue_label: $queue_label, p_labels: ($plabels | split(" ") | map(select(length > 0))),
      label_qc_ready: $qc_ready, label_qc_done: $qc_done, label_merge_ready: $merge_ready,
      label_ux_skipped: $ux_skipped, label_needs_ux: $needs_ux, label_qc_escalated: $qc_escalated, skill_prefix: $prefix,
      orchestrate_skill: $orch, qc_skill: $qc_skill, intake_skill: $intake,
      carry_labels: ($carry | (if test(",") then split(",") else split(" ") end) | map(gsub("^\\s+|\\s+$"; "") | select(length > 0))),
      screenshot_dir: $shots,
      max_active: ($max_active | if . == "" then null else tonumber end),
      max_active_per_repo: ($max_per_repo | if . == "" then null else tonumber end), max_active_by_repo: $max_by_repo,
      spawn_mem_floor_mb: ($mem_floor | tonumber? // 3072), spawn_mem_reserve_min: ($mem_hold | tonumber? // 10),
      weekly_ceiling: ($weekly | if . == "" then null else tonumber end),
      five_hour_ceiling: ($five | if . == "" then null else tonumber end),
      manager: $manager, manager_slug: $manager_slug, claim_assigns: ($claim_assigns == "1"),
      claim_label: (if $manager_slug == "" then null else "managed-by:" + $manager_slug end), repo_manager: $repo_mgr, portfolio_priority: ($prio | tonumber? // 3),
      question_grace_min: ($q_grace | tonumber? // 60),
      resource_profile: $profile, agent_mb: ($agent_mb | if . == "" then null else (tonumber? // null) end), agent_mb_by_repo: $mb_by_repo,
      agent_usage_weight: ($weight | if . == "" then null else (tonumber? // null) end),
      fleet_advice: $fleet, usage_cache: $usage_cache,
      deps_cache_dir: $deps_cache, deps_cache_days: ($deps_days | tonumber? // 14), deps_link_dirs: $deps_dirs, deps_npm_cmd: $deps_cmd,
      spec_repo: $spec_repo, spec_scope: $spec_scope, review_guard: $review_guard}'
}

# identity_wrapper <dir>: the command prefix that gives an agent working in <dir> its GitHub identity.
#  - GH_USER set: pin gh to that login (bin/with-gh-user), since other sessions can flip gh's
#    machine-wide active account mid-run. Unset: no pin.
#  - IDENTITY_HOOK set: the hook is run with <dir> and prints extra wrapper words (e.g. a bot
#    identity for one repo); they are appended after the pin.
identity_wrapper() {
  [[ -n "${GH_USER:-}" ]] && printf '%s --user %s' "$PDO_HOME/bin/with-gh-user" "$GH_USER"
  if [[ -n "${IDENTITY_HOOK:-}" && -x "$IDENTITY_HOOK" ]]; then
    local extra; extra="$("$IDENTITY_HOOK" "$1" 2>/dev/null || true)"
    [[ -n "$extra" ]] && printf ' %s' "$extra"
  fi
  return 0
}

# pdo_qc_dir <qc|agent-qc> [claim]: this project's state folder for Human Review (qc) or agent QC. Projects can share a
# state dir, so each has its own, <kind>-<project>. The older shared folder, <kind>, stays with the one project its
# file "project" names; with "claim" (what starts work there), a folder without a name gets this project's.
pdo_qc_dir() {
  local own="$PDO_STATE_DIR/$1-$PDO_PROJECT" old="$PDO_STATE_DIR/$1" owner="" tmp
  if [[ -d "$own" || ! -d "$old" ]]; then printf '%s' "$own"; return 0; fi
  if [[ "${2:-}" == claim && ! -e "$old/project" ]]; then
    tmp="$old/project.$$"; echo "$PDO_PROJECT" >"$tmp"; ln "$tmp" "$old/project" 2>/dev/null || true; rm -f "$tmp"
  fi
  if [[ -e "$old/project" ]]; then owner="$(tr -d '[:space:]' <"$old/project")"; fi
  if [[ -z "$owner" || "$owner" == "$PDO_PROJECT" ]]; then printf '%s' "$old"; else printf '%s' "$own"; fi
}
pdo_agent_qc_dir() { pdo_qc_dir agent-qc "$@"; }  # the same rule in Python: pdo_config.agent_qc_dir

# launch_agent <pane_id> <trusted_dir> <name> <model> <prompt> [extra agent args...]
# Starts the agent CLI (AGENT_CLI; only `claude` is supported today) in a herdr pane with Remote
# Control on, and waits until it is ready. This is the one seam for supporting other CLIs.
# Uses pane run (not `agent start`, which refuses a pane blocked on startup dialogs).
# Claude asks "trust this folder?" for every new git worktree; the dialog is accepted
# only when it names <trusted_dir>, which the caller created or chose. Returns 2 when
# the agent is blocked on anything else (left for a human), 1 when it never came up.
launch_agent() {
  local pane="$1" dir="$2" name="$3" model="$4" prompt="$5" cmd status="" trusted=0 screen
  shift 5
  case "${AGENT_CLI:-claude}" in
    claude) ;;
    *) echo "launch_agent: AGENT_CLI '${AGENT_CLI}' is not supported yet (only claude)" >&2; return 1 ;;
  esac
  cmd="$(agent_command "$dir" "$name" "$model" "$prompt" "$@")"
  local since; since="$(date +%s)"
  herdr pane run "$pane" "$cmd" >/dev/null
  # a standing tab of the team: the engine's own record of what it started, for `pdo team down`; right away too, because a start may be slow
  [[ -z "${PDO_STANDING:-}" ]] || python3 -B "$PDO_HOME/bin/pdo_team.py" launched "$name" "$pane" "$since" open || true
  for _ in $(seq 1 60); do
    sleep 1
    status="$(herdr agent list | jq -r --arg p "$pane" '.result.agents[] | select(.pane_id == $p) | .agent_status' | head -1)"
    case "$status" in
      working|idle|done)
        [[ -z "${PDO_STANDING:-}" ]] || python3 -B "$PDO_HOME/bin/pdo_team.py" launched "$name" "$pane" "$since" || true
        return 0 ;;
      blocked)
        screen="$(herdr pane read "$pane")"
        if [[ $trusted -eq 0 ]] && grep -q "one you trust" <<<"$screen" && grep -qF "$dir" <<<"$screen"; then
          herdr pane send-keys "$pane" down enter >/dev/null; trusted=1
        else
          return 2
        fi ;;
    esac
  done
  return 1
}
launch_claude() { launch_agent "$@"; }  # old name, kept for hooks and overlays that call it

# agent_command <trusted_dir> <name> <model> <prompt> [extra agent args...]: the shell command
# launch_agent runs in the pane. PDO_DISPATCHED=1 tells the agent it was started by the engine,
# not by a collaborator (it skips the one-time human-guide check in AGENTS.md).
# No -n: a session name draws a labelled rule under question menus, which hides them from
# herdr's blocked detection (it only reads text after the last horizontal rule).
# PDO_REMOTE_CONTROL=0 leaves out --remote-control (an agent nobody watches, like the QC Agent); spawn and
# resume-agent set it from COMMAND_AGENT_REMOTE_CONTROL (default 0), so command agents start without it.
agent_command() {
  local dir="$1" name="$2" model="$3" prompt="$4" cmd rc=() noreap=()
  shift 4
  [[ "${PDO_REMOTE_CONTROL:-1}" == 0 ]] || rc=(--remote-control "$name")
  # PDO_NO_REAP=1: Claude Code's low-memory reaper leaves this session's background shells alone
  # (it can only be set at launch); start-orchestrator sets it so the watcher survives memory pressure
  [[ "${PDO_NO_REAP:-0}" != 1 ]] || noreap=(CLAUDE_CODE_DISABLE_BG_SHELL_PRESSURE_REAP=1)
  # AGENT_ENV: space-separated NAME=VALUE words for every agent the engine launches (e.g. a plugin's
  # kill switch); the human's own sessions don't get them. A word that isn't NAME=VALUE is skipped.
  local w extra=()
  for w in ${AGENT_ENV:-}; do
    if [[ "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then extra+=("$w"); else echo "AGENT_ENV: skipped '$w' (not NAME=VALUE)" >&2; fi
  done
  # a standing tab of a team: a command without --project then means its own project, whatever folder it stands in
  [[ -z "${PDO_STANDING:-}" || -z "${PDO_PROJECT:-}" ]] || extra+=("PDO_PROJECT=$PDO_PROJECT")
  # shellcheck disable=SC2046
  printf -v cmd '%q ' env PDO_DISPATCHED=1 "${extra[@]}" "${noreap[@]}" $(identity_wrapper "$dir") claude "$@" "${rc[@]}" --model "$model" "$prompt"
  printf '%s' "$cmd"
}

# pdo_default_branch <repo root>: the branch origin's HEAD names (main, master, ...). Asks origin when the clone
# doesn't record it (bare clones often don't); "main" when origin can't say.
pdo_default_branch() {
  local b
  b="$(git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" || b=""
  b="${b#origin/}"
  [[ -n "$b" ]] || b="$(git -C "$1" ls-remote --symref origin HEAD 2>/dev/null | sed -n 's#^ref: refs/heads/\(.*\)\tHEAD$#\1#p' | head -1)" || b=""
  printf '%s' "${b:-main}"
}

# pdo_deps_link_bg <repo> <worktree> <log tag>: link the worktree's node_modules from the shared
# cache (bin/deps-link) in the background, so a cache-miss `npm ci` never holds up a launch. The
# agent's own `pdo deps-link` waits on the same per-lockfile lock, so it never races the build.
pdo_deps_link_bg() {
  local log; log="$(pdo_state_dir)/deps-link/$3.log"
  mkdir -p "$(dirname "$log")"
  setsid -f nohup "$HERE/bin/deps-link" --project "$PROJECT" --repo "$1" "$2" >"$log" 2>&1 </dev/null || true
}

# write_meta <repo> <num> <json-fields>: merge fields into the agent's metadata file, which
# the watcher, human-review and resume-agent read (route, branch, worktree, cwd, session_id, …).
write_meta() {
  local dir; dir="$(pdo_state_dir)/agents"; local f
  mkdir -p "$dir"; f="$dir/$1-$2.json"
  jq -s '.[0] * .[1]' <([[ -f "$f" ]] && cat "$f" || echo '{}') <(echo "$3") >"$f.tmp" && mv "$f.tmp" "$f"
}

# session_of <pane_id>: the agent session id herdr reports for a pane
session_of() {
  herdr agent list | jq -r --arg p "$1" '.result.agents[] | select(.pane_id == $p) | .agent_session.value // empty' | head -1
}

# pdo_free_port <port>: kill whatever listens on a port. Match by port (ss), never by
# command-line pattern: `pkill -f` patterns also match the invoking shell and kill it.
pdo_free_port() {
  local port="$1" pids
  pids="$(ss -ltnpH "sport = :$port" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u || true)"
  [[ -z "$pids" ]] && return 0
  echo "${PDO_SCRIPT:-qc}: stopping pid(s) $(echo $pids) on :$port" >&2
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  for _ in $(seq 1 20); do
    ss -ltnH "sport = :$port" | grep -q . || return 0
    sleep 0.5
  done
  # shellcheck disable=SC2086
  kill -9 $pids 2>/dev/null || true
}
