#!/usr/bin/env bash
# Tests for the hooks, the installer and the skills. Run from anywhere; exits non-zero on any failure.
# Needs bash, python3 and jq. CI also runs shellcheck over the scripts.
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
# The private list of client names, read before HOME moves to a scratch folder below.
NAMES_FILE="${CLIENT_NAMES_FILE:-$HOME/.claude/private/client-names.txt}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
check() {  # check <name> <command...>
  local name=$1; shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}
quiet() { "$@" >/dev/null; }

for tool in python3 jq; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is required"; exit 1; }
done

# Hooks get a JSON payload on stdin. Isolate them from the real ~/.claude.
export HOME="$TMP/home"
mkdir -p "$HOME"
export SESSION_LOG_CONFIG="$TMP/config.env"
payload() { printf '{"session_id":"abcdef123456","cwd":"%s","transcript_path":"%s","reason":"exit"}' "$1" "${2:-}"; }
context() { jq -r '.hookSpecificOutput.additionalContext'; }

# Plan hook: always a reminder, never a block.
out=$(echo '{}' | "$REPO/hooks/plan-mode-unknowns-nudge.sh"); code=$?
check "plan hook exits 0" test "$code" -eq 0
check "plan hook names its event" test "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$out")" = PreToolUse
check "plan hook reminds about the discovery pass" grep -q "find-your-unknowns" <<<"$out"

# Start hook without a config: silent.
out=$(payload "$TMP" | "$REPO/hooks/session-log-start.sh")
check "start hook is silent without a config" test -z "$out"

# Start hook with a log holding two auto-drafts.
LOG="$TMP/log.md"
printf '# Log\n\n### 2026-01-01 · auto-draft · x · session 1\n\n### 2026-01-02 · auto-draft · y · session 2\n' >"$LOG"
printf 'SESSION_LOG_FILE="%s"\n' "$LOG" >"$SESSION_LOG_CONFIG"
out=$(payload "$TMP" | "$REPO/hooks/session-log-start.sh" | context)
check "start hook names the log" grep -qF "$LOG" <<<"$out"
check "start hook counts the drafts" grep -q "there are currently 2\." <<<"$out"

printf '# Log\n' >"$LOG"
out=$(payload "$TMP" | "$REPO/hooks/session-log-start.sh" | context)
check "start hook counts zero drafts" grep -q "there are currently 0\." <<<"$out"

# Start hook with a note of your own.
printf 'Log at {log_file}, {drafts} drafts.\n' >"$TMP/note.md"
printf 'SESSION_LOG_FILE="%s"\nSESSION_LOG_NOTE="%s"\n' "$LOG" "$TMP/note.md" >"$SESSION_LOG_CONFIG"
out=$(payload "$TMP" | "$REPO/hooks/session-log-start.sh" | context)
check "start hook fills in a custom note" test "$out" = "Log at $LOG, 0 drafts."

# Workspace limit.
printf 'SESSION_LOG_FILE="%s"\nSESSION_LOG_WORKSPACE="%s/work"\n' "$LOG" "$TMP" >"$SESSION_LOG_CONFIG"
mkdir -p "$TMP/work/app" "$TMP/workshop"
check "start hook runs inside the workspace" test -n "$(payload "$TMP/work/app" | "$REPO/hooks/session-log-start.sh")"
check "start hook skips a sibling folder" test -z "$(payload "$TMP/workshop" | "$REPO/hooks/session-log-start.sh")"

# The summariser's own `claude -p` session is never nudged or summarised.
check "start hook skips the child session" test -z "$(payload "$TMP/work/app" | SESSION_LOG_CHILD=1 "$REPO/hooks/session-log-start.sh")"
payload "$TMP/work/app" | SESSION_LOG_CHILD=1 "$REPO/hooks/session-log-end.sh"
check "end hook skips the child session" test ! -e "$HOME/.claude/hooks/logs/session-log.log"
# DRY_RUN keeps a failing check from calling the real `claude`.
payload "$TMP/work/app" | CLAUDE_CODE_USER_DELEGATED_SESSION=1 SESSION_LOG_DRY_RUN=1 "$REPO/hooks/session-log-end.sh"
check "end hook skips a teammate session" test ! -e "$HOME/.claude/hooks/logs/session-log.log"

# Summariser: only the user's and Claude's own words reach the model.
printf '%s' "$(payload "$TMP" "$REPO/tests/fixtures/transcript.jsonl")" >"$TMP/payload.json"
out=$(SESSION_LOG_FILE="$LOG" SESSION_LOG_STATE="$TMP/state.json" SESSION_LOG_DRY_RUN=1 \
  python3 -I "$REPO/hooks/session-log-summarize.py" "$TMP/payload.json")
check "summariser keeps both users' messages" grep -q "2 user messages" <<<"$out"
check "summariser keeps the user's words" grep -q "^USER: Add a retry to the fetch.$" <<<"$out"
check "summariser keeps Claude's words" grep -q "^CLAUDE: Done: three attempts, then fail.$" <<<"$out"
for hidden in REMINDER_TEXT TOOL_INPUT TOOL_OUTPUT SIDECHAIN_TEXT META_TEXT; do
  check "summariser drops $hidden" test -z "$(grep "$hidden" <<<"$out")"
