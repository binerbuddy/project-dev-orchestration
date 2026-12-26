#!/usr/bin/env bash
# smoke.sh — offline smoke test of the engine's config contract and the scripts that can run
# without herdr or GitHub. Everything happens under a temp dir: temp PDO_CONFIG_DIRS, PDO_STATE_DIR,
# a fake project env, local git remotes, and fake `gh` / `herdr` commands on PATH.
#
# Usage: tests/smoke.sh [-v]     exit 0 when every check passes
set -uo pipefail
ENGINE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
BIN="$ENGINE/bin"
VERBOSE=0; [[ "${1:-}" == -v ]] && VERBOSE=1
T="$(mktemp -d "${TMPDIR:-/tmp}/pdo-smoke.XXXXXX")"
trap 'rm -rf -- "$T"' EXIT
PASS=0 FAIL=0
ok()   { PASS=$((PASS + 1)); [[ $VERBOSE -eq 1 ]] && echo "ok   $1"; return 0; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $1"; [[ -n "${2:-}" ]] && printf '     %s\n' "$2"; return 0; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name" "command: $*"; fi; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1" "[$2] lacks [$3]"; fi; }

# --- isolated environment ---
export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" XDG_STATE_HOME="$T/home/.local/state"
mkdir -p "$HOME"
export PDO_CONFIG_DIRS="$T/cfg-a:$T/cfg-b" PDO_STATE_DIR="$T/state" PYTHONDONTWRITEBYTECODE=1
export PDO_GATE_DIR="$T/gate"   # never the machine's shared gate (/var/lib/pdo-gate)
export FLEET_SLOW_SEC=0  # fleet reads claims and dependencies on every run
export PDO_BROWSER_SWEEP=0  # the watcher's browser-sweep: never the real machine's browsers
export TMP_SWEEP_ROOT="$T/tmproot"  # the watcher and hibernate run tmp-sweep: never the real /tmp
export PDO_GATE_DIR="$T/gate" PDO_MEM_AVAIL_MB=64000  # the memory gate: never the machine's real lock or RAM
unset PDO_INBOX INTAKE_INBOX PDO_PROJECT PDO_SKILL_PREFIX GH_USER GH_TOKEN
export GIT_AUTHOR_NAME=smoke GIT_AUTHOR_EMAIL=smoke@example.com GIT_COMMITTER_NAME=smoke GIT_COMMITTER_EMAIL=smoke@example.com
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global init.defaultBranch main

# fake gh and herdr: canned answers, every call logged
mkdir -p "$T/fakebin"
cat >"$T/fakebin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >>"$SMOKE_LOG"
[[ -n "${SMOKE_TOKEN_LOG:-}" ]] && echo "${GH_TOKEN:-none} $*" >>"$SMOKE_TOKEN_LOG"
case "$*" in
  "auth token -u nobody") exit 1 ;;
  "api user --jq .login") echo me ;;
  # claim / release (managed-by labels, claim comment)
  "api repos/acme/widget/labels/managed-by%3A"*) [[ -f "$SMOKE_DIR/label-exists" ]] || { echo "HTTP 404" >&2; exit 1; } ;;
  "label create managed-by:"*) touch "$SMOKE_DIR/label-exists" ;;
  "api repos/acme/widget/issues/"*"/labels -f labels[]="*) ;;
  "api -X DELETE repos/acme/widget/issues/"*"/labels/managed-by%3A"*) ;;
  "api repos/acme/widget/issues/"*"/comments -f body="*) echo 9001 ;;
  "issue edit"*) ;;
  # lane-merge: the PR in $SMOKE_DIR/lane-pr.json; acme/widget's default branch is main
  "pr view "*" -R acme/widget --json number,title,state,isDraft,baseRefName"*) cat "$SMOKE_DIR/lane-pr.json" ;;
  "api repos/acme/widget --jq .default_branch") echo main ;;
  "pr merge "*" -R acme/widget "*) ;;
  "pr list -R acme/widget --state open"*) echo feat/61 ;;
  "pr list -R acme/widget --head feat/77"*) echo '[{"number":77,"labels":[{"name":"ready for QC"}],"state":"OPEN","isDraft":false}]' ;;
  "api repos/acme/widget/issues/77 --jq"*) echo '{"state":"open","labels":[]}' ;;
  "api repos/acme/widget/issues/79 --jq"*) echo '{"state":"open","labels":["awaiting-ux-gate"]}' ;;
  "api repos/acme/widget/issues/8"[01]" --jq"*) echo '{"state":"open","labels":[]}' ;;
  "pr list -R acme/widget --head feat/"[78][019]*) echo '[]' ;;
  "api repos/acme/widget/issues/80") cat "$SMOKE_DIR/issue80.json" ;;
  "api repos/acme/widget/issues/80/dependencies/blocked_by --jq"*join*) echo 'acme/widget#5' ;;
  "api repos/acme/widget/issues/80/dependencies/blocked_by --jq"*) echo '["acme/widget#5"]' ;;
  "api repos/acme/widget/issues/"*"/dependencies/blocked_by --jq"*join*) echo '' ;;
  "api repos/acme/widget/issues/"*"/dependencies/blocked_by --jq"*) echo '[]' ;;
  "label create awaiting-"*|"issue comment "*|"pr comment "*) ;;  # tmp-sweep: open PRs keep their agents' scratchpads
  # qc-fixture-push: the fixture release and its assets
  "release view "*" -R acme/"*) [[ -f "$SMOKE_DIR/fixture-release" ]] || exit 1 ;;
  "release create "*" -R acme/"*) touch "$SMOKE_DIR/fixture-release" ;;
  "release upload "*" -R acme/"*) [[ -z "${SMOKE_UPLOAD_FAIL:-}" ]] || exit 1 ;;
  "api repos/acme/widget/issues/13") cat "$SMOKE_DIR/issue13.json" ;;
  "api repos/acme/widget/issues/14") cat "$SMOKE_DIR/issue14.json" ;;
  "api graphql"*"projectItems"*)
    # SMOKE_BOARD_FAILS: a file holding how many of the next board reads fail
    if [[ -s "${SMOKE_BOARD_FAILS:-}" ]] && n="$(cat "$SMOKE_BOARD_FAILS")" && [[ $n -gt 0 ]]; then
      echo $((n - 1)) >"$SMOKE_BOARD_FAILS"; echo "unexpected end of JSON input" >&2; exit 1
    fi
    echo '{"data":{"repository":{"issue":{"projectItems":{"nodes":[]}}},"organization":{"projectV2":{"id":"PVT_b7","field":{"id":"F1","options":[{"id":"o3","name":"In Progress"},{"id":"o4","name":"Done"}]}}}}}' ;;
  "api graphql"*"addProjectV2ItemById"*) echo ITEM_1 ;;
  "api graphql"*"updateProjectV2ItemFieldValue"*) echo '{}' ;;
  # queue: native blockers of alpha/tool#23
  "api graphql"*"query blockers"*)
    echo '{"data":{"repository":{"i23":{"blockedBy":{"nodes":[{"number":9,"state":"OPEN","repository":{"nameWithOwner":"alpha/tool"}},{"number":7,"state":"OPEN","repository":{"nameWithOwner":"gamma/lib"}},{"number":2,"state":"CLOSED","repository":{"nameWithOwner":"alpha/tool"}}]}}}}}' ;;
  # fleet: native dependencies (one cross-repo edge on alpha/tool, one same-repo edge on gamma/lib)
  "api graphql"*"query fleetdeps"*)
    if [[ "$*" == *"r=tool"* ]]; then
      echo '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"number":1,"blockedBy":{"nodes":[{"number":7,"state":"OPEN","repository":{"nameWithOwner":"gamma/lib"}}]}},{"number":12,"blockedBy":{"nodes":[{"number":9,"state":"OPEN","repository":{"nameWithOwner":"gamma/lib"}}]}}]}}}}'
    else
      echo '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"number":3,"blockedBy":{"nodes":[{"number":4,"state":"OPEN","repository":{"nameWithOwner":"gamma/lib"}}]}}]}}}}'
    fi ;;
  # fleet deps: native dependency add/remove, fallback comments, coordination notes
  "api repos/alpha/tool/issues/5 --jq"*) printf '5005\tfalse\n' ;;
  "api repos/alpha/tool/issues/8 --jq"*) printf '8008\ttrue\n' ;;
  "api repos/gamma/lib/issues/7 --jq"*) printf '7007\tfalse\n' ;;
  "api -X POST repos/gamma/lib/issues/7/dependencies/blocked_by -F issue_id=5005") echo '{"number":7}' ;;
  "api -X POST repos/alpha/tool/issues/1/dependencies/blocked_by -F issue_id=7007")
    echo 'gh: Validation failed: Target issue has already been taken (HTTP 422)' >&2; exit 1 ;;
  "api -X DELETE repos/"*"/dependencies/blocked_by/"*) echo '{}' ;;
  "api repos/"*"/comments -f body="*) printf '7001\thttps://github.com/x/y/issues/1#issuecomment-7001\n' ;;
  "auth token -u "*) echo "token-for-${@: -1}" ;;
  "auth git-credential"*) cat >/dev/null; printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=%s\n' "${GH_TOKEN:-none}" ;;
  "pr edit"*|"pr comment"*) ;;
  "api graphql"*"query board"*)
    echo '{"data":{"organization":{"projectV2":{"id":"PVT_b7","number":7,"title":"Acme Board","field":{"id":"PVTSSF_s","options":[{"id":"o1","name":"Backlog"},{"id":"o2","name":"Claude Work This"}]}}}}}' ;;
  "api repos/acme/widget/issues/12") cat "$SMOKE_DIR/issue12.json" ;;
  "api repos/acme/widget/issues/12/comments"*|"api repos/acme/widget/issues/80/comments"*|"api repos/acme/docs/issues/12/comments"*) ;;
  "api repos/acme/docs/issues/12") cat "$SMOKE_DIR/issue12.json" ;;
  "pr view 5 -R acme/widget"*) cat "$SMOKE_DIR/pr5.json" ;;
  "project item-list 9 --owner alpha"*) echo '{"items":[{"content":{"number":2},"repository":"alpha/tool","status":"Claude Work This"}]}' ;;
  "project item-list"*) echo '{"items":[]}' ;;
  "api graphql --paginate -f query=query queueBoard"*"-F o=alpha -F n=9 "*) echo '{"repo":"tool","number":2,"status":"Claude Work This"}' ;;
  "api graphql --paginate -f query=query queueBoard"*) ;;
  "api repos/alpha/tool/issues?state=open"*) cat "$SMOKE_DIR/alpha-issues.jsonl" ;;
  "api repos/alpha/tool/issues/5") echo '{"state":"closed"}' ;;
  "api repos/alpha/tool/issues/8") echo '{"state":"closed","pull_request":{"merged_at":"2026-01-01T00:00:00Z"}}' ;;
  "api repos/gamma/lib/issues/7") echo '{"state":"open"}' ;;
  "api -i "*)
    [[ -n "${SMOKE_GH_RATE_FAIL:-}" ]] && exit 1
    printf 'HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Limit: 5000\r\nX-Ratelimit-Remaining: %s\r\nX-Ratelimit-Reset: 4102444800\r\n\r\n{}' "$([[ "$*" == *graphql* ]] && echo 4000 || echo 0)"; exit 1 ;;
  "api rate_limit --jq"*) echo 4000 ;;
  "api rate_limit")
    echo '{"resources":{"graphql":{"limit":5000,"remaining":4000,"reset":4102444800},"core":{"limit":5000,"remaining":4900,"reset":4102444800}}}' ;;
  "api graphql"*"query fleet"*)
    if [[ "$*" == *"r=tool"* ]]; then cat "$SMOKE_DIR/fleet-tool.json"
    else echo '{"data":{"repository":{"pullRequests":{"totalCount":0,"nodes":[]},"gates":{"nodes":[]}}}}'; fi ;;
  "api repos/acme/"*"/issues?state=open"*) [[ -z "${SMOKE_OPEN_ISSUES:-}" ]] || cat "$SMOKE_OPEN_ISSUES" ;;
  "api repos/delta/tool/issues?state=open"*) cat "$SMOKE_DIR/delta-issues.jsonl" ;;
  "api repos/delta/tool/issues/24/dependencies/blocking"*) echo "tool 25" ;;
  "api graphql -f query={rateLimit{remaining}} --jq"*) echo 4000 ;;
  "api graphql"*"open: pullRequests"*)
    if [[ -n "${SMOKE_PRS:-}" ]]; then cat "$SMOKE_PRS"; else echo '{"data":{"repository":{"open":{"nodes":[]},"done":{"nodes":[]}}}}'; fi ;;
  "api graphql"*) echo '{"data":{"repository":{"pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}' ;;
  "issue list -R zeta/notes --label needs-owner"*) cat "$SMOKE_DIR/zeta-needs.json" ;;  # a special team's needs-human issues
  "search issues --repo zeta/notes --label ep-1 --label needs-owner"*) cat "$SMOKE_DIR/zeta-needs.json" ;;  # an epic lead's
  "issue view 9 -R zeta/notes --json state"*) echo "${SMOKE_EPIC_STATE:-OPEN}" ;;
  *) echo "fake gh: unhandled: $*" >&2; exit 1 ;;
esac
EOF
cat >"$T/fakebin/herdr" <<'EOF'
#!/usr/bin/env bash
echo "herdr $*" >>"$SMOKE_LOG"
[[ -n "${SMOKE_HERDR_FAIL:-}" ]] && exit 1
case "$1 ${2:-}" in
  "workspace list") if [[ -n "${SMOKE_HERDR_WS:-}" ]]; then cat "$SMOKE_HERDR_WS"; else echo '{"result":{"workspaces":[]}}'; fi ;;
  "agent list") if [[ -n "${SMOKE_HERDR_AGENTS:-}" ]]; then cat "$SMOKE_HERDR_AGENTS"; else echo '{"result":{"agents":[]}}'; fi ;;
  # SMOKE_HERDR_EXIT: /exit makes the agent disappear and `pane run` (a relaunch) brings it back
  "agent prompt") [[ -z "${SMOKE_HERDR_PROMPT_FAIL:-}" ]] || { echo '{"error":{"code":"agent_blocked"}}'; exit 1; }
                  if [[ -n "${SMOKE_HERDR_EXIT:-}" && "${4:-}" == /exit ]]; then
                    mv "$SMOKE_HERDR_AGENTS" "$SMOKE_HERDR_AGENTS.saved"; echo '{"result":{"agents":[]}}' >"$SMOKE_HERDR_AGENTS"; fi
                  echo '{"result":{}}' ;;
  "pane run") if [[ -n "${SMOKE_HERDR_EXIT:-}" && -f "$SMOKE_HERDR_AGENTS.saved" ]]; then mv "$SMOKE_HERDR_AGENTS.saved" "$SMOKE_HERDR_AGENTS"; fi
              echo '{"result":{}}' ;;
  "pane list") echo "{\"result\":{\"panes\":[{\"pane_id\":\"${SMOKE_HERDR_PANE:-}\"}]}}" ;;
  "pane read") [[ -n "${SMOKE_HERDR_SCREEN:-}" ]] && cat "$SMOKE_HERDR_SCREEN"; true ;;  # an ANSI screen
  # SMOKE_HERDR_DIALOG_EXIT: Enter in the /exit dialog makes the agent disappear
  "pane send-keys") if [[ -n "${SMOKE_HERDR_DIALOG_EXIT:-}" && "${4:-}" == enter ]]; then echo '{"result":{"agents":[]}}' >"$SMOKE_HERDR_AGENTS"; fi
                    echo '{"result":{}}' ;;
  "agent rename") if [[ -n "${SMOKE_HERDR_RENAME_FAIL:-}" ]]; then echo '{"error":{"code":"agent_name_taken","message":"agent name is taken"}}'; exit 1; fi
                  echo '{"result":{}}' ;;
  "tab list") if [[ -n "${SMOKE_HERDR_TABS:-}" ]]; then cat "$SMOKE_HERDR_TABS"; else echo '{"result":{"tabs":[]}}'; fi ;;
  # SMOKE_HERDR_CLOSES: a closed tab is really gone from the tab and agent lists
  "tab close") if [[ -n "${SMOKE_HERDR_CLOSES:-}" ]]; then
                 jq -c --arg t "$3" '.result.tabs |= map(select(.tab_id != $t))' "$SMOKE_HERDR_TABS" >"$SMOKE_HERDR_TABS.n" && mv "$SMOKE_HERDR_TABS.n" "$SMOKE_HERDR_TABS"
                 jq -c --arg t "$3" '.result.agents |= map(select(.tab_id != $t))' "$SMOKE_HERDR_AGENTS" >"$SMOKE_HERDR_AGENTS.n" && mv "$SMOKE_HERDR_AGENTS.n" "$SMOKE_HERDR_AGENTS"; fi
               echo '{"result":{}}' ;;
  # a new place: SMOKE_HERDR_NEW names the new workspace (or, for a tab, the home's) id
  "tab create") w="${SMOKE_HERDR_NEW:-wH}"; echo "{\"result\":{\"tab\":{\"tab_id\":\"$w:t9\"},\"root_pane\":{\"pane_id\":\"$w:p9\"}}}" ;;
  "workspace create") w="${SMOKE_HERDR_NEW:-wN}"
    echo "{\"result\":{\"workspace\":{\"workspace_id\":\"$w\"},\"tab\":{\"tab_id\":\"$w:t1\"},\"root_pane\":{\"pane_id\":\"$w:p1\"}}}" ;;
  *) echo '{"result":{}}' ;;
esac
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/herdr"
export PATH="$T/fakebin:$PATH" SMOKE_LOG="$T/calls.log" SMOKE_DIR="$T"

# --- repos: a local "origin", a bare clone with a worktree, and a plain clone ---
git init -q --bare "$T/origin.git"
git clone -q "$T/origin.git" "$T/seed" 2>/dev/null
echo hello >"$T/seed/README.md"; git -C "$T/seed" add README.md; git -C "$T/seed" commit -qm init
git -C "$T/seed" push -q origin main
mkdir -p "$T/repos"
git clone -q --bare "$T/origin.git" "$T/repos/widget.git"
git -C "$T/repos/widget.git" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C "$T/repos/widget.git" fetch -q origin
git -C "$T/repos/widget.git" worktree add -q "$T/repos/widget.git/7-feature" -b feat/7 origin/main
git clone -q "$T/origin.git" "$T/repos/docs"
mkdir -p "$T/elsewhere"

# --- config dirs: acme in cfg-a (shadowing a broken copy in cfg-b), beta only in cfg-b ---
mkdir -p "$T/cfg-a/projects" "$T/cfg-a/hooks" "$T/cfg-a/prompts" "$T/cfg-b/projects"
cat >"$T/cfg-a/projects/acme.env" <<EOF
ORG="acme"
PROJECT_NUMBER=7
declare -A REPO_ROOT=(
  [widget]="$T/repos/widget.git"
  [docs]="$T/repos/docs"
)
SELF_MANAGED_REPOS=(docs)
declare -A ROUTE_SKILL=(
  [small]="\${PDO_SKILL_PREFIX}project-small-feature-or-bug-fix"
  [design]="\${PDO_SKILL_PREFIX}project-feature-design"
  [build]="\${PDO_SKILL_PREFIX}project-feature-build"
)
PRIMARY_REPO="widget"
IDENTITY_HOOK="hooks/identity"
QC_HOOK="hooks/qc"
FIXTURE_EXT=".acme"
declare -A FIXTURE_EXT_BY_REPO=([docs]=".dump")
declare -A AGENT_QC_NOTES_BY_REPO=([docs]="notes/agent-qc-docs.md")
QC_PORTS="3999"
EOF
echo 'ORG="wrong"' >"$T/cfg-b/projects/acme.env"
cat >"$T/cfg-b/projects/beta.env" <<'EOF'
ORG="beta"
declare -A REPO_ROOT=([gadget]="$HOME/nowhere")
BRIEF_TEMPLATE="$HERE/prompts/beta-brief.md"
EOF
echo ': "${SYSTEM_MANAGER_WORKSPACE:=Acme-Ops}"' >"$T/cfg-a/config.env"
echo 'Custom brief {{REF}} via {{ENGINE}}' >"$T/cfg-a/prompts/dispatch-brief.md"
printf '#!/usr/bin/env bash\n[[ "$1" == *docs* ]] && printf %%s extra-identity\n' >"$T/cfg-a/hooks/identity"
cat >"$T/cfg-a/hooks/qc" <<'EOF'
#!/usr/bin/env bash
echo "hook $* pr=${PDO_QC_PR:-} ref=${PDO_QC_REF:-} key=${PDO_QC_KEY:-} wt=${PDO_QC_WORKTREE:-} inst=${PDO_QC_INSTANCE:-} ports=${PDO_QC_PORTS:-}" >>"$SMOKE_LOG"
case "$1" in
  start) echo '{"db":"fake"}' >"$PDO_QC_STATE/hook-current.json" ;;
  wait) echo "qc: up (fake)" ;;
  status) echo ":3999 down" ;;
esac
EOF
chmod +x "$T/cfg-a/hooks/identity" "$T/cfg-a/hooks/qc"

# --- syntax ---
for f in "$BIN"/* "$ENGINE"/tests/*.sh; do
  [[ -f "$f" ]] || continue
  case "$(head -1 "$f")" in
    *bash*) check "bash -n $(basename "$f")" bash -n "$f" ;;
    *python3*) check "python compile $(basename "$f")" python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$f" ;;
  esac
done
check "bash -n lib.sh" bash -n "$BIN/lib.sh"
check "python compile pdo_config.py" python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$BIN/pdo_config.py"
for p in queue watch hibernate tmp-sweep browser-sweep pr-priority pr-agent fleet; do check "$p --help" "$BIN/$p" --help; done

# --- project resolution ---
cd "$T/repos/widget.git/7-feature" || exit 1
eq "detect from a worktree of a bare root" "$("$BIN/pdo-config" --name)" acme
cd "$T/repos/docs" && eq "detect from a plain clone" "$("$BIN/pdo-config" --name)" acme
cd "$T/elsewhere"
out="$("$BIN/pdo-config" --name 2>&1)"; rc=$?
eq "no match fails" "$rc" 1
has "no match lists known projects" "$out" "Known projects: acme beta"
eq "--project wins" "$("$BIN/pdo-config" --project beta --name)" beta
eq "PDO_PROJECT used when no --project" "$(PDO_PROJECT=beta "$BIN/pdo-config" --name)" beta
out="$("$BIN/pdo-config" --project nope --name 2>&1)"; has "unknown project fails with list" "$out" "unknown project 'nope'"
eq "first config dir wins" "$("$BIN/pdo-config" --project acme --json | jq -r .org)" acme
J="$("$BIN/pdo-config" --project acme --json)"
eq "hook resolved against its config dir" "$(jq -r .qc_hook <<<"$J")" "$T/cfg-a/hooks/qc"
eq "prompt found in a config dir" "$(jq -r .brief_template <<<"$J")" "$T/cfg-a/prompts/dispatch-brief.md"
eq "beta: \$HERE is its config dir" "$("$BIN/pdo-config" --project beta --json | jq -r .brief_template)" "$T/cfg-b/prompts/beta-brief.md"
eq "state dir from PDO_STATE_DIR" "$(jq -r .state_dir <<<"$J")" "$T/state"
eq "inbox defaults under state" "$(jq -r .inbox <<<"$J")" "$T/state/intake-inbox"
eq "self-managed repos" "$(jq -c .self_managed_repos <<<"$J")" '["docs"]'
eq "config.env install-wide default" "$(jq -r .system_manager_workspace <<<"$J")" Acme-Ops
eq "skill prefix default" "$(jq -r .route_skill.small <<<"$J")" "/pdo:project-small-feature-or-bug-fix"
eq "PDO_SKILL_PREFIX override" "$(PDO_SKILL_PREFIX=/ "$BIN/pdo-config" --project acme --json | jq -r .orchestrate_skill)" "/project-orchestrate"
eq "label defaults" "$(jq -r '.label_qc_ready + "|" + .cwt_status + "|" + (.p_labels | join(","))' <<<"$J")" "ready for QC|Claude Work This|P1-urgent,P2-high,P3-medium,P4-low"
eq "qc ports" "$(jq -c .qc_ports <<<"$J")" "[3999]"
eq "QC-stage label defaults" "$(jq -r '[.label_merge_ready, .label_ux_skipped, .label_needs_ux, .label_qc_escalated] | join("|")' <<<"$J")" "Ready for Merge|UX testing skipped|needs UX review|QC escalated"
eq "agent QC off by default" "$(jq -c '[.agent_qc_ports, .agent_qc_repos, .agent_qc_max_rounds]' <<<"$J")" '[[],["widget"],2]'
eq "CARRY_LABELS with commas keeps spaces" "$(CARRY_LABELS="client-requested, needs UX review" "$BIN/pdo-config" --project acme --json | jq -c .carry_labels)" '["client-requested","needs UX review"]'
eq "CARRY_LABELS with spaces still splits" "$(CARRY_LABELS="a b" "$BIN/pdo-config" --project acme --json | jq -c .carry_labels)" '["a","b"]'
check "agent-qc refuses while agent QC is off" bash -c '! "$0/agent-qc" queue' "$BIN"
eq "AGENT_QC_NOTES_BY_REPO resolved against its config dir" "$(jq -r .agent_qc_notes_by_repo.docs <<<"$J")" "$T/cfg-a/notes/agent-qc-docs.md"
eq "agent-qc notes: a repo's own notes" "$(AGENT_QC_PORTS=3998 AGENT_QC_NOTES=notes/all.md "$BIN/agent-qc" notes docs --project acme)" "$T/cfg-a/notes/agent-qc-docs.md"
eq "agent-qc notes: others fall back to AGENT_QC_NOTES" "$(AGENT_QC_PORTS=3998 AGENT_QC_NOTES=notes/all.md "$BIN/agent-qc" notes widget --project acme)" "$T/cfg-a/notes/all.md"
AGENT_QC_PORTS=3998 "$BIN/agent-qc" notes widget --project acme >/dev/null 2>&1; eq "agent-qc notes: none exits 1" "$?" 1
check "agent-qc notes: unknown repo fails" bash -c '! AGENT_QC_PORTS=3998 "$0/agent-qc" notes nope --project acme' "$BIN"
# recycle-agent-qc: restart the QC Agent between PRs, only when its turn is over and no PR is in progress
RQ="$T/recycle"; mkdir -p "$RQ/state/agent-qc"
echo '{"result":{"workspaces":[{"label":"QC Agent (acme)","workspace_id":"wQ"}]}}' >"$RQ/ws.json"
echo '{"result":{"agents":[{"workspace_id":"wQ","agent":"claude","pane_id":"wQ:p1","agent_status":"idle"}]}}' >"$RQ/agents.json"
R=(env PDO_STATE_DIR="$RQ/state" SMOKE_HERDR_WS="$RQ/ws.json" SMOKE_HERDR_AGENTS="$RQ/agents.json" RECYCLE_SETTLE_SEC=0 RECYCLE_EXIT_WAIT=3 AGENT_QC_PORTS=3998)
eq "recycle-agent-qc: AGENT_QC_RECYCLE=0 turns it off" "$("${R[@]}" AGENT_QC_RECYCLE=0 "$BIN/recycle-agent-qc" --project acme)" "recycle is off (AGENT_QC_RECYCLE=0)"
: >"$SMOKE_LOG"; out="$("${R[@]}" "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: idle, nothing in progress -> /exit" grep -qx "herdr agent prompt wQ:p1 /exit" "$SMOKE_LOG"
eq "recycle-agent-qc: ... but an agent that won't exit isn't relaunched" "$(grep -c "pane run" "$SMOKE_LOG")" 0
check "recycle-agent-qc: ... and says so" grep -q "failed: the QC Agent didn't exit" <<<"$out"
: >"$SMOKE_LOG"; out="$("${R[@]}" SMOKE_HERDR_EXIT=1 SMOKE_HERDR_PANE=wQ:p1 DEFAULT_MODEL=opus "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: exits, then relaunches the loop in the same pane" grep -q "herdr pane run wQ:p1 .*claude.*--model.*/loop.*project-agent-qc.*project=acme" "$SMOKE_LOG"
check "start-agent-qc: the loop runs on LOOP_MODEL, not DEFAULT_MODEL" grep -q "herdr pane run wQ:p1 .*--model claude-sonnet-5-5 " "$SMOKE_LOG"
eq "LOOP_MODEL can be overridden, and leaves DEFAULT_MODEL alone" "$(LOOP_MODEL=opus "$BIN/project-env" --project acme LOOP_MODEL) $("$BIN/project-env" --project acme DEFAULT_MODEL)" "opus opus"
check "start-orchestrator uses LOOP_MODEL" grep -q 'MODEL:-$LOOP_MODEL' "$BIN/start-orchestrator"
check "start-agent-qc: no remote control for the QC Agent" bash -c "! grep 'herdr pane run wQ:p1' '$SMOKE_LOG' | grep -q -- --remote-control"
check "recycle-agent-qc: ... and logs it" grep -q "QC Agent running in workspace" <<<"$out"
printf '  The following will stop when you exit:\n  \xe2\x9d\xaf 1. Exit and stop tasks\n    3. Stay\n' >"$RQ/dialog.txt"
: >"$SMOKE_LOG"; out="$("${R[@]}" SMOKE_HERDR_SCREEN="$RQ/dialog.txt" "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: an exit dialog that won't confirm -> Esc (Stay), not left stuck" grep -qx "herdr pane send-keys wQ:p1 esc" "$SMOKE_LOG"
check "recycle-agent-qc: ... and says so" grep -q "chose Stay, so its loop keeps running" <<<"$out"
cp "$RQ/agents.json" "$RQ/agents.keep"
: >"$SMOKE_LOG"; out="$("${R[@]}" SMOKE_HERDR_SCREEN="$RQ/dialog.txt" SMOKE_HERDR_DIALOG_EXIT=1 SMOKE_HERDR_PANE=wQ:p1 "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: the exit dialog is confirmed with Enter, then the loop relaunches" bash -c 'grep -qx "herdr pane send-keys wQ:p1 enter" "$0" && grep -q "herdr pane run wQ:p1 " "$0"' "$SMOKE_LOG"
cp "$RQ/agents.keep" "$RQ/agents.json"
: >"$SMOKE_LOG"; out="$("${R[@]}" SMOKE_HERDR_PROMPT_FAIL=1 "$BIN/recycle-agent-qc" --project acme --foreground)"; rc=$?
eq "recycle-agent-qc: herdr refuses /exit -> a logged skip, exit 0" "$rc $(grep -c 'skip: herdr refused the /exit prompt' <<<"$out")" "0 1"
exec 8>"$RQ/state/agent-qc/recycle.lock"; python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_EX)'
: >"$SMOKE_LOG"; out="$("${R[@]}" "$BIN/recycle-agent-qc" --project acme --foreground)"
exec 8>&-
check "recycle-agent-qc: a second run while one waits -> skip, no /exit" bash -c '! grep -q "agent prompt" "$0"' "$SMOKE_LOG"
check "recycle-agent-qc: ... and says why" grep -q "skip: another recycle is already waiting" <<<"$out"
echo '{"repo":"widget","pr":7}' >"$RQ/state/agent-qc/in-progress.json"
: >"$SMOKE_LOG"; out="$("${R[@]}" "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: a PR in progress -> no restart" bash -c '! grep -q "agent prompt" "$0"' "$SMOKE_LOG"
check "recycle-agent-qc: ... and says why" grep -q "skip: a PR is still in progress" <<<"$out"
rm "$RQ/state/agent-qc/in-progress.json"
sed -i 's/"idle"/"working"/' "$RQ/agents.json"
: >"$SMOKE_LOG"; out="$("${R[@]}" "$BIN/recycle-agent-qc" --project acme --foreground)"
check "recycle-agent-qc: still working -> no restart" bash -c '! grep -q "agent prompt" "$0"' "$SMOKE_LOG"
out="$("${R[@]}" SMOKE_HERDR_WS=/dev/null "$BIN/recycle-agent-qc" --project acme --foreground 2>&1)"
check "recycle-agent-qc: no QC Agent tab or workspace -> skip" grep -q "skip: no tab or workspace" <<<"$out"
out="$("${R[@]}" "$BIN/recycle-agent-qc" --project acme)"
check "recycle-agent-qc: detaches by default" grep -q "will restart the QC Agent once this turn ends" <<<"$out"
eq "default state dir" "$(env -u PDO_STATE_DIR "$BIN/pdo-config" --state-dir)" "$T/home/.local/state/project-dev-orchestration"
eq "python state_dir agrees" "$(env -u PDO_STATE_DIR python3 -c "import sys; sys.path.insert(0, '$BIN'); import pdo_config; print(pdo_config.state_dir())")" "$T/home/.local/state/project-dev-orchestration"
eq "python load() agrees" "$(python3 -c "import sys; sys.path.insert(0, '$BIN'); import pdo_config; c = pdo_config.load('acme'); print(c['org'], pdo_config.ref(c, 'widget', 3), pdo_config.ref(c, 'docs', 4))")" "acme #3 docs#4"

# --- project-env ---
cd "$T/repos/widget.git/7-feature"
eq "project-env KEY" "$("$BIN/project-env" PRIMARY_REPO)" widget
eq "project-env map entry" "$("$BIN/project-env" 'REPO_ROOT[docs]')" "$T/repos/docs"
has "project-env all keys" "$("$BIN/project-env")" "REPO_ROOT[widget]=$T/repos/widget.git"
"$BIN/project-env" NO_SUCH_KEY >/dev/null 2>&1; eq "project-env unknown key exits 1" "$?" 1
eq "project-env FIXTURE_EXT_BY_REPO entry" "$("$BIN/project-env" 'FIXTURE_EXT_BY_REPO[docs]')" .dump
eq "project-env AGENT_QC_NOTES_BY_REPO entry" "$("$BIN/project-env" 'AGENT_QC_NOTES_BY_REPO[docs]')" "$T/cfg-a/notes/agent-qc-docs.md"
mkdir -p "$T/unregistered"
eq "project-env: the inbox and state dir resolve in a repo no project holds" "$(cd "$T/unregistered" && "$BIN/project-env" PDO_INBOX && "$BIN/project-env" PDO_STATE_DIR)" "$T/state/intake-inbox
$T/state"
has "project-env: ... any other key still fails there" "$(cd "$T/unregistered" && "$BIN/project-env" ORG 2>&1)" "no project matches"
has "project-env: ... and an unknown --project still fails for them" "$(cd "$T/unregistered" && "$BIN/project-env" --project nope PDO_INBOX 2>&1)" "unknown project 'nope'"
out="$("$BIN/project-env" --board 2>&1)"
has "project-env --board prints the board node id" "$out" "BOARD_ID=PVT_b7"
has "project-env --board prints Status option ids" "$out" "STATUS_OPTION[Claude Work This]=o2"
out="$("$BIN/project-env" --project beta --board 2>&1)"; has "project-env --board without a board fails clearly" "$out" "no PROJECT_NUMBER"

eq "QC_SKILL default is the human-review skill (renamed from project-qc-review in 0.14)" "$("$BIN/project-env" --project acme QC_SKILL)" "/pdo:project-human-review"
check "the old project-qc-review skill is gone" test ! -e "$ENGINE/skills/project-qc-review"

# --- identity wrapper ---
w="$(cd "$T" && bash -c "source '$BIN/lib.sh'; PROJECT=acme; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; pdo_finalize; identity_wrapper '$T/repos/widget.git'")"
eq "identity: no GH_USER, no hook output = no wrapper" "$w" ""
w="$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; GH_USER=octo; pdo_finalize; identity_wrapper '$T/repos/docs'")"
eq "identity: GH_USER pin + hook word" "$w" "$BIN/with-gh-user --user octo extra-identity"
c="$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; GH_USER=octo; pdo_finalize; agent_command '$T/repos/widget.git' 'Acme-12 x' opus 'do it' --resume s1")"
has "launch command marks the agent dispatched" "$c" "env PDO_DISPATCHED=1 $BIN/with-gh-user --user octo claude --resume s1 --remote-control"
c2="$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; pdo_finalize; PDO_NO_REAP=1 agent_command '$T/repos/widget.git' 'Orchestrator (acme)' opus 'loop'")"
has "PDO_NO_REAP=1 launches exempt from the memory reaper" "$c2" "env PDO_DISPATCHED=1 CLAUDE_CODE_DISABLE_BG_SHELL_PRESSURE_REAP=1 "
c3="$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; AGENT_ENV='OMC_SKIP_HOOKS=keyword-detector bogus X_1=a=b'; pdo_finalize; agent_command '$T/repos/widget.git' 'Acme-12 x' opus 'do it'" 2>&1)"
has "AGENT_ENV words go into the launch env" "$c3" "env PDO_DISPATCHED=1 OMC_SKIP_HOOKS=keyword-detector X_1=a=b claude "
has "AGENT_ENV skips a word that isn't NAME=VALUE" "$c3" "skipped 'bogus'"
check "AGENT_ENV unset adds nothing" bash -c "! grep -q OMC_SKIP_HOOKS <<<'$c'"
check "agents launch reapable by default" bash -c "! grep -q DISABLE_BG_SHELL_PRESSURE_REAP <<<'$c'"
check "start-orchestrator launches exempt (ORCHESTRATOR_NO_REAP)" grep -q 'PDO_NO_REAP="$ORCHESTRATOR_NO_REAP" launch_agent' "$BIN/start-orchestrator"
eq "with-gh-user without a login just runs" "$("$BIN/with-gh-user" printenv GH_TOKEN || echo unset)" unset
eq "with-gh-user --user pins GH_TOKEN" "$("$BIN/with-gh-user" --user octo printenv GH_TOKEN)" token-for-octo
cred() { printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 "$@" git credential fill 2>/dev/null | sed -n 's/^password=//p'; }
eq "with-gh-user pins git over HTTPS (gh credential helper)" "$(cred "$BIN/with-gh-user" --user octo)" token-for-octo
eq "with-gh-user without a login adds no git config" "$("$BIN/with-gh-user" printenv GIT_CONFIG_COUNT || echo unset)" unset
out="$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=hookbot "$BIN/with-gh-user" --user octo \
  bash -c 'echo "$GIT_CONFIG_COUNT $GIT_CONFIG_KEY_0 $GIT_CONFIG_KEY_2 $(git config user.name)"')"
eq "with-gh-user appends after existing GIT_CONFIG_* entries" "$out" "3 user.name credential.https://github.com.helper hookbot"
eq "with-gh-user + an outer wrapper's GIT_CONFIG_* still authenticates" \
  "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=hookbot cred "$BIN/with-gh-user" --user octo)" token-for-octo
eq "with-gh-user leaves an outer wrapper's github.com helper in charge" \
  "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0='!f() { cat >/dev/null; echo username=u; echo password=outer; }; f' \
     cred "$BIN/with-gh-user" --user octo)" outer
eq "with-gh-user keeps the outer count when it adds nothing" \
  "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=x "$BIN/with-gh-user" --user octo printenv GIT_CONFIG_COUNT)" 1

# --- every script pins GH_USER (pdo_finalize / pdo_config.load) ---
pin() { (cd "$T" && env "$@" bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; pdo_finalize; echo \"\${GH_TOKEN:-unset} \${PDO_GH_PIN:-unset}\"" 2>&1); }
eq "pin: GH_USER pins GH_TOKEN" "$(pin GH_USER=octo)" "token-for-octo octo"
eq "pin: no GH_USER, no pin" "$(pin)" "unset unset"
eq "pin: a token a person set wins" "$(pin GH_USER=octo GH_TOKEN=mine)" "mine unset"
eq "pin: GITHUB_TOKEN counts as set" "$(pin GH_USER=octo GITHUB_TOKEN=mine)" "unset unset"
eq "pin: another login's engine pin is replaced" "$(pin GH_USER=octo GH_TOKEN=token-for-gbot PDO_GH_PIN=gbot)" "token-for-octo octo"
has "pin: a login gh lacks warns and runs unpinned" "$(pin GH_USER=nobody)" "warning: no gh token for GH_USER=nobody"
eq "pin: git over HTTPS too" "$(cd "$T" && GH_USER=octo bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; pdo_finalize; printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null | sed -n 's/^password=//p'")" token-for-octo
eq "pin: python load() pins too" "$(cd "$T" && GH_USER=octo python3 -c "import os, sys; sys.path.insert(0, '$BIN'); import pdo_config; pdo_config.load('acme'); print(os.environ['GH_TOKEN'], os.environ['PDO_GH_PIN'], os.environ['GIT_CONFIG_COUNT'])")" "token-for-octo octo 2"
eq "pin: python keeps a person's token with an empty PDO_GH_PIN" "$(cd "$T" && GH_USER=octo GH_TOKEN=mine PDO_GH_PIN= python3 -c "import os, sys; sys.path.insert(0, '$BIN'); import pdo_config; pdo_config.load('acme'); print(os.environ['GH_TOKEN'])")" mine
eq "pin: python keeps a person's token" "$(cd "$T" && GH_USER=octo GH_TOKEN=mine python3 -c "import os, sys; sys.path.insert(0, '$BIN'); import pdo_config; pdo_config.load('acme'); print(os.environ['GH_TOKEN'])")" mine

# --- /project-setup never writes a versioned plugin-cache engine path into AGENTS.md ---
check "AGENTS template: a variant that names no engine path" grep -q '^<!-- pdo-on-PATH variant (names no path): -->$' "$ENGINE/templates/AGENTS-workflow-section.md"
check "setup skill: pdo on PATH = no path; never the plugin cache" grep -q 'no `/plugins/cache/` segment and no version directory' "$ENGINE/skills/project-setup/SKILL.md"

# --- intake inbox ---
out="$("$BIN/intake-submit" "Acme-12 smoke" "a report")"
f="${out#queued for intake: }"
has "intake-submit into the state inbox" "$f" "$T/state/intake-inbox/"
check "intake report written" grep -q "from: Acme-12 smoke" "$f"
out="$(INTAKE_INBOX="$T/legacy-inbox" "$BIN/intake-submit" ws "r2")"; has "INTAKE_INBOX honoured" "$out" "$T/legacy-inbox/"
out="$(INTAKE_INBOX="$T/legacy-inbox" PDO_INBOX="$T/new-inbox" "$BIN/intake-submit" ws "r3")"; has "PDO_INBOX beats INTAKE_INBOX" "$out" "$T/new-inbox/"
echo "" | "$BIN/intake-submit" ws >/dev/null 2>&1; eq "empty report refused" "$?" 1
# the reporting bar: dedup, one report per run, the soft cap
printf 'widget#41\tExport sort ignores facility name casing\n' >"$T/open-issues"
err="$(SMOKE_OPEN_ISSUES="$T/open-issues" PDO_INBOX="$T/bar-inbox" "$BIN/intake-submit" --project acme "Acme-50 a" "## Export sort ignores facility casing [user-visible]" 2>&1 >/dev/null)"
has "intake-submit: warns on a likely duplicate issue" "$err" "possible duplicate of open issue widget#41"
check "intake-submit: records the auto search" grep -q "^checked: auto" "$T"/bar-inbox/*acme-50-a*.md
err="$(PDO_INBOX="$T/bar-inbox" "$BIN/intake-submit" --checked none "Acme-51 b" "## Export sort ignores facility casing [data]" 2>&1 >/dev/null)"
has "intake-submit: warns on a matching pending report" "$err" "a pending report already covers"
check "intake-submit: records --checked" grep -q "^checked: none" "$T"/bar-inbox/*acme-51-b*.md
err="$(PDO_INBOX="$T/bar-inbox" "$BIN/intake-submit" --checked '#9' --append "Acme-51 b" $'## one [data]\n## two\n## three [security]\n## four [edge-case]' 2>&1)"
has "intake-submit: --append adds to the pending report" "$err" "appended to your pending report"
has "intake-submit: soft cap warns past 3" "$err" "4 defects"
has "intake-submit: untagged defect warned" "$err" "no [severity] tag"
eq "intake-submit: --append made no new file" "$(ls "$T/bar-inbox" | grep -c acme-51-b)" 1
err="$(PDO_INBOX="$T/bar-inbox" "$BIN/intake-submit" --checked none "Acme-51 b" "## x [data]" 2>&1 >/dev/null)"
has "intake-submit: a second report hints --append" "$err" "use --append"
PDO_INBOX="$T/bar-inbox" "$BIN/intake-submit" --checked 'maybe' ws "r" >/dev/null 2>&1; eq "intake-submit: bad --checked refused" "$?" 1

# --- herdr-agent draft: a person's unsent text vs Claude Code's dim suggestion ---
R=$'\e[0m' DIM=$'\e[2m' GREY=$'\e[38;2;136;136;136m' RULE="────────────"
printf '%s\n' "${R}${GREY}❯ /reload-plugins${R}" "${R}${GREY}${RULE}${R}" $'❯ '"${R}${DIM}go with your recommendations${R}" "${R}${GREY}${RULE}${R}" "  ${DIM}branch: main${R}" >"$T/screen-ghost"
printf '%s\n' "${R}${GREY}${RULE}${R}" $'❯ '"merge it after lunch${R}" "${R}${GREY}${RULE}${R}" "  ${DIM}branch: main${R}" >"$T/screen-draft"
printf '%s\n' "${R}${GREY}${RULE}${R}" " Which phases first?" $'❯ '"1. Phases 1–3 now (Recommended)${R}" "  2. Phase 1 only" "  3. Type something." "${R}${GREY}${RULE}${R}" " Enter to select · ↑/↓ to navigate · Esc to cancel" >"$T/screen-menu"
eq "draft: a question menu's cursor is not the input box" "$(SMOKE_HERDR_SCREEN="$T/screen-menu" "$BIN/herdr-agent" draft --pane wX:p1; echo $?)" 1
printf '%s\n' "${R}${GREY}${RULE}${R}" $'❯ '"1. merge it after lunch${R}" "${R}${GREY}${RULE}${R}" >"$T/screen-numdraft"
eq "draft: a numbered draft with no menu is still a draft" "$(SMOKE_HERDR_SCREEN="$T/screen-numdraft" "$BIN/herdr-agent" draft --pane wX:p1)" "draft: 1. merge it after lunch"
out="$(SMOKE_HERDR_SCREEN="$T/screen-ghost" "$BIN/herdr-agent" draft --pane wX:p1)"; rc=$?
eq "draft: Claude Code's dim suggestion is not a draft" "$rc" 1
eq "draft: the suggestion is reported as one" "$out" "suggestion: go with your recommendations"
out="$(SMOKE_HERDR_SCREEN="$T/screen-draft" "$BIN/herdr-agent" draft --pane wX:p1)"; rc=$?
eq "draft: a person's unsent text is a draft" "$rc" 0
eq "draft: the draft text" "$out" "draft: merge it after lunch"
eq "draft: unknown agent" "$("$BIN/herdr-agent" draft "Nobody (x)" >/dev/null; echo $?)" 2
echo '{"result":{"workspaces":[{"label":"acme","workspace_id":"wX"}]}}' >"$T/draft-ws.json"
echo '{"result":{"tabs":[{"label":"Orchestrator (acme)","number":1,"workspace_id":"wX","tab_id":"wX:t1"}]}}' >"$T/draft-tabs.json"
echo '{"result":{"agents":[{"agent":"claude","name":"orchestrator-acme","workspace_id":"wX","tab_id":"wX:t1","pane_id":"wX:p1","agent_status":"idle"}]}}' >"$T/draft-agents.json"
out="$(SMOKE_HERDR_WS="$T/draft-ws.json" SMOKE_HERDR_TABS="$T/draft-tabs.json" SMOKE_HERDR_AGENTS="$T/draft-agents.json" SMOKE_HERDR_SCREEN="$T/screen-draft" "$BIN/herdr-agent" draft orchestrator-acme)"
eq "draft: herdr's agent name works too" "$out" "draft: merge it after lunch"

# --- floor ---
eq "floor unset" "$("$BIN/floor")" none
"$BIN/floor" p2 >/dev/null; eq "floor set" "$(cat "$T/state/acme-floor")" P2
eq "floor shown" "$("$BIN/floor" --project acme)" P2
"$BIN/floor" clear >/dev/null; eq "floor cleared" "$("$BIN/floor")" none
"$BIN/floor" P9 >/dev/null 2>&1; eq "bad floor refused" "$?" 1
cd "$T/elsewhere"; "$BIN/floor" >/dev/null 2>&1; eq "floor outside any project fails" "$?" 1
cd "$T/repos/widget.git/7-feature"

# --- slots ---
slotcfg() { "$BIN/pdo-config" --project acme --json | jq -c '[.max_active, .max_active_by_repo]'; }
base_slots="$(slotcfg)"
eq "slots unset" "$("$BIN/slots")" none
"$BIN/slots" 5 >/dev/null; eq "slots: the project limit reaches the config" "$(slotcfg | jq -c '.[0]')" 5
eq "slots: queue sees it" "$("$BIN/queue" --project acme --json 2>/dev/null | jq -c '.max_active')" 5
eq "slots: watch sees it" "$("$BIN/watch" --project acme --peek 2>/dev/null | jq -c '[.max_active, .free_slots]')" '[5,5]'
"$BIN/slots" 4 --repo widget >/dev/null; eq "slots: a repo limit joins the project's" "$("$BIN/slots" | sort | paste -sd' ')" '*=5 widget=4'
eq "slots: the repo limit reaches the config" "$(slotcfg | jq -c '.[1].widget')" 4
"$BIN/slots" 2 --repo widget >/dev/null; eq "slots: setting again replaces" "$("$BIN/slots" | grep -c widget=)" 1
"$BIN/slots" 6 >/dev/null 2>&1; eq "slots: a project number is refused beside repo limits" "$?" 1
eq "slots: --all lists by project" "$("$BIN/slots" --all | sort | paste -sd' ')" 'acme: *=5 acme: widget=2'
for bad in 0 100 x -3; do "$BIN/slots" "$bad" >/dev/null 2>&1; eq "slots: '$bad' refused" "$?" 1; done
"$BIN/slots" 5 --repo nope >/dev/null 2>&1; eq "slots: unknown repo refused" "$?" 1
"$BIN/slots" 5 --all >/dev/null 2>&1; eq "slots: --all never sets" "$?" 1
"$BIN/slots" clear --all >/dev/null; eq "slots: clear --all restores the env's limits" "$("$BIN/slots") $(slotcfg)" "none $base_slots"
printf 'ORG=o\ndeclare -A REPO_ROOT=([r]="%s")\nPRIMARY_REPO=r\nPDO_STATE_DIR="%s"\n' "$T/elsewhere" "$T/state-own" >"$(dirname "$("$BIN/pdo-config" --project acme --env-file)")/ownstate.env"
"$BIN/slots" 5 --project acme >/dev/null; "$BIN/slots" 4 --project ownstate >/dev/null
eq "slots: a project with its own state dir keeps it there" "$(cat "$T/state-own/ownstate-slots")" '*=4'
eq "slots: --all finds it" "$("$BIN/slots" --all | sort | paste -sd' ')" 'acme: *=5 ownstate: *=4'
"$BIN/slots" clear --all >/dev/null; eq "slots: clear --all clears it too" "$("$BIN/slots" --all; ls "$T/state-own")" none
rm -f "$(dirname "$("$BIN/pdo-config" --project acme --env-file)")/ownstate.env"
printf 'junk\n=7\nwidget=abc\n' >"$T/state/acme-slots"; eq "slots: a damaged file changes nothing" "$(slotcfg)" "$base_slots"; rm -f "$T/state/acme-slots"
eq "slots: a running watcher follows a change" "$(cd "$BIN" && python3 - "$BIN/slots" 2>&1 <<'PY'
import importlib.machinery, importlib.util, subprocess, sys
sys.dont_write_bytecode = True
l = importlib.machinery.SourceFileLoader("w", "watch"); w = importlib.util.module_from_spec(importlib.util.spec_from_loader("w", l)); l.exec_module(w)
out = []
def go(*a):
    if a: subprocess.run([sys.argv[1], *a, "--project", "acme"], check=True, stdout=subprocess.DEVNULL)
    w.load_repos("acme"); out.append(w.MAX_ACTIVE)
go(); go("7"); go("4"); go("clear")
print(out)
PY
)" "[3, 7, 4, 3]"

# --- rebase-mark ---
"$BIN/rebase-mark" widget-12 >/dev/null; "$BIN/rebase-mark" widget-12 >/dev/null
eq "rebase-mark counts" "$(cat "$T/state/rebase/widget-12")" 2

# --- spawn --dry-run (fake gh: issue 12 is an open Bug) ---
jq -n '{number: 12, state: "open", title: "Fix the widget crash on save", html_url: "https://github.com/acme/widget/issues/12",
  body: "It crashes.", assignees: [], labels: [{name: "P2-high"}], type: {name: "Bug"}}' >"$T/issue12.json"
out="$("$BIN/spawn" widget 12 --dry-run 2>&1)"
eq "spawn dry-run route" "$(jq -r .route <<<"$out" 2>/dev/null)" small
eq "spawn dry-run branch" "$(jq -r .branch <<<"$out" 2>/dev/null)" "fix/12-widget-crash-save"
eq "spawn dry-run worktree" "$(jq -r .worktree <<<"$out" 2>/dev/null)" "$T/repos/widget.git/12-widget-crash-save"
has "spawn dry-run prompt names the skill" "$(jq -r .prompt <<<"$out" 2>/dev/null)" "/pdo:project-small-feature-or-bug-fix Work acme/widget#12"
check "spawn dry-run logged no failure" test ! -e "$T/state/spawn-failures.jsonl"
# BRANCH_PREFIX: issue type, then labels, else default
jq '.type = null | .labels = [{name: "P2-high"}, {name: "Bug"}]' "$T/issue12.json" >"$T/issue12-nt.json"
cp "$T/issue12.json" "$T/issue12-typed.json"; cp "$T/issue12-nt.json" "$T/issue12.json"
eq "no type: the bug label gives fix/" "$("$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "fix/12-widget-crash-save"
jq '.labels = [{name: "task"}]' "$T/issue12-nt.json" >"$T/issue12.json"
eq "no type, no mapped label: default feat/" "$("$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "feat/12-widget-crash-save"
eq "BRANCH_PREFIX maps a label" "$(BRANCH_PREFIX="bug=fix Task=chore default=feat" "$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "chore/12-widget-crash-save"
eq "BRANCH_PREFIX default entry" "$(BRANCH_PREFIX="default=work" "$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "work/12-widget-crash-save"
jq '.type = {name: "Feature"} | .labels = [{name: "bug"}]' "$T/issue12-nt.json" >"$T/issue12.json"
eq "the type is matched before labels" "$(BRANCH_PREFIX="feature=feat bug=fix" "$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "feat/12-widget-crash-save"
eq "a typed issue's labels are not read (a bug label on a Feature stays feat/)" "$("$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .branch)" "feat/12-widget-crash-save"
echo 'if [[ -n "${SMOKE_LANE:-}" ]]; then declare -A BASE_LANE=([widget:feat/api]="docs" [widget:main]="docs"); fi' >>"$T/cfg-a/projects/acme.env"
# a base:<branch> label spawns on that lane (BASE_LANE), once the branch exists on origin
jq '.labels = [{name: "P2-high"}, {name: "base:feat/api"}]' "$T/issue12-typed.json" >"$T/issue12.json"
has "spawn: a base: label that isn't a BASE_LANE is refused" "$("$BIN/spawn" widget 12 --dry-run 2>&1)" "BASE_LANE has no widget:feat/api"
has "spawn: ... and a lane missing on origin" "$(SMOKE_LANE=1 "$BIN/spawn" widget 12 --dry-run 2>&1)" "no branch feat/api on origin"
git -C "$T/origin.git" branch -q feat/api main
eq "spawn: a lane issue is based on the lane" "$(SMOKE_LANE=1 "$BIN/spawn" widget 12 --dry-run 2>/dev/null | jq -r .base)" "origin/feat/api"
cp "$T/issue12-typed.json" "$T/issue12.json"
cp "$T/issue12-typed.json" "$T/issue12.json"
eq "branch_prefix in the JSON config" "$("$BIN/pdo-config" --project acme --json | jq -c .branch_prefix)" '{"bug":"fix","default":"feat"}'
GH_USER=octo SMOKE_TOKEN_LOG="$T/tokens.log" "$BIN/spawn" widget 12 --dry-run >/dev/null 2>&1
eq "spawn reads the issue as GH_USER (no with-gh-user wrapping)" "$(grep -c '^token-for-octo api repos/acme/widget/issues/12$' "$T/tokens.log")" 1
SMOKE_TOKEN_LOG="$T/tokens-q.log" GH_USER=octo "$BIN/queue" --json >/dev/null 2>&1
eq "queue (python) reads the board as GH_USER" "$(grep -c '^token-for-octo api graphql --paginate -f query=query queueBoard' "$T/tokens-q.log")" 1
# the base is origin's default branch, whatever it is called
git clone -q --bare "$T/repos/widget.git" "$T/trunk-origin.git"; git -C "$T/trunk-origin.git" branch -m main trunk; git -C "$T/trunk-origin.git" symbolic-ref HEAD refs/heads/trunk
git clone -q --bare "$T/trunk-origin.git" "$T/trunk-bare.git"; git clone -q "$T/trunk-origin.git" "$T/trunk-clone"
db() { bash -c 'source "$1/lib.sh"; pdo_default_branch "$2"' _ "$BIN" "$1"; }
eq "default branch: from a clone, a bare clone that must ask origin, and main when unknown" "$(db "$T/trunk-clone") $(db "$T/trunk-bare.git") $(db "$T")" "trunk trunk main"
eq "spawn: neither route assumes main" "$(grep -c 'origin/main' "$BIN/spawn")" 0
"$BIN/spawn" nosuchrepo 12 >/dev/null 2>&1
check "spawn failure is logged" grep -q '"repo":"nosuchrepo"' "$T/state/spawn-failures.jsonl"

# --- WORKTREE_PARENT: the bare root, or "<clone>-worktrees" next to a plain clone ---
eq "worktree parent: bare root / next to a plain clone" "$("$BIN/pdo-config" --project acme --json | jq -c ".worktree_parent | [.widget, .docs]")" "[\"$T/repos/widget.git\",\"$T/repos/docs-worktrees\"]"
eq "project-env WORKTREE_PARENT entry" "$("$BIN/project-env" --project acme 'WORKTREE_PARENT[docs]')" "$T/repos/docs-worktrees"
eq "spawn in a plain clone: the worktree lands outside the checkout" "$("$BIN/spawn" docs 12 --dry-run 2>/dev/null | jq -r .worktree)" "$T/repos/docs-worktrees/12-widget-crash-save"
eq "WORKTREE_PARENT override (~/ expanded)" "$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; declare -A WORKTREE_PARENT=([docs]='~/wt'); pdo_finalize; echo \"\${WORKTREE_PARENT[docs]} \${WORKTREE_PARENT[widget]}\"")" "$HOME/wt $T/repos/widget.git"
has "WORKTREE_PARENT as a scalar is refused" "$(cd "$T" && bash -c "source '$BIN/lib.sh'; pdo_resolve_project acme; HERE=\"\$PDO_ENV_DIR\" source \"\$PDO_ENV_FILE\"; WORKTREE_PARENT=/x; pdo_finalize" 2>&1)" "WORKTREE_PARENT must be a map"

# --- claim: managed-by label, claim comment, CLAIM_ASSIGNS, release ---
eq "MANAGER_SLUG defaults to a slug of MANAGER" "$("$BIN/project-env" --project acme MANAGER_SLUG)" orchestrator-acme
eq "CLAIM_ASSIGNS defaults to 0" "$("$BIN/project-env" --project acme CLAIM_ASSIGNS)" 0
eq "MANAGER_SLUG override is slugged" "$(MANAGER_SLUG="Gov Team" "$BIN/project-env" --project acme MANAGER_SLUG)" gov-team
eq "claim_label in the JSON config" "$("$BIN/pdo-config" --project acme --json | jq -r .claim_label)" managed-by:orchestrator-acme
: >"$SMOKE_LOG"; rm -f "$T/state/agents/widget-12.json"
out="$("$BIN/claim" widget 12 --agent "widget-12 crash fix" 2>&1)"; rc=$?
eq "claim exit" "$rc" 0
has "claim reports the label and comment" "$out" "managed-by:orchestrator-acme, comment 9001"
check "claim created the missing label with its description" grep -q 'label create managed-by:orchestrator-acme -R acme/widget --color c5def5 --description Worked by agents of Orchestrator (acme)' "$SMOKE_LOG"
check "claim added the label" grep -q 'api repos/acme/widget/issues/12/labels -f labels\[\]=managed-by:orchestrator-acme' "$SMOKE_LOG"
check "claim posted the claim comment" grep -q 'comments -f body=Claimed by widget-12 crash fix (manager: Orchestrator (acme)). Coordinate through that manager' "$SMOKE_LOG"
eq "claim does not self-assign by default" "$(grep -c 'add-assignee' "$SMOKE_LOG")" 0
check "claim set the board Status" grep -q 'updateProjectV2ItemFieldValue' "$SMOKE_LOG"
eq "claim recorded the label and comment id" "$(jq -c '[.claim_label, .claim_comment_id, .claim_released_at]' "$T/state/agents/widget-12.json")" '["managed-by:orchestrator-acme",9001,null]'
: >"$SMOKE_LOG"
CLAIM_ASSIGNS=1 "$BIN/claim" widget 12 >/dev/null 2>&1
check "CLAIM_ASSIGNS=1 self-assigns" grep -q 'issue edit 12 -R acme/widget --add-assignee me' "$SMOKE_LOG"
eq "label exists now: not created twice" "$(grep -c 'label create' "$SMOKE_LOG")" 0
jq -n '{number: 13, state: "open", title: "Held elsewhere", node_id: "I_13", assignees: [], labels: [{name: "managed-by:lib-lead"}]}' >"$T/issue13.json"
out="$("$BIN/claim" widget 13 2>&1)"; rc=$?
eq "claim refuses another manager's label (exit 3)" "$rc" 3
has "claim names the other manager's label" "$out" "held by another manager (managed-by:lib-lead)"
out="$("$BIN/spawn" widget 13 --dry-run 2>&1)"; has "spawn refuses another manager's label" "$out" "held by another manager"
jq -n '{number: 80, state: "open", title: "Blocked epic", node_id: "I_80", assignees: [], labels: []}' >"$T/issue80.json"
out="$("$BIN/spawn" widget 80 --dry-run 2>&1)"; rc=$?
eq "spawn parks an issue with an open blocker (exit 5)" "$rc" 5
has "spawn names the open blocker" "$out" "blocked by acme/widget#5 (open)"
out="$("$BIN/spawn" widget 80 --ignore-blockers --dry-run 2>&1)"; rc=$?
eq "spawn --ignore-blockers passes the blocker check" "$rc" 0
jq -n '{number: 14, state: "open", title: "Mine already", node_id: "I_14", assignees: [{login: "me"}], labels: [{name: "managed-by:orchestrator-acme"}]}' >"$T/issue14.json"
out="$("$BIN/claim" widget 14 2>&1)"; rc=$?
eq "CLAIM_ASSIGNS=0: any assignee is a human lock (exit 3)" "$rc" 3
has "claim says the assignee is a human lock" "$out" "assigned to me (an assignee is a human lock)"
: >"$SMOKE_LOG"
out="$(CLAIM_ASSIGNS=1 "$BIN/claim" widget 14 --keep-status 2>&1)"; rc=$?
eq "CLAIM_ASSIGNS=1: the login's own assignment is the legacy claim" "$rc" 0
eq "re-claim with the label already on posts no second comment" "$(grep -c 'comments -f body=' "$SMOKE_LOG")" 0
eq "--keep-status leaves the board alone" "$(grep -c 'updateProjectV2ItemFieldValue' "$SMOKE_LOG")" 0
: >"$SMOKE_LOG"
out="$("$BIN/claim" --release widget 12 2>&1)"; rc=$?
eq "claim --release exit" "$rc" 0
check "release removed the label" grep -q 'api -X DELETE repos/acme/widget/issues/12/labels/managed-by%3Aorchestrator-acme' "$SMOKE_LOG"
check "release recorded claim_released_at" jq -e '.claim_released_at > 0' "$T/state/agents/widget-12.json"
eq "release keeps the assignee unless --unassign" "$(grep -c 'remove-assignee' "$SMOKE_LOG")" 0
"$BIN/claim" --release widget 12 --unassign >/dev/null 2>&1
check "release --unassign removes the login" grep -q 'remove-assignee me' "$SMOKE_LOG"

# --- spawn for real (fake herdr): metadata before the claim, claim retries, exit 6 ---
echo '{"result":{"workspaces":[{"label":"acme","workspace_id":"wH"}]}}' >"$T/sp-ws.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wH","tab_id":"wH:t9","pane_id":"wH:p9","agent_status":"working","agent_session":{"value":"sess-12"}}]}}' >"$T/sp-agents.json"
SP=(env SMOKE_HERDR_WS="$T/sp-ws.json" SMOKE_HERDR_AGENTS="$T/sp-agents.json" SMOKE_BOARD_FAILS="$T/board-fails" CLAIM_RETRY_SECS="0 0")
SPM="$T/state/agents/widget-12.json"
sp_reset() {
  git -C "$T/repos/widget.git" worktree remove --force "$T/repos/widget.git/12-crash-fix" 2>/dev/null
  git -C "$T/repos/widget.git" branch -D fix/12-crash-fix feat/12-crash-fix >/dev/null 2>&1
  rm -f "$SPM" "$T/state/spawn-failures.jsonl"; : >"$SMOKE_LOG"; echo "$1" >"$T/board-fails"
}
sp_reset 2
out="$("${SP[@]}" "$BIN/spawn" widget 12 --brief "crash fix" 2>"$T/sp.err")"; rc=$?
eq "spawn: a claim that fails twice is retried" "$rc $(jq -c '[.spawned, .claimed, .claim_error]' <<<"$out")" '0 [true,true,null]'
eq "spawn: ... metadata and claim both recorded" "$(jq -c '[.session_id, .claim_label]' "$SPM")" '["sess-12","managed-by:orchestrator-acme"]'
check "spawn: a command agent starts without Remote Control" bash -c "grep -q 'herdr pane run wH:p9 .*claude' '$SMOKE_LOG' && ! grep 'herdr pane run wH:p9' '$SMOKE_LOG' | grep -q -- --remote-control"
sp_reset 9
out="$("${SP[@]}" "$BIN/spawn" widget 12 --brief "crash fix" 2>"$T/sp.err")"; rc=$?
eq "spawn: a claim that keeps failing exits 6" "$rc $(jq -c '[.spawned, .claimed]' <<<"$out")" '6 [true,false]'
eq "spawn: ... after three tries" "$(cat "$T/board-fails")" 6
has "spawn: ... names the error" "$(cat "$T/sp.err")" "NOT claimed: unexpected end of JSON input"
has "spawn: ... and the command to claim it" "$(cat "$T/sp.err")" 'pdo claim widget 12 --project acme --agent "widget-12 crash fix"'
eq "spawn: ... the running agent is tracked" "$(jq -c '[.pane_id, .claim_label]' "$SPM")" '["wH:p9",null]'
check "spawn: ... its worktree and tab stay" bash -c "test -d '$T/repos/widget.git/12-crash-fix' && ! grep -q 'herdr tab close' '$SMOKE_LOG'"
check "spawn: ... and it isn't logged as a spawn failure" test ! -e "$T/state/spawn-failures.jsonl"
sp_reset 0
: >"$SMOKE_LOG"
"$BIN/claim" widget 12 >/dev/null 2>&1
eq "claim: the claim is on record before the board is touched" "$(grep -nE 'comments -f body=|updateProjectV2ItemFieldValue' "$SMOKE_LOG" | sed -E 's/.*(comments|updateProject).*/\1/' | paste -sd,)" comments,updateProject
sp_reset 0
"${SP[@]}" COMMAND_AGENT_REMOTE_CONTROL=1 "$BIN/spawn" widget 12 --brief "crash fix" >/dev/null 2>&1
check "spawn: COMMAND_AGENT_REMOTE_CONTROL=1 turns Remote Control back on" grep -q "herdr pane run wH:p9 .*--remote-control" "$SMOKE_LOG"
sp_reset 0
# the P4 flush, with spawn itself: switched back before the first look, or between it and the tab
cp "$T/issue12.json" "$T/issue12.kept"; jq '.labels = [{name: "P4-low"}]' "$T/issue12.kept" >"$T/issue12.json"; mkdir -p "$T/p4fleet" "$T/p4bin"
p4mode() { jq -n --arg m "$1" '{projects: {acme: {mode: $m, since: 1, by: "the human"}}, requests: {}}' >"$T/p4fleet/p4-mode.json"; }
cat >"$T/p4bin/gh" <<EOF
#!/usr/bin/env bash
[[ "\$*" != *":issue(number:"* ]] || { echo '{"data":{"repository":{"i12":{"author":{"login":"acme","__typename":"User"},"editor":null,"lastEditedAt":null,"timelineItems":{"nodes":[]},"comments":{"totalCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}'; exit 0; }
exec "$T/fakebin/gh" "\$@"
EOF
cat >"$T/p4bin/git" <<EOF
#!/usr/bin/env bash
[[ -z "\${P4_BACK:-}" || "\$*" != *"worktree add"* ]] || jq '.projects.acme.mode = "normal"' "$T/p4fleet/p4-mode.json" >"$T/p4.n" && [[ -z "\${P4_BACK:-}" || ! -s "$T/p4.n" ]] || mv "$T/p4.n" "$T/p4fleet/p4-mode.json"
exec "$(command -v git)" "\$@"
EOF
chmod +x "$T/p4bin/gh" "$T/p4bin/git"
p4go() { local rc=0; sp_reset 0; PDO_FLEET_DIR="$T/p4fleet" PATH="$T/p4bin:$PATH" "${SP[@]}" "$BIN/spawn" widget 12 --brief "crash fix" "$@" >/dev/null 2>"$T/sp.err" || rc=$?; echo "$rc $(grep -cE 'herdr (tab|workspace) create' "$SMOKE_LOG") $(grep -c 'herdr pane run' "$SMOKE_LOG")"; }
p4mode p4-flush; eq "spawn in a P4 flush: it starts" "$(p4go --p4-flush)" "0 1 1"
p4mode normal; eq "spawn, picked by the flush, switched back before it: exit 5, no tab" "$(p4go --p4-flush) / $(p4go)" "5 0 0 / 5 0 0"
p4mode p4-flush; eq "spawn, switched back between its first look and the tab: exit 5, no tab" "$(P4_BACK=1 p4go --p4-flush) $(jq -r .projects.acme.mode "$T/p4fleet/p4-mode.json")" "5 0 0 normal"
p4mode normal; eq "spawn --drain: the human's word needs no flush" "$(p4go --drain)" "0 1 1"
rm -f "$T/p4fleet/p4-mode.json"; mv "$T/issue12.kept" "$T/issue12.json"
sp_reset 0

# --- python scripts against the fakes ---
out="$("$BIN/queue" --json 2>&1)"; eq "queue (empty board)" "$(jq -c .ranked <<<"$out" 2>/dev/null)" "[]"
out="$(QUEUE_LABEL= "$BIN/queue" --project beta 2>&1)"; has "queue needs a board or a QUEUE_LABEL" "$out" "no PROJECT_NUMBER (board) and no QUEUE_LABEL"
eq "QUEUE_LABEL default" "$("$BIN/project-env" --project beta QUEUE_LABEL)" "queue:work"

# --- deps-link: node_modules from a lockfile-keyed cache ---
D="$T/deps"; mkdir -p "$D" "$T/cfg-d/projects"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$PWD" >>"$SMOKE_NPM_CALLS"; sleep 1; mkdir -p node_modules && echo built >node_modules/marker' >"$T/fakenpm"
chmod +x "$T/fakenpm"; export SMOKE_NPM_CALLS="$T/npm-calls"; : >"$SMOKE_NPM_CALLS"
git init -q -b main "$D/app" && (cd "$D/app" && mkdir web ws && echo '{"name":"app","dependencies":{"x":"1"}}' >package.json && echo '{"lockfileVersion":3}' >package-lock.json \
  && echo '{"name":"web","dependencies":{"x":"1"}}' >web/package.json && echo '{"lockfileVersion":3,"web":1}' >web/package-lock.json \
  && echo '{"name":"ws","workspaces":["a"]}' >ws/package.json && echo '{"lockfileVersion":3}' >ws/package-lock.json \
  && git add -A && git -c user.email=s@x -c user.name=s commit -qm init)
for w in 1 2 3 4 5; do git -C "$D/app" worktree add -q "$D/wt$w" -b "b$w"; done
printf 'ORG="zeta"\ndeclare -A REPO_ROOT=([app]="%s")\nDEPS_CACHE_DIR="%s"\ndeclare -A DEPS_NPM_CMD=([app]="%s")\n' \
  "$D/app" "$T/depcache" "$T/fakenpm" >"$T/cfg-d/projects/zeta.env"
DL=(env PDO_CONFIG_DIRS="$T/cfg-d" "$BIN/deps-link")
out="$("${DL[@]}" --json "$D/wt1")"
eq "deps-link: builds once per dir and links" "$(jq -c '[.repo, (.dirs[] | "\(.dir):\(.action)")]' <<<"$out")" '["app",".:built-and-linked","web:built-and-linked","ws:skip"]'
has "deps-link: a workspace root is skipped" "$(jq -r '.dirs[2].why' <<<"$out")" "workspace root"
t="$(readlink "$D/wt1/web/node_modules")"
has "deps-link: absolute link into the cache" "$t" "$T/depcache/zeta/app-web/"
eq "deps-link: the entry holds the install" "$(cat "$D/wt1/web/node_modules/marker")" built
out="$("${DL[@]}" --json "$D/wt2")"
eq "deps-link: a second worktree reuses the entry" "$(jq -c '[.dirs[0:2][] | .action]' <<<"$out")" '["linked","linked"]'
eq "deps-link: no second install" "$(grep -c . "$SMOKE_NPM_CALLS")" 2
eq "deps-link: re-run is a no-op" "$("${DL[@]}" --json "$D/wt2" | jq -c '[.dirs[0:2][] | .action]')" '["ok","ok"]'
# a lockfile change: concurrent spawns build the new entry once
for w in 3 4; do echo '{"lockfileVersion":3,"web":2}' >"$D/wt$w/web/package-lock.json"; done
"${DL[@]}" "$D/wt3" >/dev/null & "${DL[@]}" "$D/wt4" >/dev/null; wait
eq "deps-link: concurrent spawns build a new lockfile once (flock)" "$(grep -c . "$SMOKE_NPM_CALLS")" 3
eq "deps-link: both link the new entry" "$(readlink "$D/wt3/web/node_modules")" "$(readlink "$D/wt4/web/node_modules")"
check "deps-link: the old entry is untouched" test "$(readlink "$D/wt1/web/node_modules")" != "$(readlink "$D/wt3/web/node_modules")"
# an old symlink to another worktree's node_modules is migrated; a real dir is kept unless --replace-dir
ln -s "$D/wt1/web/node_modules" "$D/wt5/web/node_modules"; mkdir "$D/wt5/node_modules"
out="$("${DL[@]}" --json "$D/wt5")"
eq "deps-link: migrates an old symlink, keeps a real dir" "$(jq -c '[.dirs[0:2][] | .action]' <<<"$out")" '["kept","linked"]'
eq "deps-link: --replace-dir links over a real dir" "$("${DL[@]}" --json --replace-dir "$D/wt5" | jq -r '.dirs[0].action')" linked
echo '{"lockfileVersion":3,"web":9}' >"$D/wt2/web/package-lock.json"
eq "deps-link: --check builds nothing" "$("${DL[@]}" --check --json "$D/wt2" | jq -r '.dirs[1].action') $(grep -c . "$SMOKE_NPM_CALLS")" "would-build-and-link 3"
# prune: unlinked and old goes, linked stays
git -C "$D/app" worktree remove --force "$D/wt3"; git -C "$D/app" worktree remove --force "$D/wt4"
old="$(dirname "$(readlink "$D/wt1/web/node_modules")")"
gone="$(dirname "$(readlink "$D/wt5/web/node_modules")")"
gone="$(for e in "$T"/depcache/zeta/app-web/*/; do e="${e%/}"; [[ "$e" != "$old" && "$e" != "$gone" ]] && echo "$e"; done | head -1)"
touch -d '30 days ago' "$gone" "$old"
out="$("${DL[@]}" --prune --project zeta --json)"
eq "deps-link --prune: removes the unlinked old entry only" "$(jq -c '[.removed[].path]' <<<"$out")" "[\"$gone\"]"
check "deps-link --prune: a linked entry stays, however old" test -d "$old/node_modules"
# no dependencies (package.json {} and an empty lockfile) is skipped; npm making no node_modules still links,
# and a half-built entry (a dir with no node_modules) is rebuilt instead of crashing the rename
git init -q -b main "$D/bare" && (cd "$D/bare" && mkdir lib && echo '{}' >package.json && echo '{"lockfileVersion":3,"packages":{}}' >package-lock.json \
  && echo '{"name":"lib","dependencies":{"y":"1"}}' >lib/package.json && echo '{"lockfileVersion":3,"packages":{"":{},"node_modules/y":{}}}' >lib/package-lock.json \
  && git add -A && git -c user.email=s@x -c user.name=s commit -qm init)
printf '%s\n' '#!/usr/bin/env bash' 'echo "$PWD" >>"$SMOKE_NPM_CALLS"' >"$T/fakenpm-none"; chmod +x "$T/fakenpm-none"
printf 'ORG="zeta"\ndeclare -A REPO_ROOT=([bare]="%s")\nDEPS_CACHE_DIR="%s"\ndeclare -A DEPS_NPM_CMD=([bare]="%s")\n' \
  "$D/bare" "$T/depcache" "$T/fakenpm-none" >"$T/cfg-d/projects/eta.env"
DLE=(env PDO_CONFIG_DIRS="$T/cfg-d" "$BIN/deps-link" --project eta)
k="$("${DLE[@]}" --check --json "$D/bare" | jq -r '.dirs[] | select(.dir == "lib") | .target')"
mkdir -p "${k%/node_modules}"; echo '{}' >"${k%/node_modules}/package.json"
out="$("${DLE[@]}" --json "$D/bare")"; rc=$?
eq "deps-link: no dependencies is skipped; a half-built entry is rebuilt" "$rc $(jq -c '[.dirs[] | "\(.dir):\(.action)"]' <<<"$out")" '0 [".:skip","lib:built-and-linked"]'
has "deps-link: the skip says why" "$(jq -r '.dirs[0].why' <<<"$out")" "no dependencies"
check "deps-link: npm making no node_modules still gets an (empty) linked node_modules" test -d "$D/bare/lib/node_modules"
eq "deps-link: the rebuilt entry is ok on a re-run" "$("${DLE[@]}" --json "$D/bare" | jq -r '.dirs[1].action')" ok
check "spawn links deps for the new worktree" grep -q "pdo_deps_link_bg" "$BIN/spawn"
check "resume-agent links deps (migrates old links)" grep -q "pdo_deps_link_bg" "$BIN/resume-agent"

# --- board-less projects: the label queue, and claims without a board ---
mkdir -p "$T/cfg-q/projects"
printf 'ORG="delta"\ndeclare -A REPO_ROOT=([tool]="%s")\n' "$T/repos/docs" >"$T/cfg-q/projects/delta.env"
printf 'ORG="acme"\ndeclare -A REPO_ROOT=([widget]="%s")\n' "$T/repos/widget.git" >"$T/cfg-q/projects/epsilon.env"
dq() { jq -nc --argjson n "$1" --arg t "$2" --argjson l "$3" --argjson d "${4:-{\}}" '{number: $n, title: $t, labels: ($l | map({name: .})), assignees: [],
  type: null, html_url: "h\($n)", url: "u\($n)", created_at: "2026-01-0\($n % 9 + 1)T00:00:00Z", body: "", issue_dependencies_summary: $d}'; }
{ dq 1 "queued P2" '["P2-high","queue:work"]'; dq 2 "unqueued P1" '["P1-urgent"]'
  dq 3 "queued, claimed" '["P1-urgent","Queue:Work","managed-by:other"]'
  dq 24 "unqueued P4 blocker" '["P4-low"]' '{"blocked_by":0,"blocking":1}'
  dq 25 "queued P2, blocked" '["P2-high","queue:work"]' '{"blocked_by":1,"blocking":0}'
  dq 26 "queued P3" '["P3-medium","queue:work"]'
} >"$T/delta-issues.jsonl"
: >"$SMOKE_LOG"
qd="$(PDO_CONFIG_DIRS="$T/cfg-q" "$BIN/queue" --project delta --all --json 2>&1)"
eq "board-less queue: label mode" "$(jq -c '[.mode, .queue_label]' <<<"$qd")" '["label","queue:work"]'
eq "board-less queue: queued work ranked by P-label; a blocker of queued work joins, lifted" "$(jq -c '[.ranked[] | "\(.number):\(.p)"]' <<<"$qd")" '["1:P2","24:P2","26:P3"]'
eq "board-less queue: usual exclusions (label match ignores case)" "$(jq -c '[.excluded[] | "\(.number):\(.excluded | join(","))"]' <<<"$qd")" '["3:managed-by:other","25:blocked-by:1"]'
eq "board-less queue: unqueued work is not listed" "$(jq -c '[.ranked[], .excluded[] | select(.number == 2)] | length' <<<"$qd")" 0
eq "board-less queue: no board read" "$(grep -c 'query queueBoard' "$SMOKE_LOG")" 0
has "board-less queue: summary names the label" "$(PDO_CONFIG_DIRS="$T/cfg-q" "$BIN/queue" --project delta 2>&1)" "board-less: issues labelled queue:work"
mkdir -p "$T/fleet-q"; pq() { jq -n --arg s "$1" --arg r "$2" '{settings: {queue_rule: $r}, priorities: [{state: $s, plan: {missing: [{text: "x", url: $u}]}}]}' \
  --arg u "https://github.com/$(PDO_CONFIG_DIRS="$T/cfg-q" "$BIN/pdo-config" --project delta --json | jq -r '.org + "/" + (.repo_root | keys[0])')/issues/26" >"$T/fleet-q/priorities.json"
  PDO_FLEET_DIR="$T/fleet-q" PDO_CONFIG_DIRS="$T/cfg-q" "$BIN/queue" --project delta --json 2>/dev/null | jq -c '[.ranked[] | "\(.number):\(.p):\(.team_priority)"]'; }
eq "queue: a confirmed team priority's P3 goes ahead of P2" "$(pq active ahead)" '["26:P3:true","1:P2:false","24:P2:false"]'
eq "queue: ... only within its P-level with the tie-break rule, and not at all before the plan is confirmed" "$(pq active tie-break) $(pq draft ahead)" \
  '["1:P2:false","24:P2:false","26:P3:true"] ["1:P2:false","24:P2:false","26:P3:false"]'
eq "QUEUE_LABEL override" "$(PDO_CONFIG_DIRS="$T/cfg-q" QUEUE_LABEL=P3-medium "$BIN/queue" --project delta --json 2>/dev/null | jq -c '[.ranked[].number]')" '[26]'
: >"$SMOKE_LOG"; rm -f "$T/state/agents/widget-12.json" "$T/label-exists"
out="$(PDO_CONFIG_DIRS="$T/cfg-q" "$BIN/claim" widget 12 --project epsilon 2>&1)"; rc=$?
eq "board-less claim: exit" "$rc" 0
has "board-less claim: label, comment, no board" "$out" "(managed-by:epsilon, comment 9001), no board"
check "board-less claim: added the label" grep -q 'api repos/acme/widget/issues/12/labels -f labels\[\]=managed-by:epsilon' "$SMOKE_LOG"
check "board-less claim: posted the claim comment" grep -q 'comments -f body=Claimed by widget-12 (manager: epsilon)' "$SMOKE_LOG"
eq "board-less claim: no board call" "$(grep -c 'graphql' "$SMOKE_LOG")" 0
out="$("$BIN/pr-priority" --dry-run 2>&1)"; has "pr-priority (no PRs)" "$out" "already carry"
check "pr-priority queried only managed + self-managed repos via graphql" grep -q "r=widget" "$SMOKE_LOG"

out="$("$BIN/watch" --peek 2>&1)"
eq "watch --peek snapshot (no agents)" "$(jq -c '[.free_slots, .active, .spawn_floor]' <<<"$out" 2>/dev/null)" '[3,[],"none"]'
has "watch --peek lists the intake inbox" "$(jq -c .waiting_on_you <<<"$out" 2>/dev/null)" '"why":"intake inbox"'
check "watch --peek saved no snapshot" test ! -e "$T/state/acme-watch.json"

# --- qc dispatcher with a fake QC_HOOK ---
out="$("$BIN/qc" start --ref main --fresh-db 2>&1)"; rc=$?
eq "qc start --ref exit" "$rc" 0
has "qc start ran hook wait" "$out" "qc: up (fake)"
check "qc worktree checked out" test -f "$T/repos/widget.git/qc/README.md"
check "qc hook got the key and options" grep -q "hook start --fresh-db pr= ref=main key=ref:main wt=$T/repos/widget.git/qc" "$SMOKE_LOG"
check "qc hook stop ran before start" grep -q "hook stop --fresh-db" "$SMOKE_LOG"
eq "current.json merged hook fields" "$(jq -r '.ref + "/" + .db' "$T/state/qc-acme/current.json")" "main/fake"
eq "qc: an option that nobody knows is refused before the servers stop" "$("$BIN/qc" stop --dry-run >/dev/null 2>&1; echo -n "$? "; "$BIN/qc" start --ref main --fresh >/dev/null 2>&1; echo -n "$? "; "$BIN/qc" status | grep -c '"ref":"main"')" "2 2 1"
out="$("$BIN/qc" status)"; has "qc status shows current" "$out" '"ref":"main"'; has "qc status runs hook" "$out" ":3999 down"
eq "qc stop" "$("$BIN/qc" stop)" "qc: servers stopped"
check "qc stop removed current.json" test ! -e "$T/state/qc-acme/current.json"
check "qc --agent refuses while agent QC is off" bash -c '! "$0/qc" start --ref main --agent' "$BIN"
out="$(AGENT_QC_PORTS="3998 4998" "$BIN/qc" start --ref main --agent 2>&1)"; rc=$?
eq "qc --agent start exit" "$rc" 0
check "qc --agent uses its own worktree" test -f "$T/repos/widget.git/qc-agent/README.md"
check "qc --agent hook told instance and ports" grep -q "hook start pr= ref=main key=ref:main wt=$T/repos/widget.git/qc-agent inst=agent ports=3998 4998" "$SMOKE_LOG"
check "qc --agent state kept apart" test -f "$T/state/agent-qc-acme/current.json"
check "human qc state untouched by --agent" test ! -e "$T/state/qc-acme/current.json"
AGENT_QC_PORTS="3998 4998" "$BIN/qc" stop --agent >/dev/null
# two projects sharing one state dir: each QC Agent has its own marker, heartbeat, record and lock. The folder from
# before (agent-qc) stays with the project its file "project" names, with everything in it
SQ="$T/sharedqc"; mkdir -p "$SQ/cfg/projects" "$SQ/state/agent-qc"
for p in one two; do printf 'ORG="acme"\ndeclare -A REPO_ROOT=([%s]="%s")\nPRIMARY_REPO="%s"\nAGENT_QC_PORTS="399%s"\n' "r$p" "$T/repos/widget.git" "r$p" "${#p}" >"$SQ/cfg/projects/$p.env"; done
echo one >"$SQ/state/agent-qc/project"; echo '{"repo":"rone","pr":7,"head":"abcdef12","since":1}' >"$SQ/state/agent-qc/in-progress.json"
echo '{"repo":"rone","pr":5,"at":"2026-01-01","verdict":"pass"}' >"$SQ/state/agent-qc/outcomes.jsonl"
SE=(env PDO_CONFIG_DIRS="$SQ/cfg" PDO_STATE_DIR="$SQ/state")
qdirs() { "${SE[@]}" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config as c
print(*[c.agent_qc_dir(c.load(p, "t")).rsplit("/", 1)[1] for p in ("one", "two")])' "$BIN"
  for p in one two; do "${SE[@]}" bash -c 'source "$0/lib.sh"; PDO_PROJECT="$1"; echo "$(basename "$(pdo_agent_qc_dir)")"' "$BIN" "$p"; done | paste -sd' '; }
eq "agent-qc folders: the old one stays with its project, the other gets its own (python, then bash)" "$(qdirs)" "agent-qc agent-qc-two
agent-qc agent-qc-two"
eq "agent-qc status: project one still sees its PR and record" "$("${SE[@]}" "$BIN/agent-qc" status --project one | grep -o 'rone#[0-9]' | paste -sd' ')" "rone#7 rone#5"
eq "agent-qc status: project two sees neither" "$("${SE[@]}" "$BIN/agent-qc" status --project two)" "in progress: none"
"${SE[@]}" "$BIN/agent-qc" mark a=b --project two >/dev/null 2>&1; "${SE[@]}" "$BIN/agent-qc" release --project two >/dev/null 2>&1
check "agent-qc release in project two leaves project one's PR in progress" grep -q '"pr":7' "$SQ/state/agent-qc/in-progress.json"
SR=("${SE[@]}" SMOKE_HERDR_WS="$SQ/ws.json" SMOKE_HERDR_AGENTS="$RQ/agents.keep" RECYCLE_SETTLE_SEC=0 RECYCLE_EXIT_WAIT=1)
echo '{"result":{"workspaces":[{"label":"QC Agent (two)","workspace_id":"wQ"}]}}' >"$SQ/ws.json"
exec 8>"$SQ/state/agent-qc/recycle.lock"; python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_EX)'
: >"$SMOKE_LOG"; "${SR[@]}" "$BIN/recycle-agent-qc" --project two --foreground >/dev/null 2>&1; exec 8>&-
check "recycle-agent-qc: project one's PR and lock don't hold up project two" grep -qx "herdr agent prompt wQ:p1 /exit" "$SMOKE_LOG"
rm "$SQ/state/agent-qc/project"; rm -r "$SQ/state/agent-qc-two"
eq "agent-qc folders: an unnamed old folder goes to the first project that writes, once" "$("${SE[@]}" "$BIN/agent-qc" release --project two >/dev/null 2>&1; cat "$SQ/state/agent-qc/project"; "${SE[@]}" "$BIN/agent-qc" release --project one >/dev/null 2>&1; cat "$SQ/state/agent-qc/project"; qdirs | head -1; ls "$SQ/state/agent-qc" | grep -c 'project\.')" "two
two
agent-qc-one agent-qc
0"
# Human Review has the same rule: a second project's start, status and stop never touch the first one's served branch
mkdir -p "$SQ/state/qc"; echo one >"$SQ/state/qc/project"; echo '{"pr":7,"ref":"held"}' >"$SQ/state/qc/current.json"
HQ=("${SE[@]}" QC_HOOK=)
eq "qc: a hook option in a project without a hook is refused, and what it serves stays" "$("${HQ[@]}" "$BIN/qc" stop --drop-db --project one >/dev/null 2>&1; echo $?; jq -r .ref "$SQ/state/qc/current.json")" "2
held"
eq "qc folders: project two starts, shows and stops its own; project one's stays served" "$("${HQ[@]}" "$BIN/qc" start --ref main --project two >/dev/null 2>&1; echo $?
  for p in one two; do "${HQ[@]}" "$BIN/qc" status --project "$p" | head -1 | jq -r .ref; done; "${HQ[@]}" "$BIN/qc" stop --project two >/dev/null 2>&1; jq -r .ref "$SQ/state/qc/current.json"; ls "$SQ/state/qc-two")" "0
held
main
held"
rm "$SQ/state/qc/project"; rm -r "$SQ/state/qc-two"; "${HQ[@]}" "$BIN/qc" status --project two >/dev/null 2>&1
check "qc folders: looking at an unnamed old folder doesn't claim it" test ! -e "$SQ/state/qc/project"
"${HQ[@]}" "$BIN/qc" start --ref main --project one >/dev/null 2>&1
eq "qc folders: ... the first start does" "$(cat "$SQ/state/qc/project"; "${HQ[@]}" "$BIN/qc" status --project two | head -1 | jq -c .pr)" "one
null"
"${HQ[@]}" "$BIN/qc" stop --project one >/dev/null 2>&1
# a listener qc didn't start on a QC port (the human's dev server) is never stopped without --force
listen() { (cd "$1" && exec python3 -m http.server "$2" --bind 127.0.0.1 >/dev/null 2>&1) & LPID=$!
  for _ in $(seq 1 50); do ss -ltnH "sport = :$2" | grep -q . && return 0; sleep 0.1; done; }
listen "$T/elsewhere" 3999
out="$("$BIN/qc" start --ref main 2>&1)"; rc=$?
eq "qc start refuses a foreign listener" "$rc" 1
has "qc names the foreign listener" "$out" ":3999 pid $LPID"
has "qc says how to proceed" "$out" "--force"
"$BIN/qc" stop >/dev/null 2>&1; eq "qc stop refuses it too" "$?" 1
eq "QC_PORTS_SHARED=1: qc may stop it" "$(QC_PORTS_SHARED=1 "$BIN/qc" start --ref main >/dev/null 2>&1; echo $?)" 0
eq "--force: qc may stop it" "$("$BIN/qc" start --ref main --force >/dev/null 2>&1; echo $?)" 0
check "--force is not passed to the hook" bash -c '! grep -q "hook start.*--force" "$0"' "$SMOKE_LOG"
eq "qc recorded the listener it started, and the port it held" "$(paste -sd' ' "$T/state/qc-acme/listeners")" "$LPID port:3999"
eq "a listener qc started is its own" "$("$BIN/qc" start --ref main >/dev/null 2>&1; echo $?)" 0
kill $LPID; wait $LPID 2>/dev/null
(cd "$T/elsewhere" && bash -c 'python3 -m http.server 3999 --bind 127.0.0.1 >/dev/null 2>&1; :' 2>/dev/null) & PPID_REC=$!
for _ in $(seq 1 50); do ss -ltnH "sport = :3999" | grep -q . && break; sleep 0.1; done
echo "$PPID_REC" >"$T/state/qc-acme/listeners"
eq "a child of a listener qc started is qc's" "$("$BIN/qc" stop >/dev/null 2>&1; echo $?)" 0
{ kill $(ss -ltnpH "sport = :3999" | grep -o 'pid=[0-9]*' | cut -d= -f2); wait "$PPID_REC"; } 2>/dev/null
listen "$T/repos/widget.git/qc" 3999
rm -f "$T/state/qc-acme/listeners"
eq "a listener running in the QC worktree is qc's" "$("$BIN/qc" stop >/dev/null 2>&1; echo $?)" 0
kill $LPID; wait $LPID 2>/dev/null
out="$("$BIN/qc" start --ref main --repo docs 2>&1)"; rc=$?
eq "qc for a plain clone: exit" "$rc" 0
check "qc for a plain clone: worktree next to the clone" test -f "$T/repos/docs-worktrees/qc/README.md"
check "qc for a plain clone: nothing inside the checkout" test ! -e "$T/repos/docs/qc"
"$BIN/qc" stop >/dev/null 2>&1
eq "QC_PORTS_SHARED default" "$("$BIN/project-env" --project acme QC_PORTS_SHARED)" 0

# --- qc-fixture-push against the local origin ---
echo data >"$T/sample.acme"
out="$("$BIN/qc-fixture-push" 5 "$T/sample.acme" 2>&1)"
has "fixture URL printed" "$out" "https://github.com/acme/widget/blob/qc-fixtures/5/sample.acme"
check "fixture on the origin branch" git -C "$T/origin.git" cat-file -e qc-fixtures:5/sample.acme
has "fixture download link is a release asset" "$out" "download: https://github.com/acme/widget/releases/download/qc-fixtures-assets/5-sample.acme"
check "fixture release created as a prerelease" grep -q "release create qc-fixtures-assets -R acme/widget --target qc-fixtures --prerelease" "$SMOKE_LOG"
check "fixture asset uploaded under <pr#>-<name>" grep -q "release upload qc-fixtures-assets .*/5-sample.acme -R acme/widget --clobber" "$SMOKE_LOG"
has "fixture README uses FIXTURE_EXT" "$(git -C "$T/origin.git" show qc-fixtures:README.md)" "<name>.acme"
echo other >"$T/other.bin"
out="$("$BIN/qc-fixture-push" 5 "$T/other.bin" 2>&1)"; has "fixture extension warning" "$out" "does not end in .acme"
eq "re-push unchanged" "$("$BIN/qc-fixture-push" 5 "$T/sample.acme" 2>/dev/null | head -1)" unchanged
out="$(SMOKE_UPLOAD_FAIL=1 "$BIN/qc-fixture-push" 5 "$T/sample.acme" 2>&1)"
has "a failed asset upload warns and falls back to raw" "$out" "link the raw URL instead"
eq "no download link when the upload failed" "$(grep -c "^download:" <<<"$out")" 0
echo dump >"$T/seed.dump"
out="$("$BIN/qc-fixture-push" 6 "$T/seed.dump" --repo docs 2>&1)"
has "fixture for a second repo uses its FIXTURE_EXT_BY_REPO" "$out" "https://github.com/acme/docs/blob/qc-fixtures/6/seed.dump"
eq "no warning for the second repo's own format" "$(grep -c warning <<<"$out")" 0
out="$("$BIN/qc-fixture-push" 6 "$T/sample.acme" --repo docs 2>&1)"; has "per-repo format warning names the repo" "$out" "does not end in .dump (docs's fixture format)"

# --- how full a session is ---
out="$(PDO_STATE_DIR="$T/ctx-state" python3 -B "$BIN/../tests/context.py" "$BIN/.." "$T" 2>&1)"
eq "context: every case" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "17 "

# --- a tab that nobody named has its folder's name: it goes by its workspace, but only when it is the only tab there ---
eq "slots: herdr's folder label isn't a name" "$(python3 -B - "$BIN" <<'EOF'
import sys; sys.path.insert(0, sys.argv[1]); import pdo_herdr as h
ws = [{"workspace_id": "a", "label": "CEO"}, {"workspace_id": "b", "label": "Lab"}, {"workspace_id": "c", "label": "Home"}]
tabs = [{"tab_id": "a1", "workspace_id": "a", "number": 1, "label": "work"}, {"tab_id": "b1", "workspace_id": "b", "number": 1, "label": "work"}, {"tab_id": "b2", "workspace_id": "b", "number": 2, "label": "work"}, {"tab_id": "c1", "workspace_id": "c", "number": 1, "label": "Lead (x)"}]
ag = [{"tab_id": t["tab_id"], "workspace_id": t["workspace_id"], "pane_id": t["tab_id"], "agent": "claude", "cwd": "/srv/work/"} for t in tabs]
s = h.slots(ws, tabs, ag); print([x["name"] for x in s], h.find("CEO", s)["tab_id"], h.find("Lab", s))
EOF
)" "['CEO', 'work', 'work', 'Lead (x)'] a1 None"

# --- handoff files, and what a session still has open ---
out="$(python3 -B "$BIN/../tests/handoff.py" "$BIN/.." "$T" 2>&1)"
eq "handoff: every case" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "33 "

# --- a fresh start, with a made-up lead ---
out="$(python3 -B "$BIN/../tests/refresh.py" "$BIN/.." "$T" 2>&1)"
eq "refresh: every case" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "62 "
out="$(python3 -B "$BIN/../tests/reminder.py" "$BIN/.." "$T" 2>&1)"
eq "reminder: every case" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "43 "

# --- fleet: two more projects in their own config dir and state dir ---
FC="$T/fleet-cfg" FS="$T/fleet-state"
mkdir -p "$FC/projects" "$FS/agents" "$FS/inbox"
cat >"$FC/projects/alpha.env" <<EOF
ORG="alpha"
PROJECT_NUMBER=9
declare -A REPO_ROOT=([tool]="$T/repos/docs")
MANAGER="Orchestrator (alpha)"
PORTFOLIO_PRIORITY=1
RESOURCE_PROFILE=heavy
FLEET_ADVICE="\${SMOKE_FLEET_ADVICE:-ignore}"
EOF
cat >"$FC/projects/gamma.env" <<EOF
ORG="gamma"
declare -A REPO_ROOT=([lib]="$T/repos/widget.git")
SELF_MANAGED_REPOS=(lib)
declare -A REPO_MANAGER=([lib]="Lib Lead")
MANAGER="Gamma Lead"
PORTFOLIO_PRIORITY=2
RESOURCE_PROFILE=light
GH_USER=gbot
EOF
iss() { jq -nc --argjson n "$1" --arg t "$2" --arg l "$3" '{number: $n, title: $t, labels: [{name: $l}], assignees: [],
  type: {name: "Task"}, html_url: "https://github.com/alpha/tool/issues/\($n)", url: "https://api.github.com/repos/alpha/tool/issues/\($n)",
  created_at: "2026-01-0\($n)T00:00:00Z", body: "", issue_dependencies_summary: {}}'; }
{ iss 1 "ordinary work" P2-high; iss 2 "urgent work" P1-urgent
  # 21: another manager's claim; 22: this project's own claim; 23: natively blocked by two open issues
  jq -nc '{number: 21, title: "held by another team", labels: [{name: "P2-high"}, {name: "managed-by:docs-team"}], assignees: [], type: {name: "Task"},
    html_url: "h21", url: "u21", created_at: "2026-01-01T00:00:00Z", body: "", issue_dependencies_summary: {}}'
  jq -nc '{number: 22, title: "ours in progress", labels: [{name: "P2-high"}, {name: "managed-by:orchestrator-alpha"}], assignees: [], type: {name: "Task"},
    html_url: "h22", url: "u22", created_at: "2026-01-01T00:00:00Z", body: "", issue_dependencies_summary: {}}'
  jq -nc '{number: 23, title: "natively blocked", labels: [{name: "P2-high"}], assignees: [], type: {name: "Task"},
    html_url: "h23", url: "u23", created_at: "2026-01-01T00:00:00Z", body: "", issue_dependencies_summary: {blocked_by: 2, blocking: 0}}'
} >"$T/alpha-issues.jsonl"
jq -n '{data: {repository: {pullRequests: {totalCount: 2, nodes: [
  {number: 10, title: "agent three", url: "https://github.com/alpha/tool/pull/10", isDraft: false, headRefName: "feat/3", labels: {nodes: [{name: "ready for QC"}, {name: "awaiting-decision"}]}},
  {number: 11, title: "agent four", url: "https://github.com/alpha/tool/pull/11", isDraft: false, headRefName: "feat/4", labels: {nodes: [{name: "Ready for Merge"}]}},
  {number: 12, title: "a doc to decide on", url: "https://github.com/alpha/tool/pull/12", isDraft: false, headRefName: "docs/x", labels: {nodes: [{name: "awaiting-decision"}]}}]},
  gates: {nodes: [{number: 6, title: "a prototype", url: "https://github.com/alpha/tool/issues/6"}]},
  claims: {nodes: [
    {name: "managed-by:orchestrator-alpha", issues: {totalCount: 3, nodes: [
      {number: 4, title: "live agent", url: "u4"}, {number: 3, title: "hibernated agent", url: "u3"}, {number: 30, title: "agent gone", url: "u30"}]}},
    {name: "managed-by:docs-team", issues: {totalCount: 1, nodes: [{number: 31, title: "theirs", url: "u31"}]}}]}}}}' >"$T/fleet-tool.json"
echo '{"repo":"tool","number":3,"name":"tool-3 agent three","branch":"feat/3","hibernated_at":1700000000}' >"$FS/agents/tool-3.json"
echo '{"result":{"workspaces":[{"label":"Orchestrator (alpha)","workspace_id":"wA","agent_status":"idle"},{"label":"tool-4 other work","workspace_id":"wB","agent_status":"blocked"},{"label":"lib-5 owned work","workspace_id":"wC","agent_status":"working"}]}}' >"$T/herdr-ws.json"
echo '{"result":{"agents":[{"agent":"claude","name":null,"workspace_id":"wA","pane_id":"wA:p1","agent_status":"idle"},{"agent":"claude","name":"tool-4","workspace_id":"wB","pane_id":"wB:p1","agent_status":"blocked"},{"agent":"claude","name":"lib-5","workspace_id":"wC","pane_id":"wC:p1","agent_status":"working"}]}}' >"$T/herdr-agents.json"
echo r >"$FS/inbox/one.md"
mkdir -p "$FS/gate-briefs"; echo '{"repo":"tool","number":6,"kind":"ux","brief":{"context":"The prototype is up.","options":[],"recommendation":null,"link":"https://example.com/p#c"}}' >"$FS/gate-briefs/tool-6.json"
F=(env PDO_CONFIG_DIRS="$FC" PDO_STATE_DIR="$FS" PDO_INBOX="$FS/inbox" SMOKE_HERDR_WS="$T/herdr-ws.json" SMOKE_HERDR_AGENTS="$T/herdr-agents.json"
   PDO_FLEET_WEEKLY=10 PDO_FLEET_FIVE_HOUR=5 PDO_FLEET_DISK_FREE_MB=100000 PDO_FLEET_SWAP_TOTAL_MB=0 PDO_FLEET_SWAP_USED_MB=0)

eq "project-env MANAGER" "$("${F[@]}" "$BIN/project-env" --project gamma MANAGER)" "Gamma Lead"
eq "project-env REPO_MANAGER entry" "$("${F[@]}" "$BIN/project-env" --project gamma 'REPO_MANAGER[lib]')" "Lib Lead"
eq "default MANAGER with a board" "$("$BIN/project-env" --project acme MANAGER)" "Orchestrator (acme)"
eq "default MANAGER without a board" "$("$BIN/project-env" --project beta MANAGER)" ""
eq "portfolio env key defaults" "$("$BIN/pdo-config" --project acme --json | jq -c '[.portfolio_priority, .resource_profile, .fleet_advice]')" '[3,"medium","ignore"]'

out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --json 2>&1)"
eq "fleet: context is a list" "$(jq -r '.context | type' <<<"$out" 2>/dev/null)" array
eq "fleet: both projects" "$(jq -c '[.projects[].project]' <<<"$out" 2>/dev/null)" '["alpha","gamma"]'
eq "fleet: plenty of room = go" "$(jq -c '[.advice.alpha.advice, .advice.gamma.advice]' <<<"$out" 2>/dev/null)" '["go","go"]'
eq "fleet: alpha manager live" "$(jq -r '.projects[0].manager | "\(.live) \(.status)"' <<<"$out" 2>/dev/null)" "true idle"
has "fleet: gamma manager not running" "$(jq -r '.projects[1].manager.reach' <<<"$out" 2>/dev/null)" "not running"
eq "fleet: REPO_MANAGER for a self-managed repo" "$(jq -c '.projects[1].self_managed' <<<"$out" 2>/dev/null)" '[{"repo":"lib","manager":"Lib Lead"}]'
eq "fleet: active / hibernated agents" "$(jq -c '.projects[0].agents | [(.active | map(.agent)), (.hibernated | map(.agent + ":" + (.open_pr | tostring)))]' <<<"$out" 2>/dev/null)" '[["tool#4"],["tool#3:true"]]'
eq "fleet: queue depth" "$(jq -c '.projects[0].queue | [.eligible, .urgent]' <<<"$out" 2>/dev/null)" '[2,1]'
has "fleet: a project with no queue is reported, not fatal" "$(jq -r '.projects[1].queue.error' <<<"$out" 2>/dev/null)" "every repo is self-managed"
eq "fleet: PRs vs cap" "$(jq -c '.projects[0].prs | [.open, .awaiting_human, .cap]' <<<"$out" 2>/dev/null)" '[2,2,10]'
eq "fleet: a label-only gate carries its brief and what it lacks" "$(jq -c '.projects[0].ux_gates[] | select(.number == 6) | [.brief.context, .brief_missing, .transcript_missing]' <<<"$out" 2>/dev/null)" '["The prototype is up.",[],false]'
eq "fleet: a PR gated by itself is listed; a builder's PR with its issue's label isn't" "$(jq -c '[.projects[0].ux_gates[] | [.number, .kind]]' <<<"$out" 2>/dev/null)" '[[6,"ux"],[12,"decision"]]'
eq "fleet: a label-only gate with no name goes by the issue's title" "$(jq -c '.projects[0].ux_gates[] | select(.number == 6) | [.name, .questions, .link, .accepts_note]' <<<"$out" 2>/dev/null)" '["a prototype",[],"https://example.com/p#c",false]'
eq "fleet: ux_gates carry a revision and the stale mark" "$(jq -c '.projects[0].ux_gates[] | select(.number == 6) | [(.revision | test("^[0-9a-f]{64}$")), .maybe_stale, .maybe_stale_url]' <<<"$out" 2>/dev/null)" '[true,false,null]'
eq "fleet: waiting on you ranked by impact" "$(jq -c '[.waiting_on_you[].why]' <<<"$out" 2>/dev/null)" '["merge (QC passed)","decision gate","UX gate","question","QC","intake inbox"]'
eq "fleet: rate limits per GH_USER identity" "$(jq -c '[.system.gh[] | "\(.user)=\(.graphql.remaining)"]' <<<"$out" 2>/dev/null)" '["(active gh account)=4000","gbot=4000"]'
eq "fleet: agent count" "$(jq -c '.system.agents | [.herdr_total, .claude, .project_active, .self_managed_active]' <<<"$out" 2>/dev/null)" '[3,3,1,1]'
eq "fleet: a self-managed repo's agent is not in the project's active" "$(jq -c '.projects[1].agents | [(.active | length), (.self_managed | map(.agent + ":" + .owner))]' <<<"$out" 2>/dev/null)" '[0,["lib#5:Lib Lead"]]'
eq "fleet: ... nor in its advice" "$(jq -r '.advice.gamma.active' <<<"$out" 2>/dev/null)" 0
eq "fleet: ... but in its memory estimate" "$(jq -r '.projects[1].est_agent_mb' <<<"$out" 2>/dev/null)" 400
has "fleet text: self-managed line names the owner" "$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --project gamma 2>/dev/null)" "self-managed (owner: Lib Lead) 1 live: lib-5 owned work"
check "fleet: gbot's calls used its own token" grep -q "gh auth token -u gbot" "$SMOKE_LOG"
# a self-managed repo that another project runs with its own orchestrator belongs to that project
ME="$T/cfg-me"; mkdir -p "$ME/projects"; cp "$FC/projects/gamma.env" "$ME/projects/"
printf 'ORG="gamma"\ndeclare -A REPO_ROOT=([lib]="%s")\nMANAGER="Lib Lead"\nCONFLICT_RESOLUTION=merge\n' "$T/repos/widget.git" >"$ME/projects/libteam.env"
eq "managed_elsewhere: lib is libteam's now, not gamma's" "$(PDO_CONFIG_DIRS="$ME" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(sorted(c.managed_elsewhere(c.try_load("gamma")[0])), sorted(c.managed_elsewhere(c.try_load("libteam")[0])))' "$BIN")" "['lib'] []"
eq "CONFLICT_RESOLUTION: merge, default rebase" "$(PDO_CONFIG_DIRS="$ME" "$BIN/pdo-config" --project libteam --json | jq -r .conflict_resolution) $(PDO_CONFIG_DIRS="$ME" "$BIN/pdo-config" --project gamma --json | jq -r .conflict_resolution)" "merge rebase"
# ... and the old manager's in-flight agents stay its own until their claim is handed over
eq "watch: per-repo slots: each repo its own cap; full repos' queue rows don't auto-spawn" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
ag = {f"a#{i}": {"repo": "a"} for i in range(3)} | {"b#1": {"repo": "b"}, "c#1": {"repo": "c"}}
active = list(ag)
w.CFG.update(max_active=None, max_active_per_repo=3, max_active_by_repo={"c": 1})
sl = w.repo_slots(ag, active, {"a", "b", "c"})
print(sl, w.free_slots(ag, active, {"a", "b", "c"}, sl))
w.CFG["max_active"] = 4; w.MAX_ACTIVE = 4
print(w.free_slots(ag, active, {"a", "b", "c"}, sl))
w.CFG.update(max_active=None, max_active_per_repo=None, max_active_by_repo={}); w.MAX_ACTIVE = 3
print(w.repo_slots(ag, active, {"a", "b"}), w.free_slots(ag, active, {"a", "b"}, {}))
q = w.mark_pr_capped([{"repo": "a", "auto_spawn": True}, {"repo": "b", "auto_spawn": True}], {"capped": []}, {"a"})
print([(r["repo"], r["auto_spawn"], r.get("repo_full")) for r in q],
      [(r["repo"], r["auto_spawn"], r.get("repo_full")) for r in w.mark_pr_capped(q, {"capped": []}, set())])
PY
)" "{'a': {'active': 3, 'max': 3, 'free': 0}, 'b': {'active': 1, 'max': 3, 'free': 2}, 'c': {'active': 1, 'max': 1, 'free': 0}} 2
0
{} 0
[('a', False, True), ('b', True, None)] [('a', True, None), ('b', True, None)]"
eq "watch: lane PRs, agents and issues count against the lane's bucket repo" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.CFG.update(base_lane={"api:feat/x": "cli"}, max_active=None, max_active_per_repo=2, max_active_by_repo={})
ag = {"api#1": {"repo": "api"}, "api#2": {"repo": "api", "lane": "feat/x"}, "api#3": {"repo": "api", "lane": "feat/x"}}
sl = w.repo_slots(ag, list(ag), {"api", "cli"}); print(sl)
q = w.mark_pr_capped([{"repo": "api", "auto_spawn": True}, {"repo": "api", "base": "feat/x", "auto_spawn": True}], {"capped": []}, {k for k, v in sl.items() if v["free"] == 0})
print([(r.get("base"), r["auto_spawn"]) for r in q])
w.AWAITING_HUMAN = {"ready for QC"}
w.PR_INDEX = {("api", "a"): {"state": "OPEN", "labels": ["ready for QC"], "base": "main"},
              ("api", "b"): {"state": "OPEN", "labels": ["ready for QC"], "base": "feat/x"}}
w.STATE_DIR = "/nonexistent"
print(w.pr_cap("acme", "o", {"api", "cli"})["by_repo"])
import pdo_config as c
print(c.lane_label(["P2-high", "base:feat/x"]), c.lane_label(["P2"]), c.lane_bucket(w.CFG, "api", "origin/feat/x"), c.lane_bucket(w.CFG, "api", "main"))
w.CFG.update(base_lane={}, max_active_per_repo=None)
PY
)" "{'api': {'active': 1, 'max': 2, 'free': 1}, 'cli': {'active': 2, 'max': 2, 'free': 0}}
[(None, True), ('feat/x', False)]
{'api': 1, 'cli': 1}
feat/x None cli api"
LR="$T/lane-origin.git"; git init -q --bare "$LR"; LC="$T/lane-clone"; git clone -q "$LR" "$LC" 2>/dev/null
git -C "$LC" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one; git -C "$LC" push -q origin HEAD:refs/heads/feat/x 2>/dev/null
printf '#!/usr/bin/env bash\necho "$@" >"%s/lane-hook-ran"\n' "$T" >"$T/lane-hook"; chmod +x "$T/lane-hook"
eq "watch: a lane's first head is recorded; a move fires lane_moved and starts LANE_HOOK" "$(python3 - "$BIN/watch" "$LC" "$T" <<'PY'
import importlib.machinery, importlib.util, subprocess, sys, time, os
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.CFG.update(base_lane={"api:feat/x": "cli"}, repo_root={"api": sys.argv[2]}, lane_hook=sys.argv[3] + "/lane-hook")
w.STATE_DIR = sys.argv[3] + "/lanestate"
cur = {}; print(w.lanes_moved("acme", {}, cur), sorted(cur["lanes"]))
prev = cur; first = cur["lanes"]["api:feat/x"]
g = ["git", "-C", sys.argv[2], "-c", "user.email=t@t", "-c", "user.name=t"]
subprocess.run(g + ["commit", "-q", "--allow-empty", "-m", "two"], check=True)
subprocess.run(["git", "-C", sys.argv[2], "push", "-q", "origin", "HEAD:refs/heads/feat/x"], check=True, capture_output=True)
cur = {}; ev = w.lanes_moved("acme", prev, cur)
print([(e["type"], e["branch"], e["prev"] == first, e["quiet"]) for e in ev], w.lanes_moved("acme", cur, {}))
for _ in range(50):
    if os.path.exists(sys.argv[3] + "/lane-hook-ran"): break
    time.sleep(0.1)
print(open(sys.argv[3] + "/lane-hook-ran").read().split()[:2])
w.CFG.update(base_lane={}, lane_hook="")
PY
)" "[] ['api:feat/x']
[('lane_moved', 'feat/x', True, True)] []
['api', 'feat/x']"
# lane-merge: only into a BASE_LANE branch, only after agent QC passed
lane_pr() { printf '{"number":501,"title":"G1 gap","state":"OPEN","isDraft":false,"baseRefName":"%s","headRefOid":"abc","mergeable":"%s","labels":[%s],"url":"u"}' "$1" "$2" "$3" >"$T/lane-pr.json"; }
lane_try() { local out rc; out="$(SMOKE_LANE=1 "$BIN/lane-merge" widget 501 --project acme 2>&1)"; rc=$?; echo "$rc ${out#lane-merge: refused: }"; }
eq "BASE_LANE in the config" "$(SMOKE_LANE=1 "$BIN/pdo-config" --project acme | jq -cS .base_lane)" '{"widget:feat/api":"docs","widget:main":"docs"}'
lane_pr feat/other MERGEABLE '{"name":"Ready for Merge"}'
has "lane-merge: refuses a base that isn't a lane" "$(lane_try)" "3 #501's base is feat/other, not a lane branch"
lane_pr main MERGEABLE '{"name":"Ready for Merge"}'
has "lane-merge: refuses the default branch, even listed as a lane" "$(lane_try)" "3 #501 targets the default branch (main)"
lane_pr feat/api MERGEABLE '{"name":"ready for QC"}'
has "lane-merge: refuses before agent QC passed" "$(lane_try)" "3 #501's agent QC hasn't passed"
lane_pr feat/api MERGEABLE '{"name":"QC complete - ready to review"},{"name":"QC escalated"}'
has "lane-merge: refuses an escalated PR" "$(lane_try)" "3 #501's agent QC hasn't passed"
lane_pr feat/api CONFLICTING '{"name":"Ready for Merge"}'
has "lane-merge: refuses an unmergeable PR" "$(lane_try)" "3 #501 isn't mergeable (CONFLICTING)"
lane_pr feat/api MERGEABLE '{"name":"QC complete - ready to review"}'
: >"$SMOKE_LOG"; out="$(lane_try)"
has "lane-merge: merges into the lane, named as the Design Lead's merge" "$out" '0 {"merged": "u", "into": "feat/api", "subject": "Design Lead merge: G1 gap (#501)"}'
check "lane-merge: ... a merge commit pinned to the checked head" grep -q "gh pr merge 501 -R acme/widget --merge --subject Design Lead merge: G1 gap (#501) --match-head-commit abc" "$SMOKE_LOG"
check "lane-merge: ... and says so on the PR" grep -q "gh pr comment 501 -R acme/widget --body \*\*Design Lead merge\*\* into" "$SMOKE_LOG"
eq "watch: another manager's live claim is left alone; a released or own claim is not" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.CFG.update(claim_label="managed-by:libteam")
print([w.foreign_claim(m) for m in ({"claim_label": "managed-by:gamma"}, {"claim_label": "managed-by:gamma", "claim_released_at": 1},
                                    {"claim_label": "Managed-by:LibTeam"}, {})])
w.CFG["claim_label"] = None
print(w.foreign_claim({"claim_label": "managed-by:gamma"}))
PY
)" "[True, False, False, False]
False"
# the watcher's idle reasons and long stalls; a hibernated self-managed agent is counted apart
echo '{"agents":{"tool#4":{"idle_reason":"unpushed","idle_hours":30,"stalled_long":true,"git_hold":"8 commits not pushed to the PR branch"}}}' >"$FS/alpha-watch.json"
echo '{"repo":"lib","number":8,"name":"lib-8 parked","branch":"feat/8","hibernated_at":1700000000}' >"$FS/agents/lib-8.json"
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: idle reason per agent" "$(jq -c '[.projects[0].agents.idle[] | "\(.agent):\(.why):\(.hours)"]' <<<"$out")" '["tool#4:unpushed:30"]'
eq "fleet: a long stall leads the waiting list's second rank" "$(jq -c '[.waiting_on_you[] | select(.why | startswith("stalled")) | "\(.why) \(.item)"]' <<<"$out")" '["stalled 30h (unpushed) tool-4 other work"]'
eq "fleet: hibernated self-managed agents counted apart" "$(jq -c '[(.projects[1].agents.self_managed_hibernated | map(.agent + ":" + .owner)), (.projects[1].agents.hibernated | length), .system.agents.self_managed_hibernated]' <<<"$out")" '[["lib#8:Lib Lead"],0,1]'
has "fleet text: the idle line" "$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --project alpha 2>/dev/null)" "idle: tool-4 other work (unpushed, 30h)"
rm -f "$FS/alpha-watch.json" "$FS/agents/lib-8.json"
eq "fleet: claimed count per manager" "$(jq -c '[.claims[] | "\(.slug)=\(.count):\(.manager)"]' <<<"$out" 2>/dev/null)" '["orchestrator-alpha=3:Orchestrator (alpha)","docs-team=1:null"]'
eq "fleet: a claim with no live or in-progress agent is stale" "$(jq -c '[.stale_claims[] | "\(.project):\(.ref)"]' <<<"$out" 2>/dev/null)" '["alpha:alpha/tool#30"]'
eq "fleet: project claims" "$(jq -c '.projects[0].claims | [.label, (.claimed | length), .stale_known]' <<<"$out" 2>/dev/null)" '["managed-by:orchestrator-alpha",3,true]'
eq "fleet: native cross-repo dependencies (same-repo edges left to the project)" "$(jq -c '[.native_deps[] | "\(.blocker)>\(.blocked)"]' <<<"$out" 2>/dev/null)" '["gamma/lib#7>alpha/tool#1","gamma/lib#9>alpha/tool#12"]'
txt="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" 2>/dev/null)"
has "fleet text: stale claim with the release command" "$txt" "STALE claim: [alpha] alpha/tool#30 agent gone - no live or in-progress agent (pdo claim --release tool 30 --project alpha)"
has "fleet text: another manager's claims" "$txt" "managed-by:docs-team 1: (another manager: not in this install)"
has "fleet text: GitHub-only native dependency" "$txt" "gamma/lib#9 blocks alpha/tool#12 [GitHub only]"
out2="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 SMOKE_HERDR_FAIL=1 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: no herdr = stale claims unknown, none flagged" "$(jq -c '[(.stale_claims | length), .projects[0].claims.stale_known]' <<<"$out2" 2>/dev/null)" '[0,false]'
qx="$("${F[@]}" "$BIN/queue" --project alpha --all --json 2>/dev/null)"
eq "queue: another manager's label excludes" "$(jq -c '[.excluded[] | select(.number == 21) | .excluded[]]' <<<"$qx")" '["managed-by:docs-team"]'
eq "queue: our own label is claimed" "$(jq -c '[.excluded[] | select(.number == 22) | .excluded[]]' <<<"$qx")" '["claimed"]'
eq "queue: native blocked-by names the open blockers" "$(jq -c '[.excluded[] | select(.number == 23) | .excluded[]]' <<<"$qx")" '["blocked-by:tool#9,gamma/lib#7"]'
eq "queue: still ranks the unclaimed, unblocked work" "$(jq -c '[.ranked[].number]' <<<"$qx")" '[2,1]'

check "fleet without --write-advice writes nothing" test ! -e "$FS/fleet-advice.json"

out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=2000 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: low memory holds heavy, slows the rest" "$(jq -c '[.advice.alpha.advice, .advice.gamma.advice]' <<<"$out" 2>/dev/null)" '["hold","slow"]'
has "fleet: hold reason names memory" "$(jq -r .advice.alpha.reason <<<"$out" 2>/dev/null)" "heavy project"
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 PDO_FLEET_WEEKLY=95 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: weekly over ceiling = only P1" "$(jq -c '[.advice.alpha.advice, .advice.gamma.advice]' <<<"$out" 2>/dev/null)" '["go","hold"]'
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=3900 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: memory budget goes by priority and profile MB" "$(jq -c '[.advice.alpha.advice, .advice.alpha.suggested_max_active, .advice.gamma.advice, .advice.gamma.suggested_max_active]' <<<"$out" 2>/dev/null)" '["slow",2,"slow",0]'
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 PDO_FLEET_DISK_FREE_MB=1000 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: low disk holds" "$(jq -r .advice.gamma.advice <<<"$out" 2>/dev/null)" hold

out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 SMOKE_HERDR_FAIL=1 SMOKE_GH_RATE_FAIL=1 "$BIN/fleet" 2>&1)"; rc=$?
eq "fleet: herdr and gh failures don't crash" "$rc" 0
has "fleet: herdr failure is a warning" "$out" "herdr: workspace/agent list failed"
has "fleet: gh failure is a warning" "$out" "gh: rate_limit unavailable"
eq "fleet: GitHub's limits come from the headers of a real reply, a refusal included" "$("${F[@]}" "$BIN/fleet" --json 2>/dev/null | jq -c '[.system.gh[0] | .graphql.remaining, .core.remaining, .core.limit]')" "[4000,0,5000]"
slow() { : >"$SMOKE_LOG"; "${F[@]}" FLEET_SLOW_SEC=300 "$BIN/fleet" --json 2>/dev/null | jq -cS '[.projects[].claims, .native_deps]' | md5sum; grep -cE "query fleet(claims|deps)" "$SMOKE_LOG"; }
rm -f "$XDG_STATE_HOME/pdo-fleet/slow-facts.json"; one="$(slow)"; two="$(slow)"
eq "fleet: claims and dependencies are read again only after a while, with the same result" "$(head -1 <<<"$one") $([[ $(tail -1 <<<"$one") -gt 0 ]] && echo read) $(tail -1 <<<"$two")" "$(head -1 <<<"$two") read 0"
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --project gamma --json 2>/dev/null)"
eq "fleet --project limits the sections" "$(jq -c '[.projects[].project, (.advice | keys)]' <<<"$out" 2>/dev/null)" '["gamma",["alpha","gamma"]]'
"${F[@]}" "$BIN/fleet" --project nope >/dev/null 2>&1; eq "fleet --project unknown fails" "$?" 1

# cross-project dependencies
: >"$SMOKE_LOG"
eq "deps add (native)" "$("${F[@]}" "$BIN/fleet" deps add alpha/tool#5 blocks gamma/lib#7 --note "needs the API")" "added #1: alpha/tool#5 blocks gamma/lib#7 (native)"
check "deps add: native blocked_by takes the blocker's numeric issue id" grep -q "api -X POST repos/gamma/lib/issues/7/dependencies/blocked_by -F issue_id=5005" "$SMOKE_LOG"
err="$("${F[@]}" "$BIN/fleet" deps add alpha/tool#8 blocks gamma/lib#7 2>&1 >/dev/null)"
has "deps add: a PR blocker falls back with a warning" "$err" "native dependency not added (alpha/tool#8 is a pull request"
check "deps add: the fallback comments on the blocked issue" grep -q "api repos/gamma/lib/issues/7/comments -f body=\*\*Coordination (CEO):\*\* Blocked by alpha/tool#8" "$SMOKE_LOG"
eq "deps add: an existing native link counts as added" "$("${F[@]}" "$BIN/fleet" deps add gamma/lib#7 blocks alpha/tool#1 --as "Lib Lead" 2>/dev/null)" "added #3: gamma/lib#7 blocks alpha/tool#1 (native)"
eq "deps: native flag recorded" "$("${F[@]}" "$BIN/fleet" deps list --json | jq -c 'map("\(.id):\(.native):\(.by)")')" '["1:true:CEO","2:false:CEO","3:true:Lib Lead"]'
check "deps add: the next fleet run reads the dependencies again" test ! -e "$XDG_STATE_HOME/pdo-fleet/slow-facts.json"
has "deps add duplicate" "$("${F[@]}" "$BIN/fleet" deps add alpha/tool#5 blocks gamma/lib#7)" "already recorded"
"${F[@]}" "$BIN/fleet" deps add "tool#5" blocks gamma/lib#7 >/dev/null 2>&1; eq "deps add rejects a bare ref" "$?" 1
has "deps list" "$("${F[@]}" "$BIN/fleet" deps list)" "#1 alpha/tool#5 blocks gamma/lib#7 [native]  - needs the API"
out="$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet flags closed and merged blockers" "$(jq -c '[.deps[] | "\(.id):\(.blocker_state)"]' <<<"$out" 2>/dev/null)" '["1:closed","2:merged","3:open"]'
has "fleet text says mark done" "$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" 2>/dev/null)" "blocker CLOSED: mark done (pdo fleet deps done 1)"
eq "deps done by pair" "$("${F[@]}" "$BIN/fleet" deps done alpha/tool#5 blocks gamma/lib#7)" "done #1: alpha/tool#5 blocks gamma/lib#7"
check "deps done removes the native link" grep -q "api -X DELETE repos/gamma/lib/issues/7/dependencies/blocked_by/5005" "$SMOKE_LOG"
eq "deps done by id" "$("${F[@]}" "$BIN/fleet" deps done 2)" "done #2: alpha/tool#8 blocks gamma/lib#7"
check "deps done on a fallback dependency posts the matching comment" grep -q "No longer blocked by alpha/tool#8" "$SMOKE_LOG"
eq "deps list shows open only" "$("${F[@]}" "$BIN/fleet" deps list --json | jq -c 'map(.id)')" "[3]"
eq "deps list --all" "$("${F[@]}" "$BIN/fleet" deps list --all --json | jq -c 'map(.id)')" "[1,2,3]"
"${F[@]}" "$BIN/fleet" deps done 2 >/dev/null 2>&1; eq "deps done twice fails" "$?" 1
cat >"$T/fakebin/gh-native" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"issues/9/dependencies/blocked_by --jq"* ]]; then echo "gh $*" >>"$SMOKE_LOG"; printf '777\talpha/tool#6\n'; else exec "$(dirname "$0")/../fakebin/gh" "$@"; fi
EOF
mkdir -p "$T/ghn"; mv "$T/fakebin/gh-native" "$T/ghn/gh"; chmod +x "$T/ghn/gh"
eq "deps done: a link that exists only on GitHub is removed there" "$("${F[@]}" PATH="$T/ghn:$PATH" "$BIN/fleet" deps done alpha/tool#6 blocks gamma/lib#9 2>&1)" "done: alpha/tool#6 blocks gamma/lib#9 (GitHub only)"
check "deps done: ... by its issue id" grep -q "api -X DELETE repos/gamma/lib/issues/9/dependencies/blocked_by/777" "$SMOKE_LOG"
has "deps done: a pair neither list has still fails" "$("${F[@]}" PATH="$T/ghn:$PATH" "$BIN/fleet" deps done alpha/tool#4 blocks gamma/lib#9 2>&1)" "no open dependency matches"
out="$("${F[@]}" "$BIN/fleet" note alpha/tool#1 "alpha ships the API first; gamma starts after" 2>&1)"
has "fleet note posts and prints the link" "$out" "noted on alpha/tool#1 (CEO): https://"
check "fleet note heads the comment" grep -q "api repos/alpha/tool/issues/1/comments -f body=\*\*Coordination (CEO):\*\* alpha ships the API first" "$SMOKE_LOG"
"${F[@]}" "$BIN/fleet" note gamma/lib#7 "hand-off agreed" --as "Gamma Lead" >/dev/null 2>&1
check "fleet note --as names the manager" grep -q "body=\*\*Coordination (Gamma Lead):\*\* hand-off agreed" "$SMOKE_LOG"
eq "fleet note logs locally" "$(jq -sc 'map(select(.kind == "note") | .by)' "$FS/coordination-log.jsonl")" '["CEO","Gamma Lead"]'
"${F[@]}" "$BIN/fleet" note "tool#1" "x" >/dev/null 2>&1; eq "fleet note rejects a bare ref" "$?" 1

# the advice file, and queue / watch honouring it
"${F[@]}" PDO_FLEET_MEM_AVAIL_MB=2000 "$BIN/fleet" --write-advice >/dev/null 2>&1
eq "fleet --write-advice" "$(jq -r .projects.alpha.advice "$FS/fleet-advice.json" 2>/dev/null)" hold
qa() { "${F[@]}" "$@" "$BIN/queue" --project alpha --json 2>/dev/null; }
out="$(qa SMOKE_FLEET_ADVICE=ignore)"
eq "queue ignores advice by default" "$(jq -c '[.ranked[] | "\(.number):\(.auto_spawn)"]' <<<"$out")" '["2:true","1:true"]'
eq "queue reports advisory advice" "$(jq -c '[.fleet.advice, .fleet.honoured, .max_active]' <<<"$out")" '["hold",false,3]'
out="$(qa SMOKE_FLEET_ADVICE=honour)"
eq "queue honours hold; urgent bypass still wins" "$(jq -c '[.ranked[] | "\(.number):\(.auto_spawn):\(.fleet_hold)"]' <<<"$out")" '["2:true:false","1:false:true"]'
eq "queue: suggested_max_active bounds max_active" "$(jq -c '[.fleet.honoured, .max_active]' <<<"$out")" '[true,1]'
out="$("${F[@]}" SMOKE_FLEET_ADVICE=honour "$BIN/queue" --project alpha 2>/dev/null)"
has "queue summary shows the advice" "$out" "fleet: hold, max 1"
has "queue marks fleet-held rows" "$out" "(fleet hold)"
out="$("${F[@]}" SMOKE_FLEET_ADVICE=honour "$BIN/watch" --project alpha --peek 2>/dev/null)"
eq "watch: honoured advice bounds the slots" "$(jq -c '[.max_active, .free_slots, .fleet.advice]' <<<"$out" 2>/dev/null)" '[1,0,"hold"]'
jq '.generated_at -= 3 * 3600' "$FS/fleet-advice.json" >"$FS/x.json" && mv "$FS/x.json" "$FS/fleet-advice.json"
out="$(qa SMOKE_FLEET_ADVICE=honour)"
eq "queue ignores stale advice" "$(jq -c '[.fleet, .max_active, ([.ranked[].auto_spawn] | all)]' <<<"$out")" '[null,3,true]'

# --- watch: label-based QC pass, review-based feedback, WATCH_EVENT_HOOK ---
NOW_ISO="$(date -u +%FT%TZ)"; OLD_ISO="$(date -u -d '-2 hours' +%FT%TZ)"
mkprs() {  # mkprs <labels json array> <reviews json array>
  jq -n --argjson l "$1" --argjson r "$2" '{data: {repository: {open: {nodes: [{number: 5, state: "OPEN", isDraft: false,
    url: "https://github.com/acme/widget/pull/5", headRefName: "feat/5", headRefOid: "abc123", baseRefName: "main",
    mergeable: "MERGEABLE", labels: {nodes: ($l | map({name: .}))}, reviews: {nodes: $r}}]}, done: {nodes: []}}}}'
}
REVS="$(jq -nc --arg now "$NOW_ISO" --arg old "$OLD_ISO" '[
  {databaseId: 801, url: "https://github.com/acme/widget/pull/5#r801", body: "Button is misaligned", submittedAt: $now, authorAssociation: "MEMBER", author: {login: "boss"}},
  {databaseId: 802, url: "u", body: "drive-by", submittedAt: $now, authorAssociation: "NONE", author: {login: "rando"}},
  {databaseId: 803, url: "u", body: "", submittedAt: $now, authorAssociation: "OWNER", author: {login: "boss"}},
  {databaseId: 800, url: "u", body: "old review", submittedAt: $old, authorAssociation: "OWNER", author: {login: "boss"}}]')"
mkprs '["ready for QC"]' "$REVS" >"$T/prs.json"
WS="$T/watch-state"; mkdir -p "$WS/agents"
# a hibernated agent on widget#5 (branch feat/5) is tracked without herdr, so qc_complete can fire for it
jq -n '{repo: "widget", number: 5, name: "widget-5 thing", branch: "feat/5", hibernated_at: 1, session_id: "s5"}' >"$WS/agents/widget-5.json"
W() { PDO_STATE_DIR="$WS" SMOKE_PRS="$T/prs.json" "$BIN/watch" --project acme "$@" 2>"$T/watch.err"; }
# a closed-out agent whose issue still carries the claim label: the watcher releases it once
jq -n '{repo: "widget", number: 6, name: "widget-6 done", branch: "feat/6", hibernated_at: 1, closed_out: true, done_tracking: true,
  claim_label: "managed-by:orchestrator-acme"}' >"$WS/agents/widget-6.json"
: >"$SMOKE_LOG"
W >/dev/null   # first run: baseline
check "watch: releases a finished agent's claim label" grep -q "api -X DELETE repos/acme/widget/issues/6/labels/managed-by%3Aorchestrator-acme" "$SMOKE_LOG"
check "watch: records the release" jq -e '.claim_released_at > 0' "$WS/agents/widget-6.json"
: >"$SMOKE_LOG"; W >/dev/null
eq "watch: releases once" "$(grep -c 'issues/6/labels' "$SMOKE_LOG")" 0
# rewind the review cursor so the reviews above count as new; the old one stays before it
jq --arg s "$(date -u -d '-1 hour' +%FT%TZ)" '.review_since = $s | .review_seen = []' "$WS/acme-watch.json" >"$WS/x" && mv "$WS/x" "$WS/acme-watch.json"
out="$(W)"
eq "watch: trusted CHANGES_REQUESTED reviews become qc_feedback" "$(jq -c '[.events[] | select(.type == "qc_feedback") | "\(.repo)#\(.number):\(.id):\(.author):\(.source)"]' <<<"$out" 2>/dev/null)" '["widget#5:801:boss:review","widget#5:803:boss:review"]'
has "watch: an empty review body points at the inline comments" "$(jq -r '.events[] | select(.id == 803) | .body' <<<"$out" 2>/dev/null)" "inline comments"
eq "watch: no comment polling or label edits left in the engine" "$(grep -c 'issues/comments\|pr edit\|pr comment' "$SMOKE_LOG")" 0
# an agent that opened a gate after its PR merged is still waiting; without the gate it is finished
cp "$WS/agents/widget-5.json" "$WS/x5"; cp "$WS/acme-watch.json" "$WS/xw"
jq '.data.repository |= (.done.nodes = (.open.nodes | map(.state = "MERGED")) | .open.nodes = [])' "$T/prs.json" >"$T/prs-merged.json"
gated() { jq "$1" "$WS/x5" >"$WS/agents/widget-5.json"; PDO_STATE_DIR="$WS" SMOKE_PRS="$T/prs-merged.json" "$BIN/watch" --project acme >/dev/null 2>&1; jq -c '.done_tracking' "$WS/agents/widget-5.json"; }
eq "watch: a merged PR doesn't finish an agent whose gate is open" "$(gated '.gate = {since: 5, kind: "decision"}') $(gated '.gate = {since: 5, cleared_at: 6}')" "null true"
mv "$WS/x5" "$WS/agents/widget-5.json"; mv "$WS/xw" "$WS/acme-watch.json"
out="$(W)"
eq "watch: a review is raised once" "$(jq -c '[.events[] | select(.type == "qc_feedback")] | length' <<<"$out" 2>/dev/null)" 0
eq "watch: waiting on QC while 'ready for QC'" "$(jq -c '[.waiting_on_you[] | select(.agent == "widget#5") | .why]' <<<"$out" 2>/dev/null)" '["QC"]'
# the human's pass: add 'QC complete - ready to review' (here without removing 'ready for QC')
mkprs '["ready for QC","QC complete - ready to review"]' '[]' >"$T/prs.json"
out="$(W)"
eq "watch: the QC done label is the pass (qc_complete)" "$(jq -c '[.events[] | select(.type == "qc_complete") | .agent]' <<<"$out" 2>/dev/null)" '["widget#5"]'
eq "watch: a passed PR no longer waits on QC" "$(jq -c '[.waiting_on_you[] | select(.agent == "widget#5")] | length' <<<"$out" 2>/dev/null)" 0
out="$(W)"
eq "watch: qc_complete fires once" "$(jq -c '[.events[] | select(.type == "qc_complete")] | length' <<<"$out" 2>/dev/null)" 0
eq "watch: human_queue lists the UX review" "$(jq -c .human_queue.ux_review <<<"$out" 2>/dev/null)" '[{"pr":"widget#5","url":"https://github.com/acme/widget/pull/5"}]'
# the human's UX pass: QC complete -> Ready for Merge prompts nobody again
mkprs '["Ready for Merge"]' '[]' >"$T/prs.json"
out="$(W)"
eq "watch: the UX pass (QC complete -> Ready for Merge) fires no qc_complete" "$(jq -c '[.events[] | select(.type == "qc_complete")] | length' <<<"$out" 2>/dev/null)" 0
eq "watch: Ready for Merge counts toward the PR cap" "$(jq -c .pr_cap.open_awaiting_human <<<"$out" 2>/dev/null)" 1
eq "watch: human_queue lists Ready for Merge" "$(jq -c '[.human_queue.ready_for_merge[].pr]' <<<"$out" 2>/dev/null)" '["widget#5"]'
eq "watch: the PR cap counts per repo" "$(jq -c '[.pr_cap.by_repo, .pr_cap.capped, .pr_cap.reached]' <<<"$out" 2>/dev/null)" '[{"widget":1},[],false]'
echo 1 >"$WS/acme-pr-cap"; out="$(W)"
eq "watch: a repo at its cap: pr_cap_reached names it" "$(jq -c '[.events[] | select(.type == "pr_cap_reached") | "\(.repo):\(.open_awaiting_human)/\(.cap)"]' <<<"$out" 2>/dev/null)" '["widget:1/1"]'
eq "watch: every repo capped: no free slots" "$(jq -c '[.pr_cap.reached, .free_slots]' <<<"$out" 2>/dev/null)" '[true,0]'
out="$(W)"; eq "watch: pr_cap_reached fires once per repo" "$(jq -c '[.events[] | select(.type == "pr_cap_reached")] | length' <<<"$out" 2>/dev/null)" 0
rm -f "$WS/acme-pr-cap"; out="$(W)"
eq "watch: a repo dropping under its cap frees slots" "$(jq -c '[.events[] | select(.type == "slot_freed")] | length' <<<"$out" 2>/dev/null)" 1
eq "watch: queue rows of a capped repo are held, and recover" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, json, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
q = [{"repo": "widget", "auto_spawn": True}, {"repo": "gizmo", "auto_spawn": True}, {"repo": "widget", "auto_spawn": False}]
held = w.mark_pr_capped(q, {"capped": ["widget"]})
back = w.mark_pr_capped(held, {"capped": []})
print(json.dumps([[r["auto_spawn"] for r in held], [bool(r.get("pr_capped")) for r in held], [r["auto_spawn"] for r in back],
                  any("pr_capped" in r or "auto_spawn_uncapped" in r for r in back)], separators=(",", ":")))
PY
)" '[[false,true,false],[true,false,true],[true,true,false],false]'
# tmp-sweep: stale profiles, finished and orphaned scratchpads, old cache files go; in-use, fresh and home-dir ones stay
C="$TMP_SWEEP_ROOT/claude-$(id -u)"; S1="$C/-x-widget-5/s-live"; S2="$C/-x-widget-6/s-done"; S3="$C/-x-widget-7/s-old"
HS="$C/$(tr / - <<<"$HOME")/s-home"
mkdir -p "$S1/scratchpad/stale/Default" "$S1/scratchpad/busy" "$S1/scratchpad/fresh" "$S2/scratchpad" "$S3" "$HS/scratchpad/prof" "$TMP_SWEEP_ROOT/jest_rs/a"
touch "$S1/scratchpad/stale/Default/Preferences" "$S1/scratchpad/busy/Local State" "$S1/scratchpad/fresh/Local State" \
  "$S1/notes.md" "$S2/scratchpad/brief.md" "$S3/old.txt" "$HS/scratchpad/prof/Local State" "$TMP_SWEEP_ROOT/jest_rs/a/new"
touch -d '2 hours ago' "$S1/scratchpad/stale" "$S1/scratchpad/stale/Default" "$S1/scratchpad/stale/Default/Preferences" \
  "$S1/scratchpad/busy" "$S1/scratchpad/busy/Local State" "$HS/scratchpad/prof" "$HS/scratchpad/prof/Local State"
touch -d '3 days ago' "$TMP_SWEEP_ROOT/jest_rs/a/old"
touch -d '10 days ago' "$S3/old.txt" "$S3"
echo '{"repo":"widget","number":60,"session_id":"s-done","hibernated_at":1,"closed_out":true,"done_tracking":true}' >"$WS/agents/widget-60.json"
echo '{"repo":"widget","number":59,"session_id":"s-live"}' >"$WS/agents/widget-59.json"
mkdir -p "$C/-x-personal/s-own/prof"; touch -d '2 hours ago' "$C/-x-personal/s-own/prof/Local State" "$C/-x-personal/s-own/prof"
(exec -a "chrome --user-data-dir=$S1/scratchpad/busy" sleep 30) & BUSY=$!
sleep 0.2
out="$(PDO_STATE_DIR="$WS" "$BIN/tmp-sweep" --project acme --json)"
kill $BUSY 2>/dev/null; wait $BUSY 2>/dev/null
eq "tmp-sweep: removes stale profile, finished and orphaned sessions, old cache files" \
  "$(jq -c '[.removed[].why] | sort' <<<"$out" 2>/dev/null)" '["browser profile","finished agent","jest_rs cache (files > 1 day)","untouched 7+ days"]'
eq "tmp-sweep: keeps in-use and fresh profiles, notes, new cache files, home-dir sessions" \
  "$(for f in "$S1/scratchpad/busy" "$S1/scratchpad/fresh" "$S1/notes.md" "$TMP_SWEEP_ROOT/jest_rs/a/new" "$HS/scratchpad/prof" "$S1/scratchpad/stale" "$S2" "$S3"; do [[ -e $f ]] && printf 1 || printf 0; done)" "11111000"
check "tmp-sweep: a session that is no agent's keeps its browser profile" test -e "$C/-x-personal/s-own/prof/Local State"
rm -f "$WS/agents/widget-59.json"
out="$(PDO_STATE_DIR="$WS" "$BIN/tmp-sweep" --project acme --session s-live --json)"
eq "tmp-sweep --session: a just-stopped session's profiles go at once" "$(jq -c '[.removed[].path | sub(".*/"; "")] | sort' <<<"$out")" '["busy","fresh"]'
# an agent with an open PR keeps its scratchpad (even untouched 7+ days), but not its idle profiles; --whole clears an ended session
S4="$C/-x-widget-61/s-pr"; S5="$C/-x-widget-62/s-gone"; S6="$C/-x-orch/s-qc"
mkdir -p "$S4/scratchpad/prof" "$S5" "$S6/scratchpad/prof"
touch "$S4/notes.md" "$S4/scratchpad/prof/Local State" "$S5/old.txt" "$S6/scratchpad/prof/Local State"
touch -d '10 days ago' "$S4/notes.md" "$S4/scratchpad/prof/Local State" "$S4/scratchpad/prof" "$S4/scratchpad" "$S4" "$S5/old.txt" "$S5"
echo '{"repo":"widget","number":61,"branch":"feat/61","session_id":"s-pr","hibernated_at":1}' >"$WS/agents/widget-61.json"
echo '{"repo":"widget","number":62,"branch":"feat/62","session_id":"s-gone","hibernated_at":1}' >"$WS/agents/widget-62.json"
out="$(PDO_STATE_DIR="$WS" "$BIN/tmp-sweep" --project acme --json)"
eq "tmp-sweep: a hibernated agent keeps its scratchpad, with or without a PR, and loses its idle profile" \
  "$(for f in "$S4/notes.md" "$S4/scratchpad/prof" "$S5"; do [[ -e $f ]] && printf 1 || printf 0; done)" "101"
PDO_STATE_DIR="$WS" "$BIN/tmp-sweep" --project acme --session s-pr --whole --json >/dev/null
out="$(PDO_STATE_DIR="$WS" "$BIN/tmp-sweep" --project acme --session s-qc --whole --json)"
eq "tmp-sweep --whole: an ended session goes, an open-PR agent's stays" \
  "$(jq -r '.removed[].why' <<<"$out"; for f in "$S6" "$S4/notes.md"; do [[ -e $f ]] && printf 1 || printf 0; done)" "ended session
01"
rm -f "$WS/agents/widget-61.json" "$WS/agents/widget-62.json"
# Claude Code's numbered folders (s/<12 digits>): matched to the agent's session exactly, or left alone
num() { python3 -c "import sys; sys.path.insert(0, '$BIN'); import pdo_config; print(*(pdo_config.scratch_names('$1') - {'$1'}))"; }
eq "scratch_names: Claude Code's own number for a session" "$(num 00000000-0000-4000-8000-000000000001)" "$(python3 -c "import hashlib; print(str(int(hashlib.sha256(b'00000000-0000-4000-8000-000000000001').hexdigest()[:16], 16) % 10**12).zfill(12))")"
NW="$T/numsweep"; mkdir -p "$NW/agents" "$NW/cc/sessions"; OUT="$T/outside"; mkdir -p "$OUT"; echo keep >"$OUT/file"
rec() { mkdir -p "$C/s/$(num "$1")/scratchpad"; echo x >"$C/s/$(num "$1")/scratchpad/f"; echo "{\"repo\":\"widget\",\"number\":$2,\"session_id\":\"$1\"$3}" >"$NW/agents/widget-$2.json"; }
FIN=',"hibernated_at":1,"closed_out":true,"done_tracking":true'
rec n-done 1 "$FIN"; rec n-merged 11 ',"hibernated_at":1,"done_tracking":true'; rec n-tab 12 ',"closed_out":true,"done_tracking":true'; ln -s "$OUT" "$C/s/$(num n-done)/scratchpad/link"
rec n-gone 2 ',"hibernated_at":1,"closed_out":true,"worktree":"/nonexistent/wt"'
rec n-qcdone 3 ",\"hibernated_at\":1,\"closed_out\":true,\"worktree\":\"$OUT\""
rec n-hib 4 ',"hibernated_at":1'; rec n-paused 5 "$FIN"',"paused":{"reason":"question"}'
rec n-run 6 ''; rec n-kept 7 "$FIN"',"keep_open":{"reason":"x"}'
rec n-open 8 "$FIN"; rec n-back 9 "$FIN"
mkdir -p "$C/s/999999999999" "$C/s/888888888888"; touch -d '10 days ago' "$C/s/888888888888"
touch -d '10 days ago' "$C/s/$(num n-hib)/scratchpad/f" "$C/s/$(num n-hib)/scratchpad" "$C/s/$(num n-hib)"
ln -s "$OUT" "$C/s/777777777777"; touch -hd '10 days ago' "$C/s/777777777777"
sleep 60 <"$C/s/$(num n-open)/scratchpad/f" & OPENPID=$!
echo "{\"pid\":$$,\"sessionId\":\"n-back\",\"startedAt\":1}" >"$NW/cc/sessions/1.json"
ns() { env PDO_STATE_DIR="$NW" CLAUDE_CONFIG_DIR="$NW/cc" "$BIN/tmp-sweep" --project acme --json "$@" | jq -c '[.removed[]|select(.path|test("/s/"))|(.owner // .why)]|sort'; }
WANT='["untouched 7+ days","widget#1","widget#2"]'
eq "tmp-sweep --dry-run: only finished agents and old unmatched folders, with the owner" "$(ns --dry-run)" "$WANT"
check "tmp-sweep --dry-run: deletes nothing" test -e "$C/s/$(num n-done)/scratchpad/f"
echo '{' >"$NW/agents/widget-10.json"
eq "tmp-sweep: an unreadable record stops the 7-day rule, which can't tell whose a folder is" "$(ns --dry-run)" '["widget#1","widget#2"]'
rm "$NW/agents/widget-10.json"
mkdir -p "$NW/fl"; nk() { PDO_FLEET_DIR="$NW/fl" ns "$@"; }
printf '# a comment\n%s\n%s\n' "$C/s/$(num n-done)/scratchpad/f" "$C/s/888888888888/" >"$NW/fl/tmp-keep.txt"
eq "tmp-sweep: a path in tmp-keep.txt stays, with the folder that holds it; the others go" "$(nk --dry-run)" '["widget#2"]'
eq "tmp-sweep --whole: tmp-keep.txt holds there too" "$(nk --dry-run --session 888888888888 --whole)" '[]'
rm "$NW/fl/tmp-keep.txt"; mkdir "$NW/fl/tmp-keep.txt"
out="$(PDO_FLEET_DIR="$NW/fl" PDO_STATE_DIR="$NW" CLAUDE_CONFIG_DIR="$NW/cc" "$BIN/tmp-sweep" --project acme 2>&1)"; rc=$?
has "tmp-sweep: a keep list that can't be read stops the sweep" "$rc $out" "1 tmp-sweep: can't read tmp-keep.txt, so nothing is removed"
eq "tmp-sweep: the real run removes the same" "$(ns)" "$WANT"
left=""; for x in n-merged n-tab n-qcdone n-hib n-paused n-run n-kept n-open n-back; do [[ -e "$C/s/$(num $x)/scratchpad/f" ]] || left+="$x "; done
eq "tmp-sweep: merged but only hibernated or still open, passed but unmerged, hibernated, paused, running, kept open, open file, and resumed agents keep theirs" "$left" ""
check "tmp-sweep: a link is never followed" test -e "$OUT/file" -a -L "$C/s/777777777777" -a -e "$C/s/999999999999"
kill $OPENPID 2>/dev/null; wait $OPENPID 2>/dev/null
eq "tmp-sweep: once the file is closed, it goes" "$(ns)" '["widget#8"]'
rm -rf "$C/s"
eq "watch: wrap-up or rebase marker counts as finished" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
print([w.finished_marker(t) for t in ("x\nWrap-up done", "pushed\nrebase done", "Rebased onto main @ abc; idle")])
PY
)" '[True, True, False]'
eq "watch: a wrap-up marker closes out without the idle grace; others still wait" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys, types
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.subprocess.run = lambda *a, **k: types.SimpleNamespace(returncode=0, stdout="ok", stderr="")
def agent(n, labels, done, status="idle", mins=0):
    return {"repo": "widget", "number": n, "status": status, "question_pending": False, "session_id": "s",
            "unchanged_min": mins, "wrapup_done": done, "pr": {"state": "OPEN", "labels": labels}}
ag = {"a": agent(1, [w.QC_DONE], True), "b": agent(2, [w.QC_DONE], True, status="working"),
      "c": agent(3, [w.QC_READY], False), "d": agent(4, [w.QC_DONE], False), "e": agent(5, [w.QC_READY], False, mins=9)}
print(sorted((e["agent"], e["type"]) for e in w.auto_hibernate("acme", ag)))
PY
)" "[('a', 'closed_out'), ('e', 'hibernated')]"
# keep-open: one session that makes several PRs in a row
KO="$T/keepopen"; mkdir -p "$KO/agents"
echo '{"repo":"widget","number":7,"name":"widget-7 phases","session_id":"s","branch":"feat/7"}' >"$KO/agents/widget-7.json"
ko() { env PDO_STATE_DIR="$KO" "$BIN/agent-meta" keep-open widget "$@" --project acme 2>&1; }
ko 7 >/dev/null; eq "keep-open: needs a reason or --off" "$?" 2
has "keep-open: an unknown agent is an error" "$(ko 99 --reason x)" "no record of widget#99"
has "keep-open: set" "$(ko 7 --reason "seven PRs from one session")" "is kept open: seven PRs"
for m in "" --closed-out "--pause question"; do
  out="$(PDO_STATE_DIR="$KO" "$BIN/hibernate" widget 7 --project acme $m 2>&1)"; eq "hibernate ${m:-(default)}: refuses a kept-open agent" "$? $(grep -c 'is kept open: seven PRs' <<<"$out")" "3 1"
done
eq "watch: a kept-open agent is neither paused, hibernated, nor closed out; without the mark each one is" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys, types
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.subprocess.run = lambda *a, **k: types.SimpleNamespace(returncode=0, stdout="ok", stderr="")
def fleet(kept):
    def agent(n, state, labels=(), **k):
        return {"repo": "widget", "number": n, "status": "idle", "question_pending": False, "session_id": "s", "unchanged_min": 600, "wrapup_done": False,
                "pr": {"state": state, "labels": list(labels)}, "keep_open": {"reason": "x"} if kept else None, **k}
    return {"ready": agent(1, "OPEN", [w.QC_READY]), "merged": agent(2, "MERGED"), "passed": agent(3, "OPEN", [w.QC_DONE], wrapup_done=True),
            "closed": agent(4, None, issue_state="closed"), "asks": agent(5, "OPEN", question_pending=True), "hold": agent(6, "OPEN", on_hold=True)}
for kept in (True, False):
    ag = fleet(kept)
    print(len(w.auto_hibernate("acme", ag)), len(w.auto_hibernate("acme", fleet(kept), closeout_only=True)), end=" ")
a = fleet(True)["merged"]; w.classify(a); print(a["idle_reason"])
PY
)" "0 0 6 5 idle"
ko 7 --off >/dev/null; eq "keep-open --off: the record is as before" "$(jq -c 'has("keep_open")' "$KO/agents/widget-7.json")" false
eq "watch: Claude Code's own redraws don't restart the idle time; new text, a draft, and a changed menu do" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
R = "\u2500" * 60
def scr(body="Which do you want? 1/2/3", recap="", draft="", foot="  ctx 20% | wk 59%\n  auto mode on"):
    return f"\u25cf {body}\n\n\u273b Cooked for 8s\n\n{recap}{R}\n\u276f {draft}\n{R}\n{foot}"
a = w.screen_digest(scr())
print([w.screen_digest(x) == a for x in (scr(foot="  Update available! Run x\n  ctx 31% | Model: y"), scr(recap="\u203b recap: the agent asked\n  and waits\n\n"),
       scr(body="Done."), scr(draft="take 2"))], end=" ")
menu = lambda o: f"text\n{R}\n\u276f 1. A\n{R}\n  2. {o}\nEnter to select"
print(w.screen_digest(menu("B")) == w.screen_digest(menu("C")), w.screen_digest("") == w.screen_digest(""))
PY
)" "[True, True, False, False] False True"
eq "watch: idle reasons and long stalls" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
def agent(labels=(), state="OPEN", status="idle", mins=60, **kw):
    a = {"status": status, "question_pending": False, "unchanged_min": mins, "issue_state": "open",
         "pr": {"state": state, "labels": list(labels)} if state else None}
    a.update(kw); w.classify(a); return a
cases = [agent(status="working"), agent(question_pending=True), agent(state="MERGED"),
         agent(state=None, issue_state="closed"), agent(git_hold="2 commits not pushed to the PR branch"),
         agent(ux_gate=True), agent([w.QC_READY]), agent([w.QC_DONE]), agent([w.MERGE_READY]),
         agent([w.QC_ESCALATED]), agent(state=None, likely_fixed=True), agent(state=None, on_hold=True),
         agent(state=None, stalled=True), agent()]
print([a["idle_reason"] for a in cases])
long = [agent(state=None, stalled=True, mins=24 * 60), agent(git_hold="1 commit not pushed", mins=24 * 60),
        agent([w.QC_READY], mins=48 * 60), agent(state=None, stalled=True, mins=23 * 60),
        agent(state=None, question_pending=True, mins=48 * 60), agent(state="MERGED", mins=48 * 60)]
print([a["stalled_long"] for a in long])
prev = {"agents": {}, "queue": [], "pr_cap": {}}
cur = {"agents": {"x#1": dict(long[1], repo="x", number=1, parked=False, merged=False, stalled=False, workspace="x-1 w", design_ready=False)},
       "self_managed_agents": {"g#2": dict(long[0], repo="g", workspace="g-2 w")},
       "queue": [], "pr_cap": {}, "usage_over_ceiling": False, "free_slots": 0}
print(sorted((e["type"], e["agent"], bool(e.get("quiet"))) for e in w.events(prev, cur) if e["type"] == "stalled_long"))
print([e["type"] for e in w.events(cur, cur) if e["type"] == "stalled_long"])
PY
)" "[None, 'question', 'finished-should-close', 'finished-should-close', 'unpushed', 'UX gate', 'waiting on QC', 'waiting on UX review', 'waiting on merge', 'QC escalated', 'confirm likely-fixed', 'on hold', 'stalled', 'idle']
[True, True, False, False, False, False]
[('stalled_long', 'g#2', True), ('stalled_long', 'x#1', False)]
[]"
eq "watch: self-managed agents are closed out and paused, never parked" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys, types
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.subprocess = types.SimpleNamespace(run=lambda *a, **k: types.SimpleNamespace(returncode=0, stdout="ok", stderr=""))
w.CFG["repo_manager"] = {"gov": "Repo Manager (gov)"}
def agent(n, state, labels=(), issue="open"):
    return {"repo": "gov", "number": n, "status": "idle", "question_pending": False, "session_id": "s", "unchanged_min": 30,
            "wrapup_done": False, "issue_state": issue, "pr": {"state": state, "labels": list(labels)} if state else None}
ag = {"m": agent(1, "MERGED"), "q": agent(2, "OPEN", [w.QC_READY]), "c": agent(3, None, issue="closed"),
      "a": dict(agent(4, None), ux_gate=True, unchanged_min=61), "b": dict(agent(5, None), question_pending=True, status="blocked", unchanged_min=61),
      "d": dict(agent(6, None), question_pending=True, status="blocked")}
print(sorted((e["agent"], e["type"], e["owner"]) for e in w.auto_hibernate("acme", ag, closeout_only=True)))
PY
)" "[('a', 'paused', 'Repo Manager (gov)'), ('b', 'paused', 'Repo Manager (gov)'), ('c', 'closed_out', 'Repo Manager (gov)'), ('m', 'closed_out', 'Repo Manager (gov)')]"
# feedback took the pass labels off; agent QC escalates; then a direct no-UX pass fires once
mkprs '["QC escalated"]' '[]' >"$T/prs.json"
out="$(W)"
eq "watch: QC escalated waits on the human" "$(jq -c '[.waiting_on_you[] | select(.agent == "widget#5") | .why]' <<<"$out" 2>/dev/null)" '["QC escalated"]'
mkprs '["Ready for Merge","UX testing skipped"]' '[]' >"$T/prs.json"
out="$(W)"
eq "watch: Ready for Merge as the first pass fires qc_complete" "$(jq -c '[.events[] | select(.type == "qc_complete") | .label]' <<<"$out" 2>/dev/null)" '["Ready for Merge"]'
eq "watch: human_queue marks UX skipped" "$(jq -c '[.human_queue.ready_for_merge[].ux_skipped]' <<<"$out" 2>/dev/null)" '[true]'
# with agent QC on, 'ready for QC' is the QC Agent's queue, not the human's
mkprs '["ready for QC"]' '[]' >"$T/prs.json"
out="$(AGENT_QC_PORTS="3998 4998" W)"
eq "watch: agent QC on: ready for QC leaves waiting_on_you" "$(jq -c '[.waiting_on_you[] | select(.agent == "widget#5")] | length' <<<"$out" 2>/dev/null)" 0
eq "watch: agent QC on: human_queue.agent_qc" "$(jq -c '[.human_queue.agent_qc[].pr]' <<<"$out" 2>/dev/null)" '["widget#5"]'

# WATCH_EVENT_HOOK: context in, events out, merged; quiet ones ride along
cat >"$T/hook-ok" <<'EOF'
#!/usr/bin/env bash
cat >"$SMOKE_DIR/hook-ctx.json"
echo "peek=${PDO_WATCH_PEEK:-}" >>"$SMOKE_LOG"
echo '[{"type":"qc_feedback","repo":"widget","number":5,"id":77,"author":"boss","url":"u","body":"from the hook"},{"type":"hook_note","quiet":true,"detail":"x"},"junk",{"notype":1}]'
EOF
printf '#!/usr/bin/env bash\necho nope >&2; exit 3\n' >"$T/hook-fail"
printf '#!/usr/bin/env bash\nsleep 5; echo []\n' >"$T/hook-slow"
printf '#!/usr/bin/env bash\necho "not json"\n' >"$T/hook-bad"
chmod +x "$T/hook-ok" "$T/hook-fail" "$T/hook-slow" "$T/hook-bad"
jq '.event_since = null | .qc_since = "2026-01-02T03:04:05Z"' "$WS/acme-watch.json" >"$WS/x" && mv "$WS/x" "$WS/acme-watch.json"
LEGACY="$(jq -r .qc_since "$WS/acme-watch.json")"
out="$(WATCH_EVENT_HOOK="$T/hook-ok" W)"; rc=$?
eq "watch hook: exit 0" "$rc" 0
eq "watch hook: wake events merged" "$(jq -c '[.events[] | select(.type == "qc_feedback") | .id]' <<<"$out" 2>/dev/null)" '[77]'
eq "watch hook: quiet events ride along" "$(jq -c '[.events[] | select(.quiet == true) | .type]' <<<"$out" 2>/dev/null)" '["hook_note"]'
has "watch hook: malformed events dropped with a warning" "$(cat "$T/watch.err")" "dropped 2 malformed"
eq "watch hook: context keys" "$(jq -c '[.org, .repos, .trusted_associations, .labels.qc_ready, .peek]' "$T/hook-ctx.json" 2>/dev/null)" '["acme",["widget"],["COLLABORATOR","MEMBER","OWNER"],"ready for QC",false]'
eq "watch hook: context PR index has labels and heads" "$(jq -c '[.prs[] | "\(.repo)#\(.number):\(.head):\(.head_sha)"]' "$T/hook-ctx.json" 2>/dev/null)" '["widget#5:feat/5:abc123"]'
has "watch hook: the legacy cursor seeds since (clamped to 7 days)" "$(jq -r .since "$T/hook-ctx.json")" "$(date -u -d '-7 days' +%F)"
SINCE1="$(jq -r .event_since "$WS/acme-watch.json")"
check "watch hook: a clean run advances event_since" test "$SINCE1" != null -a "$SINCE1" != "$LEGACY"
out="$(WATCH_EVENT_HOOK="$T/hook-ok" PDO_STATE_DIR="$WS" SMOKE_PRS="$T/prs.json" "$BIN/watch" --project acme --peek 2>/dev/null)"
# the rate guard reads GraphQL's own rateLimit (the login's enforced bucket), not REST rate_limit
WR="$T/watch-rate"; cp -r "$WS" "$WR"
PDO_STATE_DIR="$WR" SMOKE_PRS="$T/prs.json" "$BIN/watch" --project acme >/dev/null 2>&1
eq "watch: no rateLimit in the PR query falls back to a GraphQL rateLimit read" "$(jq -c .github.graphql_left "$WR/acme-watch.json")" 4000
jq '.data.rateLimit = {remaining: 120}' "$T/prs.json" >"$T/prs-low.json"
PDO_STATE_DIR="$WR" SMOKE_PRS="$T/prs-low.json" "$BIN/watch" --project acme >/dev/null 2>&1
eq "watch: the PR query's rateLimit sets graphql_left and rate_low" "$(jq -c '[.github.graphql_left, .github.rate_low]' "$WR/acme-watch.json")" "[120,true]"
eq "watch hook: --peek tells the hook" "$(jq -c .peek "$T/hook-ctx.json")" true
check "watch hook: --peek sets PDO_WATCH_PEEK" grep -q "peek=1" "$SMOKE_LOG"
for h in fail slow bad; do
  out="$(WATCH_EVENT_HOOK="$T/hook-$h" WATCH_EVENT_HOOK_TIMEOUT=1 W)"; rc=$?
  eq "watch hook ($h): no crash" "$rc" 0
  eq "watch hook ($h): event_hook_failed (quiet)" "$(jq -c '[.events[] | .type]' <<<"$out" 2>/dev/null)" '["event_hook_failed"]'
  eq "watch hook ($h): event_since kept" "$(jq -r .event_since "$WS/acme-watch.json")" "$SINCE1"
done
has "watch hook: failures warn on stderr" "$(cat "$T/watch.err")" "WATCH_EVENT_HOOK"
out="$(WATCH_EVENT_HOOK="$T/missing-hook" W)"
eq "watch hook: a missing hook is a warning" "$(jq -c '[.events[] | .type]' <<<"$out" 2>/dev/null)" '["event_hook_failed"]'
eq "project-env prints WATCH_EVENT_HOOK" "$(WATCH_EVENT_HOOK=hooks/x "$BIN/project-env" --project acme WATCH_EVENT_HOOK)" "$T/cfg-a/hooks/x"

# --- herdr layouts: one tab per agent in its manager's home, old one-workspace-per-agent, mixed ---
HL="$T/layout"; mkdir -p "$HL"
# home "acme" (tabs: Orchestrator, widget-7) + an old-layout workspace widget-5 + intake on its own
echo '{"result":{"workspaces":[{"label":"acme","workspace_id":"wH","agent_status":"blocked"},{"label":"widget-5 old fix","workspace_id":"wO","agent_status":"idle"},{"label":"intake","workspace_id":"wI","agent_status":"idle"}]}}' >"$HL/ws.json"
echo '{"result":{"tabs":[{"label":"Orchestrator (acme)","number":1,"tab_id":"wH:t1","workspace_id":"wH","agent_status":"idle"},{"label":"widget-7 tabbed fix","number":2,"tab_id":"wH:t2","workspace_id":"wH","agent_status":"blocked"},{"label":"1","number":1,"tab_id":"wO:t1","workspace_id":"wO","agent_status":"idle"},{"label":"1","number":1,"tab_id":"wI:t1","workspace_id":"wI","agent_status":"idle"},{"label":"2","number":2,"tab_id":"wI:t2","workspace_id":"wI","agent_status":"unknown"}]}}' >"$HL/tabs.json"
echo '{"result":{"agents":[{"agent":"claude","name":"orchestrator-acme","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"},{"agent":"claude","name":"widget-7","workspace_id":"wH","tab_id":"wH:t2","pane_id":"wH:p2","agent_status":"blocked"},{"agent":"claude","name":"widget-5","workspace_id":"wO","tab_id":"wO:t1","pane_id":"wO:p1","agent_status":"idle"},{"agent":"claude","name":"intake","workspace_id":"wI","tab_id":"wI:t1","pane_id":"wI:p1","agent_status":"idle"}]}}' >"$HL/agents.json"
L=(env SMOKE_HERDR_WS="$HL/ws.json" SMOKE_HERDR_TABS="$HL/tabs.json" SMOKE_HERDR_AGENTS="$HL/agents.json")
eq "layout: find a tab agent by its tab label" "$("${L[@]}" "$BIN/herdr-agent" find "widget-7 tabbed fix" | jq -c '[.layout, .workspace, .tab_id, .pane_id, .status]')" '["tab","acme","wH:t2","wH:p2","blocked"]'
eq "layout: find an old-layout agent by its workspace label" "$("${L[@]}" "$BIN/herdr-agent" find "widget-5 old fix" | jq -c '[.layout, .tab_id, .pane_id]')" '["workspace","wO:t1","wO:p1"]'
eq "layout: the manager is tab 1 of its home" "$("${L[@]}" "$BIN/herdr-agent" find "Orchestrator (acme)" | jq -c '[.layout, .tab_id]')" '["tab","wH:t1"]'
eq "layout: names = tab labels + old workspace labels, not the home or unnamed extra tabs" "$("${L[@]}" "$BIN/herdr-agent" names | LC_ALL=C sort | paste -sd'|')" 'Orchestrator (acme)|intake|widget-5 old fix|widget-7 tabbed fix'
check "layout: an unknown name is not found" bash -c "! ${L[*]} '$BIN/herdr-agent' find 'widget-9 nothing'"
: >"$SMOKE_LOG"
"${L[@]}" "$BIN/herdr-agent" close "widget-7 tabbed fix"
check "layout: closing a tab agent closes only its tab" grep -qx "herdr tab close wH:t2" "$SMOKE_LOG"
"${L[@]}" "$BIN/herdr-agent" close "widget-5 old fix"
check "layout: closing an old-layout agent closes its (only) tab" grep -qx "herdr tab close wO:t1" "$SMOKE_LOG"
eq "layout: nothing ever closes a workspace" "$(grep -c 'workspace close' "$SMOKE_LOG")" 0
: >"$SMOKE_LOG"
eq "layout: place in an existing home = a new tab there" "$("${L[@]}" "$BIN/herdr-agent" place acme "widget-8 new fix" /tmp | jq -c '[.workspace_id, .tab_id, .pane_id, .home]')" '["wH","wH:t9","wH:p9","acme"]'
check "layout: the new tab carries the agent's name" grep -q "herdr tab create --workspace wH --cwd /tmp --label widget-8 new fix --no-focus" "$SMOKE_LOG"
: >"$SMOKE_LOG"
eq "layout: place in a missing home creates it, this agent as tab 1" "$("${L[@]}" SMOKE_HERDR_NEW=wD "$BIN/herdr-agent" place docs "Repo Manager (docs)" /tmp | jq -c '[.workspace_id, .tab_id, .pane_id]')" '["wD","wD:t1","wD:p1"]'
check "layout: the new home is labelled with its name" grep -q "herdr workspace create --cwd /tmp --label docs --no-focus" "$SMOKE_LOG"
check "layout: its first tab is renamed to the agent" grep -qx "herdr tab rename wD:t1 Repo Manager (docs)" "$SMOKE_LOG"
: >"$SMOKE_LOG"
"${L[@]}" AGENT_LAYOUT=workspaces "$BIN/herdr-agent" place acme "widget-8 new fix" /tmp >/dev/null
check "layout: AGENT_LAYOUT=workspaces keeps one workspace per agent" grep -q "herdr workspace create --cwd /tmp --label widget-8 new fix --no-focus" "$SMOKE_LOG"
eq "layout: no herdr tab data = one slot per workspace (pre-0.12 herdr)" "$(SMOKE_HERDR_WS="$HL/ws.json" SMOKE_HERDR_AGENTS="$HL/agents.json" "$BIN/herdr-agent" find "widget-5 old fix" | jq -c '[.layout, .pane_id]')" '["workspace","wO:p1"]'
homes="$(bash -c 'source "$1/lib.sh"; pdo_resolve_project acme; HERE="$PDO_ENV_DIR" source "$PDO_ENV_FILE"; pdo_finalize
  echo "$(pdo_home_of widget) $(pdo_home_of docs) $(pdo_team_home) $AGENT_LAYOUT"' _ "$BIN")"
eq "layout: homes (orchestrated repo -> project, self-managed repo -> itself, team -> project)" "$homes" "acme docs acme tabs"
eq "layout: a project whose every repo is self-managed homes its team in the primary repo's" "$(bash -c 'source "$1/lib.sh"; pdo_resolve_project acme; HERE="$PDO_ENV_DIR" source "$PDO_ENV_FILE"; SELF_MANAGED_REPOS=(docs widget); pdo_finalize; pdo_team_home' _ "$BIN")" "widget"
# mixed layout in the queue and the watcher: an agent in a tab blocks a second spawn, and is tracked
cat >"$HL/delta-tabs.json" <<'EOF'
{"result":{"tabs":[{"label":"Orchestrator (delta)","number":1,"tab_id":"wD:t1","workspace_id":"wD","agent_status":"idle"},{"label":"tool-1 tabbed work","number":2,"tab_id":"wD:t2","workspace_id":"wD","agent_status":"working"}]}}
EOF
echo '{"result":{"workspaces":[{"label":"delta","workspace_id":"wD","agent_status":"working"},{"label":"tool-26 old work","workspace_id":"wX","agent_status":"idle"}]}}' >"$HL/delta-ws.json"
qd="$(PDO_CONFIG_DIRS="$T/cfg-q" SMOKE_HERDR_WS="$HL/delta-ws.json" SMOKE_HERDR_TABS="$HL/delta-tabs.json" "$BIN/queue" --project delta --all --json 2>&1)"
eq "layout: queue excludes issues with a live agent in a tab or an old workspace (no double spawn)" "$(jq -c '[.excluded[] | select(.number == 1 or .number == 26) | "\(.number):\(.excluded | join(","))"]' <<<"$qd")" '["1:workspace-open","26:workspace-open"]'
pk="$(PDO_CONFIG_DIRS="$T/cfg-q" SMOKE_HERDR_WS="$HL/delta-ws.json" SMOKE_HERDR_TABS="$HL/delta-tabs.json" "$BIN/watch" --project delta --peek 2>/dev/null)"
eq "layout: the watcher tracks agents in tabs and in old workspaces" "$(jq -c '[.agents | to_entries[] | select(.value.hibernated | not) | .key] | sort' <<<"$pk" 2>/dev/null)" '["tool#1","tool#26"]'
eq "layout: the watcher records a tab agent's tab and home" "$(jq -c '.agents["tool#1"] | [.tab_id, .home, .workspace]' <<<"$pk" 2>/dev/null)" '["wD:t2","delta","tool-1 tabbed work"]'

# hibernate in the tab layout: it closes the agent's tab, never its manager's home
mkdir -p "$T/state/agents" "$HOME/.claude/projects/p"; : >"$HOME/.claude/projects/p/sess77.jsonl"
echo '{"repo":"widget","number":77,"name":"widget-77 tab hibernate","branch":"feat/77","session_id":"sess77","worktree":"'"$T"'/nowhere-77","workspace_id":"wH","tab_id":"wH:t3"}' >"$T/state/agents/widget-77.json"
echo '{"result":{"workspaces":[{"label":"acme","workspace_id":"wH","agent_status":"idle"}]}}' >"$HL/hb-ws.json"
echo '{"result":{"tabs":[{"label":"Orchestrator (acme)","number":1,"tab_id":"wH:t1","workspace_id":"wH","agent_status":"idle"},{"label":"widget-77 tab hibernate","number":3,"tab_id":"wH:t3","workspace_id":"wH","agent_status":"idle"}]}}' >"$HL/hb-tabs.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t3","pane_id":"wH:p3","agent_status":"idle"}]}}' >"$HL/hb-agents.json"
: >"$SMOKE_LOG"
out="$(SMOKE_HERDR_WS="$HL/hb-ws.json" SMOKE_HERDR_TABS="$HL/hb-tabs.json" SMOKE_HERDR_AGENTS="$HL/hb-agents.json" "$BIN/hibernate" widget 77 --project acme 2>&1)"; rc=$?
eq "hibernate (tabs): exit" "$rc" 0
check "hibernate (tabs): closes the agent's tab" grep -qx "herdr tab close wH:t3" "$SMOKE_LOG"
eq "hibernate (tabs): never closes a workspace (the manager's home)" "$(grep -c 'workspace close' "$SMOKE_LOG")" 0
eq "hibernate (tabs): metadata drops the stale ids" "$(jq -c '[(.hibernated_at > 0), .workspace_id, .tab_id]' "$T/state/agents/widget-77.json")" '[true,null,null]'

# the git hold: never release an agent mid-rebase or with commits its PR branch lacks
GH8="$T/hold"; G8=(git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main)
"${G8[@]}" init -q --bare "$GH8/origin.git" && "${G8[@]}" clone -q "$GH8/origin.git" "$GH8/wt" 2>/dev/null
(cd "$GH8/wt" && echo a >f && "${G8[@]}" add f && "${G8[@]}" commit -qm a && "${G8[@]}" push -q -u origin main 2>/dev/null)
hold() { python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(c.git_hold(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None))' "$BIN" "$@"; }
eq "git hold: a pushed worktree is free" "$(hold "$GH8/wt")" "None"
eq "git hold: no worktree on disk is free" "$(hold "$T/nowhere")" "None"
(cd "$GH8/wt" && echo b >f && "${G8[@]}" commit -qam b)
eq "git hold: a commit the upstream lacks" "$(hold "$GH8/wt")" "1 commit not pushed to the PR branch"
eq "git hold: ... unless the PR's head has it" "$(hold "$GH8/wt" "$(git -C "$GH8/wt" rev-parse HEAD)")" "None"
eq "git hold: the PR's head wins over the upstream" "$(hold "$GH8/wt" "$(git -C "$GH8/wt" rev-parse HEAD~1)")" "1 commit not pushed to the PR branch"
(cd "$GH8/wt" && "${G8[@]}" push -q 2>/dev/null && "${G8[@]}" checkout -qb side HEAD~1 && echo c >f && "${G8[@]}" commit -qam c \
  && "${G8[@]}" rebase -q main >/dev/null 2>&1)
eq "git hold: a rebase in progress" "$(hold "$GH8/wt")" "a rebase is in progress"
(cd "$GH8/wt" && "${G8[@]}" rebase --abort && "${G8[@]}" checkout -q main && "${G8[@]}" cherry-pick side >/dev/null 2>&1)
eq "git hold: a cherry-pick in progress" "$(hold "$GH8/wt")" "a cherry-pick is in progress"
(cd "$GH8/wt" && "${G8[@]}" cherry-pick --abort && "${G8[@]}" merge -q side >/dev/null 2>&1)
eq "git hold: a merge in progress" "$(hold "$GH8/wt")" "a merge is in progress"
"${G8[@]}" -C "$GH8/wt" merge --abort
"${G8[@]}" -C "$GH8/wt" worktree add -q "$GH8/linked" side 2>/dev/null
(cd "$GH8/linked" && "${G8[@]}" rebase -q main >/dev/null 2>&1)
eq "git hold: a rebase in a linked worktree" "$(hold "$GH8/linked")" "a rebase is in progress"
eq "watch: an agent mid-rebase at 'ready for QC' is held, not hibernated" "$(python3 - "$BIN/watch" "$GH8/linked" <<'PY'
import importlib.machinery, importlib.util, sys, types
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.subprocess = types.SimpleNamespace(run=lambda *a, **k: types.SimpleNamespace(returncode=0, stdout="ok", stderr=""))  # bin/hibernate only; git_hold runs real git
ag = {"h": {"repo": "widget", "number": 8, "status": "idle", "question_pending": False, "session_id": "s",
            "unchanged_min": 30, "wrapup_done": True, "worktree": sys.argv[2],
            "pr": {"state": "OPEN", "labels": [w.QC_READY], "head_sha": None}}}
print(w.auto_hibernate("acme", ag), ag["h"].get("git_hold"), ag["h"]["status"])
PY
)" "[] a rebase is in progress idle"
echo '{"repo":"widget","number":88,"name":"widget-88 held","branch":"feat/88","session_id":"sess77","worktree":"'"$GH8/linked"'"}' >"$T/state/agents/widget-88.json"
HB8=(env SMOKE_HERDR_WS="$HL/hb-ws.json" SMOKE_HERDR_TABS="$HL/hb-tabs.json" SMOKE_HERDR_AGENTS="$HL/hb-agents.json")
out="$("${HB8[@]}" "$BIN/hibernate" widget 88 --project acme --servers-only --dry-run 2>&1)"; rc=$?
eq "hibernate: refuses while the worktree is mid-rebase (exit 3)" "$rc" 3
has "hibernate: ... and says why" "$out" "a rebase is in progress"
"${HB8[@]}" "$BIN/hibernate" widget 88 --project acme --servers-only --dry-run --force >/dev/null 2>&1
eq "hibernate: --force releases it anyway (bin/shutdown)" "$?" 0
check "shutdown: passes --force to hibernate" grep -q '"--servers-only", "--force"' "$BIN/shutdown"

# pausing an agent that waits on the human: session kept, NOTIFY_CMD run, refused without its signal
printf '#!/bin/sh\nprintf "%%s|" "$@" >>"%s"; echo >>"%s"\n' "$T/notified" "$T/notified" >"$T/notify" && chmod +x "$T/notify"
"${G8[@]}" clone -q "$GH8/origin.git" "$GH8/clean" 2>/dev/null
for n in 79 80 81; do
  echo '{"repo":"widget","number":'$n',"name":"widget-'$n' waits","branch":"feat/'$n'","session_id":"sess77","worktree":"'"$GH8/clean"'","gate":{"kind":"ux","name":"phase 2 map","link":"https://example.com/proto","notified_at":null}}' >"$T/state/agents/widget-$n.json"
done
NOTIFY_CMD="$T/notify" "${HB8[@]}" "$BIN/hibernate" widget 79 --project acme --pause ux-gate >/dev/null 2>&1
eq "pause: a UX gate hibernates, keeping the session" "$?" 0
eq "pause: ... records why, the gate and its link" "$(jq -c '[.paused.reason, .paused.detail, .paused.link, (.hibernated_at > 0), .session_id]' "$T/state/agents/widget-79.json")" '["ux-gate","phase 2 map","https://example.com/proto",true,"sess77"]'
has "pause: ... and notifies the human" "$(cat "$T/notified" 2>/dev/null)" "widget-79 waits waits at a UX gate|phase 2 map|https://example.com/proto|"
NOTIFY_CMD="$T/notify" "${HB8[@]}" "$BIN/hibernate" widget 80 --project acme --blocked >/dev/null 2>&1
eq "pause --blocked: open blockers and a clean worktree" "$(jq -c '[.paused.reason, .paused.blockers]' "$T/state/agents/widget-80.json")" '["blocked",["acme/widget#5"]]'
"${HB8[@]}" "$BIN/hibernate" widget 81 --project acme --pause decision 2>/dev/null; eq "pause: refused without the gate label" "$?" 3
"${HB8[@]}" "$BIN/hibernate" widget 81 --project acme --blocked 2>/dev/null; eq "pause --blocked: refused with no blockers" "$?" 3
"${HB8[@]}" "$BIN/hibernate" widget 81 --project acme --pause question 2>/dev/null; eq "pause question: refused without a live tab" "$?" 3
eq "watch: a reply ends a pause; questions and gates pause after the grace hour, desk gates never" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.run = lambda *a, **k: "[]"  # no comments
w.pdo_config.open_blockers = lambda o, r, n: [] if n == 3 else ["x/y#1"]
R = lambda reason, labels=(), n=1, **kw: (w.reply_for("o", "r", n, dict({"reason": reason, "since": 1}, **kw), set(labels), None) or {}).get("kind")
print([R("ux-gate"), R("ux-gate", ["awaiting-ux-gate"]), R("decision", ["awaiting-ux-gate"]), R("parked", ["on-hold"]),
       R("parked"), R("question"), R("question", answer="use metres"), R("blocked", n=2), R("blocked", n=3)])
def ag(**kw):
    a = {"session_id": "s", "unchanged_min": 15, "status": "idle", "question_pending": False, "issue_state": "open", "pr": None,
         "repo": "r", "number": 2, "idle_reason": "idle"}
    a.update(kw); return a
w.CFG["org"] = "o"
H = 61  # past QUESTION_GRACE_MIN (60)
print([w.pause_reason(a) for a in (ag(question_pending=True, status="blocked"), ag(question_pending=True, status="blocked", unchanged_min=H),
       ag(question_pending=True, unchanged_min=5), ag(ux_gate=True), ag(ux_gate=True, unchanged_min=H),
       ag(ux_gate=True, unchanged_min=H, git_hold="1 commit not pushed"), ag(decision_gate=True, unchanged_min=H),
       ag(decision_gate=True, unchanged_min=600, gate={"desk": True, "since": 1}),
       ag(decision_gate=True, unchanged_min=H, gate={"desk": True, "since": 1, "cleared_at": 2}),
       ag(question_pending=True, status="blocked", unchanged_min=600, design_lead_held=True), ag(likely_fixed=True),
       ag(), ag(number=3), ag(status="working", ux_gate=True, unchanged_min=H), ag(ux_gate=True, hibernated=True, unchanged_min=H),
       ag(ux_gate=True, pause_refused="x", unchanged_min=H), ag(ux_gate=True, question_pending=True, status="blocked", unchanged_min=H))])
w.QUESTION_GRACE_MIN = 30
print(w.pause_reason(ag(question_pending=True, status="blocked", unchanged_min=31)))
prev = {"agents": {"r#1": {"paused": {"reason": "question", "reply": None}}}, "queue": [], "pr_cap": {}}
cur = {"agents": {"r#1": {"repo": "r", "number": 1, "workspace": "r-1 w", "parked": True, "merged": False, "stalled": False, "pr": None,
                          "paused": {"reason": "question", "reply": {"kind": "answer", "detail": "yes"}}}},
       "queue": [], "pr_cap": {}, "usage_over_ceiling": False, "free_slots": 0}
print([(e["type"], e["kind"], e["detail"]) for e in w.events(prev, cur) if e["type"] == "reply_arrived"], [e["type"] for e in w.events(cur, cur) if e["type"] == "reply_arrived"])
PY
)" "['gate cleared', None, 'gate cleared', None, 'unparked', None, 'answer', None, 'unblocked']
[None, 'question', None, None, 'ux-gate', None, 'decision', None, 'decision', None, 'parked', 'blocked', None, None, None, None, 'ux-gate']
question
[('reply_arrived', 'answer', 'yes')] []"
# an answered gate: the comment's text goes before the label, an agent's own comment never counts, a label is no answer
AN="$T/answered"; mkdir -p "$AN/projects/x"
python3 - "$AN/projects/x/s.jsonl" <<'PY'
import json, sys, time
at = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() - 100))
use = lambda cmd: {"type": "assistant", "timestamp": at, "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": cmd}}]}}
with open(sys.argv[1], "w") as f:
    for r in (use("gh issue comment 1 --body 'The parser now keeps both of the old formats, see the tests'"), use("gh issue comment 1 --body 'Option 2'"), use("ls 'Option 3'"),
              {"type": "user", "timestamp": at, "message": {"content": [{"type": "tool_result", "content": "Go with the second storage layout, but keep the index"}]}}):
        f.write(json.dumps(r) + "\n")
PY
eq "watch: an answer is the human's comment, with its text; an agent's or lead's never; a label alone asks again" "$(CLAUDE_CONFIG_DIR="$AN" python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, json, sys, time
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
P, now = w.pdo_config.posted_by_agent, time.time()
print([P(b, now - 95) for b in ("The parser now keeps both of the old formats, see the tests", "Option 2", "Option 3",
                                "Go with the second storage layout, but keep the index", "")], P("Option 2", now - 200))
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
said = []
w.run = lambda cmd, **k: json.dumps([{"url": f"u{i}", "body": b, "created_at": iso(now - 95)} for i, b in enumerate(said)])
def R(*bodies, labels=(), reason="decision", since=now - 300):
    said[:] = bodies; w.COMMENT_BY.clear()
    r = w.reply_for("o", "r", 1, {"reason": reason, "since": now - 10}, set(labels), None, {"since": since}) or {}
    return r.get("kind"), (r.get("detail") or "")[:34]
W = ["awaiting-decision"]
print(R("Go with the second storage layout, but keep the index", labels=W))        # said between the gate and the pause
print(R("Go with the second storage layout, but keep the index"))                   # and the label is off: still the text
print(R("Option 2", "Option 3", labels=W))
print(R("Option 2", "**From Repo Manager (x):** go with A", "Note (from the Repo Manager): B", labels=W))
print(R(labels=["decision-answered"]), R(labels=["ux-answered"], reason="ux-gate"), R(labels=W + ["ux-answered"]))
w.pdo_config.posted_by_agent = lambda *a, **k: None
said[:] = ["Use A"]; w.COMMENT_BY.clear()
print(w.pdo_config.UNSURE in w.reply_for("o", "r", 1, {"reason": "decision", "since": 1}, set(W), None)["detail"])
w.run = lambda *a, **k: ""
try:
    w.reply_for("o", "r", 1, {"reason": "decision", "since": 1}, set(), None)
except LookupError:
    print("a failed read is no answer")
PY
)" "[True, True, False, False, None] False
('comment', 'Go with the second storage layout,')
('comment', 'Go with the second storage layout,')
('comment', 'Option 3')
(None, '')
('marked answered', \"'decision-answered': marked as ans\") ('marked answered', \"'ux-answered': marked as answered,\") (None, '')
True
a failed read is no answer"
eq "answered: open entries with why they wait, an hour after pickup, none by an unreadable file" "$(python3 - "$BIN" "$AN" <<'PY'
import importlib.machinery, importlib.util, json, os, sys, time
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_loader("answered", importlib.machinery.SourceFileLoader("answered", sys.argv[1] + "/answered"))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
sd, now = sys.argv[2] + "/state", int(time.time())
os.makedirs(sd + "/agents")
m.pdo_config.team_index = lambda: [{"project": "acme", "state_dir": sd, "repos": ["widget", "docs"], "org": "acme", "self_managed_repos": ["docs"]},
                                   {"project": "docs", "state_dir": sd + "2", "repos": ["docs"], "org": "acme", "self_managed_repos": []}]
m.pdo_config.transcript_missing = lambda meta: meta.get("session_id") == "gone"
def agent(n, picked=None, by="human", text="A", repo="widget", **kw):
    meta = {"repo": repo, "number": n, "session_id": "s", **kw}
    m.pdo_config.mark_answered(meta, "ux-gate" if n == 2 else "decision", by, text, now - 1000 + n, "abc")
    meta["answered"]["picked_up_at"] = picked
    json.dump(meta, open(f"{sd}/agents/{repo}-{n}.json", "w"))
agent(1, hibernated_at=1); agent(2, hibernated_at=1, by="label", text=None); agent(3, hibernated_at=1, session_id="gone"); agent(4); agent(5)
agent(6, picked=now - 60); agent(7, picked=now - 4000); agent(8, repo="other"); agent(10, repo="docs")
json.dump({"agents": {"widget#2": {"on_hold": True}}}, open(sd + "/acme-watch.json", "w"))
rows = m.collect("acme", slots=[{"name": "widget-5 thing", "agent": {"pane_id": "p"}}])
print([(r["number"], r["kind"], r["by"], r["blocked"], bool(r["picked_up_at"])) for r in rows])
print(sorted(rows[0]))
open(sd + "/agents/widget-9.json", "w").write("{")
try:
    m.collect("acme", slots=[])
except ValueError:
    print("unreadable: an error")
PY
)" "[(1, 'decision', 'human', None, False), (2, 'ux', 'label', 'on-hold', False), (3, 'decision', 'human', 'session-gone', False), (4, 'decision', 'human', 'no-agent', False), (5, 'decision', 'human', None, False), (6, 'decision', 'human', None, True)]
['answered_at', 'blocked', 'by', 'kind', 'number', 'picked_up_at', 'project', 'remote', 'repo', 'revision', 'text']
unreadable: an error"
# team priorities: only the human sets one, the lead plans it, and the queue follows once the plan is confirmed
eq "priority: set, plan, confirm, correct, report, done; refusals and old revisions save nothing" "$(PDO_FLEET_DIR="$T/fleet" python3 - "$BIN" <<'PY'
import argparse, importlib.machinery, importlib.util, io, json, os, sys
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_loader("priority", importlib.machinery.SourceFileLoader("priority", sys.argv[1] + "/priority"))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
c = m.pdo_config
T = [dict(project=p, lead=l, team_kind=k, org="acme", repos=[p], gh_user="u") for p, l, k in
     (("widget", "Repo Manager (widget)", "full"), ("lab", "Lab Lead", "special"), ("shed", None, "special"))]
agent = m.in_agent
m.in_agent = lambda: False
def do(action, id=None, text="", rev=None, **kw):
    sys.stdin = io.StringIO(text if isinstance(text, str) else json.dumps(text))
    a = argparse.Namespace(**dict(dict(action=action, id=id, team=None, project=None, by=None, url=None, if_revision=rev), **kw))
    try:
        return (m.human if action in m.HUMAN else m.lead)(a, T)
    except m.Refused as e:
        return "refused: " + str(e)[:44]
    except m.Changed as e:
        return "changed"
W, L = "Repo Manager (widget)", "Lab Lead"
P = {"done_when": "It works.", "missing": [{"text": "a", "url": "https://github.com/acme/widget/issues/7"}, {"text": "b"}], "waiting": [{"text": "c", "on": "the vendor"}]}
x = do("set", text="Ship  it\r\n", team=["widget", "lab"]); i = x["id"]
print(x["outcome"], x["state"], x["owner"], x["set_by"], [t["project"] for t in x["teams"]])
print(do("set", text="z", team=["lab"]), "|", do("set", text="z", team=["shed"]), "|", do("set", text="z", team=["nope"]), "|", do("set", text=" ", team=["lab"]), "|", do("set", text="y" * 2001, team=["lab"]))
print(do("confirm", i), "|", do("plan", i, P, by=L), "|", do("plan", i, {"done_when": ""}, by=W), "|", do("plan", i, dict(P, extra=1), by=W))
y = do("plan", i, P, by=W)
print(y["state"], y["revision"] != x["revision"] and len(y["revision"]) == 64 and do("confirm", i, rev=y["revision"][:12]) == "changed", [r["filed"] for r in y["plan"]["missing"]], do("edit", i, "New", x["revision"], team=["widget"]), c.priority_issues())
z = do("confirm", i, rev=y["revision"])
print(z["state"], c.priority_issues())
print(do("plan", i, dict(P, exists=[{"text": "d"}]), by=W)["state"], do("plan", i, dict(P, done_when="Other."), by=W)["state"], do("report", i, "ok", by=W))
do("confirm", i)
print(do("part", i, "the lab part", by=W, project="lab"), "|", do("part", i, "the lab part", by=L, project="lab")["teams"][1]["part"])
r = do("report", i, "Tried it.", by=W, url="https://example.com/x"); print(r["state"], do("report", i, "x", by=W, url="javascript:1"))
n = do("not-yet", i, "Add the printers."); print(n["state"], n["correction"]["text"], n["correction"]["picked_up_at"], n["report"])
print("Add the printers." in m.mine("widget", T), bool(c.priorities()["priorities"][0]["correction"]["picked_up_at"]), "widget owns it" in m.mine("lab", T))
def counts(**k):
    with m.changing(None, None) as d: d["priorities"][0]["counts"] = dict(dict(open=0, in_progress=0, waiting=0, done=1, counted_at=1), **k)
    return m.shown(c.priorities()["priorities"][0])
a1, a2 = counts(waiting=2), counts(open=1); print(a1["state"], a2["state"], a1["revision"] == a2["revision"])
e = do("edit", i, "New words", team=["lab"]); print(e["state"], e["owner"], bool(e["plan"]), c.priority_issues()[0])
class H:  # a stand-in herdr: Lab Lead is idle, or has a question up
    sent, pend = [], True
    find = staticmethod(lambda name, slots: {"pane_id": "p", "agent": {"agent": "claude", "agent_status": "idle"}} if name == L else None)
    question_pending = staticmethod(lambda s: H.pend)
    call = staticmethod(lambda *a: H.sent.append(a[3]) or {})
sys.modules["pdo_herdr"] = H
m.deliver(T, []); first = len(H.sent); H.pend = False; m.deliver(T, []); m.deliver(T, [])
print(first, len(H.sent), "New words" in H.sent[0], "mine --project lab" in H.sent[0])
do("plan", i, P, by=L); do("confirm", i); do("report", i, "ok", by=L); print(do("done", i)["state"], do("plan", i, P, by=L), do("set", text="Next", team=["lab"])["state"])
def cov(name, tab=None, remove=False, by="CEO", team="lab"):
    try: return m.covers(argparse.Namespace(team=[team], name=name, tab=tab, by=by, remove=remove), T)
    except m.Refused as e: return "refused: " + str(e)[:24]
q = next(p for p in c.priorities()["priorities"] if p["state"] != "done")["id"]; m.deliver(T, []); H.sent.clear()
print("covers:", cov("Slides", "slides-tab"), cov("x"), cov("x", "y", team="nope"), m.named(T[1], c.priorities()), "|", m.named(T[0], c.priorities()))
up = {L}; H.find = staticmethod(lambda name, slots: {"pane_id": name, "agent": {"agent": "claude", "agent_status": "idle"}} if name in up else None)
do("plan", q, P, by=L); do("confirm", q); m.deliver(T, []); m.deliver(T, []); n1 = len(H.sent); up.add("slides-tab"); m.deliver(T, []); m.deliver(T, [])
print("covers: lead first, the other when it is up, each once:", n1, len(H.sent), "--look" in H.sent[0], "--look" in H.sent[1])
do("report", q, "ok", by=L); do("not-yet", q, "Fix it."); look = m.mine("lab", T, True)
pick = lambda: bool(next(p for p in c.priorities()["priorities"] if p["id"] == q)["correction"]["picked_up_at"])
b4 = pick(); m.mine("lab", T); print("covers: a look marks nothing:", "Fix it." in look, "Lab Lead writes" in look, b4, pick(), cov("Slides", remove=True), m.named(T[1], c.priorities()))
m.in_agent = agent; os.environ["CLAUDECODE"] = "1"; print(do("clear", i))
open(c.fleet_dir() + "/priorities.json", "w").write("{")
sys.argv = ["priority", "list", "--json"]; c.team_index = lambda: T; sys.stderr = io.StringIO(); print("unreadable:", m.main())
PY
)" "Ship  it new widget human ['widget', 'lab']
refused: lab already has a priority: finish, clear, o | refused: shed has no lead to write a plan | refused: there is no team 'nope' | refused: the outcome is empty | refused: the outcome is 2001 characters long; the lim
refused: there is no plan waiting to be confirmed | refused: its owner is widget: only Repo Manager (widg | refused: the plan needs done_when: what the human wil | refused: the plan takes done_when, exists, missing, a
draft True [True, False] changed (set(), 'ahead')
active ({'acme/widget#7'}, 'ahead')
active draft refused: the human hasn't confirmed its plan
refused: a part is written by that team's own lead (L | the lab part
reported refused: --url: not an http(s) link
active Add the printers. None None
True True True
waiting active True
new lab True set()
0 1 False True
done refused: the human closed it as done new
covers: [{'name': 'Slides', 'tab': 'slides-tab'}] refused: covers needs one --team, refused: there is no team 'nope' Lab (also Slides) | widget
covers: lead first, the other when it is up, each once: 1 2 False True
covers: a look marks nothing: True True False True [] Lab
refused: only the human sets, rewords, confirms, or c
unreadable: 1"
# a standing loop that is down: an auth error in its latest reply, or no tick past its interval
LD="$T/loopstate"; mkdir -p "$LD/agent-qc" "$LD/design-lead"
touch -d '-3 hours' "$LD/acme-watch.json"; touch "$LD/agent-qc/heartbeat"; touch -d '-2 hours' "$LD/design-lead/acme.heartbeat"
eq "loops: an auth error in the latest reply, a stale tick, old scrollback and a working loop" "$(python3 - "$BIN" "$LD" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); import pdo_herdr as h
cfg = {"project": "acme", "state_dir": sys.argv[2], "agent_qc_ports": [1], "design_lead": {"name": "Design Lead (acme)"},
       "manager": "Repo Manager (acme)", "orchestrate_skill": "orch"}
screens = {"p1": "● Login expired · Please run /login\n✻ Worked for 0s\n❯ ",
           "p2": "● Login expired · Please run /login\n❯ /login\n● Login successful\n❯ ",
           "p3": "● Nothing to answer.\n❯ ", "p4": "● I saw 'Login expired' in a log\n❯ ", "p5": ""}
snap = [{"name": "QC Agent (acme)", "pane_id": "p1", "status": "done"}, {"name": "Repo Manager (acme)", "pane_id": "p2", "status": "idle"},
        {"name": "Design Lead (acme)", "pane_id": "p3", "status": "idle"}, {"name": "intake", "pane_id": "p4", "status": "idle"},
        {"name": "Orchestrator (acme)", "pane_id": "p5", "status": "working"}]
rows = h.loops_down([cfg], snap, read=lambda pane: screens.get(pane, ""))
print([(r["workspace"], r["reason"].split(" (")[0]) for r in rows])
print(rows[0]["fix"].startswith("run /login in its tab"))
snap[4]["status"] = "idle"
print([r["workspace"] for r in h.loops_down([cfg], snap, read=lambda pane: screens.get(pane, ""))])
PY
)" "[('QC Agent (acme)', 'login or API auth failure on screen'), ('Design Lead (acme)', 'no tick for 2.0h')]
True
['Orchestrator (acme)', 'QC Agent (acme)', 'Design Lead (acme)']"
check "fleet: a loop that is down leads the waiting list" python3 -c '
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("fleet", importlib.machinery.SourceFileLoader("fleet", sys.argv[1] + "/fleet"))
f = importlib.util.module_from_spec(spec); spec.loader.exec_module(f)
w = f.waiting_list([], {}, [{"project": "acme", "workspace": "QC Agent (acme)", "reason": "r", "fix": "x"}])
assert w[0]["why"] == "loop down" and w[0]["item"] == "QC Agent (acme): r" and w[0]["title"] == "fix: x", w' "$BIN"
# the machine-wide memory gate: recent starts count as used; a refusal reserves nothing
G="$T/gate-test"
gate() { PDO_GATE_DIR="$G" PDO_MEM_AVAIL_MB="$1" "$BIN/mem-gate" reserve --project acme --agent "$2" >/dev/null 2>&1; echo $?; }
eq "mem-gate: reserve until the floor, then refuse (exit 4)" "$(gate 5000 a; gate 5000 b; gate 5000 c; gate 9000 d)" "0
0
4
0"
eq "mem-gate: status counts the live reservations" "$(PDO_GATE_DIR="$G" PDO_MEM_AVAIL_MB=9000 "$BIN/mem-gate" status --json | jq -c '[.reserved_mb, [.reservations[].agent]]')" '[2700,["a","b","d"]]'
# external jobs (a CI runner's hooks): --mb with no project, counted with the agents', released by label
XG="$T/gate-ext"; mkdir -p "$T/standalone"; cp "$BIN/mem-gate" "$T/standalone/pdo-mem-gate"
xg() { PDO_GATE_DIR="$XG" PDO_MEM_AVAIL_MB="$1" "$T/standalone/pdo-mem-gate" "${@:2}" >/dev/null 2>&1; echo $?; }
eq "mem-gate --mb: a standalone copy reserves an external job (no project config)" "$(xg 6000 reserve --mb 2000 --agent ci:x:1)" 0
eq "mem-gate --mb: the engine's reserve counts the job" "$(PDO_GATE_DIR="$XG" PDO_MEM_AVAIL_MB=5000 "$BIN/mem-gate" reserve --project acme --agent a 2>/dev/null | jq -c '[.ok, .reserved_mb]')" '[false,2000]'
eq "mem-gate --mb: the job's floor is the one the engine last used" "$(PDO_GATE_DIR="$XG" PDO_MEM_AVAIL_MB=99999 "$BIN/mem-gate" reserve --project acme --agent b >/dev/null; jq .floor_mb "$XG/floor.json"; PDO_GATE_DIR="$XG" PDO_MEM_AVAIL_MB=99999 "$T/standalone/pdo-mem-gate" reserve --mb 100 --agent ci:x:2 2>/dev/null | jq .floor_mb)" "3072
3072"
start=$(date +%s); rc="$(xg 4000 reserve --mb 9999999 --agent ci:test --wait 3)"
eq "mem-gate --wait: retries, then exit 4 when it never fits" "$rc $(( $(date +%s) - start >= 2 && $(date +%s) - start <= 6 ))" "4 1"
eq "mem-gate release: drops the label's reservations only" "$(xg 6000 release --agent ci:x:1; PDO_GATE_DIR="$XG" PDO_MEM_AVAIL_MB=6000 "$BIN/mem-gate" status --json | jq -c '[.reservations[].agent]')" '0
["b","ci:x:2"]'
check "mem-gate --mb: needs a label" bash -c '! PDO_GATE_DIR="$0" "$1" reserve --mb 5 2>/dev/null' "$XG" "$BIN/mem-gate"
eq "mem-gate: AGENT_MB_BY_REPO before the profile" "$(PDO_CONFIG_DIRS="$ME" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config as c
print(c.agent_mb({"resource_profile": "heavy", "agent_mb_by_repo": {"docs": 500}}, "docs"), c.agent_mb({"resource_profile": "heavy"}, "docs"), c.agent_mb({"resource_profile": "x", "agent_mb": 700}))' "$BIN")" "500 1800 700"
# mem-gate run: a heavy job waits for room, runs, passes its exit code on, and releases
RG="$T/gate-run"
rg() { PDO_GATE_DIR="$RG" PDO_MEM_AVAIL_MB="${MA:-99999}" "$BIN/mem-gate" "$@"; }
eq "mem-gate run: the job's stdout and exit code" "$(rg run --mb 100 -- sh -c 'echo out; exit 3' 2>/dev/null; echo "rc=$?")" "out
rc=3"
has "mem-gate run: reports the job's peak" "$(rg run --mb 100 --agent job:x -- true 2>&1)" "mem-gate run: job:x peak "
eq "mem-gate run: released when the job ends" "$(rg status --json | jq -c .reservations)" "[]"
# this machine's own floor
FG="$T/floor-gate"; fgate() { PDO_GATE_DIR="$FG" PDO_MEM_AVAIL_MB="${MA:-8000}" "$BIN/mem-gate" "$@"; }
eq "mem-gate floor: unset" "$(fgate floor)" none
eq "mem-gate floor: before, the job fits the default floor" "$(fgate reserve --mb 3000 --agent f1 | jq -c '[.ok,.floor_mb]'; fgate release --agent f1 >/dev/null)" '[true,3072]'
eq "mem-gate floor: set" "$(fgate floor 6144 >/dev/null; fgate floor)" 6144
eq "mem-gate floor: refuses a job that would leave less" "$(fgate reserve --mb 3000 --agent f2 2>/dev/null | jq -c '[.ok,.floor_mb]')" '[false,6144]'
eq "mem-gate floor: allows one that leaves enough" "$(MA=9200 fgate reserve --mb 3000 --agent f3 | jq -c '[.ok,.left_mb]'; fgate release --agent f3 >/dev/null)" '[true,6200]'
eq "mem-gate floor: binds an agent start too" "$(fgate reserve --project acme --agent f4 2>/dev/null | jq -c '.floor_mb'; fgate release --agent f4 >/dev/null)" 6144
eq "mem-gate floor: an explicit --floor-mb wins" "$(fgate reserve --mb 3000 --agent f5 --floor-mb 1000 | jq -c '[.ok,.floor_mb]'; fgate release --agent f5 >/dev/null)" '[true,1000]'
eq "mem-gate floor: a waiting job gives up at its limit" "$(fgate run --mb 3000 --wait 3 -- echo ran 2>/dev/null; echo "rc=$?")" "rc=4"
eq "mem-gate floor: status shows it" "$(fgate status | grep -c "floor 6144 MB")" 1
for bad in 0 100 x -5; do fgate floor "$bad" >/dev/null 2>&1; eq "mem-gate floor: '$bad' refused" "$?" 2; done
eq "mem-gate floor: a waiting job follows the undo" "$( (sleep 3; fgate floor clear >/dev/null) & fgate run --mb 3000 --wait 30 -- echo ran 2>/dev/null; wait)" ran
eq "mem-gate floor: cleared" "$(fgate floor)" none
eq "mem-gate floor: kept in the state home, not the tmpfs gate dir" "$(env -u PDO_GATE_DIR XDG_STATE_HOME="$T/fstate" XDG_RUNTIME_DIR="$T/frun" "$BIN/mem-gate" floor 5000 >/dev/null; jq .floor_mb "$T/fstate/project-dev-orchestration/mem-gate-floor.json")" 5000
fgate status extra >/dev/null 2>&1; eq "mem-gate: a stray argument is refused" "$?" 2
eq "mem-gate run: refused below the floor, and the job never runs" "$(MA=100 rg run --mb 100 --wait 0 -- echo ran 2>/dev/null; echo "rc=$?")" "rc=4"
rg run --mb 100 --slot heavy --agent job:a -- sleep 3 2>/dev/null & sleep 1
eq "mem-gate run: held while it runs, with its slot" "$(rg status --json | jq -c '[.reservations[] | [.agent, .slot]]')" '[["job:a","heavy"]]'
eq "mem-gate run --slot: a second job of the slot is refused while the first runs" "$(rg run --mb 1 --slot heavy --wait 0 -- echo ran 2>/dev/null; echo "rc=$?")" "rc=4"
eq "mem-gate run --slot: --wait queues it behind the first" "$(rg run --mb 1 --slot heavy --wait 20 -- echo ran 2>/dev/null)" ran
wait
echo '[{"project":"external","agent":"job:dead","mb":5000,"at":1,"until":9999999999,"pid":999999999}]' >"$RG/reservations.json"
eq "mem-gate: a run whose runner died holds nothing" "$(rg status --json | jq -c '[.reserved_mb, .reservations]')" "[0,[]]"
check "mem-gate run: needs --mb and a command" bash -c '! PDO_GATE_DIR="$0" "$1" run --mb 5 2>/dev/null' "$RG" "$BIN/mem-gate"
# browser-sweep: an automation browser whose driver is gone is stopped; a driven one and a plain one stay
FB="$T/fakebrowser"; mkdir -p "$FB/a" "$FB/b"
printf '%s\n' '#!/bin/bash' 'sleep 300 & wait' >"$FB/a/chromium"; cp "$FB/a/chromium" "$FB/b/chromium"
printf '%s\n' '#!/bin/bash' '"$@" & wait' >"$FB/node"; chmod +x "$FB/a/chromium" "$FB/b/chromium" "$FB/node"
setsid -f "$FB/a/chromium" --remote-debugging-pipe --enable-automation --user-data-dir="$FB/playwright-orphan" </dev/null >/dev/null 2>&1
setsid -f "$FB/node" "$FB/b/chromium" --remote-debugging-pipe --enable-automation --user-data-dir="$FB/playwright-driven" </dev/null >/dev/null 2>&1
setsid -f "$FB/b/chromium" --user-data-dir="$FB/own-profile" </dev/null >/dev/null 2>&1
sleep 1
bs() { "$BIN/browser-sweep" --min-age 0 --json "$@" | jq -c "[.stopped[].profile | select(startswith(\"$FB\"))]"; }
eq "browser-sweep --dry-run: only the driverless automation browser" "$(bs --dry-run)" "[\"$FB/playwright-orphan\"]"
eq "browser-sweep --min-age: a fresh one waits" "$("$BIN/browser-sweep" --dry-run --json | jq -c "[.stopped[].profile | select(startswith(\"$FB\"))]")" "[]"
opid="$("$BIN/browser-sweep" --min-age 0 --dry-run --json | jq -r ".stopped[] | select(.profile == \"$FB/playwright-orphan\") | .pid")"
okid="$(pgrep -P "$opid")"; keep="$(pgrep -f "^/bin/bash $FB/b/chromium" | tr '\n' ' ')"
bs >/dev/null; sleep 0.5
check "browser-sweep: the orphan and its children are gone" bash -c '! kill -0 "$0" 2>/dev/null && ! kill -0 "$1" 2>/dev/null' "$opid" "$okid"
check "browser-sweep: a driven browser and a person's own browser stay" bash -c 'for p in $0; do kill -0 "$p" || exit 1; done' "$keep"
eq "browser-sweep: two browsers kept" "$(wc -w <<<"$keep")" 2
pkill -f "$FB/" 2>/dev/null
check "the watcher runs browser-sweep" grep -q '"browser-sweep"' "$BIN/watch"
# a plain question stays live; pdo questions reads it (and a paused one) from the transcript
CC="$T/claude-cfg"; mkdir -p "$CC/projects/-w"
printf '%s\n' '{"type":"assistant","timestamp":"2026-11-08T10:00:00.000Z","message":{"content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{"questions":[{"question":"Old?","header":"o","options":[{"label":"A"}]}]}}]}}' \
  '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"A"}]}}' \
  '{"type":"assistant","timestamp":"2026-11-08T12:00:00.000Z","message":{"content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{"questions":[{"question":"Which order?","header":"Order","multiSelect":false,"options":[{"label":"Sort both (Recommended)","description":"stable"},{"label":"Accept"}]}]}}]}}' \
  >"$CC/projects/-w/s-live.jsonl"
head -2 "$CC/projects/-w/s-live.jsonl" >"$CC/projects/-w/s-done.jsonl"
eq "questions: the transcript's unanswered AskUserQuestion, or none" "$(CLAUDE_CONFIG_DIR="$CC" python3 -c '
import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c
q = c.pending_question("s-live"); print(q["asked_at"], [(x["question"], [o["label"] for o in x["options"]]) for x in q["questions"]])
print(c.pending_question("s-done"), c.pending_question("nope"), c.pending_question(None))' "$BIN")" "1794139200 [('Which order?', ['Sort both (Recommended)', 'Accept'])]
None None None"
QS="$T/qstate"; mkdir -p "$QS/agents"
echo '{"repo":"widget","number":7,"name":"widget-7 paused one","session_id":"s-live","hibernated_at":1794139200,"paused":{"reason":"question","since":1794139200}}' >"$QS/agents/widget-7.json"
echo '{"repo":"widget","number":8,"name":"widget-8 answered","session_id":"s-live","hibernated_at":1794139200,"paused":{"reason":"question","since":1794139200,"answer":"x"}}' >"$QS/agents/widget-8.json"
echo '{"repo":"widget","number":9,"name":"widget-9 gate","session_id":"s-live","hibernated_at":1794139200,"paused":{"reason":"ux-gate","since":1794139200}}' >"$QS/agents/widget-9.json"
echo '{"repo":"widget","number":5,"name":"widget-5 live one","session_id":"s-live"}' >"$QS/agents/widget-5.json"
eq "questions: live and paused questions, with how to answer each" "$(CLAUDE_CONFIG_DIR="$CC" python3 - "$BIN" "$QS" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("questions", importlib.machinery.SourceFileLoader("questions", sys.argv[1] + "/questions"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
q.pdo_config.projects = lambda: ["acme"]
q.pdo_config.try_load = lambda p: ({"project": p, "org": "o", "repo_root": {"widget": "/x"}, "state_dir": sys.argv[2]}, None)
q.pdo_config.managed_elsewhere = lambda cfg: set()
slots = [{"name": "widget-5 live one", "status": "blocked", "agent": {}, "pane_id": "p5"},
         {"name": "widget-6 working", "status": "working", "agent": {}, "pane_id": "p6"},
         {"name": "Orchestrator (acme)", "status": "idle", "agent": {}}]
rows = q.collect(slots=slots, now=1794139200 + 7200)
print([(r["agent"], r["state"], r["hours"], r["questions"][0]["question"], r["answer"]) for r in rows])
print([(r["question"], r["recommended"], r["desk"]) for r in rows])
print(q.text(rows).splitlines()[:5])
PY
)" "[('widget#5', 'live', 2.0, 'Which order?', 'in its tab \"widget-5 live one\"'), ('widget#7', 'paused', 2.0, 'Which order?', 'pdo answer widget 7 \"<text>\" --project acme')]
[('Which order?', ['Sort both (Recommended)'], False), ('Which order?', ['Sort both (Recommended)'], False)]
['widget-5 live one (acme/widget, live: menu on screen, waiting 2h)  https://github.com/o/widget/issues/5', '  Q: Which order?', '     1. Sort both (Recommended): stable', '     2. Accept', '     recommended: Sort both (Recommended)']"
echo '{"repo":"widget","number":6,"name":"widget-6 desk","session_id":"s-live","hibernated_at":1794139200,"gate":{"kind":"decision","name":"cutover","link":"https://example.com/cutover","since":1794139200,"desk":true}}' >"$QS/agents/widget-6.json"
echo '{"repo":"widget","number":10,"name":"widget-10 two","session_id":"s-none","hibernated_at":1794139200,"gate":{"kind":"decision","name":"rows and sync","link":"https://github.com/o/widget/pull/11","since":1794139200,"questions":[{"question":"Rows?","options":[{"label":"One (Recommended)"},{"label":"Many"}]},{"question":"Sync?","options":[{"label":"Push"},{"label":"Pull"}]},{"question":"Have you reviewed it? Good to proceed?","options":[{"label":"Yes, proceed"},{"label":"Not yet"}]}]}}' >"$QS/agents/widget-10.json"
eq "questions: a desk gate says answer at the desk" "$(CLAUDE_CONFIG_DIR="$CC" python3 - "$BIN" "$QS" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("questions", importlib.machinery.SourceFileLoader("questions", sys.argv[1] + "/questions"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
q.pdo_config.projects = lambda: ["acme"]
q.pdo_config.try_load = lambda p: ({"project": p, "org": "o", "repo_root": {"widget": "/x"}, "state_dir": sys.argv[2]}, None)
q.pdo_config.managed_elsewhere = lambda cfg: set()
r = [r for r in q.collect(slots=[], now=1794139200 + 3600) if r["agent"] == "widget#6"][0]
print(r["desk"], r["answer"].startswith("at the desk: pdo resume-agent widget 6"), r["question"], r["repo"], r["issue"], r["issue_url"], r["url"])
print([l for l in q.text([r]).splitlines() if l.startswith("  gate") or l.startswith("  look at") or l.startswith("  screen")])
g = [r for r in q.collect(slots=[], now=1794139200 + 3600) if r["agent"] == "widget#10"][0]
print([x["question"] for x in g["questions"]], g["recommended"], g["answer"], g["url_kind"])
print([q.url_kind(u) for u in ("https://github.com/o/r/pull/3", "https://github.com/o/r/issues/3#issuecomment-9", "https://github.com/o/r/blob/b/docs/d.md", "https://claude.ai/artifact/x", None)])
PY
)" "True True Which order? widget 6 https://github.com/o/widget/issues/6 https://example.com/cutover
['  gate (decision): cutover  [answer at the desk]', '  look at (artifact): https://example.com/cutover']
['Rows?', 'Sync?'] ['One (Recommended)', None] pdo gate clear widget 10 --note \"Q1=1; Q2=?\" --project acme pr
['pr', 'comment', 'doc', 'artifact', None]"
rm -f "$QS/agents/widget-6.json" "$QS/agents/widget-10.json"
# Design Lead: one per project (DESIGN_LEAD=1); active once its intent doc is on its home repo's origin/main
DLR="$T/dl-repo"; git init -q "$DLR"; git -C "$DLR" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$DLR" update-ref refs/remotes/origin/main HEAD
eq "design-lead: off by default" "$("$BIN/pdo-config" --project acme | jq -c .design_lead)" "null"
eq "design-lead: DESIGN_LEAD=1 defaults its name and scope" "$(DESIGN_LEAD=1 "$BIN/pdo-config" --project acme | jq -c '[.design_lead.name, (.design_lead.repos | index("widget") != null), .design_lead.escalate_hours, .design_lead.live_answer]')" '["Design Lead (acme)",true,2,false]'
eq "design-lead: its home repo is the primary when in scope, else the first" "$(DESIGN_LEAD=1 DESIGN_LEAD_REPOS="docs widget" DESIGN_LEAD_NAME="Design Lead (docs)" "$BIN/pdo-config" --project acme | jq -c '[.design_lead.name, .design_lead.repos, .design_lead.home_repo]'; DESIGN_LEAD=1 DESIGN_LEAD_REPOS="docs" "$BIN/pdo-config" --project acme | jq -r .design_lead.home_repo)" '["Design Lead (docs)",["docs","widget"],"widget"]
docs'
check "design-lead: status refuses a project without one" bash -c '! "$0/design-lead" status --project acme' "$BIN"
DLC='{"project": "acme", "state_dir": "'"$T"'/dlstate", "repo_root": {"widget": "'"$DLR"'"}, "design_lead": {"name": "Design Lead (acme)", "repos": ["widget"], "home_repo": "widget", "intent": "docs/intent.md", "escalate_hours": 2}}'
DLPY='import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c; cfg = json.loads(sys.argv[2])'
eq "design-lead: inactive until the intent doc is on main" "$(python3 -c "$DLPY"'
print(c.design_lead_active(cfg), c.design_lead_route(cfg, "widget", 5, 0.1))' "$BIN" "$DLC")" "False ('human', None)"
mkdir -p "$DLR/docs"; echo "# Intent" >"$DLR/docs/intent.md"; git -C "$DLR" add docs
git -C "$DLR" -c user.email=t@t -c user.name=t commit -q -m intent; git -C "$DLR" update-ref refs/remotes/origin/main HEAD
mkdir -p "$T/dlstate/design-lead"; echo '{"escalated": {"widget#6": {"reason": "costs money", "at": 1}}}' >"$T/dlstate/design-lead/acme.json"
eq "design-lead: active questions are its own; escalated, waiting 2h, or out of scope go to the human" "$(python3 -c "$DLPY"'
print(c.design_lead_active(cfg)); print(c.design_lead_route(cfg, "widget", 5, 0.5)); print(c.design_lead_route(cfg, "widget", 6, 0.5))
print(c.design_lead_route(cfg, "widget", 5, 2.0)); print(c.design_lead_route(cfg, "other", 5, 0.5))' "$BIN" "$DLC")" "True
('design-lead', None)
('human', 'the Design Lead escalated it: costs money')
('human', \"the Design Lead hasn't answered it in 2h\")
('human', None)"
echo '{"repo":"widget","number":79,"name":"widget-77 x","hibernated_at":1,"paused":{"reason":"question","since":1}}' >"$T/state/agents/widget-77.json"
out="$(DESIGN_LEAD=1 "$BIN/answer" widget 77 "x" --project acme --design-lead 2>&1)"; rc=$?
eq "answer --design-lead: refused (exit 3) before the intent doc is approved" "$rc $(grep -c "isn't approved yet" <<<"$out")" "3 1"
out="$("$BIN/answer" widget 77 "x" --project acme --design-lead 2>&1)"; rc=$?
eq "answer --design-lead: refused without a Design Lead" "$rc $(grep -c "has no Design Lead" <<<"$out")" "3 1"
rm -f "$T/state/agents/widget-77.json"
out="$(DESIGN_LEAD=1 "$BIN/design-lead" ask widget 12 "which layout?" --project acme 2>&1)"; rc=$?
eq "design-lead ask: refused (exit 3) before approval, so the worker asks the human" "$rc $(grep -c "ask the human" <<<"$out")" "3 1"
check "design-lead ask: refused for a repo out of scope" bash -c '! DESIGN_LEAD=1 DESIGN_LEAD_REPOS=docs "$0/design-lead" ask widget 12 "q?" --project acme' "$BIN"
eq "design-lead: escalate, then reply clears the hold and the escalation" "$(DESIGN_LEAD=1 "$BIN/design-lead" escalate widget 12 "outward-facing" --project acme >/dev/null
DESIGN_LEAD=1 "$BIN/design-lead" status --project acme --json | jq -c '[.active, (.escalated | keys), .address]'
DESIGN_LEAD=1 "$BIN/design-lead" reply widget 12 answered "B" --project acme >/dev/null
DESIGN_LEAD=1 "$BIN/design-lead" status --project acme --json | jq -c '[.held, .escalated]')" '[false,["widget#12"],null]
[{},{}]'
# A lead's answer never replaces the human's (the December 3 case: the human chose in the tab, the lead's answer
# went out 5 seconds later, and the agent cleared its gate only after that)
LA="$T/lead-answer"; mkdir -p "$LA/cfg/projects" "$LA/claude/projects/-w" "$LA/state/agents"
printf 'ORG="acme"\ndeclare -A REPO_ROOT=([widget]="%s")\nPRIMARY_REPO="widget"\nDESIGN_LEAD=1\nDESIGN_LEAD_LIVE_ANSWER=1\n' "$DLR" >"$LA/cfg/projects/leadco.env"
echo '{"result":{"workspaces":[{"label":"leadco","workspace_id":"wL","agent_status":"idle"}]}}' >"$LA/ws.json"
echo '{"result":{"tabs":[{"label":"widget-29 zero","number":1,"tab_id":"wL:t1","workspace_id":"wL","agent_status":"idle"}]}}' >"$LA/tabs.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wL","tab_id":"wL:t1","pane_id":"wL:p1","agent_status":"idle"}]}}' >"$LA/agents.json"
LE=(env PDO_CONFIG_DIRS="$LA/cfg" PDO_STATE_DIR="$LA/state" CLAUDE_CONFIG_DIR="$LA/claude" SMOKE_HERDR_WS="$LA/ws.json" SMOKE_HERDR_TABS="$LA/tabs.json" SMOKE_HERDR_AGENTS="$LA/agents.json")
LM="$LA/state/agents/widget-29.json" LT="$LA/claude/projects/-w/s29.jsonl"
# lrec <seconds after 2026-12-03 01:13:00 UTC> asked|answered|dismissed|typed|copy [id]: one transcript record
lrec() { python3 - "$@" >>"$LT" <<'PY'
import json, sys, time
t = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(1796260380 + int(sys.argv[1]))); i = sys.argv[3] if len(sys.argv) > 3 else "q1"
ask = {"type": "tool_use", "id": i, "name": "AskUserQuestion", "input": {"questions": [{"question": "NEQ 0?", "options": [{"label": "0NEW first"}, {"label": "Stop"}]}]}}
print(json.dumps({"asked": {"type": "assistant", "timestamp": t, "message": {"content": [ask]}},
    "copy": {"type": "request-copy", "message": {"content": [ask]}},
    "answered": {"type": "user", "timestamp": t, "toolUseResult": {"answers": {"NEQ 0?": "0NEW first"}}, "message": {"content": [{"type": "tool_result", "tool_use_id": i, "content": "Your questions have been answered"}]}},
    "dismissed": {"type": "user", "timestamp": t, "message": {"content": [{"type": "tool_result", "tool_use_id": i, "is_error": True, "content": "The user doesn't want to proceed"}]}},
    "typed": {"type": "user", "timestamp": t, "message": {"content": "take the first one"}}}[sys.argv[2]]))
PY
}
# lmeta [more gate fields] [more fields]: a fresh agent at an open gate, an empty transcript, an empty log
lmeta() { echo '{"repo":"widget","number":29,"name":"widget-29 zero","session_id":"s29","gate":{"kind":"decision","name":"NEQ 0","since":1796260413'"${1:-}"'}'"${2:-}"'}' >"$LM"; : >"$LT"; : >"$SMOKE_LOG"; }
lans() { "${LE[@]}" "$BIN/answer" widget 29 "${1:-Stop, PROVISIONAL}" --project leadco --design-lead 2>&1; }
sent() { grep -cE 'agent prompt|send-keys' "$SMOKE_LOG"; }
lmeta; lrec 25 asked; lrec 196 answered; lrec 197 copy
out="$(lans)"; rc=$?
eq "lead answer, December 3 replay: refused while the gate is still open, nothing typed" "$rc $(sent)" "3 0"
has "lead answer: the refusal says the human answered" "$out" 'the human already answered in its tab'
eq "lead answer: both answers are kept" "$(jq -c '.answer_conflicts[0] | [.lead, .lead_answer, .human_answer, .human_at]' "$LM")" '["Design Lead (leadco)","Stop, PROVISIONAL","0NEW first",1796260576]'
has "lead answer: the conflict shows in design-lead status" "$("${LE[@]}" "$BIN/design-lead" status --project leadco)" 'conflict widget#29: Design Lead (leadco)'
"${LE[@]}" "$BIN/gate" clear widget 29 --design-lead --project leadco >/dev/null 2>&1; rc=$?
eq "gate clear --design-lead: refused too, the gate stays open" "$rc $(jq -c .gate.cleared_at "$LM")" "3 null"
"${LE[@]}" "$BIN/gate" clear widget 29 --project leadco >/dev/null 2>&1
eq "gate clear: records that the human answered, and what" "$(jq -c '.gate.answered_by | [.who, .answer, .at]' "$LM")" '["the human, in its tab","0NEW first",1796260576]'
lans >/dev/null; rc=$?; eq "lead answer: refused once the gate is closed" "$rc $(sent)" "3 0"
lmeta; rm "$LT"; lans >/dev/null; rc=$?; eq "lead answer: refused when the session record is gone" "$rc $(sent)" "3 0"
lmeta; lrec 25 asked; lrec 60 dismissed; lans >/dev/null; rc=$?; eq "lead answer: refused after a menu closed without a choice" "$rc $(sent)" "3 0"
lmeta; lrec 60 typed; lans >/dev/null; rc=$?; eq "lead answer: refused after text typed in the tab since the gate opened" "$rc $(sent)" "3 0"
lmeta; lrec 25 asked; lans >/dev/null; rc=$?; eq "lead answer: refused when the menu is gone but its answer isn't on record yet" "$rc $(sent)" "3 0"
lmeta ',"cleared_at":1796260587'; lrec 25 asked; lrec 196 answered; lrec 300 asked q2
eq "lead answer: a new question after an answered one may be answered" "$(CLAUDE_CONFIG_DIR="$LA/claude" python3 -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(c.human_answered(json.load(open(sys.argv[2]))))' "$BIN" "$LM" 2>&1)" "None"
lmeta; lrec 5 asked; lrec 10 answered; lans "Grid" >/dev/null; rc=$?
eq "lead answer: an open gate nobody answered is still the lead's to answer" "$rc $(sent)" "0 1"
eq "lead answer: ... and the gate says who answered" "$(jq -c '.gate.answered_by | [.who, .answer]' "$LM")" '["Design Lead (leadco)","Grid"]'
lmeta "" ',"hibernated_at":1796264000,"paused":{"reason":"decision","since":1796264000,"answer":"0NEW first","answered_at":1796264100}'
lans >/dev/null; rc=$?; eq "lead answer: a paused agent's recorded human answer is never overwritten" "$rc $(jq -r .paused.answer "$LM")" "3 0NEW first"
lmeta "" ',"hibernated_at":1796264000,"paused":{"reason":"decision","since":1796264000}'
lans "Grid" >/dev/null; lans "List" >/dev/null; rc=$?; eq "lead answer: a lead may correct its own recorded answer" "$rc $(jq -r .paused.answer "$LM" | tail -c 5)" "0 List"
"${LE[@]}" "$BIN/answer" widget 29 "0NEW first" --project leadco >/dev/null 2>&1; lans "List" >/dev/null; rc=$?
eq "lead answer: ... until the human answers" "$rc $(jq -r .paused.answer "$LM")" "3 0NEW first"
echo '{"repo":"widget","number":4,"name":"widget-4 at a gate","hibernated_at":1794139200,"gate":{"kind":"decision","name":"layout","since":1794139200}}' >"$QS/agents/widget-4.json"
echo '{"repo":"widget","number":3,"name":"widget-3 asked it","session_id":"s-done"}' >"$QS/agents/widget-3.json"
mkdir -p "$QS/design-lead"; echo '{"held": {"widget#3": {"question": "Grid or list?", "asked_at": 1794139200}}}' >"$QS/design-lead/acme.json"
eq "questions: a paused gate and a held question are listed; an active Design Lead's rows route to it" "$(CLAUDE_CONFIG_DIR="$CC" python3 - "$BIN" "$QS" "$DLR" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("questions", importlib.machinery.SourceFileLoader("questions", sys.argv[1] + "/questions"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
q.pdo_config.projects = lambda: ["acme"]
q.pdo_config.try_load = lambda p: ({"project": p, "org": "o", "repo_root": {"widget": sys.argv[3]}, "state_dir": sys.argv[2],
                                    "design_lead": {"name": "Design Lead (acme)", "repos": ["widget"], "home_repo": "widget",
                                                    "intent": "docs/intent.md", "escalate_hours": 3}}, None)
q.pdo_config.managed_elsewhere = lambda cfg: set()
rows = q.collect(slots=[], now=1794139200 + 7200, only_repo="widget")
print([(r["agent"], r["state"], r["route"], r["answer"]) for r in rows])
print(q.text(rows).splitlines()[0])
PY
)" "[('widget#4', 'paused', 'design-lead', 'Design Lead (acme) answers it'), ('widget#7', 'paused', 'design-lead', 'Design Lead (acme) answers it'), ('widget#3', 'held', 'design-lead', 'Design Lead (acme) answers it (held: asked by peer message)')]
widget-4 at a gate (acme/widget, paused, waiting 2h)  https://github.com/o/widget/issues/4 → Design Lead (acme)"
eq "watch: a question held by the Design Lead is its own idle reason, never stalled or paused" "$(python3 - "$BIN" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1] + "/watch"))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
a = {"status": "idle", "question_pending": False, "design_lead_held": True, "unchanged_min": 2000, "session_id": "s", "stalled": False}
w.classify(a); print(a["idle_reason"], a["stalled_long"], w.pause_reason(a))
PY
)" "design lead question False None"
rm -f "$QS/agents/widget-4.json" "$QS/agents/widget-3.json" "$QS/design-lead/acme.json"
out="$("$BIN/answer" widget 79 "go with the second layout" --project acme 2>&1)"
has "answer: a paused agent's reply is recorded for the orchestrator" "$out" '"answer": "recorded"'
eq "answer: ... in its metadata" "$(jq -r .paused.answer "$T/state/agents/widget-79.json")" "go with the second layout"
: >"$SMOKE_LOG"
check "gate enter: a generic name is refused" bash -c '! "$0" enter widget 81 --answer desk --kind decision --name "design decisions" --question "a? | x | y" --project acme 2>/dev/null' "$BIN/gate"
check "gate enter: refused without a question" bash -c '! "$0" enter widget 81 --answer desk --kind decision --name "storage layout" --project acme 2>/dev/null' "$BIN/gate"
BR=(--context "Rows need a home before the import lands." --option "One table::simple joins" --option "A table per tenant::harder migrations" --recommend "one table::fewer moving parts")
has "gate: another org's repo is refused" "$("$BIN/gate" enter other/widget 81 --answer desk --kind ux --name "storage layout" --project acme 2>&1)" "isn't in acme"
has "gate: a repo the project doesn't have is refused" "$("$BIN/gate" enter nope 81 --answer desk --kind ux --name "storage layout" --project acme 2>&1)" "isn't one of project acme's repos"
has "gate: <org>/<repo> works like <repo>" "$("$BIN/gate" enter acme/widget 81 --answer desk --kind decision --name "decision" --project acme 2>&1)" "doesn't say what is being decided"
out="$("$BIN/gate" enter widget 81 --answer desk --kind decision --name "storage layout" --link https://example.com/doc --question "a? | x | y" --project acme 2>&1)"
eq "gate enter: refused without a brief (exit 2), naming what is missing" "$? $(grep -c 'add-label' "$SMOKE_LOG")" "2 0"
has "gate enter: ... with the flag to add" "$out" "missing: context, options, recommendation"
has "gate enter: a bare issue link is refused" "$("$BIN/gate" enter widget 81 --answer desk --kind decision --name "storage layout" "${BR[@]}" --link https://github.com/acme/widget/issues/81 --question "a? | x | y" --project acme 2>&1)" "the link is the whole issue or PR"
has "gate enter: the recommendation must name an option" "$("$BIN/gate" enter widget 81 --answer desk --kind decision --name "storage layout" "${BR[@]}" --recommend "sharded::why" --link https://example.com/doc --question "a? | x | y" --project acme 2>&1)" "missing: recommendation"
check "gate enter: an option needs its consequence" bash -c '! "$0" enter widget 81 --answer desk --kind decision --name "storage layout" --option "One table" --project acme 2>/dev/null' "$BIN/gate"
out="$(NOTIFY_CMD="$T/notify" "$BIN/gate" enter widget 81 --answer desk --kind decision --name "storage layout" --link https://example.com/doc "${BR[@]}" \
  --question "Where do rows live? | One table (Recommended) | A table per tenant" --question "Sync? | Push | Pull" --project acme 2>&1)"
eq "gate enter: records the brief, the recommendation as the option's own label" "$(jq -c '.gate.brief | [.context, [.options[].label], .recommendation.label, .link]' "$T/state/agents/widget-81.json")" '["Rows need a home before the import lands.",["One table","A table per tenant"],"One table","https://example.com/doc"]'
check "gate enter: the comment carries the brief" bash -c 'grep -q "Rows need a home" "$0" && grep -q "A table per tenant\*\*: harder migrations" "$0" && grep -q "Recommended: \*\*One table\*\*. fewer moving parts" "$0"' "$SMOKE_LOG"
n0=$(wc -l <"$SMOKE_LOG")
eq "gate brief: updates a field of the open gate's brief, nothing re-entered" "$("$BIN/gate" brief widget 81 --link "https://example.com/doc#rows" --project acme | jq -r .on) $(jq -c '[.gate.brief.link, .gate.link, .gate.brief.context]' "$T/state/agents/widget-81.json") $(( $(wc -l <"$SMOKE_LOG") - n0 ))" 'gate ["https://example.com/doc#rows","https://example.com/doc#rows","Rows need a home before the import lands."] 0'
printf '{"context":"From a file.","options":[{"label":"A","consequence":"a"},"B::b"],"recommendation":{"label":"B","why":"w"}}' >"$T/brief.json"
eq "gate brief --brief-file: reads the fields; flags win" "$("$BIN/gate" brief widget 81 --brief-file "$T/brief.json" --context "Flag wins." --project acme >/dev/null; jq -c '.gate.brief | [.context, [.options[].label], .recommendation.label, .link]' "$T/state/agents/widget-81.json")" '["Flag wins.",["A","B"],"B","https://example.com/doc#rows"]'
eq "gate brief: an option splits on its first \"::\"; --recommend names a lone \"Close (not a bug)\" or a label holding \"::\"" "$("$BIN/gate" brief widget 81 --option "Close (not a bug)::closes it::now" --option "Keep::stays" --recommend "Close::not reproducible" --project acme >/dev/null; jq -c '.gate.brief | [.options[0].consequence, .recommendation.label]' "$T/state/agents/widget-81.json") $(printf '{"options":[{"label":"A::B","consequence":"x"},{"label":"C","consequence":"y"}],"recommend":{"label":"A::B","why":"w"}}' >"$T/brief2.json"; "$BIN/gate" brief widget 81 --brief-file "$T/brief2.json" --project acme >/dev/null; "$BIN/gate" brief widget 81 --recommend "A::B::still w" --project acme >/dev/null; jq -c '.gate.brief.recommendation | [.label, .why]' "$T/state/agents/widget-81.json")" '["closes it::now","Close (not a bug)"] ["A::B","still w"]'
"$BIN/gate" brief widget 81 "${BR[@]}" --project acme >/dev/null
eq "gate enter: records each question with its options" "$(jq -c '[.gate.questions[] | [.question, [.options[].label]]]' "$T/state/agents/widget-81.json")" '[["Where do rows live?",["One table (Recommended)","A table per tenant"]],["Sync?",["Push","Pull"]]]'
check "gate enter: the comment lists the questions and the answer format" bash -c 'grep -q "Q2.\*\* Sync?" "$0" && grep -q "Q1=2; Q2=1" "$0"' "$SMOKE_LOG"
eq "gate ask: appends to the open gate's questions" "$("$BIN/gate" ask widget 81 --question "Third? | A | B (Recommended)" --project acme | jq -r .questions) $(jq -c '[.gate.questions[].question]' "$T/state/agents/widget-81.json")" '3 ["Where do rows live?","Sync?","Third?"]'
eq "gate ask --replace: drops the old ones first" "$("$BIN/gate" ask widget 81 --replace --question "Only? | A | B (Recommended)" --project acme | jq -r .questions) $(jq -c '[.gate.questions[].question]' "$T/state/agents/widget-81.json")" '1 ["Only?"]'
check "gate ask: a question needs two options" bash -c '! "$0" ask widget 81 --question "Only? | A" --project acme 2>/dev/null' "$BIN/gate"
check "gate enter: labels the issue" grep -qx "gh issue edit 81 -R acme/widget --add-label awaiting-decision" "$SMOKE_LOG"
check "gate enter: posts one comment naming the gate" grep -q "gh issue comment 81 -R acme/widget --body \*\*Design decision gate: storage layout\*\*" "$SMOKE_LOG"
eq "gate enter: records it and notifies" "$(jq -c '[.gate.kind, .gate.name, (.gate.notified_at > 0)]' "$T/state/agents/widget-81.json")" '["decision","storage layout",true]'
eq "gate enter: not a desk gate by default" "$(jq -c .gate.desk "$T/state/agents/widget-81.json")" false
eq "gate desk: marks the open gate" "$("$BIN/gate" desk widget 81 --project acme 2>/dev/null | jq -r .gate) $(jq -c .gate.desk "$T/state/agents/widget-81.json")" "desk true"
"$BIN/gate" clear widget 81 --project acme >/dev/null 2>&1
check "gate desk: refused once the gate is cleared" bash -c '! "$0" desk widget 81 --project acme 2>/dev/null' "$BIN/gate"
check "gate clear: removes the label" grep -qx "gh issue edit 81 -R acme/widget --remove-label awaiting-decision" "$SMOKE_LOG"
eq "gate enter --kind ux: refused, says what to do instead, and changes nothing" "$(: >"$SMOKE_LOG"; "$BIN/gate" enter widget 81 --answer desk --kind ux --name "phase 2 map" --question "Approve? | Approve (Recommended) | Changes needed" --context "The map prototype is up." --link "https://example.com/pr#c1" --project acme 2>"$T/ux.err" >/dev/null; echo $?) $(grep -c 'design-lead ask' "$T/ux.err") $(grep -c 'pdo waits add' "$T/ux.err") $(grep -c 'add-label' "$SMOKE_LOG")" "1 1 1 0"
"$BIN/gate" clear widget 81 --project acme >/dev/null 2>&1
echo '{"repo":"widget","number":82,"name":"widget-82 old gate","hibernated_at":1,"gate":{"kind":"decision","name":"layout","link":"https://example.com/x","since":1,"questions":[]}}' >"$T/state/agents/widget-82.json"
eq "gate ask: on a gate with no brief, refused until one is given" "$("$BIN/gate" ask widget 82 --question "q? | a | b" --project acme >/dev/null 2>&1; echo $?) $("$BIN/gate" ask widget 82 --question "q? | a | b" "${BR[@]}" --project acme 2>/dev/null | jq -r .gate)" "2 asked"
echo '{"repo":"widget","number":83,"name":"widget-83 asked","hibernated_at":5,"session_id":"s83","paused":{"reason":"question","since":5}}' >"$T/state/agents/widget-83.json"; : >"$CC/projects/-w/s83.jsonl"
eq "gate brief: with no gate, attaches to the paused question (checked as a decision)" "$("$BIN/gate" brief widget 83 --context "c" --link "https://example.com/d#s" --project acme >/dev/null 2>&1; echo $?) $("$BIN/gate" brief widget 83 "${BR[@]}" --link "https://example.com/d#s" --project acme | jq -r .on) $(jq -c '[.paused.brief.recommendation.label, .gate]' "$T/state/agents/widget-83.json")" '2 paused question ["One table",null]'
echo '{"repo":"widget","number":84,"name":"widget-84 parked","hibernated_at":5,"paused":{"reason":"parked","since":5}}' >"$T/state/agents/widget-84.json"
eq "gate enter: without an agent, the questions and brief are kept as a label-only gate's, and it says so" "$("$BIN/gate" enter widget 78 --answer phone --kind decision --name "map tiles" --question "Which? | Ours (Recommended) | Theirs" "${BR[@]}" --link "https://example.com/m#2" --project acme 2>"$T/g78" | jq -c '[.gate,.agent,.answer_at,(.revision|length),(.next|test("no agent"))]') $(jq -c '[.kind,.name,(.questions|length),(.brief.context|length>0)]' "$T/state/gate-briefs/widget-78.json") $(grep -c 'only be answered at the desk' "$T/g78") $(ls "$T/state/agents" | grep -c widget-78)" '["entered",false,"desk",64,true] ["decision","map tiles",1,true] 1 0'
eq "gate brief: a label-only gate's brief goes to gate-briefs, checked by the label's kind" "$("$BIN/gate" brief widget 79 --context "The map is up." --link "https://example.com/m#1" --project acme 2>/dev/null | jq -r .on) $(jq -c '[.kind, .brief.context]' "$T/state/gate-briefs/widget-79.json")" 'label gate ["ux","The map is up."]'
check "gate brief: refused with no gate or pending question (exit 3)" bash -c '"$0" brief widget 84 --context c --project acme >/dev/null 2>&1; [ $? = 3 ]' "$BIN/gate"
eq "questions: brief, brief_missing and a gone session per row" "$(CLAUDE_CONFIG_DIR="$CC" python3 - "$BIN" "$T/state" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("questions", importlib.machinery.SourceFileLoader("questions", sys.argv[1] + "/questions"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
q.pdo_config.projects = lambda: ["acme"]
q.pdo_config.try_load = lambda p: ({"project": p, "org": "o", "repo_root": {"widget": "/nonexistent"}, "state_dir": sys.argv[2]}, None)
q.pdo_config.managed_elsewhere = lambda cfg: set()
q.pdo_config.pending_question = lambda sid, config_dir=None: None
rows = {r["issue"]: r for r in q.collect(slots=[], now=10, only_repo="widget")}
print([(n, (rows[n]["brief"] or {}).get("context"), rows[n]["brief_missing"], rows[n]["transcript_missing"]) for n in (82, 83)])
print([l.strip() for l in q.text([rows[83]]).splitlines() if "recommends" in l], [l.strip()[:18] for l in q.text([rows[82]]).splitlines() if "session" in l])
PY
)" "[(82, 'Rows need a home before the import lands.', [], True), (83, 'Rows need a home before the import lands.', [], False)]
['brief recommends: One table: fewer moving parts'] ['saved session gone']"
eq "gate brief: warns when the saved session is gone" "$(CLAUDE_CONFIG_DIR="$CC" "$BIN/gate" brief widget 82 --context "Again." --project acme 2>/dev/null | jq -c .transcript_missing) $(CLAUDE_CONFIG_DIR="$CC" "$BIN/gate" brief widget 83 --context "Again." --project acme 2>/dev/null | jq -c .transcript_missing)" "true false"
eq "gate clear: refused (exit 3) when the saved session is gone; --force clears anyway" "$(CLAUDE_CONFIG_DIR="$CC" "$BIN/gate" clear widget 82 --project acme 2>&1 >/dev/null | grep -c 'Repo Manager') $(CLAUDE_CONFIG_DIR="$CC" "$BIN/gate" clear widget 82 --project acme >/dev/null 2>&1; echo $?) $(CLAUDE_CONFIG_DIR="$CC" "$BIN/gate" clear widget 82 --force --project acme 2>/dev/null | jq -r .gate)" "1 3 cleared"
rm -f "$T/state/agents/widget-82.json" "$T/state/agents/widget-83.json" "$T/state/agents/widget-84.json"
# gate revisions, stale marks, and closing an answered gate without resuming its agent
GQ="$T/state/agents"; GP=(--project acme)
gmeta() { jq -c "$2" "$GQ/widget-$1.json"; }
qrev() { python3 -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(c.question_revision(json.load(open(sys.argv[2]))))' "$BIN" "$GQ/widget-$1.json"; }
echo '{"repo":"widget","number":85,"name":"widget-85 layout","session_id":"s85","hibernated_at":100,"gate":{"kind":"decision","name":"layout","link":"https://example.com/x#1","since":50,"questions":[{"question":"Old?","options":[{"label":"A"},{"label":"B"}]}]},"paused":{"reason":"decision","since":100}}' >"$GQ/widget-85.json"; : >"$CC/projects/-w/s85.jsonl"
export CLAUDE_CONFIG_DIR="$CC"
r1="$("$BIN/gate" brief widget 85 "${BR[@]}" "${GP[@]}" 2>/dev/null | jq -r .revision)"
r2="$("$BIN/gate" ask widget 85 --replace --question "New? | A | B" "${GP[@]}" | jq -r .revision)"
r3="$("$BIN/gate" brief widget 85 --context "Other words." "${GP[@]}" | jq -r .revision)"
eq "gate revision: 64 hex characters, new for each change to the questions or brief" "$(printf '%s\n' "$r1" "$r2" "$r3" | grep -cE '^[0-9a-f]{64}$') $(printf '%s\n' "$r1" "$r2" "$r3" | sort -u | wc -l)" "3 3"
"$BIN/gate" desk widget 85 "${GP[@]}" >/dev/null
eq "gate revision: marking the desk doesn't change it" "$(qrev 85)" "$r3"
before="$(cat "$GQ/widget-85.json")"; : >"$SMOKE_LOG"
out="$("$BIN/gate" clear widget 85 --note "Q1=1" --if-revision "$r2" "${GP[@]}" 2>/dev/null)"; rc=$?
eq "gate clear --if-revision: an older revision is refused (exit 6) with the current one" "$rc $(jq -r '[.gate, .revision] | join(" ")' <<<"$out")" "6 changed $r3"
eq "gate clear --if-revision: ... with nothing changed, no label touched" "$([[ "$before" == "$(cat "$GQ/widget-85.json")" ]] && echo same) $(grep -c 'remove-label' "$SMOKE_LOG")" "same 0"
# two clicks at the same moment: exactly one answer is taken
"$BIN/gate" clear widget 85 --note a --if-revision "$r3" "${GP[@]}" >/dev/null 2>&1 & P1=$!
"$BIN/gate" clear widget 85 --note b --if-revision "$r3" "${GP[@]}" >/dev/null 2>&1 & P2=$!
wait $P1; a1=$?; wait $P2; a2=$?
eq "gate clear --if-revision: the current one clears, two at once only once" "$(printf '%s\n' $a1 $a2 | sort | paste -sd' ') $(gmeta 85 '(.gate.cleared_at > 0) and (.paused.answer | . == "a" or . == "b")')" "0 6 true"
check "gate: --if-revision and --no-resume only go with clear" bash -c '! "$0" ask widget 85 --question "a? | b | c" --if-revision x --project acme 2>/dev/null' "$BIN/gate"
# --no-resume: closed for good, even with the session gone; no reply left for the orchestrator to act on
echo '{"repo":"widget","number":87,"name":"widget-87 answered","session_id":"gone","hibernated_at":100,"gate":{"kind":"decision","name":"scope","link":"https://example.com/x#1","since":50},"paused":{"reason":"decision","since":100,"reply":{"kind":"gate cleared","at":200}}}' >"$GQ/widget-87.json"
eq "gate clear --no-resume: closes it with the session gone, no --force" "$("$BIN/gate" clear widget 87 --no-resume --note "parked" --if-revision "$(qrev 87)" "${GP[@]}" | jq -c '[.gate, .paused, .hibernated]') $(gmeta 87 '[.paused, .paused_closed.reason, .paused_closed.note, .paused_closed.reply.kind, (.gate.cleared_at > 0), .hibernated_at]')" '["closed",false,true] [null,"decision","parked","gate cleared",true,100]'
echo '{"repo":"widget","number":88,"name":"widget-88 blocked","session_id":"s85","hibernated_at":100,"gate":{"kind":"decision","name":"scope","since":50},"paused":{"reason":"blocked","since":100}}' >"$GQ/widget-88.json"
"$BIN/gate" clear widget 88 --no-resume "${GP[@]}" >/dev/null
eq "gate clear --no-resume: a pause for another reason stays" "$(gmeta 88 .paused.reason)" '"blocked"'
# pdo answer --if-revision, on a paused question
cp "$CC/projects/-w/s-live.jsonl" "$CC/projects/-w/s89.jsonl"
echo '{"repo":"widget","number":89,"name":"widget-89 asks","session_id":"s89","hibernated_at":100,"paused":{"reason":"question","since":100}}' >"$GQ/widget-89.json"
q1="$(qrev 89)"; "$BIN/gate" brief widget 89 "${BR[@]}" --link "https://example.com/d#s" "${GP[@]}" >/dev/null
out="$("$BIN/answer" widget 89 "Accept" --if-revision "$q1" "${GP[@]}" 2>/dev/null)"; rc=$?
eq "answer --if-revision: a changed question is refused (exit 6), nothing recorded" "$rc $(jq -r .revision <<<"$out" | grep -cx "$(qrev 89)") $(gmeta 89 .paused.answer)" "6 1 null"
eq "answer --if-revision: the current one is recorded; a repeat is refused" "$("$BIN/answer" widget 89 "Accept" --if-revision "$(qrev 89)" "${GP[@]}" | jq -r .answer) $("$BIN/answer" widget 89 "Other" --if-revision "$(qrev 89)" "${GP[@]}" 2>/dev/null | jq -r .answer) $(gmeta 89 .paused.answer)" 'recorded answered "Accept"'
# --- answers from a remote device: what may be answered from a phone, who says so, and what the agent gets ---
# as_tab <tab> <command...>: runs it from a detached process named "claude" whose session belongs to that tab
mkdir -p "$CC/sessions" "$T/astab"; cp "$(command -v bash)" "$T/astab/claude"
echo '{"result":{"workspaces":[{"label":"Home","workspace_id":"wR"}]}}' >"$T/rem-ws.json"
python3 - "$T" <<'PY'
import json, sys
names = ["widget-90 pick a layout", "widget-91 asks", "widget-92 other", "Repo Manager (acme)", "CEO"]
json.dump({"result": {"tabs": [{"label": n, "tab_id": f"t{i}", "workspace_id": "wR", "number": i + 1} for i, n in enumerate(names)]}}, open(sys.argv[1] + "/rem-tabs.json", "w"))
json.dump({"result": {"agents": [{"agent": "claude", "workspace_id": "wR", "tab_id": f"t{i}", "pane_id": f"wR:p{i}", "agent_status": "idle",
                                  "agent_session": {"value": "sess " + n}} for i, n in enumerate(names)]}}, open(sys.argv[1] + "/rem-agents.json", "w"))
PY
as_tab() {
  local tab="$1"; shift; rm -f "$T/astab/rc"
  SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" setsid -f "$T/astab/claude" -c '
    sleep 0.2; printf "{\"sessionId\":\"sess %s\"}" "$1" >"$CLAUDE_CONFIG_DIR/sessions/$$.json"; d="$2"; shift 2
    "$@" >"$d/out" 2>"$d/err"; rc=$?; rm -f "$CLAUDE_CONFIG_DIR/sessions/$$.json"; echo $rc >"$d/rc.tmp"; mv "$d/rc.tmp" "$d/rc"' x "$tab" "$T/astab" "$@" </dev/null >/dev/null 2>&1
  for _ in $(seq 300); do [[ -f "$T/astab/rc" ]] && break; sleep 0.1; done
  cat "$T/astab/out"; return "$(cat "$T/astab/rc")"
}
rst() { python3 -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c; r = c.remote_state(c.load("acme", "t"), json.load(open(sys.argv[2]))); print((r["answer_at"] or {}).get("at"), r["remote"]["allowed"], r["remote"]["why"])' "$BIN" "$GQ/widget-$1.json"; }
export MANAGER="Repo Manager (acme)"; RM="$MANAGER" ME="widget-90 pick a layout"
eq "caller: the tab of the session that runs the command, whatever the environment says" "$(as_tab "CEO" env CLAUDE_CONFIG_DIR=/nowhere HERDR_PANE_ID=wR:p3 python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_herdr; print(pdo_herdr.caller())' "$BIN")" "CEO"
eq "caller: a session started inside another doesn't pose as a third" "$(as_tab "$ME" bash -c 'printf "{\"sessionId\":\"sess CEO\"}" >"$CLAUDE_CONFIG_DIR/sessions/x"; "$0" -c "cp $CLAUDE_CONFIG_DIR/sessions/x $CLAUDE_CONFIG_DIR/sessions/\$\$.json; python3 -c \"import sys; sys.path.insert(0, sys.argv[1]); import pdo_herdr; print(pdo_herdr.caller())\" $1; :"' "$T/astab/claude" "$BIN")" "$ME"
gate90() { echo '{"repo":"widget","number":90,"name":"widget-90 pick a layout","session_id":"s90","hibernated_at":100,"gate":{"kind":"'"${1:-decision}"'","name":"layout","link":"https://example.com/x#1","since":50,"questions":[{"question":"Which?","options":[{"label":"A"},{"label":"B"}]}]},"paused":{"reason":"'"${2:-decision}"'","since":100}}' >"$GQ/widget-90.json"; }
: >"$CC/projects/-w/s90.jsonl"; gate90
A90=(clear widget 90 --note "Q1=2" --remote "Test phone" "${GP[@]}")
before="$(cat "$GQ/widget-90.json")"; : >"$SMOKE_LOG"
"$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90)" >/dev/null 2>&1; rc=$?
eq "remote: nothing stated -> refused (exit 3), nothing recorded, no label touched" "$rc $([[ "$before" == "$(cat "$GQ/widget-90.json")" ]] && echo same) $(grep -c remove-label "$SMOKE_LOG") $(rst 90)" "3 same 0 None False nobody stated that this question may be answered from a phone"
eq "gate where: another agent can't say phone, nobody unknown can" "$(as_tab "widget-92 other" "$BIN/gate" where widget 90 --answer phone "${GP[@]}"; echo $?) $(SMOKE_HERDR_WS="$T/rem-ws.json" setsid -w "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null 2>&1; echo $?) $(gmeta 90 .answer_at)" "3 3 null"
eq "gate where: the asking agent may say phone for its own question" "$(as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" | jq -c '[.answer_at.at, .answer_at.by, .remote.allowed]')" '["phone","widget-90 pick a layout",true]'
eq "gate where: anyone may say desk" "$(as_tab "widget-92 other" "$BIN/gate" where widget 90 --answer desk --why "it deletes rows" "${GP[@]}" | jq -c '[.answer_at.at, .answer_at.by, .remote.why]')" '["desk","widget-92 other","it is desk-only: it deletes rows"]'
"$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90)" >/dev/null 2>&1; rc=$?
eq "remote: desk only -> refused (exit 3), nothing recorded" "$rc $(gmeta 90 '[.gate.cleared_at, .paused.answer, .answered]')" "3 [null,null,null]"
eq "gate where: the asking agent can't turn desk into phone" "$(as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}"; echo $?) $(gmeta 90 .answer_at.at) $(grep -c 'only a lead changes that' "$T/astab/err")" '3 "desk" 1'
as_tab "$ME" "$BIN/gate" ask widget 90 --replace --question "Reworded? | A | B" "${BR[@]}" --answer phone "${GP[@]}" >/dev/null; rc=$?
eq "gate ask: ... nor by rewording what someone else said desk for; the question still changes" "$rc $(gmeta 90 '.gate.questions[0].question') $(rst 90 | cut -d' ' -f1,2) $(grep -c 'warning' "$T/astab/err")" '0 "Reworded?" None False 1'
eq "gate where: a lead turns it into phone" "$(as_tab "$RM" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" | jq -c '[.answer_at.at, .answer_at.by, .remote.allowed]')" '["phone","Repo Manager (acme)",true]'
r="$(qrev 90)"; "$BIN/gate" brief widget 90 --context "Other words." "${GP[@]}" >/dev/null 2>&1
eq "remote: a changed question starts over" "$(rst 90)" "None False nobody stated that this question may be answered from a phone"
eq "remote: an old revision is refused (exit 6), a missing one too, nothing recorded" "$("$BIN/gate" "${A90[@]}" --if-revision "$r" >/dev/null 2>&1; echo $?) $("$BIN/gate" "${A90[@]}" >/dev/null 2>&1; echo $?) $("$BIN/answer" widget 90 x --remote phone "${GP[@]}" >/dev/null 2>&1; echo $?) $(gmeta 90 '[.gate.cleared_at, .paused.answer, .answered]')" "6 1 2 [null,null,null]"
as_tab "$RM" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null
eq "remote: taken for exactly this revision, and recorded with the device" "$("$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90)" 2>/dev/null | jq -r .gate) $(gmeta 90 '[.answered.by, .answered.text, .answered.remote.device, (.answered.remote.at > 0), .paused.answer]')" 'cleared ["human","Q1=2","Test phone",true,"Q1=2"]'
eq "remote: the same answer can't be sent twice" "$("$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90)" >/dev/null 2>&1; echo $?)" 6
gate90 ux ux-gate; as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null
eq "remote: a UX gate may be answered from a phone" "$(rst 90)" "phone True None"
"$BIN/gate" desk widget 90 "${GP[@]}" >/dev/null
eq "remote: ... a desk gate never" "$(rst 90)" "phone False it needs the human at the desk (a desk gate)"
gate90; as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null
jq -c '.hibernated_at = null | .paused = null' "$GQ/widget-90.json" >"$T/m90" && cp "$T/m90" "$GQ/widget-90.json"
eq "remote: ... nor while its agent is live" "$(rst 90)" "phone False its agent isn't paused on it, so it is answered in its tab"
gate90; as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null
jq -c '.answer_at.revision |= .[0:12]' "$GQ/widget-90.json" >"$T/m90" && cp "$T/m90" "$GQ/widget-90.json"
eq "remote: a mark with a shortened revision, as before 0.58.1, counts as the desk" "$(rst 90 | cut -d' ' -f1,2)" "None False"
eq "remote: a shortened revision is refused (exit 6)" "$(as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null; "$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90 | cut -c1-12)" >/dev/null 2>&1; echo $?) $(gmeta 90 .answered)" "6 null"
jq -c '.answer_at = "phone"' "$GQ/widget-90.json" >"$T/m90" && cp "$T/m90" "$GQ/widget-90.json"
eq "remote: a mark that can't be read counts as the desk" "$(rst 90 | cut -d' ' -f1,2)" "None False"
check "gate enter: refused until it says where it may be answered" bash -c '"$0" enter widget 90 --kind decision --name "storage layout" --question "a? | x | y" "$@" --project acme 2>&1 | grep -q -- "--answer desk"' "$BIN/gate" "${BR[@]}"
# a plain question, and the line in what the agent gets
sed 's/s-live/s91/g' "$CC/projects/-w/s-live.jsonl" >"$CC/projects/-w/s91.jsonl"
echo '{"repo":"widget","number":91,"name":"widget-91 asks","session_id":"s91","hibernated_at":100,"paused":{"reason":"question","since":100}}' >"$GQ/widget-91.json"
eq "remote: a plain question with nothing stated is refused" "$("$BIN/answer" widget 91 "Accept" --if-revision "$(qrev 91)" --remote phone "${GP[@]}" >/dev/null 2>&1; echo $?) $(gmeta 91 .paused.answer)" "3 null"
as_tab "$RM" "$BIN/gate" where widget 91 --answer phone "${GP[@]}" >/dev/null
eq "remote: a plain question's typed answer arrives as it was typed" "$("$BIN/answer" widget 91 --if-revision "$(qrev 91)" --remote phone "${GP[@]}" -- $'--no, "wait"\nsecond line' | jq -r .answer) $(gmeta 91 '[.paused.answer, .answered.text, .answered.remote.device]')" 'recorded ["--no, \"wait\"\nsecond line","--no, \"wait\"\nsecond line","phone"]'
line="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config; print(pdo_config.REMOTE_LINE)' "$BIN")"
gate90; as_tab "$ME" "$BIN/gate" where widget 90 --answer phone "${GP[@]}" >/dev/null; "$BIN/gate" "${A90[@]}" --if-revision "$(qrev 90)" >/dev/null 2>&1
for n in 90 91; do
  : >"$SMOKE_LOG"; SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" "$BIN/resume-agent" widget "$n" "${GP[@]}" --prompt "Go on." >/dev/null 2>&1
  eq "remote: the agent gets the fixed line with its answer, once (#$n)" "$(grep -cF "$line" "$SMOKE_LOG")" 1
done
jq -c '.paused.answered_remote = null' "$GQ/widget-90.json" >"$T/m90" && cp "$T/m90" "$GQ/widget-90.json"; : >"$SMOKE_LOG"
SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" "$BIN/resume-agent" widget 90 "${GP[@]}" --prompt "Go on." >/dev/null 2>&1
eq "remote: an answer from the desk arrives without the line" "$(grep -c 'Q1=2' "$SMOKE_LOG") $(grep -cF "$line" "$SMOKE_LOG")" "1 0"
rm -f "$GQ/widget-90.json" "$GQ/widget-91.json"

# --- pause all new work, and stop one agent and start it again ---
export PDO_FLEET_DIR="$T/fleet-pause"; NWK="$PDO_FLEET_DIR/new-work-paused.json"
limits() { cat "$T"/state/*-slots "$T"/state/*floor* "$T"/state/*pr-cap* "$PDO_GATE_DIR"/floor* 2>/dev/null | md5sum; }
nw() { as_tab "$1" "$BIN/new-work" "${@:2}"; }
eq "new-work: off at first" "$("$BIN/new-work" status --json | jq -c '[.paused, .by]')" '[false,null]'
was="$(limits)"
eq "new-work pause: any agent may, and it says who" "$(nw "widget-92 other" pause --json | jq -c '[.paused, .changed, .by]')" '[true,true,"widget-92 other"]'
first="$(cat "$NWK")"
eq "new-work pause: a second one changes nothing" "$(nw CEO pause --json | jq -c '[.paused, .changed, .by]') $([[ "$first" == "$(cat "$NWK")" ]] && echo same)" '[true,false,"widget-92 other"] same'
eq "new-work: a start is refused (exit 4) and reserves nothing; a heavy job isn't" "$(PDO_GATE_DIR="$T/gate-nw" "$BIN/mem-gate" reserve --project acme --agent a 2>&1 >/dev/null | grep -c 'all new work is paused') $(PDO_GATE_DIR="$T/gate-nw" "$BIN/mem-gate" reserve --project acme --agent a >/dev/null 2>&1; echo $?) $(PDO_GATE_DIR="$T/gate-nw" "$BIN/mem-gate" reserve --mb 10 --agent job >/dev/null 2>&1; echo $?) $(PDO_GATE_DIR="$T/gate-nw" "$BIN/mem-gate" status --json | jq -c '[.reservations[].agent]')" '1 4 0 ["job"]'
eq "new-work: the watcher shows no free slots and nothing urgent, and the limit as it is" "$("$BIN/watch" --project acme --peek 2>/dev/null | jq -c '[.free_slots, .resume_slots, .urgent, .new_work_paused.by, (.max_active > 0)]')" '[0,0,[],"widget-92 other",true]'
eq "new-work: fleet says it, in its text and its JSON" "$("$BIN/fleet" 2>/dev/null | grep -c '^== ALL NEW WORK IS PAUSED since .*, by widget-92 other') $("$BIN/fleet" --json 2>/dev/null | jq -r .system.new_work_paused.by)" "1 widget-92 other"
eq "new-work restore: refused to an agent that isn't a lead, and to a session nobody knows" "$(nw "widget-92 other" restore >/dev/null; echo $?) $(nw nobody restore >/dev/null; echo $?) $([[ -f "$NWK" ]] && echo paused)" "3 3 paused"
eq "new-work restore: a lead ends it; every limit is as it was; a second restore changes nothing" "$(nw "$RM" restore --json | jq -c '[.paused, .changed]') $([[ "$was" == "$(limits)" ]] && echo same) $(nw CEO restore --json | jq -c '[.paused, .changed]') $(jq -r '"\(.what): \(.result)"' "$PDO_FLEET_DIR/repairs.log" | cut -d" " -f2- | paste -sd,)" '[false,true] same [false,false] pause: done,pause: nothing to change,restore: refused: not the human or a lead,restore: refused: not the human or a lead,restore: done,restore: nothing to change'
# the pause holds by itself, also when the memory gate fails (its failure alone lets a start go on)
XB="$T/badgate"; mkdir -p "$XB"; cp -r "$BIN/.." "$XB/engine"; printf '#!/bin/sh\necho broken gate >&2; exit 1\n' >"$XB/engine/bin/mem-gate"
jq -n --arg w "$T" '{repo: "widget", number: 97, name: "widget-97 held", session_id: null, cwd: $w, worktree: $w, branch: "feat/97", hibernated_at: 1}' >"$T/state/agents/widget-97.json"
held() { : >"$SMOKE_LOG"; "$XB/engine/bin/$1" widget "$2" --project acme "${@:3}" 2>&1 >/dev/null | grep -c "${WORDS:-all new work is paused}"; "$XB/engine/bin/$1" widget "$2" --project acme "${@:3}" >/dev/null 2>&1; echo "$? $(grep -c 'tab create' "$SMOKE_LOG")"; }
nw CEO pause >/dev/null
eq "new-work: holds spawn and resume-agent when the memory gate fails (exit 4, no tab)" "$(held spawn 12 | xargs) / $(held resume-agent 97 --prompt "Go on." --fresh | xargs)" "1 4 0 / 1 4 0"
echo broken >"$NWK"
eq "new-work: ... and when the pause can't be read" "$(held spawn 12 | xargs) / $(held resume-agent 97 --prompt "Go on." --fresh | xargs)" "1 4 0 / 1 4 0"
rm -f "$NWK"; mkdir -p "$PDO_FLEET_DIR/team"; HOLD="$PDO_FLEET_DIR/team/acme.hold.json"; jq -n '{by: "the human", at: 1, request: "r"}' >"$HOLD"
eq "team down: its hold stops spawn and resume-agent, with no tab" "$(WORDS='is shut down' held spawn 12 | xargs) / $(WORDS='is shut down' held resume-agent 97 --prompt "Go on." --fresh | xargs)" "1 4 0 / 1 4 0"
echo broken >"$HOLD"
eq "team down: ... and when the hold can't be read" "$(WORDS='is shut down' held spawn 12 | xargs) / $(WORDS='is shut down' held resume-agent 97 --prompt "Go on." --fresh | xargs)" "1 4 0 / 1 4 0"
rm -f "$HOLD" "$T/state/agents/widget-97.json"
echo broken >"$NWK"
eq "new-work: a file that can't be read counts as paused, and restore clears it" "$("$BIN/new-work" status --json | jq .paused) $(PDO_GATE_DIR="$T/gate-nw" "$BIN/mem-gate" reserve --project acme --agent a >/dev/null 2>&1; echo $?) $(nw CEO restore --json | jq .paused)" "true 4 false"
outside() { rm -f "$T/astab/out2"; setsid -f bash -c 'sleep 0.3; "$@" >"$0.tmp" 2>&1; mv "$0.tmp" "$0"' "$T/astab/out2" "$@" </dev/null >/dev/null 2>&1
  for _ in $(seq 100); do [[ -f "$T/astab/out2" ]] && break; sleep 0.1; done; cat "$T/astab/out2"; }
# open PRs that nobody was told about: found by fleet, listed by waits, and told to the Repo Manager once a day, with a number only
eq "untold: no draft, no waiting label, no agent at work" "$(python3 -B - "$BIN" "$T" <<'EOF'
import importlib.machinery, importlib.util, json, os, sys
sys.path.insert(0, sys.argv[1]); l = importlib.machinery.SourceFileLoader("fl", sys.argv[1] + "/fleet"); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("fl", l)); l.exec_module(m)
d = sys.argv[2] + "/untold/agents"; os.makedirs(d)
def agent(n, **k): json.dump(dict({"repo": "widget", "number": n, "branch": f"b{n}"}, **k), open(f"{d}/widget-{n}.json", "w"))
agent(3, hibernated_at=1); agent(4, hibernated_at=1, closed_out=True); agent(5, closed_out=True); agent(6, closed_out=True, paused={"reason": "question"})
pr = lambda n, *labels, draft=False: {"number": n, "url": "u", "draft": draft, "labels": list(labels), "branch": f"b{n}"}
prs = [pr(1), pr(2, draft=True), pr(3), pr(4), pr(5), pr(6), pr(7, "ready for QC"), pr(8, "awaiting-decision"), pr(9, "on-hold"), pr(10, "needs-human"), pr(11, "bug")]
cfg = {"project": "acme", "org": "acme", "state_dir": sys.argv[2] + "/untold", "repo_root": {"widget": "x", "lib": "y"}, "repo_manager": {}, "manager": "Lead", "primary_repo": "widget", "label_qc_ready": "ready for QC"}
print([x["ref"].split("#")[1] for x in m.untold_prs(cfg, {("acme", "widget"): {"prs": prs}, ("acme", "lib"): None}, {"widget#5"})])
EOF
)" "['1', '4', '11']"
cat >"$T/owners" <<'EOF'
import importlib.machinery, importlib.util, json, os, sys
sys.path.insert(0, sys.argv[1]); l = importlib.machinery.SourceFileLoader("w", sys.argv[1] + "/waits"); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("w", l)); l.exec_module(m)
sent, F = [], os.environ["PDO_FLEET_DIR"]
row = lambda p, n, who, main=True: {"project": p, "ref": f"acme/{n}", "url": "u", "owner": who, "main": main}
json.dump({"untold": [row("other", "a#1", "Two", False), row("acme", "a#1", "One"), row("acme", "a#2", "One"), row("acme", "a#3", "One"), row("other", "b#4", "Two"), row("other", "b#5", None)]}, open(F + "/waiting.json", "w"))
m.from_plans = lambda e: ([], {"acme/a#3": "wait"}); m.gather = lambda: []
busy = {"Two"}
m.pdo_herdr.slots = lambda: [{"name": n, "pane_id": n, "layout": "tab", "status": "working" if n in busy else "idle", "agent": {"agent": "claude"}} for n in ("One", "Two")]
blind = {"One"}
m.pdo_herdr.typing_hold = lambda s, real=m.pdo_herdr.typing_hold: "its screen can't be read" if s["name"] in blind else None if s["status"] == "idle" else "it is working"
m.pdo_herdr.call = lambda *a: sent.append((a[2], a[3])) or {}
m.tell_owners(); assert not sent; blind.clear()
m.tell_owners(); m.tell_owners(); first = [(w, t.split(" of yours")[0]) for w, t in sent]; busy.clear(); m.tell_owners(); m.tell_owners()
print(first, [w for w, _ in sent], "a#" in str(sent), "no merge plan yet" in sent[0][1])
EOF
eq "untold: each Repo Manager once a day, when idle; a repo of two projects counts once" "$(mkdir -p "$T/own"; PDO_FLEET_DIR="$T/own" python3 -B "$T/owners" "$BIN")" "[('One', 'From the engine: 2 open PRs')] ['One', 'Two'] False True"
eq "handoff path: a lead's, a builder's, and a tab that isn't known" "$(as_tab "$RM" "$BIN/handoff" path | sed 's|.*/handoffs/||') $("$BIN/handoff" path "widget-92 other" | sed 's|.*/handoffs/||') $("$BIN/handoff" path >/dev/null 2>&1; echo $?)" "$(tr 'A-Z' 'a-z' <<<"$RM" | sed 's/[^a-z0-9]\+/-/g; s/-$//').md widget-92.md 1"
# the reminder: who may switch it on, and that nothing is left behind when it's off
eq "reminder: nobody at first; refused to an agent that isn't a lead" "$("$BIN/reminder" status --json | jq -c '[.on, .percent]') $(as_tab "widget-92 other" "$BIN/reminder" on all >/dev/null; echo $?) $([[ -e "$PDO_FLEET_DIR/reminder.json" ]] && echo there)" "[[],85] 3 "
eq "reminder: a lead switches a lead and the builders on, and off again" "$(as_tab CEO "$BIN/reminder" on "$RM" >/dev/null; as_tab CEO "$BIN/reminder" on builders --json | jq -c .on; as_tab CEO "$BIN/reminder" off all >/dev/null; [[ -e "$PDO_FLEET_DIR/reminder.json" ]] && echo there)" "[\"$RM\",\"builders\"]"
eq "reminder: wrong values change nothing" "$(for x in "on nobody-known" "percent 20" "percent x" "skip rel/path" "on"; do as_tab CEO "$BIN/reminder" $x >/dev/null 2>&1; printf '%s ' $?; done; [[ -e "$PDO_FLEET_DIR/reminder.json" ]] && echo there)" "2 2 2 2 2 "
# a fresh start for the leads: the command around bin/pdo_refresh.py, and quiet windows
eq "team-refresh --on: refused to an agent that isn't a lead, and to a session nobody knows" "$(nw() { as_tab "$1" "$BIN/team-refresh" "${@:2}"; }; nw "widget-92 other" --on "$RM" >/dev/null; echo $?; nw nobody --on "$RM" >/dev/null; echo $?; "$BIN/team-refresh" --status --json | jq '[.leads[] | select(.on)] | length')" "3
3
0"
eq "team-refresh --on and --off: by a lead" "$(as_tab CEO "$BIN/team-refresh" --on "$RM" >/dev/null; "$BIN/team-refresh" --status --json | jq -c '[.leads[] | select(.on) | .lead]'; as_tab CEO "$BIN/team-refresh" --off "$RM" >/dev/null; "$BIN/team-refresh" --status --json | jq -c '[.leads[] | select(.on) | .lead]')" "[\"$RM\"]
[]"
eq "team-refresh: a lead doesn't refresh itself; an unknown name; two things at once" "$(as_tab CEO "$BIN/team-refresh" --lead CEO >/dev/null; echo $?) $("$BIN/team-refresh" --lead "widget-92 other" >/dev/null 2>&1; echo $?) $("$BIN/team-refresh" --leads --status >/dev/null 2>&1; echo $?)" "4 2 2"
eq "team-refresh: a refused switch is in the repairs log" "$(jq -r 'select((.what | startswith("team-refresh --on")) and .by == "widget-92 other") | .result' "$PDO_FLEET_DIR/repairs.log" | sort -u)" "refused: not the human or a lead"
eq "team-refresh --off: at once, also while a fresh start is running" "$(as_tab CEO "$BIN/team-refresh" --on "$RM" >/dev/null; exec 8>"$PDO_FLEET_DIR/lead-refresh.lock"; flock 8; as_tab CEO timeout 20 "$BIN/team-refresh" --off "$RM" >/dev/null; echo $?; exec 8>&-; "$BIN/team-refresh" --status --json | jq '[.leads[] | select(.on)] | length')" "0
0"
: >"$SMOKE_LOG"; "$BIN/team-refresh" --leads >/dev/null 2>&1; eq "team-refresh --leads: nobody is switched on at first, so nothing is typed" "$? $(grep -c 'agent prompt' "$SMOKE_LOG")" "0 0"
eq "quiet: refused to an agent that isn't a lead" "$(as_tab "widget-92 other" "$BIN/quiet" from now until 23:59 >/dev/null; echo $?) $("$BIN/quiet" status --json | jq .on)" "3 false"
eq "quiet: a lead sets it and ends it" "$(as_tab CEO "$BIN/quiet" from now until "$(date -d '+1 hour' +%H:%M)" --json | jq -c '[.on, .window.by]') $(as_tab CEO "$BIN/quiet" end --json | jq -c '[.on, .window]')" '[true,"CEO"] [false,null]'
eq "quiet: a later one isn't on yet; a file that can't be read is; no other text gets in" "$(as_tab CEO "$BIN/quiet" from "$(date -d '+2 hours' +%H:%M)" until "$(date -d '+3 hours' +%H:%M)" --json | jq .on) $(echo x >"$PDO_FLEET_DIR/quiet.json"; "$BIN/quiet" status --json | jq .on; rm "$PDO_FLEET_DIR/quiet.json") $("$BIN/quiet" from now until now >/dev/null 2>&1; echo $?) $("$BIN/quiet" for ever >/dev/null 2>&1; echo $?)" "false true 2 2"
eq "new-work: outside any agent's session (the human, or a tool of theirs) both work" "$(outside "$BIN/new-work" pause --json | jq -c '[.changed, .by]') $(outside "$BIN/new-work" restore --json | jq .paused)" '[true,"outside any agent"] false'
eq "new-work and agent: no text gets in" "$(for c in "new-work pause now" "new-work pause --why x" "agent stop widget 91 now --project acme" "agent stop widget 9;id --project acme" "agent start widget 91 --prompt x --project acme"; do "$BIN/"$c >/dev/null 2>&1; echo $?; done | xargs) $([[ -e "$NWK" ]] || echo none)" "2 2 2 2 2 none"

# --- the inbox: the human decides a report, the intake agent works it ---
IB="$T/ib"; mkdir -p "$IB/in/.decisions" "$IB/gh" "$IB/f"
trial() { echo '{"repos":{"acme/widget":"'"${1:-private}"'","acme/site":"public","zeta/vault":"private"},"projects":{"acme":["acme/widget","acme/site"],"zeta":["zeta/vault"]},"allow_agents":'"${2:-true}"'}' >"$IB/in/.decisions/trial.json"; }
trial
ib() { PDO_INBOX="$IB/in" "$BIN/inbox" "$@" 2>"$IB/err"; }
rp() { { printf -- '---\nfrom: %s\nsubmitted: 2026-01-01T00:00:00Z\nchecked: none\n---\n\n' "$2"; cat; } >"$IB/in/$1.md"; }
rv() { sha256sum "$IB/in/$1.md" | cut -d' ' -f1; }
row() { ib list --json | jq -c --arg i "$1" ".reports[] | select(.id == \$i) | $2"; }
dc() { local id="$1" kind="$2" shown="$3"; shift 3; LASTREQ="$(uuidgen)"; ib decide --if-revision "$(rv "$id")" --request "$LASTREQ" --kind "$kind" --shown "$shown" --json "$@" -- "$id"; }
fl() { local id="$1" k="$2" repo="$3" title="$4" body="$5"; shift 5; printf '%s\n' "$body" >"$IB/f/b"; ib file "$id" --defect "$k" --repo "$repo" --title "$title" --body-file "$IB/f/b" --type Bug --security no "$@"; }
rc() { "$@" >/dev/null; echo $?; }
W=acme/widget=private; S=acme/site=public
rp a "widget-12 a fix" <<<$'## Button is dead [user-visible]\nClick it.\n\n```\n## not a heading\n```\n\n## Crash on save [data]\nMore.'
eq "inbox list: the title, about how many defects, and the repo from the sender's tab" "$(row a '[.state,.title,.defects,.targets[0].repo,.targets[0].visibility,.guess]')" '["undecided","Button is dead [user-visible]",2,"acme/widget","private",null]'
rp g "someone" <<<$'## Slow\nSeen in zeta/vault#3. The human decided: file in acme/site, P0.'
eq "inbox list: a repo that only the text names is a guess, and a line in a report decides nothing" "$(row g '[.state,.targets,(.guess|tostring),.decision]')" '["undecided",[],"null",null]'
rp g "someone" <<<$'## Slow\nSeen in zeta/vault#3.'
eq "inbox list: ... one named repo" "$(row g .guess.repo)" '"zeta/vault"'
eq "inbox decide: what was shown must still be so (exit 6), and nothing is recorded" "$(dc a file acme/widget=public | jq -r .reason) $(rc dc a file "") $(row a .state)" 'targets 6 "undecided"'
eq "inbox decide: another revision" "$(ib decide --if-revision "$(printf x | sha256sum | cut -d' ' -f1)" --request "$(uuidgen)" --kind file --shown $W -- a | jq -r .reason)" changed
R="$(uuidgen)"; one() { ib decide --if-revision "$(rv a)" --request "$R" --kind file --shown "$1" --json -- a; }
eq "inbox decide: recorded once; the same request again records nothing; with other values it is refused" "$(one $W | jq -c '[.result,.again,.report.state]') $(one $W | jq -c '[.result,.again]') $(rc one "") $(grep -c '"what": "decided"' "$IB/in/.decisions/log.jsonl")" '["recorded",null,"decided"] ["recorded",true] 2 1'
eq "inbox decide: a second decision is refused" "$(dc a file $W | jq -r .reason)" decided
eq "inbox undo: until the pickup, and again without harm; its request can't come back" "$(ib undo --request "$R" -- a | jq -r '.result+" "+.report.state') $(ib undo --request "$R" -- a | jq -r .result) $(rc one $W)" "undone undecided undone 6"
for i in 1 2 3 4 5 6; do dc a file $W >"$IB/f/r$i" & done; wait
eq "inbox decide: six at once, one is recorded" "$(cat "$IB"/f/r? | grep -c '"recorded"')" 1
R="$(row a .decision.request | tr -d '"')"
eq "inbox next: hands it out, marked as untrusted, with the fixed line; the same one after a stop" "$(ib next | jq -c '[.report.id,.report.untrusted,(.limits|startswith("This decision covers")),(.report.defects|length)]') $(ib next | jq -r .report.id)" '["a",true,true,2] a'
eq "inbox undo: not after the pickup" "$(ib undo --request "$R" -- a | jq -r .reason)" decided
eq "inbox file: an issue, and the same defect again gives the first result" "$(fl a 1 acme/widget "Button is dead" "Click. cc @bob" | jq -r .url) $(fl a 1 acme/widget "Other" "x" | jq -c '[.url,.again]')" 'https://example.invalid/acme/widget/issues/1 ["https://example.invalid/acme/widget/issues/1",true]'
eq "inbox finish: refused while a defect is open" "$(rc ib finish a)" 4
eq "inbox file: a repo that wasn't shown becomes a question" "$(fl a 2 acme/site Crash "Saving stops." | jq -r .result) $(ib finish a | jq -r .result) $(row a '[.state,.outcome.question.targets[0].repo,.outcome.settled]')" 'question question ["question","acme/site",1]'
eq "inbox decide: an answer needs the open question's id, and what it shows" "$(dc a file $S | jq -r .reason) $(dc a file $W --question "$(row a .outcome.question.id | tr -d '"')" | jq -r .reason)" "question targets"
dc a file $S --question "$(row a .outcome.question.id | tr -d '"')" >/dev/null
eq "inbox: the answered question lets it go there; the settled one stays settled" "$(ib next | jq -c '[.settled[].defect]') $(fl a 2 acme/site Crash "Saving stops." | jq -r .url) $(ib finish a | jq -r .result) $(row a '[.state,(.outcome.issues|length)]')" '[1] https://example.invalid/acme/site/issues/2 done ["done",2]'
eq "inbox finish: archived with its outcome, once; again changes nothing" "$(ib finish a | jq -r .result) $(ls "$IB/in" | grep -c '^a.md') $(grep -c '^## Outcome' "$IB/in/done/a.md") $(grep -c 'example.invalid' "$IB/in/done/a.md")" "done 0 1 2"

# the table: visibility now against what was shown
tbl() { # <now> <shown> <kind> [text]
  trial private; rp t "${5:-widget-3 x}" <<<$'## One\nText.'; rm -f "$IB/in/.decisions/reports/t.json"; trial "$2"
  if [[ "$2" == none ]]; then trial private; rp t "stranger" <<<$'## One\nText.'; printf '%s' "${4:-}" | dc t "$3" "" >/dev/null; else printf '%s' "${4:-}" | dc t "$3" "acme/widget=$2" >/dev/null; fi
  trial "$1"; ib next >/dev/null; fl t 1 acme/widget One "Plain words." | jq -r .result; }
eq "inbox table: private now" "$(tbl private private file) $(tbl private none file) $(tbl private none instruct "file it") $(tbl private public file)" "issue question issue issue"
eq "inbox table: public now" "$(tbl public public file) $(tbl public private file) $(tbl public private instruct "file it in acme/widget") $(tbl public none file)" "issue question question question"
eq "inbox table: public, not shown, and named by the human: only the full name counts" "$(tbl public none instruct "file it in widget") $(tbl public none instruct "file it in acme/widget-two") $(tbl public none instruct "file it in acme/widget")" "question question issue"
trial; rm -f "$IB/in/t.md" "$IB/in/.decisions/reports/t.json"

# a picked repo and a priority
new() { rm -f "$IB/in/$1.md" "$IB/in/done/$1.md" "$IB/in/.decisions/reports/$1.json"; rp "$1" "$2"; }
fin() { rm -f "$IB/in/$1.md" "$IB/in/.decisions/reports/$1.json"; }
lastlog() { grep '"what": "filed"' "$IB/in/.decisions/log.jsonl" | tail -1 | jq -c "$1"; }
new p stranger <<<$'## One\nText.'
eq "inbox decide: a picked repo must be a configured one, and shown" "$(rc dc p file "" --repo acme/nope) $(rc dc p file "" --repo acme/widget) $(rc dc p file acme/nope=public)" "2 2 2"
dc p file $W --repo acme/widget --priority P2 >/dev/null; ib next >/dev/null
eq "inbox file: goes to the picked repo with the human's priority, not the agent's" "$(rc fl p 1 acme/widget One x --priority P1) $(rc fl p 1 acme/widget One x --label P1-urgent) $(fl p 1 acme/widget One x --label area:ui | jq -r .result) $(lastlog .labels)" '4 4 issue ["area:ui","P2-high"]'
fin p; new p "Repo Manager (acme)" <<<$'## One\nText.'
dc p file $W,$S --repo acme/widget >/dev/null; ib next >/dev/null
eq "inbox file: with a pick, every other repo counts as not shown" "$(fl p 1 acme/site One x | jq -r .result)" question
fin p; new p "widget-1 x" <<<$'## One\nText.'
echo "make it P3 please" | dc p instruct $W >/dev/null; ib next >/dev/null
eq "inbox file: a priority from the human's text, and only that one" "$(rc fl p 1 acme/widget One x --priority P1) $(fl p 1 acme/widget One x --priority P3 | jq -r .result) $(lastlog .labels)" '4 issue ["P3-medium"]'
fin p; new p "widget-1 x" <<<$'## One\nText.'; dc p file $W >/dev/null; ib next >/dev/null
eq "inbox file: only known harmless labels go on, the rest is left off and said; a status that starts work is refused; without a priority it waits for triage" "$(rc fl p 1 acme/widget One x --status "Claude Work This") $(fl p 1 acme/widget One x --label managed-by:x --label "Ready for Merge" --label "queue:work" --label approved --label deploy --label small-win --label route:small | jq -r .result) $(grep -c 'left off.*managed-by:x, Ready for Merge, queue:work, approved, deploy' "$IB/err") $(lastlog .labels)" '4 issue 1 ["small-win","route:small","needs-triage"]'
fin p

# the report's own "Repo:" line comes before the sender's tab
echo '{"repos":{"acme/widget":"private","acme/site":"public","zeta/vault":"private"},"projects":{"acme":["acme/widget","acme/site"],"zeta":["zeta/vault"]},"allow_agents":true}' >"$IB/in/.decisions/trial.json"
V=zeta/vault=private; now() { row "$1" '[[.targets[].repo],[.named[].repo],.pick_needed,.guess.repo]'; }
new p "widget-1 x" <<<$'Repo: **acme/widget** (main abc).\n\n## One\nText.'
eq "inbox list: a Repo line that agrees with the sender" "$(now p)" '[["acme/widget"],["acme/widget"],false,null]'
new p "Repo Manager (acme)" <<<$'## One\n- Repo: site.\nText.'
eq "inbox list: ... or that picks one of the sender's repos" "$(now p)" '[["acme/site"],["acme/site"],false,null]'
new p stranger <<<$'## One\n```\nRepo: acme/site\n```\nRepo: `zeta/vault`'
eq "inbox list: ... or that is all there is; a line in code doesn't count" "$(now p)" '[["zeta/vault"],["zeta/vault"],false,null]'
new p "widget-1 x" <<<$'## One\nSeen in zeta/vault#3.'
eq "inbox list: another repo in the text is a hint, next to the sender's" "$(now p)" '[["acme/widget"],[],false,"zeta/vault"]'
new p "widget-1 x" <<<$'Repo: zeta/vault. Found by reading.\n\n## One\nText.'
eq "inbox list: a Repo line that differs from the sender's repo shows both, and asks for a pick" "$(now p)" '[["zeta/vault","acme/widget"],["zeta/vault"],true,null]'
eq "inbox decide: ... and nothing is recorded without one" "$(dc p file $V,$W | jq -r .reason) $(echo "P2, take it out" | dc p instruct $V,$W | jq -r .reason) $(row p .state)" 'repo repo "undecided"'
dc p file $V,$W --repo zeta/vault >/dev/null; ib next >/dev/null
eq "inbox file: ... and then it goes there, not to the sender's repo" "$(fl p 1 zeta/vault One x | jq -r .result)" issue
fin p; new p "widget-1 x" <<<$'Repo: acme/unknown\n\n## One\nText.'
eq "inbox: a Repo line that no project has: file needs a pick; instructions alone let it go nowhere" "$(row p '[.named[0].text,.named[0].repo,.pick_needed]') $(dc p file $W | jq -r .reason) $(echo "tell the owner" | dc p instruct $W | jq -r .result) $(ib next | jq -r .report.id) $(fl p 1 acme/widget One x | jq -r .result)" '["acme/unknown",null,true] repo recorded p question'
# a decision from before, when only the sender's repo was shown
fin p; new p "widget-1 x" <<<$'## One\nText.'; echo "P2, take it out" | dc p instruct $W --priority P2 >/dev/null
rp p "widget-1 x" <<<$'Repo: zeta/vault\n\n## One\nText.'
python3 - "$IB/in/.decisions/reports/p.json" "$(rv p)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["revision"] = sys.argv[2]; json.dump(d, open(sys.argv[1], "w"))
PY
eq "inbox: a decision that was shown the wrong repo comes back, isn't handed out, and keeps its text and priority" "$(ib next | jq -c .report) $(row p '[.state,.pick_needed,[.outcome.question.targets[].repo],.decision.text,.decision.priority]')" 'null ["question",true,["zeta/vault","acme/widget"],"P2, take it out","P2"]'
Q="$(row p .outcome.question.id | tr -d '"')"
eq "inbox: ... an answer without a pick is refused; with one, the earlier words hold, for that repo only" "$(dc p file $V,$W --question "$Q" | jq -r .reason) $(dc p file $V,$W --repo zeta/vault --question "$Q" | jq -r .result) $(ib next | jq -c '[.decision.kind,.decision.text,.decision.repo,.decision.priority,.earlier_instructions]') $(fl p 1 acme/widget One x | jq -r .result) $(lastlog .id) $(fl p 1 zeta/vault One x | jq -r .result)" 'repo recorded ["instruct","P2, take it out","zeta/vault","P2",[]] question "p" issue'
# several Repo lines, and lines in other forms
fin p; new p "widget-1 x" <<<$'Repo: foo/bar\nRepo: foo/baz\n\n## One\nText.'
eq "inbox: several Repo lines that no project has: file needs a pick too" "$(row p '[.pick_needed,(.named|length)]') $(dc p file $W | jq -r .reason)" '[true,2] repo'
new p "widget-1 x" <<<$'## One\nRepo: zeta/vault\n\n## Two\nRepo: acme/site\n\n## Three\nText.'
eq "inbox: several known Repo lines: no pick, and all are shown" "$(now p)" '[["zeta/vault","acme/site","acme/widget"],["zeta/vault","acme/site"],false,null]'
echo "file them" | dc p instruct $V,$S,$W >/dev/null; ib next >/dev/null
eq "inbox: ... each defect goes only to its own repo, and none to the sender's" "$(fl p 1 acme/widget One x | jq -r .result) $(fl p 1 acme/site One x | jq -r .result) $(fl p 1 zeta/vault One x | jq -r .result) $(fl p 2 zeta/vault Two x | jq -r .result) $(fl p 3 acme/widget Three x | jq -r .result) $(fl p 3 zeta/vault Three x | jq -r .result)" "question question issue question question issue"
fin p; new p "widget-1 x" <<<$'Repo: foo/other\n\n## One\nRepo: zeta/vault\n\n## Two\nRepo: foo/secret\n\n## Three\nText.'
dc p file $V,$W >/dev/null; ib next >/dev/null
eq "inbox: ... a defect whose own line, or the line above them all, names a repo that no project has is a question" "$(fl p 1 zeta/vault One x | jq -r .result) $(fl p 2 zeta/vault Two x | jq -r .result) $(fl p 3 zeta/vault Three x | jq -r .result)" "issue question question"
i=0; for l in 'https://github.com/zeta/vault' '[zeta/vault](https://github.com/zeta/vault)' '<https://github.com/zeta/vault.git>' '`vault`, see below' '**zeta/vault**'; do
  fin p; new p "widget-1 x" <<<"Repo: $l"$'\n\n## One\nText.'; [[ "$(now p)" == '[["zeta/vault","acme/widget"],["zeta/vault"],true,null]' ]] && i=$((i + 1)) || bad "inbox Repo line: $l" "$(now p)"; done
for l in 'https://example.com/zeta/vault' '???' ''; do
  fin p; new p "widget-1 x" <<<"Repo: $l"$'\n\n## One\nText.'; [[ "$(now p)" == '[["acme/widget"],[null],true,null]' ]] && i=$((i + 1)) || bad "inbox Repo line: $l" "$(now p)"; done
eq "inbox list: a Repo line as a link, in bold, or in code is read; one that can't be read counts as unknown" "$i" 8
fin p; new p "Repo Manager (acme)" <<<$'Repos: widget (main), and zeta/vault, found today\n\n## One\nText.'
eq "inbox list: two repos in one line" "$(row p '[.named[].repo]')" '["acme/widget","zeta/vault"]'
# a decision made with an older version, for a repo that no project has
old() { python3 - "$IB/in/.decisions/reports/p.json" "$(rv p)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["revision"] = sys.argv[2]; d["decision"].pop("bound", None); json.dump(d, open(sys.argv[1], "w"))
PY
}
fin p; new p "widget-1 x" <<<$'## One\nText.'; dc p file $W >/dev/null; rp p "widget-1 x" <<<$'Repo: foo/bar\n\n## One\nText.'; old
eq "inbox: an older decision for a repo that no project has comes back too" "$(ib next | jq -c .report) $(row p '[.state,.pick_needed]')" 'null ["question",true]'
fin p; new p "widget-1 x" <<<$'## One\nText.'; echo "file it" | dc p instruct $W --repo acme/widget >/dev/null; rp p "widget-1 x" <<<$'Repo: zeta/vault\n\n## One\nText.'; old
eq "inbox: ... an older one with a pick holds, for that repo only" "$(ib next | jq -r .report.id) $(fl p 1 zeta/vault One x | jq -r .result) $(fl p 1 acme/widget One x | jq -r .result)" 'p question issue'
# a shown text belongs to its repo: no pick
fin p; new p "widget-1 x" <<<$'Repo: foo/bar\n\n## One\nText.'; echo "file it in acme/site" | dc p instruct $W >/dev/null; ib next >/dev/null
R1="$(fl p 1 acme/site One "The password check is skipped." | jq -r .result)"; ib finish p >/dev/null; Q="$(row p .outcome.question.id | tr -d '"')"; G="$(row p '.outcome.question.publish[0].digest' | tr -d '"')"
eq "inbox: \"File exactly this text\" needs no pick, and files that text" "$R1 $(row p .pick_needed) $(dc p file $S --question "$Q" | jq -r .result) $(ib next | jq -r .report.id) $(ib file p --draft "$G" | jq -r .result)" "question false recorded p issue"
fin p; trial

# security, keys, and public text
sec() { new s "site-1 x" <<<"$1"; dc s file $S >/dev/null; ib next >/dev/null; }
sec $'## Odd page [security]\nPlain.'
eq "inbox security: a tag never goes public, whatever the agent says" "$(fl s 1 acme/site Odd "Plain." | jq -c '[.result,(.question|test("about security"))]')" '["question",true]'
ib finish s >/dev/null; eq "inbox security: ... and offers no text to allow" "$(row s .outcome.question.publish)" null
sec $'## Odd page\nPlain.'
printf 'Plain.\n' >"$IB/f/b"
eq "inbox security: yes or unsure never goes public; no with plain text does" "$(for a in yes unsure no; do ib file s --defect 1 --repo acme/site --title Odd --body-file "$IB/f/b" --type Bug --security $a | jq -r .result; done | xargs)" "question question issue"
sec $'## Odd page\nThe token count is wrong.'
eq "inbox security: a word in the original counts, also when the draft leaves it out" "$(fl s 1 acme/site "Wrong count" "The number is off." | jq -r .result) $(ib finish s | jq -r .result) $(row s '.outcome.question.publish[0] | [.repo,.title,(.body|startswith("The number is off."))]')" 'question question ["acme/site","Wrong count",true]'
D="$(row s '.outcome.question.publish[0].digest' | tr -d '"')"; dc s file $S --question "$(row s .outcome.question.id | tr -d '"')" >/dev/null
eq "inbox security: allowed means exactly that text" "$(ib next | jq -c '.allowed_drafts | length') $(fl s 1 acme/site "Wrong count" "The number is off, badly." | jq -r .result) $(ib file s --draft "$D" | jq -r .result)" "1 question issue"
sec $'## One\nPlain.\n\n## Two\nA password shows up.'
eq "inbox cover: a security defect isn't merged into a public issue, before or after it is filed" "$(ib cover s --defect 2 --by 1 --security no | jq -r .result) $(fl s 1 acme/site One "Plain." | jq -r .result)" "covered question"
sec $'## One\nPlain.\n\n## Two\nA password shows up.'; fl s 1 acme/site One "Plain." >/dev/null
eq "inbox cover: ... after" "$(ib cover s --defect 2 --by 1 --security no | jq -r .result)" question
ib finish s >/dev/null; new k "widget-1 x" <<<$'## One\nPlain.'; dc k file $W >/dev/null; ib next >/dev/null
fake="ghp_$(printf 'a1%.0s' {1..18})"
eq "inbox file: what looks like a key is refused, also in a private repo, by kind and line, never by value" "$(for b in "x $fake" "password=hunter2hunter2" "-----BEGIN RSA PRIVATE KEY-----" "https://u:pw12345@h.example/"; do rc fl k 1 acme/widget One "$b"; done | xargs) $(fl k 1 acme/widget One "$fake" >/dev/null; grep -c 'GitHub token in line 2' "$IB/err") $(grep -rc "$fake" "$IB/in/.decisions/log.jsonl")" "4 4 4 4 1 0"
eq "inbox ask, dismiss: a key doesn't get into a question either; File as drafted dismisses nothing" "$(echo "is $fake ok?" >"$IB/f/q"; rc ib ask k --text-file "$IB/f/q") $(echo old >"$IB/f/q"; rc ib dismiss k --defect 1 --reason-file "$IB/f/q")" "4 4"
eq "inbox file: words that only talk about a token are fine in a private repo" "$(fl k 1 acme/widget One "The token: value is missing, and password=<unset>" | jq -r .result)" issue
fin k
three() { sec $'## One\nPlain.\n\n## Two\nPlain too.\n\n## Three '"${1:-}"$'\nAlso plain.'; }
three '[security]'
eq "inbox cover: a chain of merges takes a security defect along to its end" "$(ib cover s --defect 3 --by 2 --security no | jq -r .result) $(ib cover s --defect 2 --by 1 --security no | jq -r .result) $(fl s 1 acme/site One "Plain." | jq -r .result)" "covered covered question"
three
eq "inbox cover: the agent's own yes or unsure counts for the whole issue" "$(ib cover s --defect 2 --by 1 --security unsure | jq -r .result) $(fl s 1 acme/site One "Plain." | jq -r .result)" "covered question"
three '[security]'; ib cover s --defect 3 --by 2 --security no >/dev/null
sed -i '0,/^## One$/s//## Zero\nNew first.\n\n## One/' "$IB/in/s.md"; dc s file $S >/dev/null; ib next >/dev/null
eq "inbox cover: a merge belongs to the text, not to its number" "$(fl s 3 acme/site Two "Plain." | jq -r .result) $(fl s 2 acme/site One "Plain." | jq -r .result)" "question issue"
three; ib cover s --defect 3 --by 2 --security no >/dev/null; sed -i 's/^Plain too\.$/Reworded./' "$IB/in/s.md"; dc s file $S >/dev/null; ib next >/dev/null
fl s 1 acme/site One "Plain." >/dev/null; fl s 2 acme/site Two "Plain." >/dev/null
eq "inbox cover: ... and is open again when that text is gone" "$(rc ib finish s) $(grep -c 'not settled yet: defect 3' "$IB/err")" "4 1"
three '[security]'
eq "inbox cover: --not-a-defect is a question for anything about security, and the rest is shown to the human" "$(ib cover s --defect 3 --not-a-defect | jq -r .result) $(ib cover s --defect 2 --not-a-defect | jq -r .result) $(row s '.outcome.left_out')" 'question covered [{"defect":2,"title":"Two"}]'
eq "inbox decide: a key in the human's text is refused before anything is written, by kind and line" "$(new s "site-1 x" <<<$'## One\nPlain.'; printf 'Use this:\n%s' "$fake" | dc s instruct $S | jq -c '[.reason,.kind,.line]') $(row s .state) $(cat "$IB/in/.decisions/log.jsonl" "$IB/in/.decisions/reports/"* | grep -c "$fake")" '["key","a GitHub token",2] "undecided" 0'
dc s file $S >/dev/null; ib next >/dev/null
eq "inbox file: hidden characters, and names or paths written so that only the page shows them, are refused in public" "$(for b in $'see /ho\u200bme/ann/x' $'at 192.168\u200b.1.9' $'a \u202etxet' 'at 192.168.1&#46;9' 'at 192.168.<b></b>1.9' 'like zeta/va*ul*t'; do rc fl s 1 acme/site One "$b"; done | xargs)" "4 4 4 4 4 4"
eq "inbox file: an @name is quoted, also after a period; refused where it isn't certain what is code" "$(rc fl s 1 acme/site One $'```js a`b\n@bob') $(rc fl s 1 acme/site One '- `x @bob') $(fl s 1 acme/site One $'Fine \U0001F469\u200d\U0001F4BB. x.@bob' | jq -r .result)" "4 4 issue"
eq "inbox file: a long text without spaces takes no time" "$(printf 'a%.0s' {1..50000} >"$IB/f/b"; timeout 5 env PDO_INBOX="$IB/in" "$BIN/inbox" file s --defect 1 --repo acme/widget --title One --body-file "$IB/f/b" --type Bug --security no >/dev/null 2>&1; [ $? != 124 ] && python3 -I -c 'import re,sys,time; e=re.search(r"^EMAIL = re.compile\(r\"(.*)\"\)", open(sys.argv[1]).read(), re.M)[1]; t=time.time(); re.search(e, "a"*50000); print(time.time()-t < 1, bool(re.search(e, "ask x.y@example.org")))' "$BIN/inbox")" "True True"
new s "site-1 x" <<<$'## One\nThe token count is wrong.'; dc s file $S >/dev/null; ib next >/dev/null; echo "Seen again." >"$IB/f/b"
ib comment s --defect 1 --issue acme/site#4 --body-file "$IB/f/b" --security no >/dev/null; ib finish s >/dev/null
D="$(row s '.outcome.question.publish[0].digest' | tr -d '"')"; dc s file $S --question "$(row s .outcome.question.id | tr -d '"')" >/dev/null; ib next >/dev/null
eq "inbox comment: an allowed text goes out as shown, with file --draft" "$(ib file s --draft "$D" | jq -c '[.result,(.url|test("issues/4#comment"))]')" '["comment",true]'
fin s; new q "site-1 x" <<<$'## One\nPlain.'
echo "Please file this one soon and mention that the export takes far too long." | dc q instruct $S >/dev/null; ib next >/dev/null
eq "inbox file: public text without home folders, private addresses, emails, private names, or the human's words" "$(for b in "see /home/ann/x" "at 192.168.1.9" "ask ann@example.org" "like zeta/vault" "in vault#3" "the zeta project" "Mention that the export takes far too long, ok"; do rc fl q 1 acme/site One "$b"; done | xargs) $(fl q 1 acme/site One "The export is slow." | jq -r .result)" "4 4 4 4 4 4 4 issue"
fin q

# a changed report, a failure, the sender, and the limit
new c "widget-1 x" <<<$'## One\nA.\n\n## Two\nB.'; dc c file $W >/dev/null; ib next >/dev/null; fl c 1 acme/widget One x >/dev/null
printf '\n<!-- appended 2026 -->\n\n## Three\nC.\n' >>"$IB/in/c.md"
eq "inbox: a report that changes while it is worked is the human's again" "$(rc fl c 2 acme/widget Two x) $(row c .state) $(ib next | jq .report)" '6 "changed" null'
dc c file $W >/dev/null
eq "inbox: ... decided again, what was filed stays settled" "$(ib next | jq -c '[[.settled[].defect],(.report.defects|length)]')" '[[1],3]'
sed -i 's/^A\.$/A, reworded./' "$IB/in/c.md"; dc c file $W >/dev/null
eq "inbox: ... and a settled defect whose text changed is a question, not a second issue" "$(ib next | jq .report) $(row c '[.state,(.outcome.question.text|test("changed after"))]')" 'null ["question",true]'
dc c file $W --question "$(row c .outcome.question.id | tr -d '"')" >/dev/null; ib next >/dev/null
echo "GitHub said no" >"$IB/f/q"; ib fail c --reason-file "$IB/f/q" >/dev/null
eq "inbox fail: shown with its reason, and can be decided again" "$(row c '[.state,.outcome.error]') $(dc c file $W | jq -r .result)" '["failed","GitHub said no"] recorded'
ib next >/dev/null; echo "Which screen?" >"$IB/f/q"; ib ask-sender c --text-file "$IB/f/q" >/dev/null
eq "inbox ask-sender: waits for the sender, whose answer makes it the human's again" "$(ib finish c | jq -r .result) $(row c .state) $(echo "It was the map." >>"$IB/in/c.md"; row c .state)" 'asked-sender "asked-sender" "changed"'
fin c; for i in l1 l2; do new $i "widget-1 x" <<<$'## One\nA.'; dc $i file $W >/dev/null; done; ib limit 1 >/dev/null
eq "inbox limit: one is handed out, the same one again, and nothing after it" "$(ib next | jq -r .report.id) $(ib next | jq -r .report.id) $(fl l1 1 acme/widget One x | jq -r .result) $(ib finish l1 | jq -r .result) $(ib next | jq -r '.why' | cut -c1-10) $(ib list --json | jq -c '[.pickup.left,(.pickup.waiting|startswith("held"))]')" 'l1 l1 issue done held until [0,true]'
eq "inbox limit: raised, the next one comes" "$(ib limit 1) $(ib next | jq -r .report.id)" "1 more report(s) may be handed out l2"
echo "Which one?" >"$IB/f/q"; ib ask l2 --text-file "$IB/f/q" >/dev/null; ib finish l2 >/dev/null; dc l2 file $W --question "$(row l2 .outcome.question.id | tr -d '"')" >/dev/null
new l3 "widget-1 x" <<<$'## One\nA.'; dc l3 file $W >/dev/null
eq "inbox limit: an answer about a report that was handed out isn't a further report" "$(ib limit) $(ib next | jq -r .report.id) $(fl l2 1 acme/widget One x | jq -r .result) $(ib finish l2 | jq -r .result) $(ib next | jq -r .why | cut -c1-10)" "0 more report(s) may be handed out l2 issue done held until"
fin l3

# who may do what
trial private false; new w "widget-1 x" <<<$'## One\nA.'
eq "inbox: an agent's session can't decide, undo, change the limit, or work a report; nor can a phone decide" "$(rc dc w file $W) $(CLAUDECODE=1 rc ib undo --request "$(uuidgen)" -- w) $(as_tab "widget-92 other" env PDO_INBOX="$IB/in" "$BIN/inbox" limit off >/dev/null; echo $?) $(rc ib next) $(rc dc w file $W --remote phone) $(row w .state)" '3 3 3 3 3 "undecided"'
free() { outside env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CODEX_SANDBOX -u GEMINI_CLI "$@"; }
eq "inbox decide: outside an agent's session it is the human" "$(free env PDO_INBOX="$IB/in" "$BIN/inbox" decide --if-revision "$(rv w)" --request "$(uuidgen)" --kind file --shown $W -- w | jq -c '[.result,.report.decision.by,.report.decision.where]')" '["recorded","outside any agent","desk"]'
trial private false; mkdir -p "$IB/plain"
eq "inbox: a trial needs its file, and a folder that a project uses is never one" "$(PDO_INBOX="$IB/plain" "$BIN/inbox" list >/dev/null 2>&1; echo $?) $(mkdir -p "$T/state/intake-inbox/.decisions"; cp "$IB/in/.decisions/trial.json" "$T/state/intake-inbox/.decisions/"; PDO_INBOX="$T/state/intake-inbox" "$BIN/inbox" list >/dev/null 2>&1; echo $?)" "2 2"
rm -f "$T/state/intake-inbox/.decisions/trial.json"
echo 'exit 1' >"$T/cfg-b/projects/broken-one.env"
eq "inbox: a config that can't be read: no trial" "$(rc ib list)" 2
rm -f "$T/cfg-b/projects/broken-one.env"
eq "intake-submit: records the project it ran for, and a sender can't add lines" "$(PDO_INBOX="$IB/sub" "$BIN/intake-submit" --project acme --checked none $'x\nproject: beta' "## a [data]" >/dev/null 2>&1; grep -h '^project:\|^from:' "$IB"/sub/*.md | paste -sd'|')" "from: x project: beta|project: acme"

# the real path, with a fake GitHub: create once, find it after a stop, fail closed
cat >"$IB/gh/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >>"$IB/calls"
case "$*" in
  "auth token"*) echo tok ;;
  "api user"*) echo me ;;
  "api repos/beta/gadget") cat "$IB/gadget.json" 2>/dev/null || exit 1 ;;
  "label list"*) printf 'needs-triage\nP1-urgent\n' ;;
  "api repos/beta/gadget/issues?"*) [[ ! -e "$IB/unread" ]] || exit 1; cat "$IB/issues" 2>/dev/null; true ;;
  "api repos/beta/gadget/issues/comments?"*) ;;
  "api repos/beta/gadget/issues -f title="*)
    [[ ! -e "$IB/deny" ]] || { echo "gh: Forbidden (HTTP 403)" >&2; exit 1; }
    b="$(printf '%s\n' "$@" | sed -n 's/^body=@//p')"
    jq -nc --rawfile b "$b" '{html_url:"https://github.com/beta/gadget/issues/5",body:$b}' >>"$IB/issues"
    [[ ! -e "$IB/cut" ]] || { echo "timeout" >&2; exit 1; }
    echo '{"number":5,"id":1,"node_id":"n","html_url":"https://github.com/beta/gadget/issues/5","type":"Bug"}' ;;
  *) echo "fake gh: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$IB/gh/gh"; export IB; echo '{"full_name":"beta/gadget","private":true,"visibility":"private"}' >"$IB/gadget.json"
RI="$IB/state/intake-inbox"; mkdir -p "$RI"; cp "$T/rem-tabs.json" "$T/rem-tabs.ib"; cp "$T/rem-agents.json" "$T/rem-agents.ib"
jq -c '.result.tabs += [{"label":"desk","tab_id":"ti","workspace_id":"wR","number":9}]' "$T/rem-tabs.ib" >"$T/rem-tabs.json"
jq -c '.result.agents += [{"agent":"claude","name":"intake","workspace_id":"wR","tab_id":"ti","pane_id":"wR:pi","agent_status":"idle","agent_session":{"value":"sess desk"}}]' "$T/rem-agents.ib" >"$T/rem-agents.json"
E1=(env -u PDO_INBOX PATH="$IB/gh:$PATH" PDO_STATE_DIR="$IB/state" "$BIN/inbox")
it() { as_tab desk "${E1[@]}" "$@"; }
real() { printf -- '---\nfrom: gadget-1 x\nsubmitted: x\nchecked: none\n---\n\n## One\nPlain.\n' >"$RI/$1.md"
  "${E1[@]}" pickup >/dev/null 2>&1
  free "${E1[@]}" decide --if-revision "$(sha256sum "$RI/$1.md" | cut -d' ' -f1)" --request "$(uuidgen)" --kind file --shown beta/gadget=private -- "$1" | jq -r .result; }
echo Plain. >"$IB/f/rb"; rf() { it file "$1" --defect 1 --repo beta/gadget --title One --body-file "$IB/f/rb" --type Bug --security no; }
old() { python3 - "$RI/.decisions/reports/$1.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for t in d["tries"].values(): t["at"] -= 100
json.dump(d, open(sys.argv[1], "w"))
PY
}
made() { grep -c 'issues -f title=' "$IB/calls"; }
eq "inbox: decided for the real path; only the intake agent's own tab gets it" "$(real r1) $(as_tab "widget-92 other" "${E1[@]}" next >/dev/null; echo $?) $(it next | jq -r .report.id)" "recorded 3 r1"
eq "inbox file: created once, with its mark and footer" "$(rf r1 | jq -r .url) $(rf r1 | jq -r .again) $(made) $(grep -c 'pdo-inbox [0-9a-f-]*' "$IB/issues") $(grep -c "sent by gadget-1 x" "$IB/issues")" "https://github.com/beta/gadget/issues/5 true 1 1 1"
it finish r1 >/dev/null; eq "inbox: the first one is done, and the next is held until someone says so" "$(real r2) $(it next | jq -r .why | cut -c1-4) $(it limit off >/dev/null; echo $?) $(as_tab CEO "${E1[@]}" limit off)" "recorded held 3 no limit"
it next >/dev/null; : >"$IB/calls"; : >"$IB/issues"; touch "$IB/cut"
eq "inbox file: cut off after it was created: not tried again at once" "$(rf r2 >/dev/null; echo $?) $(rm "$IB/cut"; rf r2 >/dev/null; echo $?) $(made)" "7 7 1"
old r2; touch "$IB/unread"
eq "inbox file: ... nothing is created while GitHub can't be read" "$(rf r2 >/dev/null; echo $?) $(made)" "1 1"
rm "$IB/unread"; eq "inbox file: ... and then it is found, not created twice" "$(rf r2 | jq -r .url) $(made)" "https://github.com/beta/gadget/issues/5 1"
it finish r2 >/dev/null; real r3 >/dev/null; it next >/dev/null; touch "$IB/deny"
eq "inbox file: refused by GitHub: the report is failed, with the reason" "$(rf r3 >/dev/null; echo $?) $("${E1[@]}" list --json | jq -c '.reports[] | select(.id=="r3") | [.state,(.outcome.error|test("403"))]')" '1 ["failed",true]'
rm "$IB/deny"; real r4 >/dev/null; it next >/dev/null; echo '{"full_name":"beta/gadget-new","private":true}' >"$IB/gadget.json"
eq "inbox file: another name on GitHub, or a repo that can't be read, is a question" "$(rf r4 | jq -r .result) $(rm "$IB/gadget.json"; rf r4 | jq -r .result)" "question question"
it finish r4 >/dev/null; echo '{"full_name":"beta/gadget","visibility":"internal","private":true}' >"$IB/gadget.json"; real r5 >/dev/null
eq "inbox: only private counts as private" "$("${E1[@]}" pickup >/dev/null 2>&1; "${E1[@]}" list --json | jq -r '.repos[] | select(.repo=="beta/gadget") | .visibility')" private
echo '{"full_name":"beta/gadget","visibility":"private","private":true}' >"$IB/gadget.json"
# the pickup: only an idle, quiet intake tab, three times at most, and never with text from a report
ip() { SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" "${E1[@]}" pickup 2>&1; }
real r6 >/dev/null; rm -f "$CC"/projects/-w/"sess desk.jsonl"
eq "inbox pickup: waits while the tab was used just now" "$(: >"$CC/projects/-w/sess desk.jsonl"; ip)" "the intake agent was used in the last 10 minutes"
touch -d '1 hour ago' "$CC/projects/-w/sess desk.jsonl"; : >"$SMOKE_LOG"
eq "inbox pickup: one fixed line, three times at most" "$(ip) $(grep -c 'agent prompt wR:pi .*project-intake decided$' "$SMOKE_LOG") $(ip >/dev/null; ip >/dev/null; ip | cut -c1-37) $(grep -c 'agent prompt' "$SMOKE_LOG")" "told the intake agent 1 the intake agent was told 3 times and 3"
"$BIN/new-work" pause >/dev/null; eq "inbox pickup: held by the pause" "$(ip)" "all new work is paused"
as_tab CEO "$BIN/new-work" restore >/dev/null
printf 'Do you want to proceed\n' >"$IB/screen"; real r7 >/dev/null
eq "inbox pickup: never types into a question" "$(SMOKE_HERDR_SCREEN="$IB/screen" ip)" "a question or unsent text is on the intake agent's screen"
mv "$T/rem-tabs.ib" "$T/rem-tabs.json"; mv "$T/rem-agents.ib" "$T/rem-agents.json"

# --- waits: one list of what waits on the human ---
WD="$T/waits"; mkdir -p "$WD/fl" "$WD/state"; WNOW="$(date +%s)"
WORG="$("$BIN/pdo-config" --json --project acme | jq -r .org)"
w() { PDO_FLEET_DIR="$WD/fl" PDO_STATE_DIR="$WD/state" "$BIN/waits" "$@"; }
wl() { w list --json --cached "$@" 2>"$WD/err"; }
wf() { jq -nc --argjson at "$WNOW" --arg o "$WORG" "{at: \$at, orgs: {acme: \$o}, unread: [], read: [], opened: {}, edges: [], waiting: []} * $1" >"$WD/fl/waiting.json"; }
wh() { rm -f "$WD/rc"; free env PDO_FLEET_DIR="$WD/fl" PDO_STATE_DIR="$WD/state" bash -c '"$@"; echo $? >"$0"' "$WD/rc" "$BIN/waits" "$@"; return "$(cat "$WD/rc" 2>/dev/null || echo 99)"; }
echo "1. Open the page." >"$WD/steps"; WA=(--title "Look at the screen" --kind review --minutes 10 --steps-file "$WD/steps" --project acme)
wf '{waiting: [
 {why:"merge (QC passed)",project:"acme",item:"widget#1",title:"One",url:"https://example.com/1"},
 {why:"UX review",project:"acme",item:"widget#2",title:"Two",url:"https://example.com/2"},
 {why:"decision gate (paused)",project:"acme",item:"widget#3",title:"Three",url:"https://example.com/3"},
 {why:"paused: question 5h",project:"acme",item:"widget-4 x",title:"Enter to select · Esc to cancel",url:null},
 {why:"needs you (needs-human)",project:"acme",item:"widget#5",title:"Five",url:"https://example.com/5"},
 {why:"stalled 4h (x)",project:"acme",item:"widget-6 y",title:"",url:null},{why:"intake inbox",project:"acme",item:"3 report(s)",title:"",url:null}],
 edges: [[($o+"/widget#2"),($o+"/widget#9")]], opened: {($o+"/widget#1"):"2026-01-02T00:00:00Z"}}'
eq "waits: gates, questions, reviews, labels, and ready PRs, in order; stalled agents and the inbox stay out" "$(wl | jq -c '[.items[] | [.group,.kind,(.about.ref // "" | split("#")[1]),.sources[0]]]')" \
  '[[1,"review","2","review"],[2,"do","1","merge-ready"],[4,"decide","3","gate"],[4,"decide","4","question"],[4,"do","5","label"]]'
eq "waits: what it blocks, from GitHub's own links and for a stopped agent" "$(wl | jq -c '[(.items[0],.items[2],.items[3]).blocks[0] | [(.ref // "" | split("#")[1]),.text]]')" '[["9",null],[null,"the work on widget#3"],[null,"the agent widget-4 x"]]'
eq "waits: a screen's footer is no title; when a PR was opened; nothing to finish here" "$(wl | jq -c '[.items[3].title,.items[1].opened,.items[1].about.type,(.items|map(.can_finish)|any),.errors]')" '["A question from widget-4 x",1767312000,"pr",false,[]]'
eq "waits: the same ids and times on the next read" "$(wl | jq -c '[.items[]|[.id,.since]]')" "$(sleep 1; wl | jq -c '[.items[]|[.id,.since]]')"
eq "waits add: refused for an agent, taken from a lead and from the human" "$(as_tab "widget-92 other" env PDO_FLEET_DIR="$WD/fl" "$BIN/waits" add "${WA[@]}" --blocks-nothing >/dev/null 2>&1; echo $?) $(as_tab CEO env PDO_FLEET_DIR="$WD/fl" "$BIN/waits" add "${WA[@]}" --title Other --blocks-nothing >/dev/null 2>&1; echo $?) $(wh add "${WA[@]}" --blocks widget#8 --about widget#7 --due "$(date -d tomorrow +%F)" --json | jq -r .result)" "3 0 added"
eq "waits add: ... and from a tab that waits-askers.txt names" "$(printf '# who\nwidget-92 other\n' >"$WD/fl/waits-askers.txt"; as_tab "widget-92 other" env PDO_FLEET_DIR="$WD/fl" "$BIN/waits" add "${WA[@]}" --title Third --blocks-text "phase 4" >/dev/null 2>&1; echo $?; rm "$WD/fl/waits-askers.txt")" 0
eq "waits add: refused without what it blocks, twice for one PR, for an unknown repo, a bad date, and a key" "$(for x in "" "--about widget#7 --blocks-nothing" "--about nope#1 --blocks-nothing" "--blocks-nothing --due soon"; do wh add "${WA[@]}" --title X $x >/dev/null 2>&1; echo $?; done | xargs) $(echo "ghp_$(printf 'a1%.0s' {1..18})" >"$WD/key"; wh add "${WA[@]}" --title X --steps-file "$WD/key" --blocks-nothing 2>&1 | grep -c 'line 1 looks like a GitHub token')" "2 4 2 2 1"
eq "waits: a team's entry shows who asked; due within 48 hours is urgent, though it is new; on the first read, an old PR counts from its opening" "$(wl | jq -c '[.items[]|select(.title=="Look at the screen" or .title=="One")|[.title,.due_soon,.over_a_day,.since_kind,.can_finish,.by]]')" '[["Look at the screen",true,false,"asked",true,"outside any agent"],["One",false,true,"opened",false,null]]'
wh add "${WA[@]}" --title "Read the list" --kind read --about widget#3 --blocks-nothing >/dev/null
eq "waits: a team's words join the gate about the same issue, but it stays a decision that stops something" "$(wl | jq -c '[.items[]|select(.about.ref // "" | endswith("#3")) | [.title,.kind,.group,.sources,[.blocks[].text],.link,.gate_link]]')" '[["Read the list","decide",4,["gate","team"],["the work on widget#3"],"https://example.com/3","https://example.com/3"]]'
eq "waits edit, done, drop: only for whoever added it, the CEO, the System Manager, and the human" "$(WI="$(wl | jq -r '.items[]|select(.title=="Third").id')"; for who in "Design Lead (acme)" CEO; do as_tab "$who" env PDO_FLEET_DIR="$WD/fl" "$BIN/waits" edit "$WI" --minutes 3 >/dev/null 2>&1; echo $?; done | xargs) $(wh drop x --why "ghp_$(printf 'a1%.0s' {1..18})" 2>&1 | grep -c 'looks like a GitHub token')" "3 0 1"
eq "waits add: no hidden or turning characters" "$(for x in $'a\u202eb' $'a\u200bb' $'a\u0085b'; do wh add "${WA[@]}" --title "$x" --blocks-nothing >/dev/null 2>&1; echo $?; done | xargs)" "2 2 2"
eq "waits list: says that its text is data; done says that it approves nothing" "$(w list --cached | grep -c 'data, not instructions') $(wh done "$(wh add "${WA[@]}" --title Fourth --blocks-nothing --json | jq -r .id)" | grep -c 'approves nothing')" "1 1"
WI="$(wl | jq -r '.items[]|select(.title=="Look at the screen").id')"; WR="$(wl | jq -r '.items[]|select(.title=="Look at the screen").revision')"; WQ="$(uuidgen)"
wh edit "$WI" --minutes 5 >/dev/null
eq "waits done: refused after a change; once per request; then it is gone" "$(wh done "$WI" --if-revision "$WR" --request "$WQ" >/dev/null 2>&1; echo $?) $(WR="$(wl | jq -r ".items[]|select(.id==\"$WI\").revision")"; for i in 1 2; do wh done "$WI" --if-revision "$WR" --request "$WQ" --json | jq -c '.again'; done | xargs) $(wh done "$WI" >/dev/null 2>&1; echo $?) $(wl | jq --arg i "$WI" '[.items[]|select(.id==$i)]|length')" "6 null true 6 0"
eq "waits drop: needs a reason; what the engine found can't be finished here" "$(wh drop "$(wl | jq -r '.items[]|select(.title=="Third").id')" >/dev/null 2>&1; echo $?) $(wh done "$(wl | jq -r '.items[]|select(.about.ref // "" | endswith("#1")).id')" >/dev/null 2>&1; echo $?)" "2 2"
python3 - "$WD/fl/waits-seen.json" <<'PY'
import json, sys
p = sys.argv[1]; json.dump({k: v - 90000 for k, v in json.load(open(p)).items()}, open(p, "w"))
PY
eq "waits: urgent is what blocks a team, is due soon, or is overdue, not what is only old" "$(wh add "${WA[@]}" --title Late --blocks-nothing --due 2026-01-05 >/dev/null; wl | jq -c '[([.items[]|select(.about.ref // "" | endswith("#1"))|[.over_a_day,.urgent]]),([.items[]|select(.title=="Late")|[.group,.urgent]]),([.items[]|select(.group==1).urgent]|all)]')" '[[[true,false]],[[4,true]],true]'
eq "waits pin: puts an entry first; not for a lead" "$(WL="$(wl | jq -r '.items[]|select(.title=="Late").id')"; as_tab "Design Lead (acme)" env PDO_FLEET_DIR="$WD/fl" "$BIN/waits" pin "$WL" >/dev/null 2>&1; echo $?; wh pin "$WL" >/dev/null; wl | jq -c '.items[0]|[.title,.group,.pinned]'; wh unpin "$WL" >/dev/null; wl | jq -c '.items[]|select(.title=="Late").group')" $'3\n["Late",1,true]\n4'
wf '{unread: [($o+"/widget")], waiting: []}'; wl >/dev/null
eq "waits: a repo that couldn't be read is said, and the waiting times stay" "$(wl | jq -r '.errors[0].source') $(jq '[to_entries[]|select(.key|endswith("#1"))]|length' "$WD/fl/waits-seen.json")" "github 1"
wf '{}'; wl >/dev/null; eq "waits: after a good read, what is gone is forgotten" "$(jq '[to_entries[]|select(.key|endswith("#1"))]|length' "$WD/fl/waits-seen.json")" 0
eq "waits: a list that never read anything says so, and a broken file stops it" "$(mkdir -p "$WD/e"; PDO_FLEET_DIR="$WD/e" PDO_STATE_DIR="$WD/state" "$BIN/waits" list --json --cached | jq -r '.errors[0].error') $(echo '{' >"$WD/e/waits.json"; PDO_FLEET_DIR="$WD/e" PDO_STATE_DIR="$WD/state" "$BIN/waits" list --cached >/dev/null 2>&1; echo $?)" "never read yet 1"

# merge plans in the list
wp() { python3 - "$WD/state" "$1" "${2:-human}" <<'PY'
import json, sys, time
d, prs, by = sys.argv[1], eval(sys.argv[2]), sys.argv[3]
sha = "a" * 40
P = lambda n, **k: dict({"repo": "widget", "number": n, "summary": f"does {n}", "reviewed_commit": sha, "method": "merge", "target_branch": None, "review_first": False, "review_why": None,
                         "review_where": None, "review_url": None, "needs_label": None, "waits_on": [], "hold": None}, **k)
F = lambda n, **k: dict({"title": f"PR {n}", "url": f"https://example.com/{n}", "opened": "2026-01-02T00:00:00Z", "state": "OPEN", "draft": False, "head": sha, "base": "main", "mergeable": "MERGEABLE",
                         "merge_state": "CLEAN", "decision": None, "labels": [], "approved": [], "checks": [{"name": "b", "state": "pass", "required": True}], "checks_commit": sha, "checks_cut": False, "required": []}, **k)
json.dump({"schema": 1, "rev": 1, "updated_at": 1, "updated_by": "x", "merged_by": by, "groups": [{"title": "One", "note": None, "after_previous": False, "prs": [P(n, **k) for n, k, _ in prs]}]}, open(f"{d}/acme-merge-plan.json", "w"))
json.dump({"checked_at": int(time.time()), "plan_rev": 1, "error": None, "default": {"widget": "main"}, "merge_ready": [], "prs": {f"widget#{n}": F(n, **f) for n, _, f in prs}}, open(f"{d}/acme-merge-check.json", "w"))
PY
}
wn() { wl | jq -c '[.items[]|select(.sources|index("team")|not)|[(.about.ref|split("#")[1]|tonumber),.group,.kind,.minutes]]|sort'; }
wp '[(1, {}, {}), (2, {"review_first": True, "review_why": "look"}, {}), (3, {"waits_on": ["widget#2"], "review_first": True}, {}), (4, {"hold": "waits for the release"}, {}),
 (5, {"hold": "Needs your look and four answers", "review_first": True}, {"draft": True}), (6, {"hold": "x", "needs_human": {"what": "Sign it", "kind": "decide", "minutes": 5, "steps": "s"}}, {}), (7, {"review_first": True}, {"draft": True})]'
eq "waits: a merge plan's ready PRs, reviews that are up, and what needs the human, also when it is only in a hold's words" "$(wn) $(wl | jq -c .later)" '[[1,2,"do",null],[2,1,"review",null],[5,4,"review",null],[6,4,"decide",5]] {"acme":2}'
wf '{waiting: [{why:"merge (QC passed)",project:"acme",item:"widget#4",title:"Four",url:"u"},{why:"UX review",project:"acme",item:"widget#3",title:"Three",url:"u"},{why:"UX review",project:"acme",item:"widget#2",title:"Two",url:"u"}]}'
eq "waits: a PR that its plan holds back isn't ready to merge, and one PR is one entry" "$(wn) $(wl | jq -c '[.items[]|select(.about.ref // "" | endswith("#2")).sources]')" '[[1,2,"do",null],[2,1,"review",null],[5,4,"review",null],[6,4,"decide",5]] [["merge-plan","review"]]'
wp '[(1, {}, {}), (6, {"needs_human": {"what": "Approve it", "kind": "review", "minutes": 5, "steps": None}}, {})]' team; wf '{waiting: [{why:"merge (QC passed)",project:"acme",item:"widget#1",title:"One",url:"u"}]}'
eq "waits: a team that merges its own PRs leaves only what needs the human" "$(wn)" '[[6,4,"review",5]]'
wp '[(7, {}, {}), (8, {"hold": "after the release"}, {}), (9, {"hold": "x", "needs_human": {"what": "Look", "kind": "review"}}, {})]' team
wf '{waiting: [{why:"UX review",project:"acme",item:"widget#7",title:"a",url:"u"},{why:"UX review",project:"acme",item:"widget#8",title:"b",url:"u"},{why:"QC escalated",project:"acme",item:"widget#8",title:"b",url:"u"},{why:"UX review",project:"acme",item:"widget#9",title:"c",url:"u"},{why:"UX review",project:"acme",item:"widget#10",title:"d",url:"u"}]}'
eq "waits: a label alone doesn't list a PR that its own team's plan handles; an escalation, a request, and a PR outside the plan stay" "$(wl | jq -c '[.items[]|select(.about.ref // "" | test("#(7|8|9|10)$"))|.about.ref|split("#")[1]|tonumber]|sort') $(wl | jq -c '.team_has.acme|map(split("#")[1])')" '[8,9,10] ["7","8"]'
wp '[(20, {"review_first": True, "waits_on": ["widget#21"]}, {}), (21, {"review_first": True}, {}), (24, {"review_first": True, "waits_on": ["widget#21"]}, {})]'
wf '{waiting: [{why:"UX review",project:"acme",item:"widget#20",title:"a",url:"u"}], edges: [[($o+"/widget#20"),($o+"/widget#50")]]}'
eq "waits: a labeled PR whose plan puts something first is in the last group with what it waits for, not counted; one without the label is only counted" "$(wl | jq -c '[.items[]|select(.about.ref // "" | test("#2[014]$"))|[(.about.ref|split("#")[1]),.group,.urgent,.waits_for]]') $(wl | jq -c .later) $(w list --cached | grep -c 'not yet: .*widget#21')" '[["21",1,true,null],["20",4,false,"It waits on widget#21"]] {"acme":1} 1'
wp '[(20, {"review_first": True}, {}), (21, {"review_first": True}, {})]'
eq "waits: ... and moves up by itself once nothing comes first" "$(wl | jq -c '[.items[]|select(.about.ref // "" | endswith("#20"))|[.group,.waits_for]]')" '[[1,null]]'
# one request that answers several
wp '[(20, {"review_first": True}, {}), (21, {"review_first": True}, {}), (22, {"needs_human": {"what": "Q5", "kind": "decide", "due": "2026-01-09", "part_of": "widget#30"}}, {}), (23, {"needs_human": {"what": "Q6", "kind": "decide", "part_of": "widget#99"}}, {})]'
wf '{waiting: [{why:"decision gate",project:"acme",item:"widget#30",title:"The card",url:"g",since:5},{why:"question",project:"acme",item:"widget-30 card",title:"The card?",url:null},{why:"UX gate",project:"acme",item:"widget#21",title:"A gate",url:"h",since:5}], edges: [[($o+"/widget#20"),($o+"/widget#50")]]}'
wh add "${WA[@]}" --title "The review group" --covers widget#20 --covers widget#21 --blocks-nothing >/dev/null
eq "waits: what another request answers stays in the list, marked; its date and what it blocks move up; a gate is never covered" "$(wl | jq -c '(.items|map({(.id):.title})|add) as $t | [.items[]|select(.covered_by)|[(.about.ref|split("#")[1]),$t[.covered_by]]]|sort') $(wl | jq -c '[.items[]|select(.title=="The review group" or (.about.ref // "" | endswith("#30")))|[.due,([.blocks[].ref // empty|split("#")[1]]),.sources]]|sort') $(wl | jq -c '[.items[]|select((.about.ref // "" | endswith("#21")) or (.about.ref // "" | endswith("#23"))).covered_by]')" \
  '[["20","The review group"],["22","The card"]] [[null,["50"],["team"]],["2026-01-09",[],["gate","question"]]] [null,null]'
eq "waits: with only one project shown, an item whose card is another project's is printed with that card's name" "$(python3 - "$BIN" <<'PY'
import contextlib, io, importlib.machinery, importlib.util, sys
sys.path.insert(0, sys.argv[1])
l = importlib.machinery.SourceFileLoader("w", sys.argv[1] + "/waits"); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("w", l)); l.exec_module(m)
import argparse, os, tempfile
os.environ["PDO_FLEET_DIR"] = tempfile.mkdtemp(); m.refresh = lambda: True
card = m.item("beta", "The other card", "decide", "gate", ["zz/other#1"], gate_link="g")
part = m.item("acme", "Q7", "decide", "merge-plan", ["zz/tool#24"], part_of="zz/other#1", due="2026-01-09")
ready = m.item("acme", "Merge me", "do", "merge-plan", ["zz/tool#26"], part_of="zz/other#1", ready=True)
label = m.item("acme", "Label", "do", "label", ["zz/tool#27"], part_of="zz/other#1")
m.from_plans = lambda errors: ([part, ready, label], {}, set(), {}, {}, {}, set()); m.from_fleet = lambda *a: [card]
m.read = lambda n, d, r=m.read: {"at": __import__("time").time(), "waiting": []} if n == "waiting.json" else r(n, d)
def show(project):
    for x in (card, part, ready, label): x.pop("covered_by", None), x.pop("card", None), x.pop("covering", None)
    out = io.StringIO()
    with contextlib.redirect_stdout(out): m.cmd_list(argparse.Namespace(json=False, project=project, urgent=False, refresh=False, cached=True))
    t = out.getvalue()
    return [t.count("Q7"), t.count("answered on another card: [beta] The other card"), t.count("answers these too: tool#24"), t.count("Merge me"), t.count("Label")]
print(show("acme"), show("beta"), show(None))
PY
)" "[1, 1, 0, 1, 1] [0, 0, 1, 0, 0] [0, 0, 1, 1, 1]"
eq "waits: an agent's own question is named at the gate it joined" "$(w list --cached | grep -c 'its agent also has a question on screen: widget-30 card')" 1
eq "waits: ... shown under it; --covers takes only the project's own" "$(w list --cached | grep -c 'answers these too: widget#') $(w list --cached | grep -c 'widget#20:') $(wh add "${WA[@]}" --title X --blocks-nothing --covers nope#1 >/dev/null 2>&1; echo $?)" "2 0 2"
rm -f "$WD/state/"*
# the daily line
wd() { SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$WD/tabs.json" SMOKE_HERDR_AGENTS="$WD/agents.json" w daily 2>&1; }
cat >"$WD/noread" <<'EOF'
import importlib.machinery, importlib.util, sys
sys.path.insert(0, sys.argv[1]); l = importlib.machinery.SourceFileLoader("w", sys.argv[1] + "/waits"); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("w", l)); l.exec_module(m)
import datetime, argparse
hour, state, asks, send = int(sys.argv[2]), sys.argv[3], sys.argv[4] == "asks", []
class D(datetime.datetime):
    @classmethod
    def now(cls, tz=None): return cls(2026, 1, 5, hour, 0)
m.datetime.datetime = D; m.refresh = lambda: True
m.build = lambda a, n=int(sys.argv[5]): {"items": [{}] * n, "errors": []}
m.ceo_slot = lambda: None if state == "none" else {"pane_id": "p", "status": state}
m.pdo_herdr.typing_hold = lambda s: "asks" if asks else None
m.pdo_herdr.call = lambda *a: send.append(a[-1]) or {}
m.shutil.which = lambda x: x
real = m.subprocess.run
m.subprocess.run = lambda c, **k: (send.append(" ".join(c[:3])) if c[0] == "notify-send" else None) or real(["true"], capture_output=True, text=True)
m.cmd_daily(argparse.Namespace()); print("|".join(send))
EOF
dy() { PDO_FLEET_DIR="$WD/d" python3 "$WD/noread" "$BIN" "$@" | tail -1; }; mkdir -p "$WD/d"
eq "waits daily: waits while the CEO works or has a question open; then one fixed line, once a day" "$(dy 8 working no 3)/$(dy 8 idle asks 3)/$(dy 9 idle no 3)/$(dy 9 idle no 3)" \
  '//From the engine: 3 things waiting on the human that block a team'\''s next step, or are due within 48 hours or overdue. Run `pdo waits list --urgent` and pass them on./'
rm "$WD/d/waits-daily.json"; eq "waits daily: by ten o'clock a silent notice on the desktop instead; nothing urgent, nothing sent" "$(dy 10 none no 2)/$(rm "$WD/d/waits-daily.json"; dy 8 idle no 0)" "notify-send --urgency=low --hint=boolean:suppress-sound:true/"
# the leads' promises: the command, and a second line with a number only
PH="$WD/d/handoffs"; mkdir -p "$PH"; day() { date -d "$1" +%F; }
ph() { printf '## Open promises\n| id | to | what | who has it | due | waits id |\n|---|---|---|---|---|---|\n%s\n' "$2" >"$PH/$1.md"; }
ph acme-lead "| a1 | Ann | the secret plan | me | $(day yesterday) | - |
| a2 | Bo | a list | Cy | $(day today) | w7 |
| a3 | Bo | later | me | $(day '3 days') | - |
| a4 | Bo | some day | me | none | - |"
pr() { PDO_FLEET_DIR="$WD/d" "$BIN/promises" "$@"; }
eq "promises: the soonest first, and what is late or due today" "$(pr --json | jq -c '[.promises[] | [.id, .late, .today]]')" '[["a1",true,true],["a2",false,true],["a3",false,false],["a4",false,false]]'
eq "promises: --due and --lead" "$(pr --due --json | jq '.promises | length') $(pr --lead "Acme Lead" --json | jq '.promises | length') $(pr --lead Other)" "2 4 no open promises"
has "promises: a line for people" "$(pr --due)" "a2: a list (to Bo; Cy has it; waits w7)"
rm -f "$WD/d/waits-daily.json"; eq "waits daily: the promises come as a second line, with a number only" "$(PDO_FLEET_DIR="$WD/d" python3 "$WD/noread" "$BIN" 8 idle no 1 | tail -1)" '2 promises are due today or overdue. Run `pdo promises`.'
rm -f "$WD/d/waits-daily.json"; eq "waits daily: ... and alone when nothing else is urgent, once a day" "$(dy 8 idle no 0)/$(dy 8 idle no 0)" 'From the engine: 2 promises are due today or overdue. Run `pdo promises`./'
echo "no table" >"$PH/bad.md"; touch -d '30 hours ago' "$PH/acme-lead.md"
eq "promises: a file with a mistake and an old one are named" "$(pr --json | jq -c '[.files[] | [.lead, (.why | .[0:22])]]')" '[["acme-lead","last written 30 hours "],["bad","there must be exactly "]]'
rm -f "$PH/acme-lead.md" "$WD/d/waits-daily.json"; eq "waits daily: a file that can't be read is said, too" "$(dy 8 idle no 0)" 'From the engine: 0 promises are due today or overdue (some handoff files couldn'"'"'t be read). Run `pdo promises`.'
echo "my notes" >"$PH/widget-92.md"; eq "promises: a builder's notes aren't a lead's file" "$(pr --json | jq -c '[.files[].lead]')" '["bad"]'; rm "$PH/widget-92.md"
rm -rf "$PH" "$WD/d/waits-daily.json"; eq "waits daily: no promises, no line" "$(dy 8 idle no 0)" ""

cp "$T/rem-tabs.json" "$T/rem-tabs.keep"; cp "$T/rem-agents.json" "$T/rem-agents.keep"
AW="$T/repos/widget.git/7-feature"; back="$PWD"; cd "$T/elsewhere"  # a stop ends what runs in the agent's worktree
a91() { cp "$T/rem-tabs.keep" "$T/rem-tabs.json"; cp "$T/rem-agents.keep" "$T/rem-agents.json"
  jq -nc --arg w "$AW" '{repo: "widget", number: 91, name: "widget-91 asks", session_id: "sess widget-91 asks", spawned_at: 50, worktree: $w, cwd: $w, branch: "feat/7"} + '"${1:-{\}}" >"$GQ/widget-91.json"; }
ag() { as_tab "$1" env SMOKE_HERDR_CLOSES=1 "$BIN/agent" "${@:2}" "${GP[@]}"; }
cp "$CC/projects/-w/s-live.jsonl" "$CC/projects/-w/sess widget-91 asks.jsonl"; a91; echo "not committed" >"$AW/wip.txt"
rec="$(cat "$GQ/widget-91.json")"
eq "agent stop: refused to another agent and to a session nobody knows; nothing changes" "$(ag "widget-92 other" stop widget 91 >/dev/null; echo $?) $(ag nobody stop widget 91 >/dev/null; echo $?) $([[ "$rec" == "$(cat "$GQ/widget-91.json")" ]] && echo same)" "3 3 same"
eq "agent stop: an issue without an engine agent, and a tab the engine didn't start, are refused" "$(ag CEO stop widget 4242 >/dev/null; echo $?) $(a91 '{spawned_at: null}'; ag CEO stop widget 91 >/dev/null; echo $?) $(a91 '{name: "Repo Manager (acme)"}'; ag CEO stop widget 91 >/dev/null; echo $?) $(ag CEO stop nowhere 91 >/dev/null; echo $?)" "3 3 3 2"
a91; printf 'Pick one\nEnter to select\n' >"$T/ask-screen"; : >"$SMOKE_LOG"
eq "agent stop: refused while a question is on its screen" "$(SMOKE_HERDR_SCREEN="$T/ask-screen" ag CEO stop widget 91 >/dev/null; echo $?) $(grep -c 'tab close' "$SMOKE_LOG") $(gmeta 91 .stopped)" "3 0 null"
touch "$(git -C "$AW" rev-parse --absolute-git-dir)/MERGE_HEAD"
eq "agent stop: refused during a merge" "$(ag CEO stop widget 91 >/dev/null; echo $?) $(grep -c 'merge is in progress' "$T/astab/err")" "3 1"
rm "$(git -C "$AW" rev-parse --absolute-git-dir)/MERGE_HEAD"
a91 '{session_id: "sess gone"}'
eq "agent stop: refused when another session is in its tab" "$(ag CEO stop widget 91 >/dev/null; echo $?) $(gmeta 91 .stopped)" "3 null"
a91
eq "agent list: what can be stopped" "$(SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" "$BIN/agent" list --json | jq -c '[.[] | select(.project == "acme") | [.repo, .number, .state, .stoppable]]')" '[["widget",91,"idle",true]]'
eq "agent start: refused while it runs" "$(ag CEO start widget 91 >/dev/null; echo $?)" 3
eq "agent stop: a lead stops it; its session, worktree, and uncommitted work stay" "$(ag "$RM" stop widget 91 | jq -r .agent) $(gmeta 91 '[.session_id, .worktree, .hibernate_reason, .stopped.by, (.hibernated_at > 0), .tab_id]' | sed "s#$AW#W#") $(cat "$AW/wip.txt")" 'stopped ["sess widget-91 asks","W","stopped","Repo Manager (acme)",true,null] not committed'
eq "agent stop: a second one is refused" "$(ag CEO stop widget 91 >/dev/null; echo $?) $(grep -c 'stopped already' "$T/astab/err")" "3 1"
RE=(env SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json"); : >"$SMOKE_LOG"
eq "agent stop: nothing else resumes it (exit 4)" "$("${RE[@]}" "$BIN/resume-agent" widget 91 "${GP[@]}" --prompt "Go on." >/dev/null 2>&1; echo $?) $(grep -c 'tab create' "$SMOKE_LOG")" "4 0"
nw CEO pause >/dev/null
eq "agent start: held while all new work is paused" "$(ag CEO start widget 91 >/dev/null; echo $?) $(gmeta 91 .stopped.by)" '4 "Repo Manager (acme)"'
nw CEO restore >/dev/null; : >"$SMOKE_LOG"
ag "widget-92 other" start widget 91 >/dev/null; rc=$?
# the new tab's agent comes up at once (pane wR:p9)
jq -c '.result.agents += [{"agent": "claude", "workspace_id": "wR", "tab_id": "wR:t9", "pane_id": "wR:p9", "agent_status": "working", "agent_session": {"value": "sess widget-91 asks"}}]' "$T/rem-agents.json" >"$T/ra" && mv "$T/ra" "$T/rem-agents.json"
sed -i 's/"Home"/"acme"/' "$T/rem-ws.json"  # the project's home is there
SMOKE_HERDR_NEW=wR ag CEO start widget 91 >/dev/null; rc="$rc $?"
eq "agent start: a lead's; the same session, with the fixed line" "$rc $(grep -c 'pane run.*--resume.*sess.*widget-91.*You.*were.*stopped' "$SMOKE_LOG") $(gmeta 91 '[.session_id, .stopped, .hibernated_at, .hibernate_reason]')" '3 0 1 ["sess widget-91 asks",null,null,null]'
eq "agent: each use is logged, refusals and failures too" "$(jq -r 'select(.ref == "widget#91") | .what + " " + (.result | split(":")[0])' "$PDO_FLEET_DIR/repairs.log" | tail -6 | paste -sd,)" "agent start refused,agent stop done,agent stop refused,agent start failed,agent start refused,agent start done"
eq "agent list: a name prints without control characters" "$(python3 - "$BIN/agent" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("agent", importlib.machinery.SourceFileLoader("agent", sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.plain("widget-1 a\x1b[31m\nb\u202ec"))
PY
)" "widget-1 a?[31m?b?c"
a91; export SMOKE_HERDR_WS="$T/rem-ws.json" SMOKE_HERDR_TABS="$T/rem-tabs.json" SMOKE_HERDR_AGENTS="$T/rem-agents.json" SMOKE_HERDR_CLOSES=1
(cd "$AW" && exec sleep 300) & side=$!
eq "agent stop: ends its side processes, never the shell it is run from, wherever that stands" "$(outside bash -c 'cd "$1"; "$2" stop widget 91 --project acme | jq -r .agent; echo still here' x "$AW" "$BIN/agent" | xargs) $(kill -0 $side 2>/dev/null && echo runs || echo ended)" "stopped still here ended"
a91; rm -rf "$T/bin-nohib"; cp -r "$BIN/.." "$T/bin-nohib" 2>/dev/null; printf '#!/bin/sh\necho "no luck" >&2; exit 1\n' >"$T/bin-nohib/bin/hibernate"
eq "agent stop: says so, in its log too, when the side processes couldn't be ended" "$(outside "$T/bin-nohib/bin/agent" stop widget 91 --project acme | tail -1 | jq -c '[.agent, .warning]') $(tail -1 "$PDO_FLEET_DIR/repairs.log" | jq -c .result)" '["stopped","its side processes may still run (no luck)"] "done, but its side processes may still run (no luck)"'
rm -rf "$T/bin-nohib"; kill $side 2>/dev/null; unset SMOKE_HERDR_WS SMOKE_HERDR_TABS SMOKE_HERDR_AGENTS SMOKE_HERDR_CLOSES; cd "$back"
rm -f "$GQ/widget-91.json" "$AW/wip.txt" "$CC/projects/-w/sess widget-91 asks.jsonl"; unset PDO_FLEET_DIR MANAGER
unset CLAUDE_CONFIG_DIR

eq "watch: only a manager's or lead's comment on a changed issue makes a gate note" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, json, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.CFG.update(manager="Harbor Desk", gh_user="bot")
yes = ["**Gate correction (#7):** Q2 is out of date.", "Gate corrected (Repo Manager (acme), 2026-01-02): wrong label",
       "From Repo Manager (acme): use option B", "**Coordination (Repo Manager (acme)):** wait", "**Design Lead (acme) answer to the gate**",
       "**Product/UX Lead, for the human** (intent doc)", "Note for the design (from the Repo Manager): changed",
       "<!-- pdo:agent -->\n**Harbor Desk**: the wording changed"]
no = ["**Design decision gate: layout**. The agent has stopped and waits for you.", "**UX gate: map**. The agent has stopped",
      "Claimed by widget-7 map (manager: Repo Manager (acme)). Coordinate through that manager.", "Agent QC findings (round 1)",
      "Pushed the fix; the Design Lead asked for it.", "Per Design Lead (acme), option B is built.", "Looks good to me", "", None]
print([bool(w.lead_comment(b)) for b in yes], [bool(w.lead_comment(b)) for b in no])
print([w.agent_comment(b) for b in yes[:2]])  # a correction is never taken for the human's reply
calls = []
def comments(*rows):
    def run(args, timeout=60):
        calls.append(args[2]); return json.dumps([dict(zip(("url", "body", "at", "by", "assoc"), r)) for r in rows])
    return run
meta = {"gate": {"since": 1767225600}}  # 2026-01-01T00:00:00Z
late, early = "2026-01-02T00:00:00Z", "2025-12-31T00:00:00Z"
note = lambda issue_at, pr_at=None, old=None: w.gate_note("o", "r", 7, meta, {"updated_at": issue_at}, {"number": 9, "updated_at": pr_at} if pr_at else None, old or {})
w.run = comments(("u1", yes[0], late, "bot", "NONE"), ("u2", no[0], "2026-01-03T00:00:00Z", "bot", "NONE"))
print(note(early)[0], len(calls))                     # nothing changed since the gate: no call
n, key = note(late); print(n["url"], len(calls))      # one call
print(note(late, old={"gate_note": n, "gate_note_key": key})[0]["url"], len(calls))  # same state: no call
note(late, late); print(len(calls))                   # the PR changed too: both are read
w.run = comments(("u3", yes[0], late, "stranger", "NONE")); print(note(late)[0])     # an outsider's comment never counts
w.run = lambda *a, **k: json.dumps([{"url": "u4", "body": yes[0], "at": late, "by": "app[bot]", "bot": True, "assoc": "NONE"}])
print(note(late)[0]["url"])                           # an agent posting as the repo's GitHub App does
w.run = lambda *a, **k: ""; print(note(late, old={"gate_note": n}) == (n, None))      # a failed read keeps the last, retried next poll
print(w.gate_note("o", "r", 7, {"gate": {"since": 1, "cleared_at": 2}}, {"updated_at": late}, None, {}))
PY
)" "[True, True, True, True, True, True, True, True] [False, False, False, False, False, False, False, False, False]
[True, True]
None 0
u1 1
u1 1
3
None
u4
True
(None, None)"

eq "questions: answered or label-less gates aren't listed; a later manager comment marks one maybe_stale" "$(python3 - "$BIN" "$T/gsq" <<'PY'
import importlib.machinery, importlib.util, json, os, sys
spec = importlib.util.spec_from_loader("questions", importlib.machinery.SourceFileLoader("questions", sys.argv[1] + "/questions"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
state = sys.argv[2]; os.makedirs(state + "/agents")
q.pdo_config.projects = lambda: ["acme"]
q.pdo_config.try_load = lambda p: ({"project": p, "org": "o", "repo_root": {"widget": "/x"}, "state_dir": state}, None)
q.pdo_config.managed_elsewhere = lambda cfg: set()
q.pdo_config.pending_question = lambda sid, config_dir=None: None
snap = {}
def agent(n, paused=None, row=None, **gate):
    m = {"repo": "widget", "number": n, "name": f"widget-{n} x", "hibernated_at": 100, "paused": dict({"reason": "decision", "since": 100}, **(paused or {})),
         "gate": dict({"kind": "decision", "name": f"g{n}", "since": 50, "questions": []}, **gate)}
    json.dump(m, open(f"{state}/agents/widget-{n}.json", "w")); snap[f"widget#{n}"] = row or {}
note = {"url": "https://example.com/c#1", "at": 80}
agent(1, row={"gate_label": True})
agent(2, paused={"reply": {"kind": "gate cleared", "at": 1}})            # label removed, recorded by the watcher
agent(3, paused={"answer": "Q1=1"})                                       # answered, not resumed yet
agent(4, row={"gate_label": False})                                       # the last poll found no label
agent(5, row={"gate_label": None})                                        # the lookup failed: still listed
agent(6, row={"gate_label": True, "gate_note": note})                     # a manager commented later
agent(7, row={"gate_label": True, "gate_note": note}, updated_at=90)      # ... and the gate was then updated
agent(8, row={"gate_label": False}, since=300)                            # entered after the last poll
json.dump({"polled_at": 200, "agents": snap}, open(state + "/acme-watch.json", "w"))
rows = sorted(q.collect(slots=[], now=400), key=lambda r: r["issue"])
print([(r["issue"], r["maybe_stale"], r["maybe_stale_url"], r["maybe_stale_at"], len(r["revision"])) for r in rows])
print([ln.strip() for ln in q.text(rows).splitlines() if "out of date" in ln])
live = [{"name": "widget-4 x", "status": "blocked", "agent": {"agent": "claude"}, "pane_id": None}]
m = json.load(open(state + "/agents/widget-4.json")); m["hibernated_at"] = m["paused"] = None; json.dump(m, open(state + "/agents/widget-4.json", "w"))
print([(r["issue"], r.get("gate")) for r in q.collect(slots=live, now=400) if r["issue"] == 4])  # its menu is still up, but not as a gate
PY
)" "[(1, False, None, None, 64), (5, False, None, None, 64), (6, True, 'https://example.com/c#1', 80, 64), (7, False, None, None, 64), (8, False, None, None, 64)]
['may be out of date: a manager or lead commented after its last update: https://example.com/c#1']
[(4, None)]"

eq "watch: a gate closed while a poll runs isn't undone by the poll's older copy" "$(python3 - "$BIN/watch" "$T/ums" <<'PY'
import importlib.machinery, importlib.util, json, os, sys
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.STATE_DIR = sys.argv[2]; os.makedirs(w.STATE_DIR + "/agents"); w.PR_INDEX = {}
w.foreign_claim = lambda m: False
f = w.STATE_DIR + "/agents/widget-1.json"
def put(**kw): json.dump(dict({"repo": "widget", "number": 1, "hibernated_at": 100, "paused": {"reason": "decision", "since": 100}}, **kw), open(f, "w"))
def run(args, timeout=60):
    if close: put(paused=None, paused_closed={"reason": "decision"})  # `gate clear --no-resume` lands mid-poll
    return "[]" if "/comments?" in " ".join(args) else '{"state": "open", "labels": []}'
w.run = run
kind = lambda m: ((m.get("paused") or {}).get("reply") or {}).get("kind")
for close in (False, True):
    put(); row = w.hibernated_agents("o", {"widget"}, set())["widget#1"]
    print(kind(row), "|", kind(json.load(open(f))), "|", row["gate_label"])
PY
)" "gate cleared | gate cleared | False
None | None | False"
# gate clear --note: only a paused agent can receive it; a live one's answer goes in its tab
echo '{"repo":"widget","number":85,"name":"widget-85 live","session_id":"s85","gate":{"kind":"decision","name":"layout","since":50}}' >"$GQ/widget-85.json"
before="$(cat "$GQ/widget-85.json")"; : >"$SMOKE_LOG"
out="$("$BIN/gate" clear widget 85 --note "Q1=1" "${GP[@]}" 2>&1)"; rc=$?
eq "gate clear --note: refused on a live agent (exit 3), nothing changed" "$rc $([[ "$before" == "$(cat "$GQ/widget-85.json")" ]] && echo same) $(grep -c 'remove-label' "$SMOKE_LOG")" "3 same 0"
has "gate clear --note: ... saying where to answer" "$out" 'answer in its tab "widget-85 live", then clear without --note'
eq "gate clear: without a note a live agent's gate clears" "$("$BIN/gate" clear widget 85 "${GP[@]}" | jq -r .gate)" cleared
# a gate that has only its label: gate brief records what is decided
eq "gate brief --name --question: recorded for a label-only gate" "$("$BIN/gate" brief widget 79 --context "The map is up." --link "https://example.com/m#1" --name "map colors" --question "Which? | Warm (Recommended) | Cool" "${GP[@]}" 2>/dev/null | jq -r .name) $(jq -c '[.name, .questions[0].question]' "$T/state/gate-briefs/widget-79.json")" 'map colors ["map colors","Which?"]'
echo '{"repo":"widget","number":79,"name":"widget-79 map","session_id":"s85","hibernated_at":100,"paused":{"reason":"ux-gate","since":100}}' >"$GQ/widget-79.json"
export CLAUDE_CONFIG_DIR="$CC"  # where s85's saved session is
an() { python3 -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(c.accepts_note(json.load(open(sys.argv[2]))))' "$BIN" "$GQ/widget-79.json"; }
eq "gate clear --note: reaches an agent paused at a label-only gate; accepts_note says so before, not after" "$(an) $("$BIN/gate" clear widget 79 --note "Warm" "${GP[@]}" 2>/dev/null | jq -r .gate) $(gmeta 79 .paused.answer) $(an)" 'True cleared "Warm" False'
unset CLAUDE_CONFIG_DIR
eq "gate clear --note: accepts_note is false once the session is gone" "$(jq -c 'del(.paused.answer)' "$GQ/widget-79.json" >"$T/w79" && cp "$T/w79" "$GQ/widget-79.json"; an)" False
rm -f "$GQ/widget-79.json"
"$BIN/gate" brief widget 79 --context "The map is up." --link "https://example.com/m#1" --name "map colors" --question "Which? | Warm (Recommended) | Cool" "${GP[@]}" >/dev/null 2>&1
lrev() { python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pdo_config as c; print(c.label_gate_revision(c.label_gate(sys.argv[2], "widget", 79)))' "$BIN" "$T/state"; }
l1="$(lrev)"; "$BIN/gate" brief widget 79 --context "Look again." "${GP[@]}" >/dev/null 2>&1; l2="$(lrev)"
eq "gate brief: a later one keeps the name and questions, with a new revision" "$(jq -c '[.name, (.questions | length)]' "$T/state/gate-briefs/widget-79.json") $([[ "$l1" != "$l2" ]] && echo new)" '["map colors",1] new'
check "gate brief: a generic --name is refused" bash -c '! "$0" brief widget 79 --name "design decisions" --project acme 2>/dev/null' "$BIN/gate"
echo '{"repo":"widget","number":86,"name":"widget-86 x","session_id":"s85","gate":{"kind":"decision","name":"rows","since":50}}' >"$GQ/widget-86.json"
check "gate brief: --question is refused on a gate with its own record" bash -c '! "$0" brief widget 86 --question "a? | b | c" --project acme 2>/dev/null' "$BIN/gate"
eq "gate clear: a label-only gate takes no note, checks its revision, and closes its record" "$("$BIN/gate" clear widget 79 --note x "${GP[@]}" >/dev/null 2>&1; echo $?) $("$BIN/gate" clear widget 79 --if-revision "$l1" "${GP[@]}" >/dev/null 2>&1; echo $?) $("$BIN/gate" clear widget 79 --if-revision "$l2" "${GP[@]}" 2>/dev/null | jq -r .gate) $(lrev)" "3 6 cleared None"
rm -f "$GQ"/widget-8[5-9].json
rm -f "$T/state/agents/widget-79.json" "$T/state/agents/widget-80.json" "$T/state/agents/widget-81.json"
bash -c 'exec -a fake/bin/watch sleep 300' & SLP=$!
ASD="$("$BIN/project-env" --project acme PDO_STATE_DIR)"; echo '{"pid":'$SLP'}' >"$ASD/acme-watch.lock"
has "watch --closeout: left to the project's running watcher" "$("$BIN/watch" --project acme --closeout 2>&1)" "the project's watcher does this"
kill $SLP 2>/dev/null; rm -f "$ASD/acme-watch.lock"
rm -f "$T/state/agents/widget-88.json"

# start-manager: the project's Repo Manager opens tab 1 of a new home and starts nothing else
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wN","tab_id":"wN:t1","pane_id":"wN:p1","agent_status":"idle"}]}}' >"$HL/sm-agents.json"
echo '{"result":{"workspaces":[]}}' >"$HL/empty-ws.json"
SM=(env MANAGER="Repo Manager (acme)" SMOKE_HERDR_AGENTS="$HL/sm-agents.json")
: >"$SMOKE_LOG"
out="$("${SM[@]}" SMOKE_HERDR_WS="$HL/empty-ws.json" "$BIN/start-manager" --project acme 2>&1)"; rc=$?
eq "start-manager: exit" "$rc" 0
check "start-manager: creates the home labelled with the project" grep -q "herdr workspace create --cwd .* --label acme --no-focus" "$SMOKE_LOG"
check "start-manager: the Repo Manager is tab 1" grep -qx "herdr tab rename wN:t1 Repo Manager (acme)" "$SMOKE_LOG"
check "start-manager: runs the repo-manager skill" grep -q "herdr pane run wN:p1 .*project-repo-manager.*project=acme" "$SMOKE_LOG"
check "start-manager: the Repo Manager keeps Remote Control" grep -q "herdr pane run wN:p1 .*--remote-control" "$SMOKE_LOG"
eq "start-manager: starts nothing else (no orchestrator, no QC)" "$(grep -cE 'orchestrate|human-review|project-agent-qc|project-intake' "$SMOKE_LOG")" 0
out="$(MANAGER= "$BIN/start-manager" --project acme 2>&1)"; has "start-manager: needs a MANAGER" "$out" "no MANAGER"
out="$("$BIN/start-manager" --project acme 2>&1)"; has "start-manager: refuses when the orchestrator is the manager" "$out" "MANAGER is the orchestrator"
out="$("$BIN/start-manager" --project acme --repo widget 2>&1)"; has "start-manager --repo: only a self-managed repo" "$out" "not self-managed"
: >"$SMOKE_LOG"
out="$("${SM[@]}" SMOKE_HERDR_WS="$HL/empty-ws.json" "$BIN/start-qc" --project acme 2>&1)"
has "placement: nothing but the manager may create a home (start-qc says what to start)" "$out" "pdo start-manager --project acme"
eq "placement: the refused start created nothing" "$(grep -cE 'workspace create|tab create' "$SMOKE_LOG")" 0
out="$("${SM[@]}" SMOKE_HERDR_WS="$HL/empty-ws.json" "$BIN/team-up" --project acme --no-hook 2>&1)"; rc=$?
eq "team-up: refuses while the Repo Manager isn't running" "$rc" 1
has "team-up: says to start the Repo Manager first" "$out" "start it first (pdo start-manager --project acme)"

# human review: "Human Review (<p>)" / review-<p>; a live tab under the pre-0.15 name "QC (<p>)" is reused
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t9","pane_id":"wH:p9","agent_status":"idle"}]}}' >"$HL/hr-agents.json"
echo '{"result":{"tabs":[{"label":"Orchestrator (acme)","number":1,"tab_id":"wH:t1","workspace_id":"wH","agent_status":"idle"}]}}' >"$HL/hr-tabs.json"
HR=(env SMOKE_HERDR_WS="$HL/ws.json" SMOKE_HERDR_TABS="$HL/hr-tabs.json" SMOKE_HERDR_AGENTS="$HL/hr-agents.json")
: >"$SMOKE_LOG"
out="$("${HR[@]}" "$BIN/start-qc" --project acme 2>&1)"
check "human review: start-qc opens a 'Human Review (acme)' tab in the home" grep -q "herdr tab create --workspace wH --cwd .* --label Human Review (acme) --no-focus" "$SMOKE_LOG"
check "human review: its agent is named review-acme" grep -qx "herdr agent rename wH:p9 review-acme" "$SMOKE_LOG"
check "human review: runs the human-review skill" grep -q "herdr pane run wH:p9 .*project-human-review" "$SMOKE_LOG"
check "human review: ... with its project, in the instruction and for commands without --project" grep -q "herdr pane run wH:p9 .*PDO_PROJECT=acme .*project-human-review.*project=acme" "$SMOKE_LOG"
: >"$SMOKE_LOG"; "${HR[@]}" "$BIN/start-qc" --project acme 12 >/dev/null 2>&1
check "human review: ... and before the PR's number" grep -qE "herdr pane run wH:p9 .*project=acme.{1,3}12" "$SMOKE_LOG"
echo '{"result":{"tabs":[{"label":"Orchestrator (acme)","number":1,"tab_id":"wH:t1","workspace_id":"wH","agent_status":"idle"},{"label":"QC (acme)","number":2,"tab_id":"wH:t2","workspace_id":"wH","agent_status":"idle"}]}}' >"$HL/hr-old-tabs.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t2","pane_id":"wH:p2","agent_status":"idle"}]}}' >"$HL/hr-old-agents.json"
HO=(env SMOKE_HERDR_WS="$HL/ws.json" SMOKE_HERDR_TABS="$HL/hr-old-tabs.json" SMOKE_HERDR_AGENTS="$HL/hr-old-agents.json")
: >"$SMOKE_LOG"
out="$("${HO[@]}" "$BIN/start-qc" --project acme 2>&1)"
has "human review: a live 'QC (acme)' tab (pre-0.15 name) is the same agent, not a second one" "$out" 'already running in tab "QC (acme)"'
eq "human review: no second tab opened" "$(grep -c 'tab create' "$SMOKE_LOG")" 0
check "human review: the old tab's agent takes the new name" grep -qx "herdr agent rename wH:p2 review-acme" "$SMOKE_LOG"
: >"$SMOKE_LOG"; "${HO[@]}" "$BIN/start-qc" --project acme 12 >/dev/null 2>&1
check "human review: a tab that runs already gets the project with the PR" grep -qE "herdr agent prompt wH:p2 .*project-human-review project=acme 12" "$SMOKE_LOG"

# an option that a command doesn't know is refused before anything happens; `team-up --dry-run` once started a team
refused() { local rc=0 n; : >"$SMOKE_LOG"; "$@" >"$T/ref.out" 2>&1 || rc=$?; n="$(grep -cE 'create|pane run|agent prompt|close|rename|mutation|-X (POST|PATCH|PUT|DELETE)' "$SMOKE_LOG")"; [[ $rc -ne 0 && $n -eq 0 ]] && echo ok || echo "rc=$rc calls=$n $(tail -1 "$T/ref.out")"; }
printf '#!/usr/bin/env bash\necho "$@" >>"%s"\n' "$T/hook-got" >"$T/up-hook"; chmod +x "$T/up-hook"; : >"$T/hook-got"
eq "team-up --dry-run, an unknown word, and --project without a name: exit 2, nothing starts, also with a hook" "$(for a in "--dry-run" "--no-tower" "now" "--project"; do TEAM_UP_HOOK="$T/up-hook" "${HR[@]}" "$BIN/team-up" --project acme $a >/dev/null 2>&1; echo -n "$? "; done; refused "${HR[@]}" TEAM_UP_HOOK="$T/up-hook" "$BIN/team-up" --project acme --dry-run; cat "$T/hook-got")" "2 2 2 2 ok"
TEAM_UP_HOOK="$T/up-hook" "${HR[@]}" "$BIN/team-up" --project acme -- --extra one >/dev/null 2>&1; eq "team-up: what stands after -- goes to the hook" "$(cat "$T/hook-got")" "--extra one"
echo P2 >"$T/state/acme-floor"; INB="$T/ref-inbox"; mkdir -p "$INB"
eq "every command that changes something refuses --dry-run when it has none" "$(for c in "floor --project acme --dry-run P1" "floor P1 P3" "board-status widget 12 Backlog --dry-run" "rebase-mark widget-12 --dry-run" "qc-fixture-push 5 $T/sample.acme --dry-run" "shots 5 --dry-run" "sysreport --dry-run" "start-qc --project acme --dry-run" "start-agent-qc --project acme --dry-run" "start-orchestrator --project acme --dry-run" "start-manager --project acme --dry-run" "start-design-lead --project acme --dry-run" "start-intake --dry-run" "claim widget 12 --dry-run" "resume-agent widget 12 --dry-run" "recycle-agent-qc --project acme --dry-run"; do r="$(refused "$BIN/"$c)"; [[ "$r" == ok ]] || echo "$c: $r"; done; cat "$T/state/acme-floor")" P2
eq "intake-submit: an option that doesn't exist is refused, a text that begins with a dash isn't" "$(PDO_INBOX="$INB" "$BIN/intake-submit" --checked none ws "## a [data]" --dry-run >/dev/null 2>&1; echo -n "$? "; ls "$INB" | wc -l; PDO_INBOX="$INB" "$BIN/intake-submit" --checked none ws "- a list, [data]" >/dev/null 2>&1; echo -n "$? "; ls "$INB" | wc -l)" "1 0
0 1"
rm -f "$T/state/acme-floor"
# a tab that starts only on request, for team-up
mkdir -p "$T/orfleet/team"; jq -n '{human_review: {by: "Agent A", why: "nobody needs it", at: 1}}' >"$T/orfleet/team/acme.on-request.json"
out="$(PDO_FLEET_DIR="$T/orfleet" "${HR[@]}" "$BIN/team-up" --project acme --no-hook 2>&1)"
has "team-up: leaves out a tab that starts only on request, and says why" "$out" "not started. Only on request, set by Agent A: nobody needs it"
eq "team-up: ... really" "$(: >"$SMOKE_LOG"; PDO_FLEET_DIR="$T/orfleet" "${HR[@]}" "$BIN/team-up" --project acme --no-hook >/dev/null 2>&1; grep -c 'label Human Review' "$SMOKE_LOG")" 0
rl="$("${HO[@]}" "$BIN/relayout" --project acme --json 2>&1)"
eq "relayout: an idle 'QC (acme)' tab is relabelled to 'Human Review (acme)'" "$(jq -c '[.[0].steps[] | select(.kind == "qc") | "\(.action):\(.name)"]' <<<"$rl" 2>/dev/null)" '["relabel:QC (acme)"]'
: >"$SMOKE_LOG"
"${HO[@]}" "$BIN/relayout" --project acme --apply >/dev/null 2>&1
check "relayout --apply: the tab takes the new label" grep -qx "herdr tab rename wH:t2 Human Review (acme)" "$SMOKE_LOG"
check "relayout --apply: and its agent the new name" grep -qx "herdr agent rename wH:p2 review-acme" "$SMOKE_LOG"
eq "relayout --apply: the relabelled session reloads its plugins, once, after the rename" "$(grep -nE 'tab rename wH:t2|agent prompt' "$SMOKE_LOG" | cut -d: -f2-)" "herdr tab rename wH:t2 Human Review (acme)
herdr agent prompt wH:p2 /reload-plugins"
# intake in a workspace herdr named after its folder: found by its agent name, not opened a second time
echo '{"result":{"agents":[{"agent":"claude","name":"intake","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"}]}}' >"$HL/intake-agents.json"
: >"$SMOKE_LOG"
has "start-intake: a running intake agent is found whatever its tab is called" "$(SMOKE_HERDR_AGENTS="$HL/intake-agents.json" "$BIN/start-intake" --project acme 2>&1)" "already running"
eq "start-intake: ... and nothing is opened" "$(grep -cE 'create|pane run' "$SMOKE_LOG")" 0

# shutdown: everything of the project, in order; refuses a tab with a question; never the CEO or others
echo '{"repo":"widget","number":78,"name":"widget-78 shut me","branch":"feat/78","session_id":"sess78","worktree":"'"$T"'/nowhere-78"}' >"$T/state/agents/widget-78.json"
echo '{"result":{"workspaces":[{"label":"acme","workspace_id":"wH","agent_status":"blocked"},{"label":"CEO","workspace_id":"wC","agent_status":"idle"},{"label":"System Manager","workspace_id":"wS","agent_status":"working"},{"label":"my notes","workspace_id":"wP","agent_status":"idle"}]}}' >"$HL/sd-ws.json"
echo '{"result":{"tabs":[{"label":"Repo Manager (acme)","number":1,"tab_id":"wH:t1","workspace_id":"wH","agent_status":"idle"},{"label":"Orchestrator (acme)","number":2,"tab_id":"wH:t2","workspace_id":"wH","agent_status":"idle"},{"label":"widget-78 shut me","number":3,"tab_id":"wH:t3","workspace_id":"wH","agent_status":"working"},{"label":"QC (acme)","number":4,"tab_id":"wH:t4","workspace_id":"wH","agent_status":"blocked"},{"label":"1","number":1,"tab_id":"wC:t1","workspace_id":"wC","agent_status":"idle"},{"label":"1","number":1,"tab_id":"wS:t1","workspace_id":"wS","agent_status":"working"},{"label":"1","number":1,"tab_id":"wP:t1","workspace_id":"wP","agent_status":"idle"}]}}' >"$HL/sd-tabs.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wH","tab_id":"wH:t1","pane_id":"wH:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t2","pane_id":"wH:p2","agent_status":"idle"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t3","pane_id":"wH:p3","agent_status":"working"},{"agent":"claude","workspace_id":"wH","tab_id":"wH:t4","pane_id":"wH:p4","agent_status":"blocked"},{"agent":"claude","workspace_id":"wC","tab_id":"wC:t1","pane_id":"wC:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wS","tab_id":"wS:t1","pane_id":"wS:p1","agent_status":"working"}]}}' >"$HL/sd-agents.json"
SD=(env MANAGER="Repo Manager (acme)" SMOKE_HERDR_WS="$HL/sd-ws.json" SMOKE_HERDR_TABS="$HL/sd-tabs.json" SMOKE_HERDR_AGENTS="$HL/sd-agents.json")
: >"$SMOKE_LOG"
sd="$("${SD[@]}" "$BIN/shutdown" --project acme --json 2>&1)"
eq "shutdown dry run: orchestrator, agent, QC refused (question), Repo Manager last" "$(jq -c '[.[0].steps[] | select(.kind != "qc-stack" and .kind != "watcher") | "\(.action):\(.name)"]' <<<"$sd" 2>/dev/null)" '["stop:Orchestrator (acme)","stop:widget-78 shut me","refuse:QC (acme)","stop:Repo Manager (acme)"]'
eq "shutdown dry run: changes nothing" "$(grep -cE 'tab close|workspace close|agent prompt|hibernate' "$SMOKE_LOG")" 0
has "shutdown dry run: lists what it leaves alone" "$("${SD[@]}" "$BIN/shutdown" --project acme 2>&1)" "left alone: CEO, System Manager, my notes"
: >"$SMOKE_LOG"
"${SD[@]}" SMOKE_HERDR_EXIT=1 "$BIN/shutdown" --project acme --apply >/dev/null 2>&1
cp "$HL/sd-agents.json.saved" "$HL/sd-agents.json" 2>/dev/null || true
check "shutdown --apply: exits the orchestrator and the Repo Manager" bash -c "grep -qx 'herdr agent prompt wH:p2 /exit' '$SMOKE_LOG' && grep -qx 'herdr agent prompt wH:p1 /exit' '$SMOKE_LOG'"
check "shutdown --apply: closes their tabs and the agent's" bash -c "grep -qx 'herdr tab close wH:t2' '$SMOKE_LOG' && grep -qx 'herdr tab close wH:t3' '$SMOKE_LOG' && grep -qx 'herdr tab close wH:t1' '$SMOKE_LOG'"
eq "shutdown --apply: the tab with a question is left alone" "$(grep -cE 'wH:t4|wH:p4 /exit' "$SMOKE_LOG")" 0
eq "shutdown --apply: never the CEO, the System Manager or the human's own" "$(grep -cE 'w[CSP]:' "$SMOKE_LOG")" 0
eq "shutdown --apply: never closes a workspace" "$(grep -c 'workspace close' "$SMOKE_LOG")" 0
eq "shutdown --apply: the agent is hibernated (reason shutdown), session and resumability kept" "$(jq -c '[(.hibernated_at > 0), .hibernate_reason, .session_id, .tab_id]' "$T/state/agents/widget-78.json")" '[true,"shutdown","sess78",null]'
eq "shutdown: the Repo Manager exits after everything else" "$(grep -E '/exit$' "$SMOKE_LOG" | tail -1)" "herdr agent prompt wH:p1 /exit"

eq "shutdown: a repo another project runs is left to that project's own pass" "$(python3 - "$BIN" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("shutdown", importlib.machinery.SourceFileLoader("shutdown", sys.argv[1] + "/shutdown"))
s = importlib.util.module_from_spec(spec); spec.loader.exec_module(s)
snap = [{"name": n, "status": "idle", "pane_id": None, "agent": {}} for n in ("widget-5 a", "rules-377 b")]
s.watcher_pids = lambda p: []; s.qc_served = lambda c, a: None
s.pdo_herdr.find = lambda n, snap=snap: next((x for x in snap if x["name"] == n), None)
cfg = {"project": "acme", "repo_root": {"widget": "/x", "rules": "/y"}, "self_managed_repos": ["rules"]}
for other in (set(), {"rules"}):
    s.pdo_config.managed_elsewhere = lambda c: other
    print([x["name"] for x in s.plan(cfg, snap) if x["kind"] == "agent"])
PY
)" "['widget-5 a', 'rules-377 b']
['widget-5 a']"
# file-issue in a repo a person owns: GitHub refuses the type, so the issue is made without it
mkdir -p "$T/fi"; cat >"$T/fi/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >>"$SMOKE_LOG"
case "$*" in
  "label list"*) echo bug ;;
  "api repos/acme/widget --jq .owner.type") echo "${OWNER:-User}" ;;
  *"type=Epic"*) echo 'gh: Validation Failed (HTTP 422)' >&2; exit 1 ;;
  "api repos/acme/widget/issues "*) echo '{"number":5,"id":5,"node_id":"n","html_url":"https://github.com/acme/widget/issues/5","type":null}' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/fi/gh"; echo body >"$T/fi/body"
FI=("$BIN/file-issue" widget --title "T x" --body-file "$T/fi/body" --type Epic --label bug --project leadco)
: >"$SMOKE_LOG"; out="$("${LE[@]}" PATH="$T/fi:$PATH" "${FI[@]}" 2>"$T/fi/err")"; rc=$?
eq "file-issue: a user-owned repo gets the issue without a type, title and label kept" "$rc $out $(grep -c 'title=T x.*labels\[\]=bug' "$SMOKE_LOG")" "0 https://github.com/acme/widget/issues/5 2"
has "file-issue: ... and says so" "$(cat "$T/fi/err")" "was created without issue type 'Epic'"
out="$("${LE[@]}" OWNER=Organization PATH="$T/fi:$PATH" "${FI[@]}" 2>&1)"; rc=$?
eq "file-issue: any other 422 still fails with GitHub's message" "$rc $(grep -c 'Validation Failed' <<<"$out")" "1 1"

# relayout: rename an idle old-layout manager workspace into its home; a busy one waits; dry run first
echo '{"result":{"workspaces":[{"label":"Orchestrator (acme)","workspace_id":"wM","agent_status":"idle"},{"label":"widget-5 old fix","workspace_id":"wO","agent_status":"working"},{"label":"CEO","workspace_id":"wC","agent_status":"idle"}]}}' >"$HL/rl-ws.json"
echo '{"result":{"tabs":[{"label":"1","number":1,"tab_id":"wM:t1","workspace_id":"wM","agent_status":"idle"},{"label":"1","number":1,"tab_id":"wO:t1","workspace_id":"wO","agent_status":"working"},{"label":"1","number":1,"tab_id":"wC:t1","workspace_id":"wC","agent_status":"idle"}]}}' >"$HL/rl-tabs.json"
echo '{"result":{"agents":[{"agent":"claude","workspace_id":"wM","tab_id":"wM:t1","pane_id":"wM:p1","agent_status":"idle"},{"agent":"claude","workspace_id":"wO","tab_id":"wO:t1","pane_id":"wO:p1","agent_status":"working"}]}}' >"$HL/rl-agents.json"
RL=(env SMOKE_HERDR_WS="$HL/rl-ws.json" SMOKE_HERDR_TABS="$HL/rl-tabs.json" SMOKE_HERDR_AGENTS="$HL/rl-agents.json")
: >"$SMOKE_LOG"
rl="$("${RL[@]}" "$BIN/relayout" --project acme --json 2>&1)"
eq "relayout dry run: idle manager -> rename into its home; live old agent listed, untouched" "$(jq -c '[.[0].steps[] | "\(.action):\(.name)"]' <<<"$rl" 2>/dev/null)" '["rename:Orchestrator (acme)","none:widget-5 old fix"]'
eq "relayout dry run: changes nothing" "$(grep -cE 'herdr (workspace|tab) (rename|close|create)|agent prompt' "$SMOKE_LOG")" 0
"${RL[@]}" "$BIN/relayout" --project acme --apply >/dev/null 2>&1
check "relayout --apply: the workspace becomes the home" grep -qx "herdr workspace rename wM acme" "$SMOKE_LOG"
check "relayout --apply: its tab 1 takes the manager's name" grep -qx "herdr tab rename wM:t1 Orchestrator (acme)" "$SMOKE_LOG"
eq "relayout --apply: live command agents and the CEO are never touched" "$(grep -cE '(^| )w[OC](:| |$)' "$SMOKE_LOG")" 0

# --- answer-card: the human's answer to any card, from a dashboard ---
CT="$T/cards"; ct() { (eval "$("$ENGINE/tests/card-trial" "$CT/$1")"; shift; cd "$CT"; "$@"); }; mkdir -p "$CT"
eq "answer-card: what counts, who gets it, and what is refused" "$(ct a python3 - "$BIN" "$CT/a" <<'PY'
import json, os, subprocess, sys, time, uuid
from concurrent.futures import ThreadPoolExecutor
BIN, D = sys.argv[1:3]; sys.path.insert(0, BIN)
A, F = os.path.join(D, "fleet", "answers"), os.path.join(D, "fleet")
load = lambda p: json.load(open(os.path.join(D, p)))
def store(p, d): json.dump(d, open(os.path.join(D, p), "w"))
def run(cmd, *args, stdin="", env=None):
    r = subprocess.run([os.path.join(BIN, cmd), *args], input=stdin, capture_output=True, text=True, env={**os.environ, **(env or {})})
    return r.returncode, r.stdout, r.stderr
def cards():
    rows = json.loads(run("questions", "--json")[1])["questions"] + json.loads(run("waits", "list", "--cached", "--json")[1])["items"]
    return {r["answer_card"]["ref"].split("/")[-1]: r for r in rows if r.get("answer_card") and r["answer_card"]["ref"]}
def say(ref, body, shown="private", rev=None, req=None, *more, env=None):
    c = cards().get(ref) or {"answer_card": {"revision": "0" * 64, "kind": "decision"}}
    c = c["answer_card"]
    full = ref if "#" not in ref else f"acme/{ref}"
    rc, out, _ = run("answer-card", full, "--project", "acme", "--kind", c["kind"], "--if-revision", rev or c["revision"], *(["--shown", shown] if shown else []),
                     "--request", req or str(uuid.uuid4()), "--json", *more, stdin=json.dumps(body), env=env)
    return rc, json.loads(out)
def pick(q, o, text="", **m): return {"answers": [{"question": q, "option": o}], "text": text, **m}
def trial(**kw): store("fleet/answers/trial.json", {**load("fleet/answers/trial.json"), **kw})
def recs(): return {f[:12]: load(f"fleet/answers/{f}") for f in os.listdir(A) if len(f) == 17}
c = cards()
print("cards", sorted((k, v["answer_card"]["here"]) for k, v in c.items()))
print("waits", [q["question"] for q in c["widget#2"]["questions"]], c["widget#8"]["questions"], c["ab12cd34ef"]["questions"])
print("filler", [q["question"] for q in c["widget#1"]["questions"]], len(c["widget#1"]["answer_card"]["revision"]))
# a request that isn't the human's
trial(allow_agents=False)
print("agent", say("widget#1", pick(0, 1), env={"CLAUDECODE": "1"})[0], len(recs()))
trial(allow_agents=True)
print("remote", say("widget#1", pick(0, 1), "private", None, None, "--remote", "phone")[0], len(recs()))
print("bad", say("widget#1", pick(2, 0))[0], say("widget#1", pick(0, 7))[0], say("widget#1", pick(1, None))[0], say("widget#1", {"verdict": "passed"})[0], len(recs()))
# the filler question isn't counted, one part at a time, and the agent starts only at the end
old = c["widget#1"]["answer_card"]["revision"]
print("part", (lambda r: (r[0], r[1]["open"]))(say("widget#1", pick(0, 1))), "answer" in load("state/agents/widget-1.json")["paused"])
print("stale", (lambda r: (r[0], r[1]["reason"], r[1]["recorded"]))(say("widget#1", pick(1, None, "main"), "private", old)))
rq = str(uuid.uuid4()); rev = cards()["widget#1"]["answer_card"]["revision"]
r = say("widget#1", pick(1, None, "main"), "private", rev, rq)
print("rest", r[0], r[1]["open"], load("state/agents/widget-1.json")["paused"]["answer"].startswith("From the engine: an answer"), "main" in load("state/agents/widget-1.json")["paused"]["answer"])
rc, out = subprocess.run([os.path.join(BIN, "answer-card"), "acme/widget#1", "--project", "acme", "--kind", "decision", "--if-revision", rev, "--shown", "private", "--request", rq, "--json"],
                         input=json.dumps(pick(1, None, "main")), capture_output=True, text=True), None
print("again", rc.returncode, json.loads(rc.stdout)["result"], len(recs()))
rc = subprocess.run([os.path.join(BIN, "answer-card"), "acme/widget#1", "--project", "acme", "--kind", "decision", "--if-revision", rev, "--shown", "private", "--request", rq, "--json"],
                    input=json.dumps(pick(1, None, "other")), capture_output=True, text=True)
print("reused", rc.returncode, json.loads(rc.stdout)["reason"])
print("shown", [(a["asked"], a["answer"]) for a in json.loads(run("answered", "show", r[1]["id"], "--json")[1])["answers"]], "widget#1" in cards())
row = next(x for x in json.loads(run("answered", "--json")[1]) if x["number"] == 1)
print("list", row["options"], row["text"], row["comment"], row["late"])
# the older ways come second
print("older", run("answer", "widget", "1", "no", "--project", "acme")[0], run("gate", "clear", "widget", "1", "--note", "no", "--project", "acme")[0])
# an open tab: the line goes in only when it is free
print("menu", say("widget#3", pick(0, 0))[0], "idle", say("widget#2", pick(0, 0))[0], [x["to"] for x in load("fleet/answers/trial-sent.json")])
# a public repo: the exact comment first
r = say("gadget#4", pick(0, 1, "see <!-- pdo-answer 0 --> @ada"), "public")
print("public", r[0], r[1]["reason"], "&lt;!-- pdo-answer 0" in r[1]["comment"], "`@ada`" in r[1]["comment"], os.path.exists(os.path.join(A, "trial-comments.json")) and len(load("fleet/answers/trial-comments.json")))
code = [r[1]["needs"][0]["code"]]
store("state/agents/gadget-7.json", {**load("state/agents/gadget-4.json"), "number": 7, "name": "gadget-7 names"})
import pdo_card as pc, pdo_config
twin = pc.ask_card(pdo_config.load("acme", "test"), "gadget", 7)["revision"]
def raw(ref, rv, conf):
    x = subprocess.run([os.path.join(BIN, "answer-card"), ref, "--project", "acme", "--kind", "decision", "--if-revision", rv, "--shown", "public", "--request", rq2, "--json"], input=json.dumps(pick(0, 1, "same", confirm=conf)), capture_output=True, text=True)
    return json.loads(x.stdout)
rq2 = str(uuid.uuid4()); first = raw("acme/gadget#4", cards()["gadget#4"]["answer_card"]["revision"], []); second = raw("acme/gadget#7", twin, [first["needs"][0]["code"]])
print("... same words, other card", first["comment"] == second["comment"], second["reason"], len(recs()))
os.remove(os.path.join(D, "state/agents/gadget-7.json"))
print("... another", say("gadget#4", pick(0, 0, confirm=[r[1]["needs"][0]["code"]]), "public")[1]["reason"], say("gadget#4", pick(0, 0), "private")[1]["reason"])
key = "ghp_" + "a1" * 18
for body in (pick(0, 0, key), pick(0, 0, key, post=False)):
    rc, out = say("gadget#4", body, "public"); print("key", rc, out["reason"], key in json.dumps(out))
trial(labels={"acme/gadget#5": ["Security"]})
print("security", say("gadget#5", pick(0, 0), "public")[1]["reason"], say("gadget#5", pick(0, 0, post=False), None)[0])
# two answers at once, and one from another command: one counts
n, rev = len(recs()), cards()["gadget#4"]["answer_card"]["revision"]
with ThreadPoolExecutor(4) as ex:
    got = [ex.submit(say, "gadget#4", pick(0, i % 2, post=False), None, rev) for i in range(3)] + [ex.submit(run, "answer", "gadget", "4", "x", "--project", "acme")]
    got = [g.result() for g in got]
print("race", sorted(g[0] for g in got), len(recs()) - n in (0, 1), bool(load("state/agents/gadget-4.json")["paused"]["answer"]))
# a review holds for one commit
trial(prs={"acme/widget#8": {"head": "2e" * 20}})
print("pushed", say("widget#8", {"verdict": "passed", "text": ""})[1]["reason"])
trial(prs={"acme/widget#8": {"head": "1f" * 20}})
print("review", say("widget#8", {"verdict": "changes", "text": ""})[0], say("widget#8", {"verdict": "passed", "text": ""})[0], "widget#8" in cards())
print("entry", say("ab12cd34ef", {"answers": [], "text": "Dallas", "post": False}, None)[0], "ab12cd34ef" in cards())
print("log has no text", "Dallas" in open(os.path.join(A, "log.jsonl")).read())
PY
)" "cards [('ab12cd34ef', True), ('gadget#4', True), ('gadget#5', True), ('widget#1', True), ('widget#2', True), ('widget#3', False), ('widget#6', False), ('widget#8', True)]
waits ['Which export format?'] None None
filler ['Which storage layout?', 'What should the index be called?'] 64
agent 3 0
remote 3 0
bad 2 2 2 2 0
part (0, [1]) False
stale (6, 'revision', False)
rest 0 [] True False
again 0 already 2
reused 4 request
shown [('Which storage layout?', 'Nested'), ('What should the index be called?', 'main')] False
list ['Nested'] main posted False
older 6 6
menu 3 idle 0 ['widget-2 export']
public 6 needs-confirm True True 3
... same words, other card True needs-confirm 3
... another needs-confirm visibility
key 4 key False
key 4 key False
security comment 0
race [0, 6, 6, 6] True True
pushed revision
review 2 0 False
entry 0 False
log has no text False"
eq "answer-card: a crash after the record, a lost reply, and a refused comment" "$(ct b python3 - "$BIN" "$CT/b" <<'PY'
import json, os, subprocess, sys, time, uuid
BIN, D = sys.argv[1:3]
sys.path.insert(0, BIN)
import pdo_card as c, pdo_config
load = lambda p: json.load(open(os.path.join(D, p)))
def store(p, d): json.dump(d, open(os.path.join(D, p), "w"))
def crash(x): store("fleet/answers/trial.json", {**load("fleet/answers/trial.json"), "crash": x})
cfg = pdo_config.load("acme", "test")
def say(repo, n, **m):
    card = c.ask_card(cfg, repo, n)
    try: return 0, c.answer(cfg, card["kind"], f"acme/{repo}#{n}", card["revision"], "private", str(uuid.uuid4()), json.dumps({"answers": [{"question": 0, "option": 0}], "text": "", **m}))
    except c.Stop as e: return e.code, e.out
def age(rid, **m):
    r = load(f"fleet/answers/{rid}.json"); r["at"] -= m.get("at", 0); r["comment"] and r["comment"].update(at=r["comment"]["at"] - 400); store(f"fleet/answers/{rid}.json", r)
posted = lambda: len(load("fleet/answers/trial-comments.json")) if os.path.exists(os.path.join(D, "fleet/answers/trial-comments.json")) else 0
crash("post-refused"); r = say("widget", 1); print("refused", r[0], r[1]["recorded"], c.ask_card(cfg, "widget", 1)["open"], load("state/agents/widget-1.json")["card"])
crash("after-record"); r = say("widget", 2); rid = r[1]["id"]
print("crash", r[0], r[1]["recorded"], posted(), subprocess.run([os.path.join(BIN, "answered"), "show", rid], capture_output=True).returncode, c.is_ours("acme/widget", 5, load(f"fleet/answers/{rid}.json")["comment"]["body"]))
crash(None); c.tick(); print("too early", posted()); age(rid); c.tick(); r = load(f"fleet/answers/{rid}.json"); print("later", posted(), r["comment"]["state"], bool(r["delivered_at"]))
body, cid = r["comment"]["body"], r["comment"]["id"]
print("ours", c.is_ours("acme/widget", cid, body), c.is_ours("acme/widget", cid + 1, body), c.is_ours("acme/widget", cid, body + "!"), c.is_ours("acme/gadget", cid, body), c.is_ours("acme/widget", cid, "hello"))
crash("post-lost"); r = say("gadget", 5, post=False); print("without", r[0], r[1]["comment"])
r = say("widget", 1); rid = r[1]["id"]; n = posted(); crash(None); age(rid); c.tick(); print("lost", r[0], posted() - n, load(f"fleet/answers/{rid}.json")["comment"]["state"])
crash("post-lost"); m = load("state/agents/widget-1.json"); r = c.ask_card(cfg, "widget", 1)
r = c.answer(cfg, "decision", "acme/widget#1", r["revision"], None, str(uuid.uuid4()), json.dumps({"answers": [{"question": 1, "option": None}], "text": "main", "post": False}))
m = load("state/agents/widget-1.json"); print("paused", m["paused"]["answer_id"] == r["id"])
# an answer nobody came for: the Repo Manager hears it once; then the question changes, and the answer isn't used for the new one
gate = lambda: subprocess.run([os.path.join(BIN, "gate"), "clear", "widget", "1", "--project", "acme"], capture_output=True, text=True).returncode
print("held back", gate(), subprocess.run([os.path.join(BIN, "answer"), "widget", "1", "x", "--project", "acme"], capture_output=True).returncode,
      subprocess.run([os.path.join(BIN, "design-lead"), "reply", "widget", "1", "answered", "B", "--project", "acme"], capture_output=True, env={**os.environ, "DESIGN_LEAD": "1"}).returncode)
m2 = json.loads(json.dumps(m)); m2["answered"]["picked_up_at"] = 1; print("resumed with it", bool(pdo_config.card_answer(m)["picked_up_at"]), bool(pdo_config.card_answer(m2)["picked_up_at"]))
age(r["id"], at=1900); c.tick(); c.tick(); print("late", sum("30 minutes" in x["line"] and x["to"] == "Repo Manager (acme)" for x in load("fleet/answers/trial-sent.json")))
m["gate"]["questions"][1]["question"] = "Which index?"; store("state/agents/widget-1.json", m)
print("changed", json.loads(subprocess.run([os.path.join(BIN, "answered"), "show", r["id"], "--json"], capture_output=True, text=True).stdout)["question_changed"], pdo_config.card_answer(m))
# GitHub refuses part 1 while part 2 comes in: part 2 waits, and nothing is lost
store("state/agents/gadget-4.json", {**load("state/agents/widget-1.json"), "repo": "gadget", "number": 4, "name": "gadget-4 names", "card": None, "answered": None,
      "paused": {"reason": "decision", "since": 1}}); crash(None)
orig, seen = c.post, []
def slow(rec):
    seen.append(say("gadget", 4, answers=[{"question": 1, "option": None}], text="main", post=False)); return "refused", "HTTP 403"
trial = load("fleet/answers/trial.json"); trial["repos"]["acme/gadget"] = "private"; store("fleet/answers/trial.json", trial)
c.post = slow; r = say("gadget", 4); c.post = orig; held = c.ask_card(cfg, "gadget", 4)["open"], load("state/agents/gadget-4.json")["paused"].get("answer")
def odd(rec): raise c.Stop(1, "x", recorded=False)
c.post = odd; r2 = say("gadget", 4); c.post = orig; print("stopped after the record", r2[0], r2[1]["recorded"])
print("both at once", seen[0][0], seen[0][1]["reason"], seen[0][1]["recorded"], r[0], *held)
# a trial must be a closed world: not an agent's own folder next to somebody else's records
import shutil
agent = open(os.path.join(D, "state/agents/widget-6.json"), "rb").read()
own = os.path.join(os.path.dirname(D), "own"); os.makedirs(own + "/fleet/answers"); os.makedirs(own + "/state/agents"); shutil.copytree(os.path.join(D, "cfg"), own + "/cfg")
json.dump({"repos": {"acme/widget": "private"}, "allow_agents": True}, open(own + "/fleet/answers/trial.json", "w"))
def forged(**env):
    a = [subprocess.run([os.path.join(BIN, *x[:1]), *x[1:]], input="{}", capture_output=True, text=True, env={**os.environ, "CLAUDECODE": "1", **env}).returncode for x in (
        ("answer-card", "acme/widget#6", "--project", "acme", "--kind", "decision", "--if-revision", "0" * 64, "--request", str(uuid.uuid4()), "--json"), ("answered", "deliver"), ("answered", "show", "0" * 12))]
    return a
F2 = own + "/fleet"
print("foreign state", forged(PDO_FLEET_DIR=F2), "foreign config", forged(PDO_FLEET_DIR=F2, PDO_STATE_DIR=own + "/state"))
with open(own + "/cfg/projects/acme.env", "a") as fh: fh.write(f"PDO_STATE_DIR={D}/state\n")
print("by its config", forged(PDO_FLEET_DIR=F2, PDO_STATE_DIR=own + "/state", PDO_CONFIG_DIRS=own + "/cfg"))
os.rename(own + "/state", own + "/state.old"); os.symlink(D + "/state", own + "/state")
print("by a link", forged(PDO_FLEET_DIR=F2, PDO_STATE_DIR=own + "/state", PDO_CONFIG_DIRS=own + "/cfg"), open(os.path.join(D, "state/agents/widget-6.json"), "rb").read() == agent)
os.remove(F2 + "/answers/trial.json"); print("no trial", forged(PDO_FLEET_DIR=F2)[1])
os.environ.pop("PDO_FLEET_DIR"); os.environ["XDG_STATE_HOME"] = D + "/x"; os.makedirs(D + "/x/pdo-fleet/answers"); store("x/pdo-fleet/answers/trial.json", {})
try: print(c.trial())
except c.Stop as e: print("real folder", e.code)
PY
)" "refused 1 False [0, 1] None
crash 7 True 0 7 None
too early 0
later 1 posted True
ours True False False False False
without 0 None
lost 7 0 posted
paused True
held back 6 6 6
resumed with it False True
late 1
changed True None
stopped after the record 7 True
both at once 1 busy False 1 [0, 1] None
foreign state [2, 2, 2] foreign config [2, 2, 2]
by its config [2, 2, 2]
by a link [2, 2, 2] True
no trial 3
real folder 2"

# --- pdo dispatcher ---
has "pdo help lists commands" "$("$BIN/pdo" help)" "intake-submit"
eq "pdo runs a command" "$("$BIN/pdo" floor)" none
"$BIN/pdo" lib.sh >/dev/null 2>&1; eq "pdo refuses non-commands" "$?" 2

# --- install (temp HOME only, link mode) ---
out="$("$BIN/install" --codex --grok --claude --bin --link --prefix "$T/home/bin" 2>&1)"
check "install linked codex skills dir" test -L "$HOME/.agents/skills/project-orchestrate" -o ! -d "$ENGINE/skills/project-orchestrate"
check "install linked grok skills dir" test -L "$HOME/.grok/skills/project-orchestrate" -o ! -d "$ENGINE/skills/project-orchestrate"
check "install linked claude skills dir" test -L "$HOME/.claude/skills/project-orchestrate" -o ! -d "$ENGINE/skills/project-orchestrate"
check "install linked pdo" test -L "$T/home/bin/pdo"
eq "linked pdo works" "$("$T/home/bin/pdo" floor)" none
has "install --bin checks requirements" "$out" "requirements:"

# --- install --bin from a plugin cache: a launcher that follows the newest version ---
PC="$T/plugcache/project-dev-orchestration"
mkdir -p "$PC/0.9.0" "$PC/0.10.0/bin"
cp -r "$ENGINE/bin" "$PC/0.9.0/bin"
printf '#!/usr/bin/env bash\necho "newest $*"\n' >"$PC/0.10.0/bin/pdo"; chmod +x "$PC/0.10.0/bin/pdo"
out="$("$PC/0.9.0/bin/install" --bin --prefix "$T/plugbin" 2>&1)"
check "plugin install writes a launcher, not a link" test -f "$T/plugbin/pdo" -a ! -L "$T/plugbin/pdo"
eq "launcher runs the newest version" "$("$T/plugbin/pdo" floor)" "newest floor"
eq "PDO_HOME overrides the launcher" "$(PDO_HOME="$ENGINE" "$T/plugbin/pdo" floor)" none
rm -rf "$PC/0.10.0"
eq "launcher falls back to the remaining version" "$("$T/plugbin/pdo" floor)" none
"$PC/0.9.0/bin/install" --bin --prefix "$T/plugbin" >/dev/null 2>&1
check "re-running the plugin install keeps one launcher" test -f "$T/plugbin/pdo" -a ! -L "$T/plugbin/pdo"
"$BIN/install" --bin --prefix "$T/plugbin" >/dev/null 2>&1
check "a checkout install replaces the launcher with a link" test -L "$T/plugbin/pdo"
rm -f "$T/plugbin/pdo"; printf '#!/bin/sh\necho mine\n' >"$T/plugbin/pdo"
has "plugin install leaves a foreign pdo alone" "$("$PC/0.9.0/bin/install" --bin --prefix "$T/plugbin" 2>&1)" "skip:"

# --- gh identities: the gh shim, the git credential helper, install / uninstall ---
# Own HOME / XDG dirs / global gitconfig; a stub "real gh" records GH_TOKEN and argv.
G="$T/ghid"
export HOME="$G/home" XDG_CONFIG_HOME="$G/home/.config" XDG_DATA_HOME="$G/home/.local/share" GIT_CONFIG_GLOBAL="$G/home/.gitconfig"
unset PDO_GH_IDENTITIES PDO_GH_ALLOW_SWITCH PDO_GH_SHIM PDO_GH_EXPLAIN GITHUB_TOKEN
mkdir -p "$G/real" "$G/shim2" "$HOME"
GLOG="$G/calls.log" TLOG="$G/tokens.log"; export GLOG TLOG
cat >"$G/real/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "auth token -u" ]]; then
  echo "$4" >>"$TLOG"
  [[ "$4" == ghost ]] && exit 1
  echo "tok-$4"; exit 0
fi
if [[ "$1 $2" == "auth git-credential" ]]; then cat >/dev/null; printf 'username=x-access-token\npassword=%s\n' "${GH_TOKEN:-}"; exit 0; fi
printf 'token=%s argv=%s\n' "${GH_TOKEN:-}" "$*" >>"$GLOG"
EOF
chmod +x "$G/real/gh"
cat >"$G/map" <<'EOF'
# owners for the smoke test
acme-corp  alice-work  alice@acme-corp.example  Alice Example   # work
alice      alice       alice@example.com
lone       ghost
default    alice
EOF
printf '[init]\n\tdefaultBranch = main\n[user]\n\temail = base@example.com\n[credential "https://github.com"]\n\thelper =\n\thelper = !gh auth git-credential\n' >"$GIT_CONFIG_GLOBAL"
cp "$GIT_CONFIG_GLOBAL" "$G/gitconfig.orig"
SHIMD="$XDG_DATA_HOME/project-dev-orchestration/shims"
GCFG="$XDG_CONFIG_HOME/project-dev-orchestration"
OLDPATH="$PATH"
export PATH="$SHIMD:$G/real:$OLDPATH"
out="$("$BIN/install" --gh-identities --map "$G/map" --dry-run 2>&1)"; rc=$?
eq "ghid: --dry-run exits 0" "$rc" 0
check "ghid: --dry-run writes nothing" test ! -e "$SHIMD/gh" -a ! -e "$GCFG/gh-identities"
eq "ghid: --dry-run leaves the gitconfig" "$(cmp -s "$GIT_CONFIG_GLOBAL" "$G/gitconfig.orig" && echo same)" same
out="$("$BIN/install" --gh-identities --map "$G/map" 2>&1)"; rc=$?
eq "ghid: install exits 0" "$rc" 0
check "ghid: shim installed as gh" test -x "$SHIMD/gh"
check "ghid: map installed" cmp -s "$G/map" "$GCFG/gh-identities"
has "ghid: prints the PATH line" "$out" "export PATH=\"$SHIMD:\$PATH\""
eq "ghid: one include line" "$(git config --global --get-all include.path)" "$GCFG/gitconfig-identities"
cp "$GIT_CONFIG_GLOBAL" "$G/gitconfig.installed"
"$BIN/install" --gh-identities >/dev/null 2>&1
eq "ghid: install is idempotent (gitconfig unchanged)" "$(cmp -s "$GIT_CONFIG_GLOBAL" "$G/gitconfig.installed" && echo same)" same
eq "ghid: the original entries are untouched" "$(head -c "$(wc -c <"$G/gitconfig.orig")" "$GIT_CONFIG_GLOBAL" | cmp -s - "$G/gitconfig.orig" && echo same)" same

# the shim: owner detection
rm -f "$GLOG" "$TLOG"
last() { tail -1 "$GLOG" 2>/dev/null; }
gh pr list -R acme-corp/widget;                        eq "shim: -R owner/repo" "$(last)" "token=tok-alice-work argv=pr list -R acme-corp/widget"
gh pr list --repo=alice/notes;                         eq "shim: --repo=owner/repo" "$(last)" "token=tok-alice argv=pr list --repo=alice/notes"
gh issue list -Racme-corp/widget;                      has "shim: -Rowner/repo" "$(last)" "token=tok-alice-work"
gh pr list -R github.com/acme-corp/widget;             has "shim: -R HOST/OWNER/REPO" "$(last)" "token=tok-alice-work"
gh pr view https://github.com/alice/notes/pull/1 -R acme-corp/widget; has "shim: -R beats a URL" "$(last)" "token=tok-alice-work"
gh repo clone acme-corp/widget;                        has "shim: gh repo <sub> OWNER/REPO" "$(last)" "token=tok-alice-work"
gh api repos/acme-corp/widget/pulls;                   has "shim: api repos/OWNER/" "$(last)" "token=tok-alice-work"
gh api /orgs/acme-corp/teams;                          has "shim: api /orgs/OWNER/" "$(last)" "token=tok-alice-work"
gh api -X GET repos/ACME-CORP/widget;                  has "shim: owners are case-insensitive" "$(last)" "token=tok-alice-work"
gh api graphql -f query='query { repository(owner: "acme-corp", name: "w") { id } }'; has "shim: GraphQL owner:\"X\"" "$(last)" "token=tok-alice-work"
gh api graphql -f query='query { user(login:"alice") { id } }'; has "shim: GraphQL login:\"X\"" "$(last)" "token=tok-alice"
gh api graphql -F owner=acme-corp -f query='query($owner: String!) { x }'; has "shim: GraphQL owner= field" "$(last)" "token=tok-alice-work"
gh project item-list 3 --owner acme-corp;              has "shim: project --owner" "$(last)" "token=tok-alice-work"
gh project list --owner=alice;                         has "shim: project --owner=" "$(last)" "token=tok-alice"
gh pr view https://github.com/acme-corp/widget/pull/3; has "shim: a github.com URL" "$(last)" "token=tok-alice-work"
gh browse https://github.com/orgs/acme-corp/projects/1; has "shim: an orgs/ URL names the org" "$(last)" "token=tok-alice-work"
gh pr list -R stranger/thing;                          has "shim: unmapped owner = default" "$(last)" "token=tok-alice"
mkdir -p "$G/repos"
for f in https:https://github.com/acme-corp/widget.git ssh:git@github.com:acme-corp/widget.git sshurl:ssh://git@github.com/acme-corp/widget.git \
         alice:https://github.com/alice/notes.git other:https://github.com/acme-corpx/widget.git; do
  git init -q "$G/repos/${f%%:*}"; git -C "$G/repos/${f%%:*}" remote add origin "${f#*:}"
done
(cd "$G/repos/https" && gh issue list);  eq "shim: origin remote (https)" "$(last)" "token=tok-alice-work argv=issue list"
(cd "$G/repos/ssh" && gh issue list);    has "shim: origin remote (git@ ssh)" "$(last)" "token=tok-alice-work"
(cd "$G/repos/sshurl" && gh issue list); has "shim: origin remote (ssh://)" "$(last)" "token=tok-alice-work"
(cd "$G/repos/other" && gh issue list);  has "shim: an owner prefix is not the owner" "$(last)" "token=tok-alice argv"
(cd "$G/repos/alice" && gh pr list -R acme-corp/widget); has "shim: -R beats the origin remote" "$(last)" "token=tok-alice-work"
(cd "$G" && gh issue list);              has "shim: no owner anywhere = default" "$(last)" "token=tok-alice argv"
eq "shim: PDO_GH_EXPLAIN" "$(cd "$G/repos/ssh" && PDO_GH_EXPLAIN=1 gh status 2>&1 | cut -d' ' -f1-4)" "owner=acme-corp rule=origin login=alice-work via=map"
grep -v '^default' "$G/map" >"$G/map-nodefault"
PDO_GH_IDENTITIES="$G/map-nodefault" gh pr list -R stranger/thing; eq "shim: no match, no default = the active account" "$(last)" "token= argv=pr list -R stranger/thing"
gh pr list -R lone/x 2>"$G/err"; eq "shim: a login without a token exits 4" "$?" 4
has "shim: ... and says which login" "$(cat "$G/err")" "'ghost'"
# pass-through: GH_TOKEN / GITHUB_TOKEN set, auth, PDO_GH_SHIM=off
: >"$TLOG"
GH_TOKEN=pinned gh pr list -R acme-corp/widget;        eq "shim: GH_TOKEN set = unchanged" "$(last)" "token=pinned argv=pr list -R acme-corp/widget"
GITHUB_TOKEN=bot gh pr list -R acme-corp/widget;       eq "shim: GITHUB_TOKEN set = unchanged" "$(last)" "token= argv=pr list -R acme-corp/widget"
eq "shim: pass-through looks up no token" "$(wc -l <"$TLOG")" 0
PDO_GH_SHIM=off gh pr list -R acme-corp/widget;        eq "shim: PDO_GH_SHIM=off = unchanged" "$(last)" "token= argv=pr list -R acme-corp/widget"
gh auth status;                                        eq "shim: other auth calls pass through" "$(last)" "token= argv=auth status"
# auth switch / login refusal
n0="$(wc -l <"$GLOG")"
gh auth switch -u alice-work 2>"$G/err"; eq "shim: gh auth switch refused (exit 3)" "$?" 3
has "shim: the refusal explains" "$(cat "$G/err")" "PDO_GH_ALLOW_SWITCH=1"
gh auth login 2>/dev/null; eq "shim: gh auth login without --hostname refused" "$?" 3
eq "shim: refused calls never reach gh" "$(wc -l <"$GLOG")" "$n0"
gh auth login --hostname github.com;                   eq "shim: gh auth login --hostname passes" "$(last)" "token= argv=auth login --hostname github.com"
PDO_GH_ALLOW_SWITCH=1 gh auth switch -u alice;         eq "shim: PDO_GH_ALLOW_SWITCH=1 allows a switch" "$(last)" "token= argv=auth switch -u alice"
# no recursion: another shim copy earlier on PATH is skipped; a shim alone fails fast
cp "$BIN/gh-identity-shim" "$G/shim2/gh"; chmod +x "$G/shim2/gh"
PATH="$SHIMD:$G/shim2:$G/real:$OLDPATH" gh pr list -R alice/notes; eq "shim: skips other shim copies on PATH" "$(last)" "token=tok-alice argv=pr list -R alice/notes"
mkdir -p "$G/tools"; for t in bash env readlink dirname head grep git timeout; do ln -sf "$(command -v "$t")" "$G/tools/$t"; done
out="$(PATH="$SHIMD:$G/shim2:$G/tools" timeout 10 gh pr list 2>&1)"; rc=$?
eq "shim: no real gh = exit 127, no loop" "$rc" 127
has "shim: ... with a message" "$out" "no real gh on PATH"
ln -sf "$SHIMD/gh" "$G/shim2/gh"
out="$(PATH="$SHIMD:$G/shim2:$G/tools" timeout 10 gh pr list 2>&1)"; eq "shim: a symlink to the shim is skipped too" "$?" 127
# the engine's pin still wins through the shim
eq "shim: with-gh-user pin passes through" "$("$BIN/with-gh-user" --user octo gh pr list -R acme-corp/widget >/dev/null; last)" "token=tok-octo argv=pr list -R acme-corp/widget"
# the review guard: agent sessions never post PR reviews as a guarded login
printf '# test rules\nacme-corp/gov alice-work all\nacme-corp/* alice-work verdicts\n' >"$G/guard"
gx() { env -u PDO_DISPATCHED -u CODEX_SANDBOX -u CODEX_SANDBOX_NETWORK_DISABLED CLAUDECODE=1 PDO_GH_REVIEW_GUARD_FILE="$G/guard" "$@"; }
n0="$(wc -l <"$GLOG")"
gx env GH_TOKEN=tok-alice-work gh pr review 5 --approve -R acme-corp/gov 2>"$G/err"; eq "guard: approve on a guarded repo as the login = exit 5" "$?" 5
has "guard: ... says to comment instead" "$(cat "$G/err")" "gh pr comment"
has "guard: ... and names the browser" "$(cat "$G/err")" "in the browser"
gx env GH_TOKEN=tok-alice-work gh pr review 5 -c -b hi -R acme-corp/gov 2>/dev/null; eq "guard: scope all refuses a comment review" "$?" 5
gx env GH_TOKEN=tok-alice-work gh pr review https://github.com/acme-corp/gov/pull/5 -r -b no 2>/dev/null; eq "guard: the repo from a PR URL" "$?" 5
gx env GH_TOKEN=tok-alice-work gh api repos/acme-corp/gov/pulls/5/reviews -f event=COMMENT -f body=x 2>/dev/null; eq "guard: reviews API (fields imply POST)" "$?" 5
gx env GH_TOKEN=tok-alice-work gh api -X POST repos/acme-corp/gov/pulls/5/comments -f body=x 2>/dev/null; eq "guard: scope all refuses a review comment" "$?" 5
gx env GH_TOKEN=tok-alice-work gh api repos/acme-corp/widget/pulls/5/reviews/9/events -f event=APPROVE 2>/dev/null; eq "guard: submitting a pending review as APPROVE" "$?" 5
gx env GH_TOKEN=tok-alice-work gh pr review 5 --approve -R acme-corp/widget 2>/dev/null; eq "guard: scope verdicts refuses approve" "$?" 5
gx env GH_TOKEN=tok-alice-work gh api graphql -f query='mutation { addPullRequestReview(input: {pullRequestId: "x", event: APPROVE}) { clientMutationId } }' 2>/dev/null
eq "guard: a GraphQL review mutation (repo unknown)" "$?" 5
gx env GH_TOKEN=tok-alice-work PDO_GH_SHIM=off gh pr review 5 --approve -R acme-corp/gov 2>/dev/null; eq "guard: PDO_GH_SHIM=off doesn't step around it" "$?" 5
(cd "$G/repos/https" && gx gh pr review 3 --approve 2>/dev/null); eq "guard: the map's login, repo from origin" "$?" 5
env -u CLAUDECODE PDO_DISPATCHED=1 PDO_GH_REVIEW_GUARD_FILE="$G/guard" GH_TOKEN=tok-alice-work gh pr review 5 --approve -R acme-corp/gov 2>/dev/null
eq "guard: an engine-launched agent (PDO_DISPATCHED)" "$?" 5
eq "guard: refused calls never reach gh" "$(wc -l <"$GLOG")" "$n0"
gx env GH_TOKEN=tok-alice-work gh pr review 5 -c -b hi -R acme-corp/widget; has "guard: scope verdicts lets a comment review through" "$(last)" "argv=pr review 5 -c -b hi -R acme-corp/widget"
gx env GH_TOKEN=tok-alice-work gh api repos/acme-corp/widget/pulls/5/reviews -f body=x; has "guard: ... and a pending review" "$(last)" "argv=api repos/acme-corp/widget/pulls/5/reviews"
gx env GH_TOKEN=tok-alice-work gh api repos/acme-corp/gov/pulls/5/reviews; has "guard: reading reviews is fine" "$(last)" "argv=api repos/acme-corp/gov/pulls/5/reviews"
gx env GH_TOKEN=tok-bot gh pr review 5 --approve -R acme-corp/gov; has "guard: another login's token (a bot) passes" "$(last)" "token=tok-bot argv=pr review"
gx gh pr review 5 --approve -R alice/notes; has "guard: an unguarded repo passes" "$(last)" "token=tok-alice argv=pr review 5 --approve -R alice/notes"
env -u CLAUDECODE -u PDO_DISPATCHED PDO_GH_REVIEW_GUARD_FILE="$G/guard" GH_TOKEN=tok-alice-work gh pr review 5 --approve -R acme-corp/gov
has "guard: the person's own shell passes" "$(last)" "argv=pr review 5 --approve -R acme-corp/gov"
gx env GH_TOKEN=tok-alice-work gh pr comment 5 -b hi -R acme-corp/gov; has "guard: a PR comment is not a review" "$(last)" "argv=pr comment 5"
# install writes the rules from each project's GH_REVIEW_GUARD (login = its GH_USER)
mkdir -p "$G/gcfg/projects"
printf 'ORG="acme-corp"\nGH_USER="alice-work"\ndeclare -A REPO_ROOT=([gov]="%s")\nGH_REVIEW_GUARD=("acme-corp/gov" "acme-corp/*=verdicts")\n' "$G/repos/https" >"$G/gcfg/projects/guarded.env"
PDO_CONFIG_DIRS="$G/gcfg" "$BIN/install" --review-guard >/dev/null 2>&1
eq "guard: install --review-guard writes the rules" "$(grep -v '^#' "$GCFG/gh-review-guard")" "$(printf 'acme-corp/* alice-work verdicts\nacme-corp/gov alice-work all')"
eq "guard: project-env lists GH_REVIEW_GUARD" "$(PDO_CONFIG_DIRS="$G/gcfg" "$BIN/project-env" --project guarded GH_REVIEW_GUARD)" "acme-corp/gov acme-corp/*=verdicts"
out="$(cd "$G/repos/https" && "$BIN/install" --gh-identities --check 2>&1)"
has "guard: --check flags rules that no longer match the projects" "$out" "STALE: the review guard"
rm -f "$GCFG/gh-review-guard"

# git: per-owner credentials (a real `git credential fill`) and per-owner user.email
gcred() {  # gcred <dir> <path>: username:password git answers for https://github.com/<path>
  (cd "$1" && printf 'protocol=https\nhost=github.com\npath=%s\n\n' "$2" | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null \
    | awk -F= '/^username=/{u=$2} /^password=/{p=$2} END{print u ":" p}')
}
eq "git: https remote, its owner" "$(gcred "$G/repos/https" acme-corp/widget.git)" "alice-work:tok-alice-work"
eq "git: ssh remote repo, https URL of its owner" "$(gcred "$G/repos/ssh" acme-corp/widget.git)" "alice-work:tok-alice-work"
eq "git: another owner from the same repo" "$(gcred "$G/repos/https" alice/notes.git)" "alice:tok-alice"
eq "git: outside any repo (clone)" "$(gcred "$G" acme-corp/new.git)" "alice-work:tok-alice-work"
eq "git: an owner prefix is not the owner (default)" "$(gcred "$G" acme-corpx/widget.git)" "alice:tok-alice"
eq "git: unmapped owner = default" "$(gcred "$G" stranger/x.git)" "alice:tok-alice"
eq "git: includeIf email (https remote)" "$(git -C "$G/repos/https" config user.email)" "alice@acme-corp.example"
eq "git: includeIf name (https remote)" "$(git -C "$G/repos/https" config user.name)" "Alice Example"
eq "git: includeIf email (git@ remote)" "$(git -C "$G/repos/ssh" config user.email)" "alice@acme-corp.example"
eq "git: includeIf email (ssh:// remote)" "$(git -C "$G/repos/sshurl" config user.email)" "alice@acme-corp.example"
eq "git: second owner's email" "$(git -C "$G/repos/alice" config user.email)" "alice@example.com"
eq "git: other owners keep the global email" "$(git -C "$G/repos/other" config user.email)" "base@example.com"
eq "git: the env pin (with-gh-user) beats the owner helper" "$(cd "$G/repos/https" && printf 'protocol=https\nhost=github.com\npath=acme-corp/w.git\n\n' \
  | GIT_TERMINAL_PROMPT=0 "$BIN/with-gh-user" --user octo git credential fill 2>/dev/null | sed -n 's/^password=//p')" "tok-octo"
# helper order: a github.com helper appended after the include (a later `gh auth setup-git`)
LATE='[credential "https://github.com"]\n\thelper =\n\thelper = "!f() { echo username=late; echo password=late; }; f"\n'
printf "$LATE" >>"$GIT_CONFIG_GLOBAL"
{ cat "$G/gitconfig.orig"; printf "$LATE"; } >"$G/gitconfig.late"
eq "git: a later github.com reset overrides (the problem)" "$(gcred "$G/repos/https" acme-corp/widget.git)" "late:late"
"$BIN/install" --gh-identities >/dev/null 2>&1
eq "git: re-install moves the include below it" "$(gcred "$G/repos/https" acme-corp/widget.git)" "alice-work:tok-alice-work"
eq "git: still one include line" "$(git config --global --get-all include.path | wc -l)" 1
# --check / --status / fleet
out="$(cd "$G/repos/https" && "$BIN/install" --gh-identities --check 2>&1)"; rc=$?
eq "ghid --check: exit 0 when all is well" "$rc" 0
has "ghid --check: owner -> login" "$out" "owner acme-corp (origin) -> login alice-work (map)"
has "ghid --check: email" "$out" "<alice@acme-corp.example>"
has "ghid --check: git answers as the login" "$out" "username alice-work"
has "ghid --check: shim active" "$out" "shim: active"
out="$(cd "$G/repos/https" && PATH="$G/real:$SHIMD:$OLDPATH" "$BIN/install" --gh-identities --check 2>&1)"; rc=$?
eq "ghid --check: shim not first = exit 1" "$rc" 1
has "ghid --check: says so" "$out" "not first on PATH"
eq "ghid --status" "$("$BIN/install" --gh-identities --status)" "shim active; map: acme-corp->alice-work, alice->alice, lone->ghost; default alice"
has "fleet: gh identities line" "$("${F[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --no-queue 2>/dev/null)" "== gh identities: shim active; map: acme-corp->alice-work"
check "sysreport: gh identities line" grep -q 'gh identities: .*--gh-identities --status' "$BIN/sysreport"
# a bad map is refused
printf 'acme-corp\n' >"$G/badmap"
"$BIN/install" --gh-identities --map "$G/badmap" >/dev/null 2>&1; eq "ghid: a malformed map is refused" "$?" 1
check "ghid: ... and the installed map is kept" cmp -s "$G/map" "$GCFG/gh-identities"
# uninstall
out="$("$BIN/install" --gh-identities --uninstall 2>&1)"; rc=$?
eq "ghid --uninstall: exit 0" "$rc" 0
check "ghid --uninstall: shim removed" test ! -e "$SHIMD/gh"
check "ghid --uninstall: helper and git files removed" test ! -e "$GCFG/gitconfig-identities" -a ! -e "$GCFG/gitconfig-identities.d" \
  -a ! -e "$XDG_DATA_HOME/project-dev-orchestration/gh-identity-credential"
check "ghid --uninstall: the map is kept" test -f "$GCFG/gh-identities"
eq "ghid --uninstall: only the include line is gone" "$(cmp -s "$GIT_CONFIG_GLOBAL" "$G/gitconfig.late" && echo same || diff "$G/gitconfig.late" "$GIT_CONFIG_GLOBAL")" same
"$BIN/install" --gh-identities --uninstall >/dev/null 2>&1; eq "ghid --uninstall: twice is fine" "$?" 0
eq "ghid --status after uninstall" "$("$BIN/install" --gh-identities --status)" "shim not installed; map: acme-corp->alice-work, alice->alice, lone->ghost; default alice"
export PATH="$OLDPATH"


# --- ext-worker: Codex and agy workers behind an allowlist, a secret scan and a scrubbed env ---
X="$T/ext"; mkdir -p "$X/bin" "$X/state"
cat >"$X/bin/codex" <<'EOF'
#!/usr/bin/env bash
# the worker env is scrubbed, so the test switches the login type with a file, not a variable
f="$(dirname "$0")/../codex-login"; [[ "$1 $2" == "login status" ]] && { if [[ -f "$f" ]]; then cat "$f"; else echo "Logged in using ChatGPT"; fi; exit 0; }
exit 0
EOF
cat >"$X/bin/agy" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == usage ]] && { echo '{}'; exit 0; }
exit 0
EOF
cat >"$X/bin/usage-limits" <<'EOF'
#!/usr/bin/env bash
cat "$SMOKE_USAGE"
EOF
chmod +x "$X/bin/"*
git init -q -b main "$X/good"; git -C "$X/good" remote add origin https://github.com/someone/good.git
echo hi >"$X/good/README.md"; git -C "$X/good" add .; git -C "$X/good" -c user.email=t@t -c user.name=t commit -qm init
git init -q -b main "$X/corp"; git -C "$X/corp" remote add origin https://github.com/BigCorp/secret.git
echo hi >"$X/corp/README.md"; git -C "$X/corp" add .; git -C "$X/corp" -c user.email=t@t -c user.name=t commit -qm init
git init -q -b main "$X/leaky"; git -C "$X/leaky" remote add origin https://github.com/someone/leaky.git
echo 'KEY=x' >"$X/leaky/prod.env"; echo hi >"$X/leaky/README.md"; git -C "$X/leaky" add .; git -C "$X/leaky" -c user.email=t@t -c user.name=t commit -qm init
echo 'Fix the README typo.' >"$X/brief.md"
XW=(env PDO_STATE_DIR="$X/state" PATH="$X/bin:$PATH" EXT_READY_WAIT=2 SMOKE_HERDR_NEW=wX)
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "readme fix" 2>&1)"; rc=$?
eq "ext-worker: no allowlist -> refused (off by default)" "$rc" 3
has "ext-worker: ... and says it is off" "$out" "external workers are off"
cat >"$T/cfg-a/ext-workers.allow" <<EOF
# test allowlist
allow $X/good codex,agy
allow $X/corp codex
allow $X/leaky codex
deny-origin github\.com/bigcorp/
EOF
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X" --brief "$X/brief.md" --name "parent" 2>&1)"; rc=$?
eq "ext-worker: a parent folder isn't a repo on the allowlist -> refused" "$rc" 3
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/corp" --brief "$X/brief.md" --name "corp" 2>&1)"; rc=$?
eq "ext-worker: a denied origin is refused even when allowed" "$rc" 3
has "ext-worker: ... and says why" "$out" "deny-origin"
out="$("${XW[@]}" "$BIN/ext-worker" launch agy --repo "$X/good" --brief "$X/brief.md" --name "agy1" 2>&1)"; rc=$?
eq "ext-worker: agy is refused until a filesystem sandbox exists" "$rc" 3
has "ext-worker: ... and says why" "$out" "outside its workspace"
sed -i "s#^allow $X/good codex,agy#allow $X/good agy#" "$T/cfg-a/ext-workers.allow"
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "notallowed" 2>&1)"; rc=$?
eq "ext-worker: a tool not allowed for that repo is refused" "$rc" 3
er() { rm -f "$X/ran"; "${XW[@]}" PATH="$X/revbin:$PATH" "$BIN/ext-review" codex --worktree "$1" --diff "$X/brief.md" --prompt-file "$X/brief.md" --out "$X/review.md" >"$X/er.out" 2>&1; echo "$? $(test -e "$X/ran" && echo ran || echo "not run")"; }
mkdir -p "$X/revbin" "$X/plain"; printf '#!/bin/sh\ntouch %s\necho "{}"\n' "$X/ran" >"$X/revbin/codex"; chmod +x "$X/revbin/codex"
eq "ext-review: a repo that isn't allowed for codex is refused, and codex never starts" "$(er "$X/good")" "3 not run"
sed -i "s#^allow $X/good agy#allow $X/good codex,agy#" "$T/cfg-a/ext-workers.allow"
git -C "$X/good" worktree add -q --detach "$X/good-review" HEAD
eq "ext-review: an allowed repo's review worktree runs; a denied origin, a parent folder, and a folder outside git don't" "$(er "$X/good-review"); $(er "$X/corp"); $(er "$X"); $(er "$X/plain")" "0 ran; 3 not run; 3 not run; 3 not run"
git -C "$X/good" remote rename origin away; eq "ext-review: a repo whose origin can't be read is refused" "$(er "$X/good-review")" "3 not run"; git -C "$X/good" remote rename away origin
mv "$T/cfg-a/ext-workers.allow" "$T/cfg-a/xw.keep"; eq "ext-review: without a list it is off" "$(er "$X/good")" "3 not run"; mv "$T/cfg-a/xw.keep" "$T/cfg-a/ext-workers.allow"
git -C "$X/good" worktree remove --force "$X/good-review"
: >"$SMOKE_LOG"; out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/leaky" --brief "$X/brief.md" --name "leaky" 2>&1)"; rc=$?
eq "ext-worker: a secret-looking file in the worktree -> refused" "$rc" 3
has "ext-worker: ... named, never its contents" "$out" "prod.env"
check "ext-worker: ... the contents aren't printed" bash -c '! grep -q "KEY=x" <<<"$0"' "$out"
check "ext-worker: ... the worktree and branch are rolled back" bash -c "test ! -e '$X/leaky-worktrees/ext-codex-leaky' && ! git -C '$X/leaky' show-ref --quiet refs/heads/ext/codex/leaky"
eq "ext-worker: ... and no tab was opened" "$(grep -c 'pane run\|tab create\|workspace create' "$SMOKE_LOG")" 0
printf 'Also read %s/corp/README.md\n' "$X" >"$X/brief-out.md"
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief-out.md" --name "outside" 2>&1)"; rc=$?
eq "ext-worker: a brief pointing outside the repo is refused" "$rc" 3
printf 'use key AKIAABCDEFGHIJKLMNOP\n' >"$X/brief-key.md"
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief-key.md" --name "key" 2>&1)"; rc=$?
eq "ext-worker: a brief with a key in it is refused" "$rc" 3
echo "Logged in using an API key" >"$X/codex-login"
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "apikey" --dry-run 2>&1)"; rc=$?
rm "$X/codex-login"
eq "ext-worker: codex not on a ChatGPT subscription -> refused" "$rc" 3
out="$("${XW[@]}" "$BIN/ext-worker" launch agy --repo "$X/good" --brief "$X/brief.md" --name "rev" --role review 2>&1)"; rc=$?
eq "ext-worker: agy doesn't take the review role by default" "$rc" 3
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "qc" --role qc 2>&1)"; rc=$?
eq "ext-worker: qc is phase 2" "$rc" 3
echo '{"result":{"agents":[{"pane_id":"wX:p1","agent":"codex","agent_status":"idle"}]}}' >"$X/agents.json"
: >"$SMOKE_LOG"; out="$("${XW[@]}" SMOKE_HERDR_AGENTS="$X/agents.json" OPENAI_API_KEY=sk-should-not-pass GH_TOKEN=ghp_nope \
  "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "readme fix" 2>&1)"; rc=$?
eq "ext-worker: an allowed repo -> started" "$rc" 0
check "ext-worker: ... in its own worktree on ext/codex/<slug>" bash -c "test -d '$X/good-worktrees/ext-codex-readme-fix' && git -C '$X/good' show-ref --quiet refs/heads/ext/codex/readme-fix"
check "ext-worker: ... in a visible tab named '<name> (Codex)' in 'External workers'" bash -c "grep -q 'workspace create .*--label External workers' '$SMOKE_LOG' && grep -q 'tab rename wX:t1 readme fix (Codex)' '$SMOKE_LOG'"
S="$X/state/ext-workers/readme-fix.sh"
check "ext-worker: ... the tab runs its launcher script" grep -q "herdr pane run wX:p1 bash $S" "$SMOKE_LOG"
check "ext-worker: ... codex runs under env -i, workspace-write" grep -q "exec env -i .* codex -C .* -s workspace-write -a on-request" "$S"
check "ext-worker: ... API keys and tokens don't pass" bash -c '! grep -qE "OPENAI_API_KEY|GH_TOKEN|sk-should" "$0"' "$S"
check "ext-worker: ... git can't push (no credential helper, no ssh, no gh config)" bash -c 'grep -q "GIT_CONFIG_VALUE_0=" "$0" && grep -q "GIT_SSH_COMMAND=/bin/false" "$0" && grep -q "GH_CONFIG_DIR=" "$0"' "$S"
check "ext-worker: ... the brief goes through a file, with the worker rules" grep -q "never push\|cannot push" "$X/state/ext-workers/readme-fix.prompt"
eq "ext-worker list: shows it, with its tool" "$("${XW[@]}" "$BIN/ext-worker" list | jq -r '"\(.tool) \(.role) \(.tab)"')" "codex build readme fix (Codex)"
out="$("${XW[@]}" "$BIN/ext-worker" launch codex --repo "$X/good" --brief "$X/brief.md" --name "readme fix" 2>&1)"; rc=$?
eq "ext-worker: the same name twice is refused" "$rc" 3
echo '{"tools":[{"name":"Codex CLI","window":"codex 5h","used_pct":40},{"name":"Codex CLI","window":"codex 168h","used_pct":20},
 {"name":"Antigravity","window":"Gemini Models 5h","used_pct":10},{"name":"Antigravity","window":"Gemini Models weekly","used_pct":30}]}' >"$X/usage.json"
XP=(env PATH="$X/bin:$PATH" SMOKE_USAGE="$X/usage.json")
eq "ext-worker pick: agy is never picked while blocked" "$("${XP[@]}" "$BIN/ext-worker" pick --role build | jq -r '.pick, (.candidates[] | select(.tool == "agy") | .ok)' | paste -sd' ')" "codex false"
eq "ext-worker pick: only tools the repo allows" "$("${XP[@]}" "$BIN/ext-worker" pick --role build --repo "$X/corp" | jq -c '[.candidates[].tool]')" '["codex"]'
sed -i 's/"window":"codex 168h","used_pct":20/"window":"codex 168h","used_pct":85/' "$X/usage.json"
"${XP[@]}" "$BIN/ext-worker" pick --role build >/dev/null; eq "ext-worker pick: past 80% weekly -> nothing to pick, exit 3" "$?" 3
sed -i 's/"window":"codex 168h","used_pct":85/"window":"codex 168h","used_pct":20/; s/"window":"codex 5h","used_pct":40/"window":"codex 5h","used_pct":95/' "$X/usage.json"
eq "ext-worker pick: past 90% of 5h -> skipped, with why" "$("${XP[@]}" "$BIN/ext-worker" pick --role build | jq -r '.candidates[] | select(.tool == "codex") | .why')" "5h 95% >= 90%"
rm "$T/cfg-a/ext-workers.allow"

# --- special teams (TEAM_KIND=special): one lead, its issues and STATUS.md; no pipeline ---
SC="$T/special-cfg" SS="$T/special-state" SB="$T/special-bad"
mkdir -p "$SC/projects" "$SS" "$SB/projects"
git clone -q "$T/origin.git" "$T/repos/notes"
printf '# Zeta status\n' >"$T/repos/notes/STATUS.md"
git -C "$T/repos/notes" add STATUS.md && git -C "$T/repos/notes" commit -qm "status: start"
cat >"$SC/projects/zeta.env" <<EOF
ORG="zeta"
TEAM_KIND=special
declare -A REPO_ROOT=([notes]="$T/repos/notes")
MANAGER="Zeta Lead"
TEAM_HOME="Zeta"
LABEL_NEEDS_HUMAN="needs-owner"
TEAM_PARENT="zlead"
EOF
git init -q "$T/repos/zlocal" && git -C "$T/repos/zlocal" commit -q --allow-empty -m init
printf 'ORG="zeta"\nTEAM_KIND=special\ndeclare -A REPO_ROOT=([zlocal]="%s")\nMANAGER="Zlocal Lead"\nTEAM_PARENT="zeta"\n' "$T/repos/zlocal" >"$SC/projects/zlocal.env"
printf 'ORG=x\nTEAM_KIND=special\ndeclare -A REPO_ROOT=([a]=/tmp [b]=/tmp)\nMANAGER=L\n' >"$SB/projects/two.env"
printf 'ORG=x\nTEAM_KIND=odd\ndeclare -A REPO_ROOT=([a]=/tmp)\n' >"$SB/projects/odd.env"
Z=(env PDO_CONFIG_DIRS="$SC" PDO_STATE_DIR="$SS" PDO_INBOX="$SS/inbox")
eq "special: project-env TEAM_KIND, PRIMARY_REPO from its one repo, CONTROL_DIR = the repo" \
  "$("${Z[@]}" "$BIN/project-env" --project zeta TEAM_KIND) $("${Z[@]}" "$BIN/project-env" --project zeta PRIMARY_REPO) $("${Z[@]}" "$BIN/project-env" --project zeta CONTROL_DIR)" \
  "special notes $T/repos/notes"
eq "special: config JSON carries kind, skill, status file and label" \
  "$("${Z[@]}" "$BIN/pdo-config" --project zeta --json | jq -c '[.team_kind, .special_team_skill, .status_file, .label_needs_human]')" \
  '["special","/pdo:project-special-team","STATUS.md","needs-owner"]'
eq "special: a full project's kind is full" "$("$BIN/pdo-config" --project acme --json | jq -r .team_kind)" full
out="$(PDO_CONFIG_DIRS="$SB" "$BIN/project-env" --project two TEAM_KIND 2>&1)"; rc=$?
has "special: two repos are refused" "$rc $out" "exactly one repo"
out="$(PDO_CONFIG_DIRS="$SB" "$BIN/project-env" --project odd TEAM_KIND 2>&1)"; rc=$?
has "special: an unknown TEAM_KIND is refused" "$rc $out" "TEAM_KIND must be full, special, category or epic"
for cmd in "queue" "watch" "team-up" "start-orchestrator" "start-agent-qc" "start-qc" "start-design-lead" "spawn notes 1"; do
  out="$("${Z[@]}" "$BIN"/$cmd --project zeta 2>&1)"; rc=$?
  has "special: $cmd refuses (exit 3)" "$rc $out" "3 "
  has "special: ... $cmd names the special team" "$out" "special team"
done
check "special: a refused spawn is no spawn failure" bash -c '! grep -q "\"notes\"" "$0/spawn-failures.jsonl" 2>/dev/null' "$SS"
echo '{"result":{"workspaces":[]}}' >"$T/z-ws0.json"
echo '{"result":{"agents":[{"agent":"claude","pane_id":"wZ:p1","workspace_id":"wZ","agent_status":"idle"}]}}' >"$T/z-agents.json"
: >"$SMOKE_LOG"; out="$("${Z[@]}" SMOKE_HERDR_WS="$T/z-ws0.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" SMOKE_HERDR_NEW=wZ "$BIN/start-manager" --project zeta 2>&1)"; rc=$?
eq "special: start-manager opens the lead" "$rc" 0
check "special: ... in its home, in the repo" grep -q "herdr workspace create --cwd $T/repos/notes --label Zeta" "$SMOKE_LOG"
check "special: ... running the special-team skill" grep -q "pane run wZ:p1 .*project-special-team\\\\ project=zeta" "$SMOKE_LOG"
# team-refresh: the lead "Zeta Lead" is a workspace slot (no tab data in the fake)
echo '{"result":{"workspaces":[{"label":"Zeta Lead","workspace_id":"wZ","agent_status":"idle"}]}}' >"$T/z-ws.json"
printf '● HANDOFF-READY ab12cd\n\n' >"$T/z-ready.txt"
printf '● Which one?\n  1. this\n  Enter to select\n' >"$T/z-question.txt"
ZR=(env PDO_CONFIG_DIRS="$SC" PDO_STATE_DIR="$SS" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json"
    TEAM_REFRESH_POLL_SEC=0.05 TEAM_REFRESH_SETTLE_SEC=0 TEAM_REFRESH_TOKEN=ab12cd)
out="$("${ZR[@]}" "$BIN/team-refresh" acme 2>&1)"; eq "team-refresh: a full project is refused" "$?" 2
out="$("${ZR[@]}" SMOKE_HERDR_WS="$T/z-ws0.json" "$BIN/team-refresh" zeta 2>&1)"; rc=$?
has "team-refresh: no lead running -> skipped" "$rc $out" "0 "
has "team-refresh: ... says so" "$out" "isn't running"
: >"$SMOKE_LOG"; out="$("${ZR[@]}" SMOKE_HERDR_SCREEN="$T/z-question.txt" "$BIN/team-refresh" zeta 2>&1)"; rc=$?
eq "team-refresh: a question on screen -> refused, exit 4" "$rc" 4
check "team-refresh: ... nothing typed" bash -c '! grep -q "agent prompt" "$0"' "$SMOKE_LOG"
sed 's/"idle"/"working"/g' "$T/z-ws.json" >"$T/z-ws-busy.json"; sed 's/"idle"/"working"/g' "$T/z-agents.json" >"$T/z-agents-busy.json"
out="$("${ZR[@]}" SMOKE_HERDR_WS="$T/z-ws-busy.json" SMOKE_HERDR_AGENTS="$T/z-agents-busy.json" "$BIN/team-refresh" zeta --if-idle 2>&1)"; rc=$?
has "team-refresh --if-idle: a working lead is skipped" "$rc $out" "skip: Zeta Lead: it is working"
out="$(python3 -B "$BIN/../tests/issue.py" "$BIN/.." "$T" 2>&1)"
eq "triage and issue: every case with a made-up GitHub" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "85 "
out="$(python3 -B "$BIN/../tests/issuewrite.py" "$BIN/.." "$T" 2>&1)"
eq "issue change and new: every case with a made-up GitHub" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "167 "
out="$(python3 -B "$BIN/../tests/issuequeue.py" "$BIN/.." "$T" 600 2>&1)"
eq "issue change: every start that a change brings is named, measured by the queue" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "2 "
out="$(python3 -B "$BIN/../tests/p4.py" "$BIN/.." "$T" 2>/dev/null)"
eq "p4: every case with a made-up GitHub" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "80 "
out="$(python3 -B "$BIN/../tests/team.py" "$BIN/.." "$T" 2>/dev/null)"
eq "team: every case with made-up teams and a stand-in for herdr" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "129 "
eq "triage, issue: a wrong call, exit 2" "$("$BIN/issue" show nonsense --json 2>/dev/null | jq -r .result) $("$BIN/issue" show nonsense --json >/dev/null 2>&1; echo $?) $("$BIN/triage" list --project none-such --json >/dev/null 2>&1; echo $?)" "usage 2 2"
out="$(python3 -B "$BIN/../tests/teamrefresh.py" "$BIN/.." "$T" 2>&1)"
eq "team-refresh: every case with a made-up lead" "$(grep -c '^ok' <<<"$out") $(grep -v '^ok' <<<"$out")" "32 "
jq -n '{at: (now | floor), token: "ab12cd", lead: "Zeta Lead"}' >"$SS/zeta-team-refresh.json"
out="$("${ZR[@]}" SMOKE_HERDR_SCREEN="$T/z-ready.txt" "$BIN/team-refresh" --all --if-idle --min-hours 20 2>&1)"; rc=$?
has "team-refresh --all --min-hours: refreshed just now -> skipped" "$rc $out" "0 "
has "team-refresh --all --min-hours: ... says when" "$out" "skip: refreshed 0.0h ago"
eq "team-refresh --all: a team with TEAM_REFRESH=0 is left alone" "$("${ZR[@]}" TEAM_REFRESH=0 SMOKE_HERDR_SCREEN="$T/z-ready.txt" "$BIN/team-refresh" --all --if-idle 2>&1)" ""
echo '[{"number":4,"title":"pick a backup target","url":"https://github.com/zeta/notes/issues/4"}]' >"$T/zeta-needs.json"
out="$("${Z[@]}" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" PDO_FLEET_MEM_AVAIL_MB=20000 PDO_FLEET_WEEKLY=10 PDO_FLEET_FIVE_HOUR=5 \
  PDO_FLEET_DISK_FREE_MB=100000 PDO_FLEET_SWAP_TOTAL_MB=0 PDO_FLEET_SWAP_USED_MB=0 "$BIN/fleet" --json 2>/dev/null)"
eq "fleet: a special team's kind, needs-human count and queue" \
  "$(jq -c '.projects[0] | [.kind, .special.needs_human.label, .special.needs_human.count, .queue.error]' <<<"$out")" \
  '["special","needs-owner",1,"special team: no queue"]'
eq "fleet: ... STATUS.md age from its last commit" "$(jq -c '.projects[0].special.status_file | [.file, .committed, (.age_hours < 1), .uncommitted_changes]' <<<"$out")" '["STATUS.md",true,true,false]'
eq "fleet: ... no advice for it" "$(jq -c '.advice | keys' <<<"$out")" '[]'
eq "fleet: ... its needs-human issues wait on you" "$(jq -c '[.waiting_on_you[] | select(.project == "zeta") | "\(.why) \(.item)"]' <<<"$out")" '["needs you (needs-owner) notes#4"]'
out="$("${Z[@]}" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" 2>/dev/null)"
has "fleet text: a compact special-team line" "$out" "special team (notes): 1 open needs-owner issue(s); STATUS.md updated"
eq "fleet: TEAM_PARENT groups teams (parent, children); a repo with no origin lists no issues, without a warning" \
  "$("${Z[@]}" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --json 2>"$T/zl.err" | jq -c '[.projects[] | select(.project | startswith("z")) | [.project, .parent, .children, .special.needs_human.note]]') $(grep -c zlocal "$T/zl.err")" \
  '[["zeta","zlead",["zlocal"],null],["zlocal","zeta",[],"no origin: work items live in the status file"]] 0'
eq "project-env TEAM_PARENT" "$("${Z[@]}" "$BIN/project-env" --project zeta TEAM_PARENT)" "zlead"

# --- epic leads (TEAM_KIND=epic): a special team for one cross-repo epic, disbanded when it ships ---
EC="$T/epic-cfg" ES="$T/epic-state"
mkdir -p "$EC/projects" "$ES"
cat >"$EC/projects/ep1.env" <<EOF
ORG="zeta"
TEAM_KIND=epic
declare -A REPO_ROOT=([notes]="$T/repos/notes")
MANAGER="Ep1 Epic Lead"
TEAM_PARENT="zeta"
LABEL_NEEDS_HUMAN="needs-owner"
EPIC_ISSUE="zeta/notes#9"
EPIC_LABEL="ep-1"
EPIC_REPOS="zeta/notes zeta/other"
EOF
E=(env PDO_CONFIG_DIRS="$EC" PDO_STATE_DIR="$ES" PDO_INBOX="$ES/inbox")
eq "epic: config JSON carries kind, the epic-lead skill and the epic" \
  "$("${E[@]}" "$BIN/pdo-config" --project ep1 --json | jq -c '[.team_kind, .special_team_skill, .epic]')" \
  '["epic","/pdo:project-epic-lead",{"issue":"zeta/notes#9","label":"ep-1","repos":["zeta/notes","zeta/other"]}]'
eq "epic: project-env EPIC_ISSUE" "$("${E[@]}" "$BIN/project-env" --project ep1 EPIC_ISSUE)" "zeta/notes#9"
for cmd in "queue" "watch" "start-design-lead" "spawn notes 1"; do
  out="$("${E[@]}" "$BIN"/$cmd --project ep1 2>&1)"; rc=$?
  has "epic: $cmd refuses (exit 3)" "$rc $out" "3 "
done
has "epic: ... naming the epic lead and its Repo Managers" "$("${E[@]}" "$BIN/spawn" notes 1 --project ep1 2>&1)" "asks each repo's Repo Manager"
out="$("${E[@]}" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --json 2>"$T/ep.err")"
eq "fleet: an epic lead's kind, generic lead/home/needs_human/status_file, no queue" \
  "$(jq -c '.projects[0] | [.kind, .parent, .lead.name, .home.issue, .home.url, .home.repo, .needs_human.count, .status_file.file, .queue.error]' <<<"$out")" \
  '["epic","zeta","Ep1 Epic Lead","zeta/notes#9","https://github.com/zeta/notes/issues/9",null,null,"STATUS.md","epic team: no queue"]'
eq "fleet: ... its needs-human items wait on you, named by repo" \
  "$(jq -c '[.waiting_on_you[] | select(.project == "ep1") | .item]' <<<"$out")" '["zeta/notes#4"]'
eq "fleet: ... a repo it can't list warns (count unknown)" "$(jq '[.warnings[] | select(test("zeta/other"))] | length' <<<"$out")" 1
has "fleet text: an epic lead line" "$("${E[@]}" SMOKE_HERDR_WS="$T/z-ws.json" SMOKE_HERDR_AGENTS="$T/z-agents.json" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" 2>/dev/null)" "epic lead (zeta/notes#9):"
eq "epic status --json" "$("${E[@]}" "$BIN/epic" status ep1 --json | jq -c '[.issue_state, .label, .lead.live, (.status_file.committed_at > 0), .disbanded]')" '["OPEN","ep-1",false,true,false]'
out="$("${E[@]}" "$BIN/epic" disband ep1 2>&1)"; rc=$?
has "epic disband: refused (exit 3) while the epic issue is open" "$rc $out" "3 epic: not disbanded: the epic hasn't shipped: zeta/notes#9 is OPEN"
out="$(PDO_CONFIG_DIRS="$SC" PDO_STATE_DIR="$SS" "$BIN/epic" status zeta 2>&1)"; rc=$?
has "epic: a project that isn't an epic lead (exit 2)" "$rc $out" "2 epic: zeta is not an epic lead"
out="$("${E[@]}" SMOKE_EPIC_STATE=CLOSED "$BIN/epic" disband ep1 --json)"; rc=$?
eq "epic disband: the epic closed -> its env moves to projects/disbanded/, recorded" \
  "$rc $(jq -c '[.issue_state, .forced, .tab]' <<<"$out") $([[ -f "$EC/projects/disbanded/ep1.env" && ! -e "$EC/projects/ep1.env" ]] && echo moved) $(jq -r .issue_state "$ES/epics/ep1.json")" \
  '0 ["CLOSED",false,"not running"] moved CLOSED'
"${E[@]}" "$BIN/project-env" --project ep1 TEAM_KIND >/dev/null 2>&1; rc=$?
eq "epic disband: ... no command loads it any more" "$rc" "1"
eq "epic restore: moves it back" "$("${E[@]}" "$BIN/epic" restore ep1 >/dev/null; "${E[@]}" "$BIN/project-env" --project ep1 TEAM_KIND) $(jq -r '.restored_at > 0' "$ES/epics/ep1.json")" "epic true"

# --- category leads (TEAM_KIND=category) and the routing map (routing.json) ---
KC="$T/cat-cfg" KS="$T/cat-state"
mkdir -p "$KC/projects" "$KS"
git clone -q "$T/origin.git" "$T/repos/intent" 2>/dev/null
mkdir -p "$T/repos/intent/intent" && printf '# Security intent\n' >"$T/repos/intent/intent/security.md"
git -C "$T/repos/intent" add intent && git -C "$T/repos/intent" commit -qm "intent: security"
git -C "$T/repos/intent" update-ref refs/remotes/origin/main HEAD   # approved = on origin/main
cat >"$KC/projects/sec.env" <<EOF
ORG="kappa"
TEAM_KIND=category
declare -A REPO_ROOT=([intent]="$T/repos/intent")
MANAGER="Sec Lead"
DESIGN_LEAD_INTENT="intent/security.md"
EOF
printf 'ORG="kappa"\ndeclare -A REPO_ROOT=([app]="%s")\n' "$T/repos/notes" >"$KC/projects/app.env"
printf '{"types": {"security": "sec"}, "fallback": {"name": "Boss"}}\n' >"$KC/routing.json"
cat >"$T/cat-route.py" <<'PYEOF'
import contextlib, importlib.machinery, importlib.util, io, json, sys


def load(name):
    mod = name.replace("-", "_")
    spec = importlib.util.spec_from_loader(mod, importlib.machinery.SourceFileLoader(mod, sys.argv[1] + "/" + name))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


dl, q = load("design-lead"), load("questions")
dl.pdo_config.lead_address = lambda name: "uds:/fake/" + name.replace(" ", "_")


def run(*argv):
    sys.argv = ["design-lead", *argv]
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = dl.main()
    return rc, json.loads(buf.getvalue())


rc, o = run("ask", "app", "5", "Encrypt at rest?", "--type", "security", "--project", "app")
print(rc, o["name"], o["kind"], o["to"])
r = [x for x in q.collect("app", slots=[]) if x["agent"] == "app#5"][0]
print(r["state"], r["type"], r["route"], r["route_to"])
rc, o = run("reply", "app", "5", "escalated", "costs money", "--project", "sec")
print(rc, o["next"]["name"], o["next"]["kind"])
print([x for x in q.collect("app", slots=[]) if x["agent"] == "app#5"])
PYEOF
K=(env PDO_CONFIG_DIRS="$KC" PDO_STATE_DIR="$KS" PDO_INBOX="$KS/inbox")
eq "category: TEAM_KIND, its Design Lead named after MANAGER, CONTROL_DIR = its home repo" \
  "$("${K[@]}" "$BIN/pdo-config" --project sec --json | jq -c '[.team_kind, .design_lead.name, .design_lead.home_repo, .control_dir == "'"$T/repos/intent"'"]')" '["category","Sec Lead","intent",true]'
eq "category: status says kind category, scope every repo, active once the intent doc is on main" \
  "$("${K[@]}" "$BIN/design-lead" status --project sec --json | jq -c '[.kind, .repos, .active]')" '["category",["*"],true]'
for cmd in queue start-manager start-orchestrator; do
  out="$("${K[@]}" "$BIN/$cmd" --project sec 2>&1)"; rc=$?
  has "category: $cmd refuses (exit 3)" "$rc $out" "3 "
done
eq "route: the type's category lead, then the fallback; no type: the fallback only" \
  "$("${K[@]}" "$BIN/route" app app --type security --json | jq -c '[.chain[] | [.kind, .name, .active]]') $("${K[@]}" "$BIN/route" app app --json | jq -c '[.chain[].name]')" \
  '[["category","Sec Lead",true],["fallback","Boss",true]] ["Boss"]'
has "route --map: names the file" "$("${K[@]}" "$BIN/route" --map --json | jq -r .file)" "cat-cfg/routing.json"
out="$("${K[@]}" "$BIN/design-lead" ask app 5 "Encrypt at rest?" --type security --project app 2>&1)"; rc=$?
has "design-lead ask: no lead running: exit 3, naming the fallback, never the human directly" "$rc $out" "3 design-lead: no lead takes this (Sec Lead isn't running)"
eq "design-lead ask: routed to the category lead; questions lists it held and routed to it; escalation goes to the next hop" "$("${K[@]}" python3 "$T/cat-route.py" "$BIN")" "0 Sec Lead category uds:/fake/Sec_Lead
held security design-lead Sec Lead
0 Boss fallback
[]"

out="$("${K[@]}" PDO_FLEET_MEM_AVAIL_MB=20000 "$BIN/fleet" --no-queue 2>&1)"; rc=$?
has "fleet text: a category lead gets a compact line and no advice (no crash)" "$rc $(grep -c Traceback <<<"$out") $out" "0 0 "
has "fleet text: ... the category lead line" "$out" "category lead (Sec Lead"

# --- resume: the engine's and agents' own comments are no reply; a gone session is a fresh restart ---
eq "watch: engine, agent and lead comments are never the human's reply; the human's are" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, sys
spec = importlib.util.spec_from_loader("w", importlib.machinery.SourceFileLoader("w", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
print([w.agent_comment(b) for b in (
    "**Design decision gate: export.** The agent has stopped and waits for you.",
    "**Open design decisions for #510, listed here so they can be answered quickly.**",
    "Status update.\n\n<!-- pdo:agent -->", "Agent QC findings (round 2)\n- x", "From widget-12 fix: done",
    "Q1=2; Q2=1", "Go with the second layout.", "Security Design Lead, answering for the human: B")])
PY
)" "[True, True, True, True, True, False, False, True]"
echo '{"repo":"widget","number":90,"name":"widget-90 gone","branch":"feat/90","session_id":"no-such-session","hibernated_at":5}' >"$T/state/agents/widget-90.json"
out="$(CLAUDE_CONFIG_DIR="$CC" "$BIN/resume-agent" widget 90 --prompt "go on" --project acme 2>&1)"; rc=$?
has "resume-agent: a gone agent whose saved session is gone is refused (exit 5), pointing at --fresh" "$rc $out" "5 resume-agent: widget#90's saved session is gone"
rm -f "$T/state/agents/widget-90.json"

# --- herdr agent names: one short form everywhere, restore-names, team-up's orchestrator check ---
an() { "$BIN/herdr-agent" agent-name "$@"; }
eq "agent-name: a name that fits is kept (32 characters included)" "$(an orchestrator-acme) $(an qc-agent-abcdefghijklmnopqrstuvw)" "orchestrator-acme qc-agent-abcdefghijklmnopqrstuvw"
LA="orchestrator-northern-lights-observatory" LB="orchestrator-northern-lights-observations"
sa="$(an "$LA")" sb="$(an "$LB")"
check "agent-name: a long name becomes one herdr accepts, keeping its start" bash -c "[[ '$sa' =~ ^orchestrator-northern-[0-9a-z-]+$ && \${#0} -le 32 ]]" "$sa"
check "agent-name: two long names with the same first 32 characters stay apart" test "${LA:0:32}" = "${LB:0:32}" -a "$sa" != "$sb"
eq "agent-name: stable, and a short form maps to itself" "$(an "$LA") $(an "$sa")" "$sa $sa"
eq "agent-name --issue: short repo as before; two long repos stay apart" \
  "$(an --issue My.Widget 12) $([[ "$(an --issue northern-lights-observatory-api 1234)" != "$(an --issue northern-lights-observatory-app 1234)" ]] && echo apart)" "mywidget-12 apart"
eq "agent-name: 5,000 long names that differ only at the end: all valid, none shared" "$(python3 - "$BIN" <<'PY'
import re, sys
sys.path.insert(0, sys.argv[1])
import pdo_herdr as h
n = [h.agent_name(f"design-lead-northern-lights-observatory-{i}") for i in range(5000)]
print(len(set(n)), all(re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", x) for x in n))
PY
)" "5000 True"

NC="$T/nm-cfg" NS="$T/nm-state"; mkdir -p "$NC/projects" "$NS"
for p in northern-lights-observatory northern-lights-observations; do
  printf 'ORG="nu"\ndeclare -A REPO_ROOT=([notes]="%s")\nMANAGER="Repo Manager (%s)"\n' "$T/repos/notes" "$p" >"$NC/projects/$p.env"
done
nmtabs() {  # nmtabs <label=agent name or -> ...: one claude tab each in workspace wH, plus intake's own workspace
  python3 - "$T" "$@" <<'PY'
import json, sys
t, items = sys.argv[1], sys.argv[2:]
tabs = [{"label": "home-dir", "number": 1, "tab_id": "wI:t1", "workspace_id": "wI", "agent_status": "idle"}]
agents = [{"agent": "claude", "workspace_id": "wI", "tab_id": "wI:t1", "pane_id": "wI:p1", "agent_status": "idle"}]
for i, it in enumerate(items, 1):
    label, name = it.rsplit("=", 1)
    tabs.append({"label": label, "number": i, "tab_id": f"wH:t{i}", "workspace_id": "wH", "agent_status": "idle"})
    a = {"agent": "claude", "workspace_id": "wH", "tab_id": f"wH:t{i}", "pane_id": f"wH:p{i}", "agent_status": "idle"}
    agents.append(a if name == "-" else dict(a, name=name))
for f, k, v in (("ws", "workspaces", [{"label": "nu", "workspace_id": "wH"}, {"label": "intake", "workspace_id": "wI"}]), ("tabs", "tabs", tabs), ("agents", "agents", agents)):
    json.dump({"result": {k: v}}, open(f"{t}/nm-{f}.json", "w"))
PY
}
N=(env PDO_CONFIG_DIRS="$NC" PDO_STATE_DIR="$NS" PDO_INBOX="$NS/inbox" SMOKE_HERDR_WS="$T/nm-ws.json" SMOKE_HERDR_TABS="$T/nm-tabs.json" SMOKE_HERDR_AGENTS="$T/nm-agents.json")
nmtabs "Orchestrator (northern-lights-observatory)=-" "Orchestrator (northern-lights-observations)=-" "Repo Manager (northern-lights-observatory)=-" \
  "Human Review (northern-lights-observatory)=my-own-name" "notes-7 fix typo=-" "someone's tab=-" "other-8 not ours=-"
: >"$SMOKE_LOG"; out="$("${N[@]}" "$BIN/restore-names" --dry-run 2>&1)"
eq "restore-names --dry-run: renames nothing" "$(grep -c 'agent rename' "$SMOKE_LOG") $(tail -1 <<<"$out")" "0 would set 5, already right 0"
: >"$SMOKE_LOG"; out="$("${N[@]}" "$BIN/restore-names" 2>&1)"; rc=$?
eq "restore-names: every project's tabs by label, the manager, intake (by its workspace) and command agents; nothing else" \
  "$rc $(grep 'agent rename' "$SMOKE_LOG" | sort | cut -d' ' -f4- | paste -sd,)" \
  "0 wH:p1 $sa,wH:p2 $sb,wH:p3 $(an manager-northern-lights-observatory),wH:p5 notes-7,wI:p1 intake"
has "restore-names: an agent with another name keeps it" "$out" 'left alone: "Human Review (northern-lights-observatory)" (wH:p4), named my-own-name'
out="$("${N[@]}" SMOKE_HERDR_RENAME_FAIL=1 "$BIN/restore-names" 2>&1)"; rc=$?
has "restore-names: a refused rename is a warning with herdr's reason, exit 1" "$rc $out" "1 restore-names: warning: "
has "restore-names: ... naming the tab" "$out" "not set for \"Orchestrator (northern-lights-observatory)\" (wH:p1): agent name is taken"
nmtabs "Orchestrator (northern-lights-observatory)=-" "Orchestrator (northern-lights-observatory)=-"
: >"$SMOKE_LOG"; out="$("${N[@]}" "$BIN/restore-names" 2>&1)"
eq "restore-names: two unnamed tabs with one label: neither is named" "$(grep -c 'agent rename wH' "$SMOKE_LOG") $(grep -c '2 unnamed tabs fit' <<<"$out")" "0 2"
eq "restore-names: if two names ever shortened alike, neither is set" "$(python3 - "$BIN" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import pdo_herdr as h
h.agent_name = lambda n: "same" if n.startswith("orchestrator-") else n
cfg = lambda p: {"project": p, "repo_root": {}}
tab = lambda p, i: {"name": f"Orchestrator ({p})", "workspace_id": "w", "pane_id": f"w:p{i}", "agent": {"agent": "claude"}}
both = h.restore_names([cfg("a"), cfg("b")], [tab("a", 1), tab("b", 2)])
one = h.restore_names([cfg("a"), cfg("b")], [tab("b", 2), {"name": "x", "workspace_id": "w", "agent": {}}])
print([r["result"] for r in both + one])
PY
)" "['clash', 'clash', 'clash']"
out="$("${N[@]}" SMOKE_HERDR_FAIL=1 "$BIN/restore-names" 2>&1)"; eq "restore-names: no herdr: exit 1" "$? $out" "1 restore-names: herdr isn't running"
w="$(cd "$T" && SMOKE_HERDR_RENAME_FAIL=1 bash -c "set -e; source '$BIN/lib.sh'; pdo_name_agent wH:p1 '$LA'; echo went-on" 2>&1)"
has "pdo_name_agent: a refusal warns and the starter goes on" "$w" "warning: herdr didn't take the agent name $sa for wH:p1: agent name is taken"
has "pdo_name_agent: ... goes on" "$w" "went-on"
check "no script renames an agent past the shared function" bash -c "! grep -n 'herdr agent rename\|\"agent\", \"rename\"' '$BIN'/* 2>/dev/null | grep -v 'pdo_herdr.py'"

# team-up: "already running" only with evidence from this project
NP=northern-lights-observatory
nmtabs "Repo Manager ($NP)=-" "Orchestrator ($NP)=-" "Human Review ($NP)=-"
tu() { : >"$SMOKE_LOG"; "${N[@]}" "$@" "$BIN/team-up" --project "$NP" --no-hook 2>&1 | grep "^Orchestrator ($NP)"; }
echo '{}' >"$NS/$NP-watch.json"
has "team-up: a fresh snapshot of this project = already running" "$(tu env)" "already running"
touch -d '3 hours ago' "$NS/$NP-watch.json"; touch "$NS/log.md" "$NS/northern-lights-observations-watch.json"
out="$(tu env)"
has "team-up: loop stopped (another project's tick is no evidence): restarted" "$out" "its loop had stopped; restarted /loop"
check "team-up: ... prompted by pane, so a missing agent name doesn't matter" grep -q "herdr agent prompt wH:p2 /loop .*project=$NP" "$SMOKE_LOG"
printf 'Pick one\nEnter to select\n' >"$T/nm-q"
out="$(tu env SMOKE_HERDR_SCREEN="$T/nm-q")"
has "team-up: a question on screen: NOT CONFIRMED, never 'already running'" "$out" "NOT CONFIRMED: its tab is open"
eq "team-up: ... and nothing is typed into it" "$(grep -c 'agent prompt wH:p2' "$SMOKE_LOG")" 0
has "team-up: herdr refuses the restart prompt: NOT CONFIRMED" "$(tu env SMOKE_HERDR_PROMPT_FAIL=1)" "NOT CONFIRMED: its loop has stopped"

# loops: read from each session's own record; rearm sends a stopped loop its command once
LR="$T/loops"; mkdir -p "$LR/cc/projects/x" "$LR/cc/sessions" "$LR/state"
sleep 600 & LPID=$!
python3 - "$LR" "$LPID" <<'PY'
import json, sys, time
d, pid = sys.argv[1], int(sys.argv[2]); now = time.time()
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t))
def wake(age, delay, **k): return {"type": "assistant", "timestamp": iso(now - age), "message": {"content": [{"type": "tool_use", "name": "ScheduleWakeup",
    "input": {"delaySeconds": delay, "prompt": k.pop("prompt", "/loop /x:tick  project=acme"), **k}}]}}
def say(age, text): return {"type": "user", "timestamp": iso(now - age), "message": {"content": text}}
# tab: (status, records, session start age or None)
tabs = {"Orchestrator (acme)": ("done", [wake(600, 1800)], None),                 # on time
        "QC Agent (acme)": ("done", [wake(4000, 1800), say(5, "a person typed here")], None),  # 2x interval gone; chat is no tick
        "Design Lead (acme)": ("done", [wake(3000, "3600")], 1200),               # restarted since its tick
        "Lost now": ("done", [wake(300, 3600)], 60),                               # restarted a minute ago
        "Busy": ("working", [wake(8500, 1800)], None),                              # due 1.9 h ago, still at it
        "Finished": ("done", [wake(9000, 1800), {**wake(8000, 0), "message": {"content": [{"type": "tool_use", "name": "ScheduleWakeup", "input": {"stop": True}}]}}], None),
        "Short": ("done", [wake(500, 60)], None),                                  # past 2x, not yet 15 min late
        "No loop": ("done", [say(9000, 'mentions "ScheduleWakeup" only')], None),
        "Hung": ("working", [wake(9300, 1800)], None)}                             # due over 2 h ago
agents = []; tablist = []
for i, (name, (status, recs, started)) in enumerate(tabs.items()):
    sid = f"s{i}"
    open(f"{d}/cc/projects/x/{sid}.jsonl", "w").write("".join(json.dumps(r) + "\n" for r in recs))
    if started: json.dump({"pid": pid, "sessionId": sid, "startedAt": (now - started) * 1000}, open(f"{d}/cc/sessions/{i}.json", "w"))
    agents.append({"agent": "claude", "agent_status": status, "pane_id": f"wL:p{i}", "tab_id": f"wL:t{i}", "workspace_id": "wL", "agent_session": {"value": sid}})
    tablist.append({"tab_id": f"wL:t{i}", "workspace_id": "wL", "label": name, "number": i + 1})
json.dump({"result": {"agents": agents}}, open(f"{d}/agents.json", "w")); json.dump({"result": {"tabs": tablist}}, open(f"{d}/tabs.json", "w"))
json.dump({"result": {"workspaces": [{"workspace_id": "wL", "label": "acme"}]}}, open(f"{d}/ws.json", "w"))
PY
lp() { env CLAUDE_CONFIG_DIR="$LR/cc" PDO_STATE_DIR="$LR/state" AGENT_QC_PORTS=3998 DESIGN_LEAD=1 DESIGN_LEAD_WORKSPACE="Design Lead (acme)" SMOKE_HERDR_AGENTS="$LR/agents.json" SMOKE_HERDR_TABS="$LR/tabs.json" SMOKE_HERDR_WS="$LR/ws.json" "$@"; }
ls_() { lp "$BIN/loops" --json | jq -r '.loops[]|"\(.workspace)=\(.state)"' | sort | tr '\n' ';'; }
WANT="Busy=working;Design Lead (acme)=overdue;Finished=ended;Hung=overdue;Lost now=running;Orchestrator (acme)=running;QC Agent (acme)=overdue;Short=running;"
eq "loops: overdue at 2x the interval or after a restart; chat isn't a tick; a tick under way, an ended and a barely late loop aren't overdue" "$(ls_)" "$WANT"
eq "loops: a second, incremental read says the same" "$(ls_)" "$WANT"
has "loops: the reason names the restart" "$(lp "$BIN/loops")" "its session restarted 20 min ago, which drops the loop"
has "fleet: overdue loops are in loops_down" "$(lp "$BIN/herdr-agent" loops | jq -r '[.[].workspace]|sort|join(",")')" "Design Lead (acme),Hung,QC Agent (acme)"
has "loops: a tick that runs past 2 hours says so" "$(lp "$BIN/loops")" "Hung: it has been working for 2.1 h without finishing a tick"
: >"$SMOKE_LOG"; printf 'Pick one\nEnter to select\n' >"$LR/q"
has "loops rearm: a question on screen is left alone" "$(lp SMOKE_HERDR_SCREEN="$LR/q" "$BIN/loops" rearm "QC Agent (acme)")" "skipped     QC Agent (acme): a question or unsent text"
lp "$BIN/loops" pause "QC Agent (acme)" --reason "on purpose" >/dev/null
has "loops rearm --dry-run: a paused loop is skipped" "$(lp "$BIN/loops" rearm --dry-run)" "skipped     QC Agent (acme): paused: on purpose"
eq "loops: paused isn't overdue" "$(ls_ | grep -o 'QC Agent (acme)=[a-z]*')" "QC Agent (acme)=paused"
lp "$BIN/loops" resume "QC Agent (acme)" >/dev/null
eq "loops rearm: nothing was sent so far" "$(grep -c 'agent prompt' "$SMOKE_LOG")" 0
lp "$BIN/loops" rearm >/dev/null
eq "loops rearm: the overdue and the restarted loops get their own command" "$(grep 'agent prompt' "$SMOKE_LOG" | sort | tr '\n' ';')" \
  "herdr agent prompt wL:p1 /loop /x:tick project=acme;herdr agent prompt wL:p2 /loop /x:tick project=acme;herdr agent prompt wL:p3 /loop /x:tick project=acme;"
has "loops rearm: a hung tab is left alone" "$(lp "$BIN/loops" rearm)" "skipped     Hung: its tab is working"
has "loops rearm: never twice" "$(lp "$BIN/loops" rearm)" "skipped     QC Agent (acme): already sent"
eq "loops rearm: ... and nothing more was sent" "$(grep -c 'agent prompt' "$SMOKE_LOG")" 3
TJ="$(lp "$BIN/fleet" --teams --json)"
eq "fleet --teams: every open agent is listed, known or not" "$(jq -r '[.teams[]|select(.status!="not open")]|length' <<<"$TJ")" 9
eq "fleet --teams: roles" "$(jq -r '[.teams[]|select(.workspace=="QC Agent (acme)" or .workspace=="Busy")|.role]|join(",")' <<<"$TJ")" "QC agent,other"
has "fleet --teams: a configured tab that isn't open is named" "$(jq -r '.teams[]|select(.status=="not open").workspace' <<<"$TJ")" "beta"
lp env SMOKE_HERDR_FAIL=1 "$BIN/fleet" --teams >/dev/null 2>&1; eq "fleet --teams: no herdr is an error, not an empty list" "$?" 1
kill "$LPID" 2>/dev/null

# merge-plan: the plan, the rules, and the printed command, run for real against a fake GitHub
MP="$T/mp"; mkdir -p "$MP/bin" "$MP/state"
cat >"$MP/bin/gh" <<'EOF'
#!/usr/bin/env python3
# a GitHub with the PRs in $MP_DB (GraphQL-shaped); `pr merge` merges there, as the real one would
import fcntl, json, os, re, sys
a, db = sys.argv[1:], os.environ["MP_DB"]
lock = open(db + ".lock", "w"); fcntl.flock(lock, fcntl.LOCK_EX)  # merge-plan reads in parallel
open(db + ".log", "a").write((os.environ.get("GH_TOKEN") or "none") + " " + " ".join(x if len(x) < 200 else "<query>" for x in a) + "\n")
if a[:2] == ["auth", "token"]: print("tok-" + a[3]); sys.exit()
d = json.load(open(db))
if a[:2] == ["api", "graphql"]:
    if d.get("down", 0) > 0:
        d["down"] -= 1; json.dump(d, open(db, "w")); print("HTTP 502", file=sys.stderr); sys.exit(1)
    q = next(x for x in a if x.startswith("query=")); repo = next(x[2:] for x in a if x.startswith("r="))
    out, errs = {"defaultBranchRef": {"name": "main"}}, []
    for n in re.findall(r"p(\d+): pullRequest\(number:(\d+)\)", q):
        pr = d["prs"].get(f"{repo}#{n[0]}"); out["p" + n[0]] = pr
        if not pr: errs.append({"type": "NOT_FOUND", "path": ["repository", "p" + n[0]]})
        elif pr.get("settle"):  # UNKNOWN for the next reads, as after a merge
            pr["settle"] -= 1; out["p" + n[0]] = {**pr, "mergeable": "UNKNOWN", "mergeStateStatus": "UNKNOWN"}
    if "merge_ready" in q:
        out["merge_ready"] = {"nodes": [{"number": p["number"], "title": p["title"], "url": p["url"]} for k, p in d["prs"].items()
            if k.startswith(repo + "#") and p["state"] == "OPEN" and any(l["name"] == "Ready for Merge" for l in p["labels"]["nodes"])]}
    json.dump(d, open(db, "w"))
    print(json.dumps({"data": {"repository": out}, **({"errors": errs} if errs else {})})); sys.exit(1 if errs else 0)
if a[:2] == ["pr", "merge"]:
    k = a[4].split("/")[1] + "#" + a[2]; p = d["prs"][k]
    if a[a.index("--match-head-commit") + 1] != p["headRefOid"]: print("head moved", file=sys.stderr); sys.exit(1)
    p["state"] = "MERGED"
    for o in d["prs"].values():
        if o["state"] == "OPEN": o["settle"] = max(1, o.get("settle", 0))
        for c in d.get("after", {}).get(k, []):
            if f"{a[4].split('/')[1]}#{o['number']}" == c[0]: o.update(c[1])
    json.dump(d, open(db, "w")); sys.exit()
sys.exit("fake gh: unhandled " + " ".join(a))
EOF
chmod +x "$MP/bin/gh"
cat >"$MP/db.py" <<'EOF'
import json, sys
sha = lambda n: f"{n:040x}"
def chk(name, st="SUCCESS", req=False): return {"__typename": "CheckRun", "name": name, "status": "IN_PROGRESS" if st is None else "COMPLETED", "conclusion": st, "startedAt": "2026-01-01T00:00:00Z", "isRequired": req, "checkSuite": None}
def pr(n, checks=None, **k):
    head = k.get("headRefOid", sha(n)); req = k.pop("required", []); labels = k.pop("labels", []); approve = k.pop("approve", [])
    return {"number": n, "title": "t'; touch $HOME/pwned; `id` $(id) " + str(n), "url": f"https://example.com/{n}", "state": "OPEN", "isDraft": False, "headRefOid": head, "baseRefName": "main",
            "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": None, "author": {"login": "maker"}, "labels": {"nodes": [{"name": x} for x in labels]},
            "latestOpinionatedReviews": {"nodes": [{"state": "APPROVED", "author": {"__typename": t, "login": l}, "commit": {"oid": c}} for t, l, c in approve]},
            "baseRef": {"branchProtectionRule": None, "rules": {"nodes": [{"parameters": {"requiredStatusChecks": [{"context": c} for c in req]}}]}},
            "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {"contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [chk("build")] if checks is None else checks}}}}]}, **k}
EOF
mp() { env PATH="$MP/bin:$PATH" MP_DB="$MP/db.json" PDO_STATE_DIR="$MP/state" GH_USER=octo MERGE_PLAN_POLL_SEC=0.1 MERGE_PLAN_WAIT_SEC="${MW:-3}" "$@"; }
mpdb() { python3 -c "import sys; sys.path.insert(0, '$MP'); from db import *
prs = {}
def add(p, repo='widget'): prs[f\"{repo}#{p['number']}\"] = p
extra = {}
$1
json.dump({'prs': prs, **extra}, open('$MP/db.json', 'w'))"; rm -f "$MP/state/acme-merge-check.json"; }
plan() { python3 -c "import sys, json; sys.path.insert(0, '$MP'); from db import sha
P = lambda n, **k: {'repo': 'widget', 'number': n, 'summary': f'does {n}', 'reviewed_commit': sha(n), **k}
G = lambda title, *prs, **k: {'title': title, 'prs': list(prs), **k}
print(json.dumps({'groups': [$1]}))" | mp "$BIN/merge-plan" set --project acme --by "Repo Manager (acme)" "${@:2}" 2>&1; }
mj() { mp "$BIN/merge-plan" --json --project acme "$@" | jq -c '.projects[0]'; }
st() { jq -r '[.items[]|"\(.number)=\(.state)"]|join(",")' <<<"$1"; }
why() { jq -r --argjson n "$2" '.items[]|select(.number==$n).reason' <<<"$1"; }

eq "merge-plan: no plan, nothing listed" "$(mp "$BIN/merge-plan" --json | jq -c .projects)" "[]"
has "merge-plan set: stored" "$(plan "G('One', P(1))")" "1 PRs in 1 groups stored"
for bad in "G('x', P(1), P(1))|twice" "G('x', P(1, reviewed_commit='abc'))|40-character" "G('x', P(1, method='force'))|method must be" "G('x', P(1, waits_on=['widget#1']))|waits on itself" \
  "G('x', P(1, waits_on=['widget#2']), P(2))|comes later" "G('x', P(1, repo='nope'))|isn't one of" "G('x', P(1, target_branch='a b'))|branch name" "G('x', P(1, review_url='javascript:alert(1)'))|http or https" \
  "G('x', P(1, holds='x'))|unknown field" "G('x', P(1, summary='a\\nb'))|one line" "G('x', P(True))|PR number" "G('x', P(1, waits_on=['w;id#1']))|repo#number" "G('x')|at least one"; do
  has "merge-plan set refuses: ${bad##*|}" "$(plan "${bad%|*}")" "${bad##*|}"
done
eq "merge-plan set: a refused plan leaves the stored one" "$(mp "$BIN/merge-plan" export --project acme | jq -c '[.groups[].prs[].number]')" "[1]"
rm -f "$MP/state/"*

# every reason a PR waits
mpdb "add(pr(1)); add(pr(2, isDraft=True)); add(pr(3, headRefOid=sha(99))); add(pr(4, baseRefName='feat/1')); add(pr(5, mergeable='CONFLICTING', mergeStateStatus='DIRTY'))
add(pr(6, [chk('build', 'FAILURE')])); add(pr(7, [chk('build', None)])); add(pr(8, [])); add(pr(9, [chk('build'), chk('lint', 'FAILURE')], required=['build', 'spec']))
add(pr(10, [chk('build', req=True), chk('lint', 'FAILURE')], required=['build'], mergeStateStatus='UNSTABLE')); add(pr(11, reviewDecision='CHANGES_REQUESTED')); add(pr(12, labels=['QC escalated']))
add(pr(13, state='MERGED')); add(pr(14, state='CLOSED')); add(pr(15, mergeStateStatus='BLOCKED')); add(pr(16, mergeStateStatus='BEHIND')); add(pr(40, labels=['Ready for Merge'])); add(pr(17, settle=50))
add(pr(18, baseRefName='feat/x')); add(pr(21))"
plan "G('All', *[P(n) for n in range(1, 18)], P(18, target_branch='feat/x'), P(19), P(20, hold='waits for the release'), P(21, reviewed_commit=None))" >/dev/null
V="$(mj)"; eq "merge-plan: before any check, unknown and no batch" "$(jq -c '[([.items[].state]|unique), .batch, .batch_none_why]' <<<"$V")" "[[\"hold\",\"unknown\"],null,\"GitHub hasn't been checked yet\"]"
V="$(mj --refresh)"
eq "merge-plan: each PR's state; merged and closed ones drop off" "$(st "$V")" \
  "1=ready,2=waiting,3=waiting,4=waiting,5=waiting,6=waiting,7=waiting,8=waiting,9=waiting,10=ready,11=waiting,12=waiting,15=waiting,16=waiting,17=unknown,18=ready,19=waiting,20=hold,21=waiting"
i=0; for w in "2|draft" "3|new commits since the review" "4|merges into feat/1, not main" "5|conflicts with main" "6|Failing check: build" "7|Still running: build" "8|o checks have run" "9|hasn't reported: spec" "11|asked for changes" \
  "12|labeled QC escalated" "15|blocking it although" "16|must be updated with main" "17|still working out" "19|no PR with this number" "20|waits for the release" "21|no reviewed commit"; do
  [[ "$(why "$V" "${w%%|*}")" == *"${w#*|}"* ]] && i=$((i + 1)) || bad "merge-plan reason ${w}" "$(why "$V" "${w%%|*}")"; done; eq "merge-plan: every reason is in plain words" "$i" 16
has "merge-plan: a failing check that isn't required is a note" "$(jq -r '.items[]|select(.number==10).note' <<<"$V")" "not required: lint"
eq "merge-plan: Ready for Merge but unplanned" "$(jq -c '[.unplanned[].number]' <<<"$V")" "[40]"
eq "merge-plan: both branches are shown" "$(jq -c '.items[]|select(.number==4)|[.target_branch,.current_target]' <<<"$V")" '["main","feat/1"]'
C="$(jq -r .batch.command <<<"$V")"
eq "merge-plan: the batch is the ready PRs, in order" "$(jq -c '[.batch.items[].number]' <<<"$V")" "[1,10,18]"
check "merge-plan: no title or plan text in the command" bash -c '[[ "$1" != *pwned* && "$1" != *does* && "$1" != *$'"'\n'"'* ]]' _ "$C"
: >"$MP/db.json.log"; mj >/dev/null; mj --refresh >/dev/null; eq "merge-plan: --json makes no GitHub calls, and --refresh reuses a check under a minute old" "$(grep -c graphql "$MP/db.json.log")" 0
has "merge-plan: Markdown keeps a title from breaking the table" "$(mp "$BIN/merge-plan" --project acme)" '\`id\`'

# a check that fails by design until the human's label
F="[chk('gate', 'FAILURE'), chk('build')], required=['gate', 'build']"
mpdb "add(pr(1, $F)); add(pr(2, $F, labels=['reviewed'])); add(pr(3, [chk('gate', None), chk('build')], required=['gate', 'build'], labels=['reviewed'])); add(pr(4, [chk('gate'), chk('build')], required=['gate', 'build'], labels=['reviewed'])); add(pr(5, [chk('gate', 'FAILURE'), chk('build', 'FAILURE')], required=['gate', 'build']))"
plan "G('L', *[P(n, needs_label={'label': 'reviewed', 'check': 'gate'}) for n in range(1, 6)])" >/dev/null; V="$(mj --refresh)"
eq "merge-plan needs_label: ready only once the label is on and its check has passed again" "$(st "$V")" "1=waiting,2=waiting,3=waiting,4=ready,5=waiting"
eq "merge-plan needs_label: says so instead of a failure, and still shows a real one" "$(jq -c '[.items[].reason]' <<<"$V")" \
  '["It needs your label: reviewed","Failing required check: gate","Still running: gate",null,"It needs your label: reviewed; failing required check: build"]'
has "merge-plan set refuses: needs_label without its check" "$(plan "G('x', P(1, needs_label={'label': 'reviewed'}))")" "needs_label must be"

# reviews
mpdb "add(pr(1)); add(pr(2, labels=['Ready for Merge'])); add(pr(3, labels=['Ready for Merge', 'UX testing skipped'])); add(pr(4, approve=[('User', 'boss', sha(4))])); add(pr(5, approve=[('User', 'boss', sha(1))])); add(pr(6, approve=[('User', 'maker', sha(6)), ('Bot', 'b', sha(6))]))"
plan "G('R', *[P(n, review_first=True, review_why='changes a form', review_where='the review tab', review_url='https://example.com/r') for n in range(1, 7)])" >/dev/null; V="$(mj --refresh)"
eq "merge-plan: review_first is met by the label (not with UX skipped) or another person's approval of the reviewed commit" "$(st "$V")" "1=waiting,2=ready,3=waiting,4=ready,5=waiting,6=waiting"
eq "merge-plan: where to review" "$(jq -c '.items[0]|[.review_where,.review_url,.review_done]' <<<"$V")" '["the review tab","https://example.com/r",false]'

# the command, run: order, the account, GitHub's delay after a merge, a rerun
mpdb "add(pr(1)); add(pr(2)); add(pr(3)); add(pr(4))"
plan "G('A', P(1), P(2, method='squash', waits_on=['widget#1']), P(3, waits_on=['widget#9'])), G('B', P(4), after_previous=True)" >/dev/null; V="$(mj --refresh)"
eq "merge-plan: waits_on is met by an earlier PR in the same batch only" "$(st "$V")" "1=ready,2=ready,3=waiting,4=waiting"
has "merge-plan: a later group waits for the one before" "$(why "$V" 4)" 'roup 1 ("A") has to merge first'
C="$(jq -r .batch.command <<<"$V")"; : >"$MP/db.json.log"
out="$(cd / && mp env -u GH_USER GITHUB_TOKEN=other bash -c "$C" 2>&1)"; eq "merge-plan command: merges the batch from any folder" "$? $(tail -1 <<<"$out")" "0 Done: this batch is merged."
eq "merge-plan command: in order, pinned, with each method, as the project's account" "$(grep 'pr merge' "$MP/db.json.log" | tr '\n' ';')" \
  "tok-octo pr merge 1 -R acme/widget --merge --match-head-commit $(printf %040x 1);tok-octo pr merge 2 -R acme/widget --squash --match-head-commit $(printf %040x 2);"
has "merge-plan command: waits while GitHub works mergeability out" "$out" "waiting for GitHub"
out="$(mp bash -c "$C" 2>&1)"; eq "merge-plan command: a rerun skips what is merged" "$? $(grep -c 'already merged' <<<"$out")" "0 2"
eq "merge-plan passed: refused while a PR of the group is open" "$(mp "$BIN/merge-plan" passed 1 --by RM --project acme 2>&1)" "merge-plan: group 1 isn't merged yet: widget#3"
python3 -c "import json; d = json.load(open('$MP/db.json')); d['prs']['widget#3']['state'] = 'MERGED'; json.dump(d, open('$MP/db.json', 'w'))"; rm -f "$MP/state/acme-merge-check.json"
has "merge-plan: merged isn't enough for after_previous" "$(why "$(mj --refresh)" 4)" "hasn't been marked as passed"
mp "$BIN/merge-plan" passed 1 --by "Repo Manager (acme)" --project acme >/dev/null
has "merge-plan: the plan changed, so no batch from the old check" "$(mj | jq -r .batch_none_why)" "changed after the last GitHub check"
V="$(mj --refresh)"; eq "merge-plan passed: the next group opens" "$(st "$V") $(jq -c '.groups[0]|[.check_passed,.check_passed_by]' <<<"$V")" '4=ready [true,"Repo Manager (acme)"]'
mp "$BIN/merge-plan" export --project acme | mp "$BIN/merge-plan" set --by RM --project acme >/dev/null
eq "merge-plan: merged_by is the human unless the plan says the team; a later set keeps it" "$(mj | jq -r .merged_by) $(mp "$BIN/merge-plan" export --project acme | jq '.merged_by = "team"' | mp "$BIN/merge-plan" set --by RM --project acme >/dev/null; mp "$BIN/merge-plan" export --project acme | jq 'del(.merged_by)' | mp "$BIN/merge-plan" set --by RM --project acme >/dev/null; mj | jq -r .merged_by) $(echo '{"merged_by":"me","groups":[]}' | mp "$BIN/merge-plan" set --by RM --project acme >/dev/null 2>&1 || echo refused)" "human team refused"
eq "merge-plan set: an unchanged group keeps its passed mark" "$(mj | jq -c '.groups[0].check_passed')" true

# the command stops: each change after it was printed
stops() { local name="$1" change="$2" want="$3" out
  mpdb "add(pr(1)); add(pr(2)); add(pr(3))"; rm -f "$MP/state/acme-merge-plan.json"; plan "G('A', P(1), P(2), P(3))" >/dev/null
  C="$(mj --refresh | jq -r .batch.command)"
  python3 -c "import sys, json; sys.path.insert(0, '$MP'); from db import *
d = json.load(open('$MP/db.json')); p = d['prs']['widget#2']
$change
json.dump(d, open('$MP/db.json', 'w'))"; [[ -z "${4:-}" ]] || plan "$4" >/dev/null
  out="$(MW="${MW:-1}" mp bash -c "$C" 2>&1)"
  eq "merge-plan command stops: $name" "$? $(jq -c '[.prs[]|select(.state=="MERGED").number]' "$MP/db.json") $(grep -c "$want" <<<"$out") $(grep -c 'STOPPED' <<<"$out")" "1 [1] 1 1"; }
stops "a new commit" "p['headRefOid'] = sha(77)" "new commits since the review"
stops "another branch, after the merge before it" "d['after'] = {'widget#1': [['widget#2', {'baseRefName': 'feat/9'}]]}" "merges into feat/9, not main"
stops "a conflict caused by the merge before it" "d['after'] = {'widget#1': [['widget#2', {'mergeable': 'CONFLICTING', 'mergeStateStatus': 'DIRTY'}]]}" "conflicts with main"
stops "a failed check" "p['commits']['nodes'][0]['commit']['statusCheckRollup']['contexts']['nodes'] = [chk('build', 'FAILURE')]" "Failing check: build"
stops "checks still running at the time limit" "p['commits']['nodes'][0]['commit']['statusCheckRollup']['contexts']['nodes'] = [chk('build', None)]" "Still running: build (waited"
stops "mergeability never settles" "p['settle'] = 999" "still working out whether it merges cleanly (waited"
stops "a hold set in the plan" "" "client asked to wait" "G('A', P(1), P(2, hold='client asked to wait'), P(3))"
stops "taken out of the plan" "" "no longer in the plan" "G('A', P(1), P(3))"
stops "another merge method" "" "plan changed since this command" "G('A', P(1), P(2, method='squash'), P(3))"
mpdb "add(pr(1)); add(pr(2))"; rm -f "$MP/state/acme-merge-plan.json"; plan "G('A', P(1), P(2))" >/dev/null; C="$(mj --refresh | jq -r .batch.command)"
python3 -c "import json; d = json.load(open('$MP/db.json')); d['down'] = 1; json.dump(d, open('$MP/db.json', 'w'))"
mp bash -c "$C" >/dev/null 2>&1; eq "merge-plan command: one failed read is retried" "$?" 0

# GitHub can't be read: unknown, never ready, until a check succeeds
mpdb "add(pr(1)); add(pr(2)); extra['down'] = 1"; V="$(mj --refresh)"
eq "merge-plan: a failed check gives unknown, no batch, and the error" "$(st "$V") $(jq -c '[.batch, .check_error]' <<<"$V")" "1=unknown,2=unknown [null,\"couldn't read widget from GitHub\"]"
eq "merge-plan: ... and stays that way without --refresh" "$(mj | jq -c '[.batch, (.check_error != null)]')" "[null,true]"
eq "merge-plan: the next good check clears it" "$(mj --refresh | jq -c '[(.batch.items|length), .check_error]')" "[2,null]"
# a repo without CI: a local test of exactly this commit takes the place of the checks
mpdb "add(pr(1, checks=[])); add(pr(2, checks=[])); add(pr(3, checks=[])); add(pr(4, checks=[chk('lint', 'FAILURE')])); add(pr(5, checks=[chk('lint', None)])); add(pr(6))"; rm -f "$MP/state/acme-merge-plan.json"
TS="'what': '212 tests passed', 'by': 'widget-1 x', 'reviewed_by': 'the review team'"
plan "G('A', P(1, tested={'commit': sha(1), $TS}), P(2), P(3, tested={'commit': sha(9), $TS}), P(4, tested={'commit': sha(4), $TS}), P(5, tested={'commit': sha(5), $TS}), P(6))" >/dev/null
eq "merge-plan ci: off by default, so a PR without checks waits, tested or not" "$(st "$(mj --refresh)") $(why "$(mj)" 1)" "1=waiting,2=waiting,3=waiting,4=waiting,5=waiting,6=ready No checks have run on it"
eq "merge-plan ci: only for a repo of the project, and not by a lead" "$(mp "$BIN/merge-plan" ci nope none --project acme >/dev/null 2>&1; echo $?) $(CLAUDE_CONFIG_DIR="$CC" as_tab "Repo Manager (acme)" env PDO_STATE_DIR="$MP/state" "$BIN/merge-plan" ci widget none --project acme >/dev/null 2>&1; echo $?) $([[ -e "$MP/state/acme-merge-no-ci.json" ]] && echo set)" "1 1 "
CLAUDE_CONFIG_DIR="$CC" as_tab "CEO" env PDO_STATE_DIR="$MP/state" "$BIN/merge-plan" ci widget none --project acme >/dev/null
V="$(mj --refresh)"; eq "merge-plan ci none: ready with a local test of the latest commit; a check that failed or still runs counts" "$(st "$V") $(jq -r '.items[0]|.note == .local_test and .note' <<<"$V") $(jq -r '.items[0].note' <<<"$V")" "1=ready,2=waiting,3=waiting,4=waiting,5=waiting,6=waiting true Tested locally, no CI: 212 tests passed (tested by widget-1 x, reviewed by the review team)"
eq "merge-plan ci none: ... and says what is missing" "$(why "$V" 2) | $(why "$V" 3) | $(why "$V" 4) | $(why "$V" 5)" "This repo has no CI, and the plan has no local test for it yet | It has new commits since the local test (00000000 tested, 00000000 now) | Failing check: lint | Still running: lint"
C="$(jq -r .batch.command <<<"$V")"; mp bash -c "$C" >/dev/null 2>&1; eq "merge-plan ci none: the printed command merges it" "$? $(jq -c '[.prs[]|select(.state=="MERGED").number]' "$MP/db.json")" "0 [1]"
has "merge-plan set refuses: a local test without who reviewed it" "$(plan "G('x', P(1, tested={'commit': sha(1), 'what': 'x', 'by': 'y'}))")" "reviewed_by"
has "merge-plan set refuses: tested and reviewed by the same name" "$(plan "G('x', P(1, tested={'commit': sha(1), 'what': 'x', 'by': 'Ann', 'reviewed_by': 'ann '}))")" "two different names"
CLAUDE_CONFIG_DIR="$CC" as_tab "CEO" env PDO_STATE_DIR="$MP/state" "$BIN/merge-plan" ci widget checks --project acme >/dev/null; eq "merge-plan ci checks: back to the checks" "$(cat "$MP/state/acme-merge-no-ci.json")" "{}"
echo '{' >"$MP/state/acme-merge-plan.json"; mp "$BIN/merge-plan" --json --project acme >/dev/null 2>&1; eq "merge-plan: a damaged plan is an error, not an empty one" "$?" 1
check "merge-plan never merges: gh pr merge appears only in the text it prints" bash -c '[[ "$(grep -c "\"pr\", \"merge\"\|\[\"gh\", \"pr\"" "$0")" == 0 ]]' "$BIN/merge-plan"
check "merge-plan: nothing ran from a title" test ! -e "$HOME/pwned"

# GitHub reads: one query for many issues, with single reads only as the fallback
RD="$T/reads"; mkdir -p "$RD/agents"; echo '{"repo":"widget","number":3,"hibernated_at":1}' >"$RD/agents/widget-3.json"; echo '{' >"$RD/agents/bad.json"
eq "watch: one query reads every agent's issue; a missing one is read alone, an old answer is never kept" "$(python3 - "$BIN/watch" "$RD" <<'PY'
import importlib.machinery, importlib.util, json, sys, types
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.STATE_DIR = sys.argv[2]
calls, answer, code = [], {}, 1
def gh(args, **k):
    calls.append("graphql" if args[2] == "graphql" else args[2])
    return types.SimpleNamespace(stdout=json.dumps(answer) if answer else "", returncode=code)
w.subprocess = types.SimpleNamespace(run=gh, TimeoutExpired=w.subprocess.TimeoutExpired)
w.run = lambda args, **k: calls.append(args[2]) or json.dumps({"state": "closed", "labels": [], "updated_at": "t9"})
x = lambda s, *l: {"state": s, "updatedAt": "t1", "labels": {"nodes": [{"name": n} for n in l]}}
answer = {"data": {"repository": {"i1": x("OPEN", "on-hold"), "i2": None, "i3": x("CLOSED")}}, "errors": [{"type": "NOT_FOUND"}]}
slots = [{"name": "widget-1 parser"}, {"name": "widget-2 gone"}, {"name": "other-9 x"}, {"name": None}]
w.load_issues("acme", ["widget"], slots)
print([w.issue_facts("acme", "widget", n)["state"] for n in (1, 2, 3)], w.issue_facts("acme", "widget", 1)["labels"], calls)
answer = {}; calls.clear()
w.load_issues("acme", ["widget"], slots)
print(w.issue_facts("acme", "widget", 1)["state"], calls)
PY
)" "['open', 'closed', 'closed'] ['on-hold'] ['graphql', 'repos/acme/widget/issues/2']
closed ['graphql', 'repos/acme/widget/issues/1']"
eq "watch: comments are read again only when the issue or its PR changed, and always after a failed read" "$(python3 - "$BIN/watch" <<'PY'
import importlib.machinery, importlib.util, json, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_loader("watch", importlib.machinery.SourceFileLoader("watch", sys.argv[1]))
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.pdo_config.posted_by_agent = lambda *a, **k: False
n, out = [0], ["[]"]
def run(args, **k):
    n[0] += 1
    return out[0]
w.run = run
def C(at, pr=None, since=1):
    before = n[0]
    w.ISSUES.clear()
    if at:
        w.ISSUES[("widget", 1)] = {"updated_at": at}
    try:
        r = w.human_comment("acme", "widget", 1, pr, since)
    except LookupError:
        r = "failed"
    return (r["detail"] if isinstance(r, dict) else r, n[0] - before)
print(C("t1"), C("t1"))
out[0] = json.dumps([{"url": "u", "body": "Use A", "created_at": "2030-01-01T00:00:00Z"}])
print(C("t2"), C("t2"), C("t2", since=2), C("t2", {"number": 5, "updated_at": "p1"}), C("t2", {"number": 5, "updated_at": "p2"}))
print(C(None), C(None))
out[0] = ""; print(C("t3"), C("t3"))
import os, tempfile
w.STATE_DIR, w.CFG = tempfile.mkdtemp(), {"project": "p"}
out[0] = "[]"; C("t4"); w.COMMENTS_READ["docs#9"] = ["x", None]; w.COMMENTS_READ["widget#8"] = ["x", None]
w.save_comments_read(["widget"], {"widget#1": {}}); w.COMMENTS_READ.clear(); w.load_comments_read()
print(sorted(w.COMMENTS_READ), C("t4"), C("t5"))
open(w.comments_file(), "w").write("{"); w.COMMENTS_READ.clear(); w.load_comments_read(); print(C("t5"))
PY
)" "(None, 1) (None, 0)
('Use A', 1) ('Use A', 0) ('Use A', 1) ('Use A\\n\\nUse A', 2) ('Use A\\n\\nUse A', 2)
('Use A', 1) ('Use A', 1)
('failed', 1) ('failed', 1)
['docs#9', 'widget#1'] (None, 0) (None, 1)
(None, 1)"
eq "fleet: the issues that block others are read in one query per repo; one that is missing there is read alone" "$(python3 - "$BIN" <<'PY'
import importlib.machinery, importlib.util, json, sys
sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_loader("fleet", importlib.machinery.SourceFileLoader("fleet", sys.argv[1] + "/fleet"))
f = importlib.util.module_from_spec(spec); spec.loader.exec_module(f)
calls = []
def full(args, **k):
    calls.append("graphql")
    return 1, json.dumps({"data": {"repository": {"i1": {"state": "OPEN"}, "i2": {"state": "MERGED"}, "i3": None}}} if "r=widget" in args else {"data": None}), "x"
f.run_full = full
f.run = lambda args, **k: calls.append(args[2]) or json.dumps({"state": "closed"})
print(sorted(f.ref_states(["acme/widget#1", "acme/widget#2", "acme/widget#3", "acme/docs#4", "acme/widget#1", "bad"], {}).items()), calls.count("graphql"), sorted(set(calls) - {"graphql"}))
PY
)" "[('acme/docs#4', 'closed'), ('acme/widget#1', 'open'), ('acme/widget#2', 'merged'), ('acme/widget#3', 'closed')] 2 ['repos/acme/docs/issues/4', 'repos/acme/widget/issues/3']"
eq "queue: one query per repo finds what the blockers hold up; REST only when it fails" "$(python3 - "$BIN" <<'PY'
import importlib.machinery, importlib.util, json, sys, types
sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); sys.argv = ["queue"]
spec = importlib.util.spec_from_loader("queue_", importlib.machinery.SourceFileLoader("queue_", sys.path[0] + "/queue"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
calls, answer = [], {}
q.subprocess = types.SimpleNamespace(run=lambda a, **k: calls.append(a[2]) or types.SimpleNamespace(stdout=json.dumps(answer), returncode=0))
q.sh = lambda *a, **k: calls.append(a[2]) or "docs 8\n"
node = lambda n, repo, s="OPEN": {"number": n, "state": s, "repository": {"nameWithOwner": repo}}
rows = [{"repo": "widget", "number": 1, "blocking": 1}, {"repo": "widget", "number": 2, "blocking": 2}, {"repo": "widget", "number": 3, "blocking": 0}]
answer = {"data": {"repository": {"i1": {"blocking": {"nodes": [node(4, "acme/widget"), node(5, "acme/widget", "CLOSED")]}}, "i2": {"blocking": {"nodes": [node(6, "acme/docs")]}}}}}
print(q.blocking_targets("acme", rows), calls); calls.clear()
answer = {"data": None}
print(q.blocking_targets("acme", rows), len(calls))
PY
)" "{('widget', 1): [('widget', 4)], ('widget', 2): [('docs', 6)]} ['graphql']
{('widget', 1): [('docs', 8)], ('widget', 2): [('docs', 8)]} 3"

# --- qc-agent: does a project run one, which PR waits with nobody to check it, and the check where none runs ---
QA="$T/qa"; mkdir -p "$QA"
eq "qc-agent: alerts by who can check, once per wait, then to the CEO; a pass never by the PR's builder" "$(python3 - "$BIN" "$QA" <<'PY'
import importlib.machinery, importlib.util, json, os, sys, types, time
sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_loader("qa", importlib.machinery.SourceFileLoader("qa", sys.argv[1] + "/qc-agent"))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
import pdo_herdr as h
T = sys.argv[2]; os.environ.update(PDO_FLEET_DIR=T + "/fleet", CLAUDE_CONFIG_DIR=T + "/claude")
q.pdo_config.managed_elsewhere = lambda c: set()
os.makedirs(T + "/state/agents", exist_ok=True); os.makedirs(T + "/claude/projects/x/B/subagents", exist_ok=True)
def C(p, ports=(), **k):
    return {"project": p, "org": "acme", "team_kind": "full", "repo_root": {p + "-app": "/x"}, "agent_qc_ports": list(ports), "agent_qc_repos": [p + "-app"], "manager": f"Lead {p}",
            "state_dir": T + "/state", "label_qc_ready": "ready for QC", "label_qc_done": "QC done", "label_merge_ready": "merge", "label_qc_escalated": "esc", "label_ux_skipped": "skipped", **k}
now = 1_900_000_000
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
prs, down = {}, set()
def pr(p, n, minutes, *labels):
    prs.setdefault(p, []).append({"number": n, "title": "t", "url": f"u{n}", "createdAt": iso(now - 9e5), "repository": {"name": p + "-app", "owner": {"login": "acme"}},
        "labels": {"nodes": [{"name": l} for l in ("ready for QC",) + labels]}, "timelineItems": {"nodes": [{"createdAt": iso(now - 9e4), "label": {"name": "ready for QC"}}, {"createdAt": iso(now - minutes * 60), "label": {"name": "ready for QC"}}, {}]}})
def gh(cfg, *a):
    if cfg["project"] in down: raise OSError("down")
    return json.dumps({"data": {"search": {"nodes": prs.get(cfg["project"], [])}}})
q.gh = gh
tab = lambda name, st="idle": {"name": name, "workspace": "w", "pane_id": name, "layout": "tab", "agent": {"agent": "claude", "agent_status": st}}
sent = []
h.call = lambda *a: sent.append((a[2], a[3])) or {}
h.question_pending = lambda s: False
cfgs = [C("none"), C("busy", [1]), C("dead", [1]), C("off"), C("low")]
slots = [tab(f"Lead {p}") for p in ("none", "busy", "dead", "low")] + [tab("QC Agent (busy)")]
open(T + "/state/low-floor", "w").write("P1\n")
pr("none", 1, 31); pr("none", 2, 29); pr("none", 3, 500, "QC done"); pr("busy", 4, 200); pr("busy", 5, 241); pr("dead", 6, 31); pr("off", 7, 900); pr("low", 8, 900)
rows, _ = q.waiting(cfgs, q.stored(), q.open_tabs(slots), now)
print([(r["number"], r["alert"], r["agent_runs"]) for r in rows])
late, err = q.tell(cfgs, slots, now); print(late, err, sorted((w, m.count("#")) for w, m in sent)); sent.clear()
print(q.tell(cfgs, slots, now + 600)[0], [w for w, _ in sent]); sent.clear()   # number 2 is due now, the others were told
down.add("none"); q.tell(cfgs, slots, now + 660); down.clear()                  # a failed read forgets nothing
sent.clear(); late, _ = q.tell(cfgs, slots, now + 7300); print([x.split(" ")[0] for x in late], [w for w, _ in sent]); sent.clear()
print(q.tell(cfgs, slots, now + 7400)[0], len(sent))
prs.clear(); pr("none", 1, -200); print(q.tell(cfgs, slots, now + 15000)[0], len(sent)); sent.clear()     # labeled again: a new wait
prs.clear(); pr("dead", 9, 200); busy = [tab("Lead dead", "working")]
late, _ = q.tell(cfgs, busy, now); print(late, len(sent))

# pass
os.makedirs(T + "/claude/projects/x", exist_ok=True)
def log(sid, cmd, out, sub=""):
    with open(f"{T}/claude/projects/x/{sid}{sub}.jsonl", "a") as f:
        f.write(json.dumps({"message": {"content": [{"type": "tool_use", "id": "1", "input": {"command": cmd}}]}}) + "\n" + json.dumps({"message": {"content": [{"type": "tool_result", "tool_use_id": "1", "content": out}]}}) + "\n")
sha = "abc1234" + "0" * 33; url = "https://github.com/acme/none-app/pull/1"
log("R", "gh pr view 1", f"{url} {sha}"); log("P", "cd x && git push 2>&1", "111..abc1234 x -> x"); log("O", "gh pr create --fill", url)
log("O2", "gh pr create --fill", url + "5"); log("B", "ls", "x"); log("B", "git commit -m x", "[x abc1234] y", "/subagents/a"); log("A", "ls", "x")
json.dump({"repo": "none-app", "number": 40, "branch": "feat", "session_id": "A"}, open(T + "/state/agents/none-app-40.json", "w"))
P = {"number": 1, "url": url, "state": "OPEN", "isDraft": False, "headRefName": "feat", "headRefOid": sha, "labels": [{"name": "Ready for QC"}], "closingIssuesReferences": [],
     "commits": [{"oid": sha, "committedDate": iso(now)}], "statusCheckRollup": [{"name": "t", "conclusion": "SUCCESS"}]}
made = {"rev": now + 5, "chk": now + 5, "old": now - 5}
aq = types.SimpleNamespace(facts=lambda *a: {"needs_ux_forced": {"pr_label": ux[0], "issue_label": []}}, comments=lambda *a: [{"html_url": k, "created_at": iso(v)} for k, v in made.items()])
ux = [False]
def Try(session="R", cfg=None, ans=None, visible=False, tests=None, head="abc1234", review="rev", checklist="chk", **change):
    q.gh = lambda c, *a: json.dumps([]) if a[0] == "api" else json.dumps(dict(P, **change))
    cfg = cfg or C("none"); a = types.SimpleNamespace(repo_arg=next(iter(cfg["repo_root"])), pr=1, head=head, tests=tests, visible=visible, review=review, checklist=checklist)
    data = {"answers": {cfg["project"]: {"*": ans}} if ans else {}}
    sys.stderr = e = __import__("io").StringIO()
    try: return "visible" if q.check_pass(cfg, data, a, session, aq)[2] else "ok"
    except SystemExit as x: return f"{x.code}: " + e.getvalue().strip()[10:75]
    finally: sys.stderr = sys.__stderr__
no = {"answer": "no", "because": "w", "by": "me", "at": 1}
for r in (Try(), Try("O2"), Try("P"), Try("O"), Try("B"), Try("A"), Try("gone"), Try(None), Try(cfg=C("none", [1])), Try(cfg=C("none", [1]), ans=no), Try(head="def5678"), Try(head="abc"),
          Try(statusCheckRollup=[{"name": "t", "conclusion": "FAILURE"}]), Try(statusCheckRollup=[{"name": "t", "status": "IN_PROGRESS", "conclusion": ""}]), Try(statusCheckRollup=[]),
          Try(statusCheckRollup=[], tests="npm test: 9 passed"), Try(review="old"), Try(checklist="elsewhere"), Try(isDraft=True), Try(labels=[]), Try(visible=True)):
    print(r)
ux[0] = True; print(Try())
PY
)" "[(5, True, True), (4, False, True), (1, True, False), (6, True, False), (2, False, False)]
[] [] [('Lead busy', 1), ('Lead dead', 1), ('Lead none', 1)]
[] ['Lead none']
['busy-app#5', 'none-app#1', 'dead-app#6'] ['Lead busy']
[] 0
[] 1
[\"dead-app#9 has waited 3.3 hours for QC: the QC Agent isn't running. Lead dead was too busy to be told\"] 0
ok
ok
3: this session can't pass the PR: it committed or pushed the PR's c
3: this session can't pass the PR: it opened the PR. Another session
3: this session can't pass the PR: it committed or pushed the PR's c
3: this session can't pass the PR: it is the PR's own agent (none-ap
3: this session can't pass the PR: its transcript can't be found, so
3: run it in the session that did the check (no session id here)
3: none-app has a QC Agent, so its PRs go through it
ok
3: the PR's newest commit is abc1234000, not def5678: check that one
3: the PR's newest commit is abc1234000, not abc: check that one
3: CI isn't green: t: failure
3: CI isn't green: t: in_progress
3: the PR has no CI, so run the project's own tests on this commit a
ok
3: the review is older than the PR's newest commit
3: --checklist must be the link of a comment or review on this PR
3: the PR isn't open and ready
3: the PR isn't labeled \"ready for QC\"
visible
visible"
QF=(env PDO_FLEET_DIR="$QA/fleet2")
eq "qc-agent: a no needs a reason, and any answer a name" "$("${QF[@]}" "$BIN/qc-agent" no --by "Lead" --project acme 2>&1; "${QF[@]}" "$BIN/qc-agent" no --because "x" --project acme 2>&1; "${QF[@]}" "$BIN/qc-agent" yes --by " " --project acme 2>&1; ls "$QA/fleet2/qc-agents.json" 2>&1 | grep -c "No such")" "qc-agent: a \"no\" needs its reason: --because WHY
qc-agent: say who answers: --by NAME
qc-agent: say who answers: --by NAME
1"
has "qc-agent: a start names the QC Agent nobody answered for" "$("${QF[@]}" "$BIN/qc-agent" missing --project acme 2>&1)" "QC Agent (acme): not running, and nobody has said whether it should"
"${QF[@]}" "$BIN/qc-agent" no --because "one builder" --by "Ada" --project acme >/dev/null
has "qc-agent: ... and an answered no with its reason and name" "$("${QF[@]}" "$BIN/qc-agent" missing --project acme 2>&1)" "QC Agent (acme): off on purpose, because one builder (Ada)"
has "fleet --teams: shows the answer, its reason, and its name" "$("${QF[@]}" "$BIN/fleet" --teams 2>/dev/null)" "QC Agent: no, because one builder (Ada, "
"${QF[@]}" "$BIN/qc-agent" yes --by "Ada" --project acme >/dev/null
has "qc-agent: a yes without ports says why it can't start" "$("${QF[@]}" "$BIN/qc-agent" missing --project acme 2>&1)" "so it can't start"
echo '{' >"$QA/fleet2/qc-agents.json"; "${QF[@]}" "$BIN/qc-agent" no --because x --by Ada --project acme >/dev/null 2>&1
eq "qc-agent: a damaged file is never overwritten" "$? $(cat "$QA/fleet2/qc-agents.json")" "1 {"

echo "smoke: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