done
out=$(SESSION_LOG_FILE="$LOG" SESSION_LOG_STATE="$TMP/state.json" SESSION_LOG_PROMPT="$TMP/missing.md" SESSION_LOG_DRY_RUN=1 \
  python3 -I "$REPO/hooks/session-log-summarize.py" "$TMP/payload.json")
check "summariser stops when its prompt file is missing" grep -q "can't read prompt file" <<<"$out"

# Summariser's model call, through a fake `claude` that records its arguments and finds nothing.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/claude-args"\necho NONE\n' "$TMP" >"$TMP/bin/claude"
chmod +x "$TMP/bin/claude"
out=$(PATH="$TMP/bin:$PATH" SESSION_LOG_FILE="$LOG" SESSION_LOG_STATE="$TMP/state-call.json" \
  python3 -I "$REPO/hooks/session-log-summarize.py" "$TMP/payload.json")
check "summariser calls claude with a full model ID" grep -qx -- "claude-sonnet-5-5" "$TMP/claude-args"
check "summariser sets medium effort" test "$(grep -A1 -x -- --effort "$TMP/claude-args" | tail -1)" = medium
check "summariser adds nothing when claude says NONE" grep -q "nothing worth keeping" <<<"$out"

# Teammate cleanup: marks idle teammates, clears the mark when the lead sends new work, and
# blocks the lead's Stop once per idle teammate it hasn't named yet.
mkdir -p "$HOME/.claude/teams/demo-team"
cp "$REPO/tests/fixtures/team-config.json" "$HOME/.claude/teams/demo-team/config.json"
key() { printf '%s' "$1" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:32])'; }
MARKS="$HOME/.claude/hooks/state/teammate-idle/$(key demo-team)"
cleanup() { "$REPO/hooks/teammate-cleanup.py" "$@"; }
mate_idle() {  # mate_idle <teammate> [team]
  jq -n --arg m "$1" --arg t "${2:-demo-team}" \
    '{session_id: "mate-session", hook_event_name: "TeammateIdle", teammate_name: $m, team_name: $t}' | cleanup idle
}
lead_send() {  # lead_send <to> <message as JSON>
  printf '{"session_id":"lead-session","tool_name":"SendMessage","tool_input":{"to":"%s","message":%s}}' "$1" "$2" | cleanup sent
}
lead_stop() {  # lead_stop [session] [stop_hook_active]
  printf '{"session_id":"%s","hook_event_name":"Stop","stop_hook_active":%s}' "${1:-lead-session}" "${2:-false}" | cleanup stop
}
decision() { jq -r '.decision // empty'; }

mate_idle builder
check "cleanup hook marks an idle teammate" test -f "$MARKS/$(key builder)"
lead_send builder '"Next task: the parser."'
check "a plain message clears the idle mark" test ! -e "$MARKS/$(key builder)"
mate_idle builder
lead_send "builder [ref1]" '{"type":"shutdown_request","reason":"done"}'
check "a shutdown request keeps the idle mark" test -f "$MARKS/$(key builder)"
check "Stop is silent when stop_hook_active is set" test -z "$(lead_stop lead-session true)"
check "Stop is silent outside the lead's session" test -z "$(lead_stop mate-session)"
out=$(lead_stop); code=$?
check "Stop blocks while a teammate is idle" test "$(decision <<<"$out")" = block
check "Stop exits 0 when it blocks" test "$code" -eq 0
check "Stop names the idle teammate" grep -q "idle: builder\." <<<"$(jq -r .reason <<<"$out")"
check "Stop doesn't block twice for the same idle teammates" test -z "$(lead_stop)"
mate_idle reviewer
out=$(lead_stop)
check "Stop blocks again when another teammate goes idle" test "$(decision <<<"$out")" = block
check "the new block names every idle teammate" grep -q "idle: builder, reviewer\." <<<"$(jq -r .reason <<<"$out")"
check "Stop stays quiet after that block" test -z "$(lead_stop)"
lead_send builder '"One more fix, please."'
check "Stop is silent while the idle set only shrinks" test -z "$(lead_stop)"
mate_idle builder
check "a teammate that took new work and went idle again counts as new" test "$(lead_stop | decision)" = block
lead_send builder '"More."'; lead_send reviewer '"More."'
check "Stop is silent with no idle teammates" test -z "$(lead_stop)"
check "an empty idle set clears what Stop last blocked on" test -z "$(ls -A "$HOME/.claude/hooks/state/teammate-idle/+last-blocked")"
mate_idle reviewer
check "Stop blocks again after the idle set emptied" test "$(lead_stop | decision)" = block
# New work, then idle again, with no Stop in between: a new idle episode, so Stop names it again.
lead_send reviewer '"One more thing."'
mate_idle reviewer
check "Stop blocks again when a teammate went idle after new work" test "$(lead_stop | decision)" = block
# Names can't reach outside the state folder, or share a file.
mate_idle fixture-marker ".."
mate_idle fixture-marker "../escape"
check "a team named .. writes nothing outside the state folder" test ! -e "$HOME/.claude/hooks/state/fixture-marker"
check "a team name with a slash stays inside the state folder" test ! -e "$HOME/.claude/hooks/state/escape"
mkdir -p "$HOME/.claude/teams/plus-team"
jq -n '{name: "plus-team", leadSessionId: "lead-2", members: [{name: "team-lead"}, {name: "a+b", joinedAt: 0}, {name: "ab", joinedAt: 0}]}' \
  >"$HOME/.claude/teams/plus-team/config.json"
mate_idle "a+b" plus-team
check "teammates a+b and ab don't share a mark" grep -q "idle: a+b\." <<<"$(lead_stop lead-2 | jq -r .reason)"
mate_idle ab plus-team
check "ab going idle is new after a+b" grep -q "idle: a+b, ab\." <<<"$(lead_stop lead-2 | jq -r .reason)"
# Marks are named by a hash of the name: case-stable on a case-insensitive volume, and short
# enough for any name. The log of unreadable payloads can't take a team's place either.
long=$(python3 -c 'print("é" * 43)')  # 258 bytes once percent-encoded, over the 255 limit
mkdir -p "$HOME/.claude/teams/case-team" "$HOME/.claude/teams/log-team"
jq -n --arg long "$long" '{name: "case-team", leadSessionId: "lead-3",
  members: [{name: "team-lead"}, {name: "Builder", joinedAt: 0}, {name: "builder", joinedAt: 0}, {name: $long, joinedAt: 0}]}' \
  >"$HOME/.claude/teams/case-team/config.json"
mate_idle Builder case-team
check "teammates Builder and builder don't share a mark" grep -q "idle: Builder\." <<<"$(lead_stop lead-3 | jq -r .reason)"
keys_differ_by_more_than_case() {  # true on any file system, not only a case-insensitive one
  python3 -I -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("cleanup", sys.argv[1])
hook = importlib.util.module_from_spec(spec); spec.loader.exec_module(hook)
sys.exit(hook.enc("Builder").casefold() == hook.enc("builder").casefold())' "$REPO/hooks/teammate-cleanup.py"
}
check "mark names for Builder and builder differ after case folding" keys_differ_by_more_than_case
mate_idle "$long" case-team
check "a teammate with a long accented name is marked idle" grep -qF "$long" <<<"$(lead_stop lead-3 | jq -r .reason)"
jq -n '{name: "unrecognised-payloads.log", leadSessionId: "lead-4", members: [{name: "team-lead"}, {name: "builder", joinedAt: 0}]}' \
  >"$HOME/.claude/teams/log-team/config.json"
echo '{}' | cleanup idle
mate_idle builder unrecognised-payloads.log
check "a team named like the payload log still gets its marks" \
  grep -q "idle: builder\." <<<"$(lead_stop lead-4 | jq -r .reason)"
out=$(echo 'not json' | cleanup stop); code=$?
check "cleanup hook exits 0 on a bad payload" test "$code" -eq 0
check "cleanup hook is silent on a bad payload" test -z "$out"

# codex exec guard: the review form from CLAUDE.md passes, and each missing part is refused.
codex_form() {  # codex_form [part to leave out]: the standard review command
  local parts=("codex exec" "-m gpt-6.2-sol" "-c 'model_reasoning_effort=\"medium\"'" "-s read-only"
    "-o /tmp/x.md \"prompt\"" "< /dev/null") kept=() part
  for part in "${parts[@]}"; do [ "$part" = "${1:-}" ] || kept+=("$part"); done
  echo "${kept[*]}"
}
guard() {  # guard <command> [event]: exit code of the guard; its stderr goes to $TMP/guard.err
  jq -n --arg c "$1" --arg e "${2:-PreToolUse}" '{hook_event_name: $e, tool_name: "Bash", tool_input: {command: $c}}' |
    "$REPO/hooks/codex-exec-guard.py" 2>"$TMP/guard.err" >"$TMP/guard.out"
}
allowed() {  # allowed <command> [event]: exit 0, no output
  guard "$@" && test ! -s "$TMP/guard.err" -a ! -s "$TMP/guard.out"
}
refused() {  # refused <text in the reason> <command> [event]: exit 2, a one-line reason naming the problem
  local want=$1; shift
  guard "$@"; local code=$?
  test "$code" -eq 2 && test "$(wc -l <"$TMP/guard.err")" -eq 1 && grep -qF -- "$want" "$TMP/guard.err"
}
check "codex guard allows the standard form" allowed "$(codex_form)"
check "codex guard allows it after cd ... &&" allowed "cd /repo/.worktrees/x && $(codex_form)"
check "codex guard allows other commands" allowed "git status && ls -la"
check "codex guard allows a quoted mention" allowed "git commit -m 'codex exec review is refused'"
check "codex guard refuses codex exec review" refused "codex exec review" "codex exec review --base main"
check "codex guard refuses a missing -m" refused "missing -m <model>" "$(codex_form "-m gpt-6.2-sol")"
check "codex guard refuses a missing effort" refused "model_reasoning_effort" \
  "$(codex_form "-c 'model_reasoning_effort=\"medium\"'")"
check "codex guard refuses a missing -s read-only" refused "-s read-only" "$(codex_form "-s read-only")"
check "codex guard refuses another sandbox" refused "-s read-only" "$(codex_form "-s read-only") -s workspace-write"
check "codex guard refuses a missing < /dev/null" refused "< /dev/null" "$(codex_form "< /dev/null")"
check "codex guard refuses a bad call after cd ... &&" refused "< /dev/null" "cd /x && $(codex_form "< /dev/null")"
check "codex guard refuses the codex e alias too" refused "missing -m" "codex e prompt"
check "codex guard allows the form in a skill's command" allowed "$(codex_form)" PreSkillShellCommand
check "codex guard refuses in a skill's command" refused "< /dev/null" "$(codex_form "< /dev/null")" PreSkillShellCommand
# Quoting and comments: a comment is not a command, and quoted text can't open a here-document.
check "codex guard allows a comment after the form" allowed "$(codex_form) # don't wait"
check "codex guard sees past a quoted <<" refused "codex exec review" \
  "$(printf '%s\n%s' "printf '%s\\n' '<<END'" "codex exec review --base main")"
check "codex guard sees into a quoted \$(...)" refused "< /dev/null" "out=\"\$($(codex_form "< /dev/null"))\""
split_cmds() {  # split_cmds <command>: each simple command the guards' splitter finds, one per line
  python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); from shellwords import simple_commands
for words, _ in simple_commands(sys.argv[2]): print(" ".join(words))' "$REPO/hooks" "$1"
}
check "shell splitter keeps the line after an arithmetic <<" \
  grep -qx "printf done" <<<"$(split_cmds $'printf \'%d\\n\' $((1 << 2))\nprintf done')"
guard_bad_payload() { echo "not json" | "$REPO/hooks/codex-exec-guard.py"; }
check "codex guard allows a payload it can't read" quiet guard_bad_payload

# Teammate guard: in a teammate or subagent session, no push, no merge into main, no deploy.
# Two repos: one on main, one on a feature branch. The lead's session is never affected.
for r in on-main on-feature; do
  git init -q -b main "$TMP/$r" && git -C "$TMP/$r" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
done
git -C "$TMP/on-feature" checkout -q -b feature
git -C "$TMP/on-main" branch -q feature  # on-main also has a feature branch and a tracked file
echo x >"$TMP/on-main/README.md" && git -C "$TMP/on-main" add README.md &&
  git -C "$TMP/on-main" -c user.name=t -c user.email=t@example.com commit -q -m readme
# The guard reads its ancestors' command lines up to the nearest Claude Code process, so every test
# runs it under a fake one: what runs the tests (a teammate's pane, say) never counts. The fake tmux
# stands for a server started with a teammate's command, above a lead's claude.
mkdir -p "$TMP/fakebin"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/fakebin/claude"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$TMP/fakebin/claude" >"$TMP/fakebin/tmux"
chmod +x "$TMP/fakebin/claude" "$TMP/fakebin/tmux"
tguard() {  # tguard <who: lead|agent|subagent|env|pane|under-tmux> <cwd> <command> [event]: the guard's exit code
  local who=$1 cwd=$2 cmd=$3 event=${4:-PreToolUse} extra='{}' run=("$TMP/fakebin/claude")
  case $who in
    agent) extra='{"agent_type":"general-purpose"}' ;;
    subagent) extra='{"agent_id":"a1b2c3"}' ;;
    pane) run=("$TMP/fakebin/claude" --agent-id probe@team --team-name team) ;;
    under-tmux) run=("$TMP/fakebin/tmux" new-session claude --agent-id probe@team) ;;
  esac
  jq -n --arg c "$cmd" --arg d "$cwd" --arg e "$event" --argjson x "$extra" \
    '{session_id: "s", hook_event_name: $e, tool_name: "Bash", tool_input: {command: $c}, cwd: $d} + $x' |
    if [ "$who" = env ]; then CLAUDE_CODE_USER_DELEGATED_SESSION=1 "${run[@]}"
    else env -u CLAUDE_CODE_USER_DELEGATED_SESSION "${run[@]}"; fi 2>"$TMP/tguard.err"
}
tg_pane_flag() {  # tg_pane_flag <flag words...>: refused, naming the flag, when the session's claude has these
  jq -n --arg d "$TMP/on-feature" '{session_id: "s", hook_event_name: "PreToolUse", tool_name: "Bash",
    tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION "$TMP/fakebin/claude" "$@" 2>"$TMP/tguard.err"
  test $? -eq 2 && grep -qF "started with ${1%%=*}" "$TMP/tguard.err"
}
tg_refused() {  # exit 2 and one line, giving the guard's own reason, not the fallback for a parse failure
  tguard "$@"; test $? -eq 2 && test "$(wc -l <"$TMP/tguard.err")" -eq 1 && ! grep -q "can't check" "$TMP/tguard.err"
}
tg_refuses_with() { local want=$1; shift; tg_refused "$@" && grep -qF -- "$want" "$TMP/tguard.err"; }
tg_allowed() { tguard "$@" && test ! -s "$TMP/tguard.err"; }
F="$TMP/on-feature" M="$TMP/on-main"
arith_push=$'printf \'%d\\n\' $((1 << 2))\ngit push'  # "<<" in arithmetic is a shift, not a here-document
refused_forms=(
  "$F|git push"
  "$F|git -C $TMP/elsewhere push origin feature"
  "$F|git -c core.pager=cat --no-pager push -u origin feature"
  "$TMP|cd $F && git push"
  "$M|git merge feature"
  "$M|git pull"
  "$F|git -C $M merge feature"
  "$F|git checkout main && git merge feature"
  "$F|git switch main; git merge feature"
  "$F|vercel deploy --prod"
  "$F|vercel --prod"
  "$F|npx vercel@latest deploy"
  "$F|supabase db push"
  "$M|git checkout README.md && git merge HEAD"
  "$F|git checkout - && git merge feature"
  "$F|git --git-dir=$M/.git --work-tree=$M merge HEAD"
  "$F|GIT_DIR=$M/.git git merge HEAD"
  "$M|$(printf '%s\n%s' "printf '%s\\n' '<<END'" "git merge HEAD")"
  "$F|out=\"\$(git push origin feature 2>&1)\""
  "$F|$(printf "cat <<EOF\n\$(git push)\nEOF")"
  "$F|$arith_push"
  "$M|git checkout feature README.md && git merge HEAD"
  "$M|git checkout -- --detach && git merge HEAD"
)
for form in "${refused_forms[@]}"; do
  shown=${form#*|}; shown=${shown//$TMP/\$TMP}; shown=${shown//$'\n'/\\n}
  check "teammate guard refuses: $shown" tg_refused agent "${form%%|*}" "${form#*|}"
  check "teammate guard leaves the lead alone: $shown" tg_allowed lead "${form%%|*}" "${form#*|}"
done
for form in "$F|git status && git log --oneline -3" "$F|git commit -m 'push and merge later'" "$F|git merge main" \
  "$M|git checkout feature && git merge main" "$F|vercel env pull .env.local" "$F|supabase db diff" \
  "$M|git checkout --detach main && git merge feature" "$M|git checkout -d main && git merge feature" \
  "$F|echo ';' git push --help" \
  "$F|$(printf "cat <<'EOF'\n\$(git push)\nEOF")"; do
  shown=${form#*|}; shown=${shown//$'\n'/\\n}
  check "teammate guard allows: $shown" tg_allowed agent "${form%%|*}" "${form#*|}"
done
check "teammate guard spots a subagent by agent_id" tg_refused subagent "$F" "git push"
check "teammate guard spots a teammate by its environment" tg_refused env "$F" "git push"
check "teammate guard spots a teammate in its own pane by --agent-id" tg_pane_flag --agent-id probe@team
check "teammate guard spots a teammate in its own pane by --team-name=" tg_pane_flag --team-name=team
check "teammate guard spots a teammate in its own pane by --parent-session-id" tg_pane_flag --parent-session-id 1234
check "teammate guard reads only up to the nearest claude" tg_allowed under-tmux "$F" "git push"
# The npm package's process (node .../claude-code/cli.js) is Claude Code too: the walk stops there.
mkdir -p "$TMP/fakebin/@anthropic-ai/claude-code"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/fakebin/@anthropic-ai/claude-code/cli.js"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$TMP/fakebin/@anthropic-ai/claude-code/cli.js" >"$TMP/fakebin/tmux-npm"
chmod +x "$TMP/fakebin/@anthropic-ai/claude-code/cli.js" "$TMP/fakebin/tmux-npm"
tg_npm_lead() {  # a lead run from the npm package, under a tmux started with a teammate's command
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION "$TMP/fakebin/tmux-npm" new-session claude --agent-id probe@team \
    2>"$TMP/tguard.err" && test ! -s "$TMP/tguard.err"
}
check "teammate guard stops at the npm package's claude too" tg_npm_lead
# Without ps the guard can't tell the lead from a teammate, so it refuses: fail closed.
mkdir -p "$TMP/nops" && ln -sf "$(command -v python3)" "$TMP/nops/python3"
tg_no_ps() {
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION PATH="$TMP/nops" "$TMP/fakebin/claude" 2>"$TMP/tguard.err"
  test $? -eq 2 && grep -qF "couldn't read its process tree" "$TMP/tguard.err"
}
check "teammate guard refuses when ps is missing" tg_no_ps
# A hook wrapper in a claude-code folder isn't Claude Code: the walk goes past it to the teammate.
mkdir -p "$TMP/tools/claude-code"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/tools/claude-code/run-hook.sh"
chmod +x "$TMP/tools/claude-code/run-hook.sh"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$TMP/tools/claude-code/run-hook.sh" >"$TMP/fakebin/claude-pane"
chmod +x "$TMP/fakebin/claude-pane"
tg_wrapper() {
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION bash "$TMP/fakebin/claude-pane" --agent-id worker@team 2>"$TMP/tguard.err"
  test $? -eq 2 && grep -qF "started with --agent-id" "$TMP/tguard.err"
}
check "teammate guard looks past a hook wrapper in a claude-code folder" tg_wrapper
# The npm package's lead behind a node option, in a folder whose name has a space.
mkdir -p "$TMP/Dev Tools/@anthropic-ai/claude-code"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/Dev Tools/@anthropic-ai/claude-code/cli.js"
chmod +x "$TMP/Dev Tools/@anthropic-ai/claude-code/cli.js"
# Its process line reads `/bin/bash --norc .../Dev Tools/@anthropic-ai/claude-code/cli.js`, as `node --opt ...` would.
printf '#!/bin/bash\nbash --norc "%s"\nexit $?\n' "$TMP/Dev Tools/@anthropic-ai/claude-code/cli.js" >"$TMP/fakebin/tmux-spaced"
chmod +x "$TMP/fakebin/tmux-spaced"
tg_npm_spaced_lead() {
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION "$TMP/fakebin/tmux-spaced" new-session claude --agent-id probe@team \
    2>"$TMP/tguard.err" && test ! -s "$TMP/tguard.err"
}
check "teammate guard sees the npm package's lead behind an option and a spaced folder" tg_npm_spaced_lead
# Only the npm entry point itself counts: a wrapper named cli.sh in a claude-code folder is passed by.
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/tools/claude-code/cli.sh"
chmod +x "$TMP/tools/claude-code/cli.sh"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$TMP/tools/claude-code/cli.sh" >"$TMP/fakebin/claude-pane-sh"
chmod +x "$TMP/fakebin/claude-pane-sh"
tg_cli_sh() {
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION bash "$TMP/fakebin/claude-pane-sh" --agent-id worker@team 2>"$TMP/tguard.err"
  test $? -eq 2 && grep -qF "started with --agent-id" "$TMP/tguard.err"
}
check "teammate guard looks past a cli.sh wrapper in a claude-code folder" tg_cli_sh
printf '#!/bin/bash\n"%s"\nexit $?\n' "$REPO/hooks/teammate-guard.py" >"$TMP/tools/claude-code/cli.js"
chmod +x "$TMP/tools/claude-code/cli.js"
printf '#!/bin/bash\n"%s"\nexit $?\n' "$TMP/tools/claude-code/cli.js" >"$TMP/fakebin/claude-pane-js"
chmod +x "$TMP/fakebin/claude-pane-js"
tg_cli_js() {
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION bash "$TMP/fakebin/claude-pane-js" --agent-id worker@team 2>"$TMP/tguard.err"
  test $? -eq 2 && grep -qF "started with --agent-id" "$TMP/tguard.err"
}
check "teammate guard looks past a project's own claude-code/cli.js wrapper" tg_cli_js
# A process line that isn't UTF-8 doesn't crash the guard: a ps that adds one, after the real list.
mkdir -p "$TMP/badps"
printf '#!/bin/bash\n"%s" "$@"\nprintf '"'"'caf\\351 x\\n'"'"'\n' "$(command -v ps)" >"$TMP/badps/ps"
chmod +x "$TMP/badps/ps"
tg_bad_ps_line() {  # tg_bad_ps_line <who: lead|pane>: the lead is allowed and a pane teammate refused, no traceback
  local run=("$TMP/fakebin/claude")
  [ "$1" = pane ] && run=("$TMP/fakebin/claude" --agent-id probe@team)
  jq -n --arg d "$TMP/on-feature" '{tool_input: {command: "git push"}, cwd: $d}' |
    env -u CLAUDE_CODE_USER_DELEGATED_SESSION PATH="$TMP/badps:$PATH" "${run[@]}" 2>"$TMP/tguard.err"
  local code=$?
  ! grep -q Traceback "$TMP/tguard.err" && if [ "$1" = pane ]; then test $code -eq 2; else test $code -eq 0; fi
}
check "teammate guard lets the lead through past a ps line that isn't UTF-8" tg_bad_ps_line lead
check "teammate guard still refuses a pane teammate past a ps line that isn't UTF-8" tg_bad_ps_line pane
# The folder says nothing about who runs a command: the lead works in worktrees too (14 Dec 2026).
check "teammate guard lets the lead push from a .worktrees/ folder" \
  tg_allowed lead "$TMP/repo/.worktrees/x" "git push origin dev"
check "teammate guard lets the lead push with -C into a worktree" tg_allowed lead "$TMP/repo" "git -C .worktrees/x push"
check "teammate guard lets the lead deploy from a worktree" tg_allowed lead "$TMP/repo" "vercel --cwd .worktrees/x --prod"
check "teammate guard still refuses a subagent's push from a worktree" \
  tg_refused subagent "$TMP/repo/.worktrees/x" "git push origin dev"
check "teammate guard names the push in a here-document body" \
  tg_refuses_with "refused git push:" agent "$F" "$(printf "cat <<EOF\n\$(git push)\nEOF")"
check "teammate guard names the push after an arithmetic <<" tg_refuses_with "refused git push:" agent "$F" "$arith_push"
# A teammate in its own pane gets every rule, as one in the lead's process does.
check "teammate guard refuses a pane teammate's merge after checkout -" \
  tg_refuses_with "can't read" pane "$F" "git checkout - && git merge feature"
check "teammate guard refuses a pane teammate's merge with --git-dir" \
  tg_refuses_with "--git-dir" pane "$F" "git --git-dir=$M/.git merge HEAD"
check "teammate guard says why it refuses --git-dir" tg_refused agent "$F" "git --git-dir=$M/.git merge HEAD"
check "teammate guard names --git-dir in its reason" grep -qF -- "--git-dir" "$TMP/tguard.err"
check "teammate guard refuses in a skill's command" tg_refused agent "$F" "git push" PreSkillShellCommand
check "teammate guard says why in its reason" grep -q "never push, merge to main or deploy" "$TMP/tguard.err"
tguard_bad_payload() { echo "not json" | CLAUDE_CODE_USER_DELEGATED_SESSION=1 "$REPO/hooks/teammate-guard.py"; }
check "teammate guard allows a payload it can't read" quiet tguard_bad_payload

# Installer: links everything, backs up what was there, and can run twice. Run it from
# another folder, as a user would.
CLAUDE_DIR="$TMP/claude"
CODEX_DIR="$TMP/codex"
mkdir -p "$CLAUDE_DIR"
echo "old" >"$CLAUDE_DIR/CLAUDE.md"
(cd "$TMP" && CLAUDE_DIR="$CLAUDE_DIR" CODEX_DIR="$CODEX_DIR" "$REPO/install.sh" >/dev/null)
check "installer links CLAUDE.md" test "$(readlink "$CLAUDE_DIR/CLAUDE.md")" = "$REPO/CLAUDE.md"
check "installer links AGENTS.md into Codex" test "$(readlink "$CODEX_DIR/AGENTS.md")" = "$REPO/AGENTS.md"
for path in "$REPO"/agents/*.md "$REPO"/hooks/*.sh "$REPO"/hooks/*.py "$REPO"/skills/*; do
  rel=${path#"$REPO"/}
  check "installer links $rel" test "$(readlink "$CLAUDE_DIR/$rel")" = "$path"
done
check "installer leaves no stray links" test -z "$(find "$CLAUDE_DIR" -name '\**')"
check "installer backs up what it replaces" grep -qx old "$CLAUDE_DIR"/backups/agent-harness-*/CLAUDE.md
check "installer is idempotent" test -z "$(cd "$TMP" && CLAUDE_DIR="$CLAUDE_DIR" CODEX_DIR="$CODEX_DIR" "$REPO/install.sh")"
# The guards import hooks/shellwords.py from their real folder, so they still work through the links.
# A guard that can't import its helper refuses a teammate's risky-looking command, so the
# allowed command must look risky too, and the refusal must give the guard's real reason.
linked_guard() {  # linked_guard <script> <command>: exit code of the linked guard in a subagent session
  jq -n --arg c "$2" '{agent_type: "general-purpose", cwd: "/", tool_input: {command: $c}}' |
    "$CLAUDE_DIR/hooks/$1" 2>"$TMP/linked.err"
}
linked_refuses() { linked_guard "$1" "$2"; test $? -eq 2 && grep -qF -- "$3" "$TMP/linked.err"; }
linked_allows() { linked_guard "$1" "$2" && test ! -s "$TMP/linked.err"; }
check "linked codex guard gives its own reason" \
  linked_refuses codex-exec-guard.py "codex exec review --base main" "refused: \`codex exec review\` takes no prompt"
check "linked codex guard allows the standard form" linked_allows codex-exec-guard.py "$(codex_form)"
check "linked teammate guard gives its own reason" linked_refuses teammate-guard.py "git push" "refused git push:"
check "linked teammate guard allows a commit that mentions a push" \
  linked_allows teammate-guard.py "git commit -m 'push it later'"

# Settings and skills.
SETTINGS="$REPO/settings.example.json"
check "settings.example.json parses" quiet jq -e '.hooks.SessionEnd' "$SETTINGS"
# Each hook command is "$HOME/.claude/hooks/<script>" in quotes, so a space in HOME can't split it,
# then any plain arguments. The script ships in hooks/.
quoted_hook() {  # quoted_hook <command>
  local path=${1#\"}; path=${path%%\"*}
  case $1 in "\"$path\"" | "\"$path\" "*) ;; *) return 1 ;; esac
  test "${path%/*}" = "\$HOME/.claude/hooks" && test -x "$REPO/hooks/${path##*/}"
}
while read -r cmd; do
  name=${cmd#*hooks/}
  check "settings run hooks/${name/\"/} by its quoted path" quoted_hook "$cmd"
done < <(jq -r '.. | objects | select(.type? == "command") | .command' "$SETTINGS" | sort -u)
spaced="$TMP/home with space"
mkdir -p "$spaced/.claude/hooks"
ln -s "$REPO"/hooks/*.py "$spaced/.claude/hooks/"
spaced_run() {  # spaced_run <command from the settings>: run it as the shell would, with a space in HOME
  echo '{"cwd": "/", "tool_input": {"command": "pwd"}}' | HOME="$spaced" sh -c "$1" 2>&1
}
while read -r cmd; do
  name=${cmd##*/}
  check "settings run ${name%\"} with a space in HOME" quiet spaced_run "$cmd"
done < <(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command' "$SETTINGS")
# Both guards run on Bash calls and on skills' shell commands, and block if they fail to run.
for event in PreToolUse PreSkillShellCommand; do
  for want in "codex-exec-guard.py|Bash(codex *)" "teammate-guard.py|"; do
    script=${want%%|*} cond=${want#*|}
    check "settings $event run $script${cond:+ if $cond}, blocking on failure" quiet jq -e \
      --arg ev "$event" --arg c "\"\$HOME/.claude/hooks/$script\"" --arg cond "$cond" \
      "[.hooks[\$ev][]? | select(.matcher == \"Bash\") | .hooks[]
        | select(.type == \"command\" and .command == \$c and (.if // \"\") == \$cond and .onFailure == \"block\")]
        | length == 1" "$SETTINGS"
  done
done
for rule in 'Bash(vercel deploy --prod:*)' 'Bash(vercel --prod:*)' 'Bash(git push origin main:*)' \
  'Bash(git push origin HEAD:main:*)'; do
  check "settings soft-deny $rule" quiet jq -e --arg r "$rule" ".autoMode.soft_deny | index(\$r)" "$SETTINGS"
done
for skill in "$REPO"/skills/*/; do
  check "skill $(basename "$skill") validates" quiet python3 -I "$REPO/skills/video-to-skill/scripts/validate_skill.py" "$skill"
done
# A description with no trigger cue fails, unless only the user can start the skill.
make_skill() {  # make_skill <name> [extra frontmatter line] [description]
  mkdir -p "$TMP/skills/$1"
  printf -- '---\nname: %s\ndescription: %s\n%s\n---\n\n%s\n' \
    "$1" "${3:-Formats release notes from the merged pull requests.}" "${2:-}" \
    "Read the merged pull requests since the last tag, group them by label, and write one line each." \
    >"$TMP/skills/$1/SKILL.md"
}
validate() { python3 -I "$REPO/skills/video-to-skill/scripts/validate_skill.py" "$TMP/skills/$1"; }
validate_fails() { validate "$1" >/dev/null; test $? -eq 1; }
make_skill no-trigger
out=$(validate no-trigger); code=$?
check "validator fails a skill with no trigger cue" test "$code" -eq 1
check "validator says the trigger cue is missing" grep -q "trigger cue" <<<"$out"
make_skill user-only "disable-model-invocation: true"
check "validator passes a user-only skill with no trigger cue" quiet validate user-only
make_skill part-word "" "Formats timestamps for ingestion."
check "validator wants a whole cue phrase, not part of a word" validate_fails part-word
make_skill with-cue "" "Formats timestamps. Use when the user pastes log lines with mixed time zones."
check "validator passes a skill with a use-when cue" quiet validate with-cue
make_skill commented "disable-model-invocation: true # only from /commented"
check "validator reads disable-model-invocation past a YAML comment" quiet validate commented
make_skill quoted-hash 'disable-model-invocation: "true # not a comment"'
check "validator keeps a # inside quotes" validate_fails quoted-hash
make_skill comment-cue "" "Formats release notes. # Use when testing"
check "validator doesn't take a cue from a YAML comment" validate_fails comment-cue

# CLAUDE.md drift: every hook it names ships in hooks/, every rule a hook cites is one of its
# headings, and it stays within a line budget, since longer files are followed less closely
# and every session pays for each line.
# hook_refs <file>: each hooks/<path> it names, written as hooks/, ./hooks/, ~/.claude/hooks/ or
# $HOME/.claude/hooks/. Only that leading part is dropped, so every later folder is kept.
hook_refs() {
  grep -oE "(^|[^A-Za-z0-9._/~\$-])(\\./|~/\\.claude/|\\\$HOME/\\.claude/)?hooks/[A-Za-z0-9._/-]*[A-Za-z0-9_-]" "$1" |
    sed -E "s#^[^A-Za-z0-9._/~\$-]?(\\./|~/\\.claude/|\\\$HOME/\\.claude/)?##" | LC_ALL=C sort -u
}
logical_lines() { grep -c '' "$1"; }  # counts a last line with no newline, unlike wc -l
printf "%s\n" "Run \`hooks/missing.py\`, then ~/.claude/hooks/a.py and \$HOME/.claude/hooks/b.sh." \
  "Also ./hooks/c.py and hooks/missing/hooks/teammate-guard.py. Not .git/hooks/pre-push or ../hooks/d.py." \
  >"$TMP/drift.md"
check "drift check finds every form of hooks/ path, and no other" test "$(hook_refs "$TMP/drift.md" | tr '\n' ' ')" = \
  "hooks/a.py hooks/b.sh hooks/c.py hooks/missing.py hooks/missing/hooks/teammate-guard.py "
{ seq 120; printf 121; } >"$TMP/long.md"
check "line budget counts a last line with no newline" test "$(logical_lines "$TMP/long.md")" -eq 121
while read -r ref; do
  check "CLAUDE.md's $ref is in the repo" test -e "$REPO/$ref"
done < <(hook_refs "$REPO/CLAUDE.md")
while read -r rule; do
  check "hooks cite CLAUDE.md's rule \"$rule\"" grep -qxF "## $rule" "$REPO/CLAUDE.md"
done < <(grep -d skip -hoE 'CLAUDE\.md, \\?"[^"\\]+' "$REPO"/hooks/* | sed -E 's/^CLAUDE\.md, \\?"//' | sort -u)
check "CLAUDE.md has at most 120 lines" test "$(logical_lines "$REPO/CLAUDE.md")" -le 120

# Client names: the repository is public. The list stays outside it, so a clone without one (CI) skips the scan.
if [ -s "$NAMES_FILE" ]; then
  names_clean() { (cd "$REPO" && CLIENT_NAMES_FILE="$NAMES_FILE" scripts/no-client-names.sh); }
  check "no client name in the files or any branch's history" quiet names_clean
else
  echo "skip no client name check: no list at $NAMES_FILE"
fi
printf 'worktree\n' >"$TMP/names"
(cd "$REPO" && CLIENT_NAMES_FILE="$TMP/names" scripts/no-client-names.sh >/dev/null 2>&1); code=$?
check "client-name guard fails on a listed name" test "$code" = 1
(cd "$REPO" && CLIENT_NAMES_FILE="$TMP/none" scripts/no-client-names.sh >/dev/null 2>&1); code=$?
check "client-name guard refuses to pass without a list" test "$code" = 2

echo
if [ "$fails" -gt 0 ]; then echo "$fails failed"; exit 1; fi
echo "all passed"
