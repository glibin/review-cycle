#!/usr/bin/env bash
# review-cycle — end-to-end tests of the Stop-hook state machine with a fake reviewer CLI.
# Usage: bash tests/run.sh [claude|codex]   (default: both hosts)
#   claude — the Claude Code plugin (plugins/review-cycle), reviewer = fake `codex`
#   codex  — the Codex plugin (codex-plugins/review-cycle), reviewer = fake `claude`
# Needs bash, git, jq, perl; no network, no real Codex or Claude.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ $# -eq 0 ]; then
  rc=0
  for h in claude codex; do bash "$HERE/run.sh" "$h" || rc=1; echo; done
  bash "$HERE/../tools/sync-shared.sh" --check || rc=1
  exit "$rc"
fi
HOST="$1"
case "$HOST" in
  claude) ROOT="$HERE/../plugins/review-cycle"; RC_REL=.claude/review-cycle; IMPL=Claude; REVIEWER=codex
          TIMEOUT_VAR=REVIEW_CYCLE_CODEX_TIMEOUT ;;
  codex)  ROOT="$HERE/../codex-plugins/review-cycle"; RC_REL=.review-cycle; IMPL=Codex; REVIEWER=claude
          TIMEOUT_VAR=REVIEW_CYCLE_CLAUDE_TIMEOUT ;;
  *) echo "usage: $0 [claude|codex]" >&2; exit 2 ;;
esac
ROOT="$(cd "$ROOT" && pwd)"
unset CLAUDE_PLUGIN_ROOT CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID REVIEW_CYCLE_SUPERVISOR REVIEW_CYCLE_NESTED
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

# ── fake reviewer: FAKE=clean|issues|fail|hang for reviews, FAKE_SUP=<decision>|fail for the supervisor.
# As `codex`: codex exec … --output-schema <file> -o <out> -   (writes <out>)
# As `claude`: claude -p --output-format stream-json --json-schema <schema> …   (stream on stdout)
mkdir -p "$TMP/bin"
cat > "$TMP/bin/fake-reviewer" <<'FAKE_EOF'
#!/usr/bin/env bash
me="$(basename "$0")"; out=""; schema=""; sup=false
printf '%s\n' "$*" > "$FAKE_ARGS"
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2" ;;
    --output-schema) [[ "$2" == *supervisor* ]] && sup=true ;;
    --json-schema) [[ "$2" == *'"decision"'* ]] && sup=true ;;
  esac
  shift
done
cat > /dev/null
emit() {   # $1 = JSON answer
  if [ "$me" = codex ]; then printf '%s\n' "$1" > "$out"
  else
    echo '{"type":"system","subtype":"init"}'
    echo "not json noise"
    jq -c -n --argjson o "$1" '{type:"result", subtype:"success", is_error:false, structured_output:$o}'
  fi
}
if [ "$sup" = true ]; then
  [ "${FAKE_SUP:-continue}" = fail ] && exit 4
  q=""; [ "${FAKE_SUP:-continue}" = escalate ] && q="Drop feature X?"
  emit "$(jq -c -n --arg d "${FAKE_SUP:-continue}" --arg q "$q" '{decision:$d, confidence:"high", pattern:"p",
    complexity_assessment:"c", root_cause:"r", simplifications:[{kind:"scope_cut", proposal:"cut X",
    eliminates:"F1 class", user_impact:"no X"}], recommendation:"do Y", question_for_user:$q, rationale:"why"}')"
  exit 0
fi
case "${FAKE:-clean}" in
  clean)  emit '{"verdict":"approve","summary":"ok","findings":[{"severity":"low","file":"a.txt","line":1,"title":"nit","details":"d","suggested_fix":"f"}]}' ;;
  issues) emit '{"verdict":"needs_changes","summary":"bugs","findings":[{"severity":"high","file":"a.txt","line":1,"title":"Bug one","details":"d","suggested_fix":"f"},{"severity":"medium","file":"a.txt","line":2,"title":"Bug two","details":"d","suggested_fix":"f"}]}' ;;
  noresult) echo '{"type":"result","subtype":"error_max_turns","is_error":true}' ;;
  authfail) if [ "$me" = codex ]; then echo "Error: Not logged in (LOGIN-EXPIRED)." >&2
            else echo '{"type":"system","subtype":"init"}'
                 echo '{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: LOGIN-EXPIRED.\nRun claude auth login"}'
            fi; exit 1 ;;
  fail)   echo "boom" >&2; exit 3 ;;
  hang)   # like the npm launcher: a wrapper whose real work runs in a child process
          sleep 300 & echo "$! $$" > "$FAKE_PIDS"; wait ;;
esac
FAKE_EOF
chmod +x "$TMP/bin/fake-reviewer"
ln -s fake-reviewer "$TMP/bin/$REVIEWER"
export PATH="$TMP/bin:$PATH" FAKE_ARGS="$TMP/reviewer.args"

# ── helpers ──
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { # check <name> <command...>
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name" "${OUT:0:300}"; fi
}

new_repo() {
  REPO="$TMP/repo-$1"; RC="$REPO/$RC_REL"; TR="$TMP/transcript-$1.jsonl"
  mkdir -p "$REPO" && : > "$TR"
  git -C "$REPO" init -q && git -C "$REPO" config user.email t@t && git -C "$REPO" config user.name t
  printf 'one\n' > "$REPO/a.txt" && git -C "$REPO" add . && git -C "$REPO" commit -qm init
  printf 'one\ntwo\n' > "$REPO/a.txt"   # an uncommitted change to review
}
start() { (cd "$REPO" && bash "$ROOT/scripts/start.sh" --session S1 "$@"); }
hook_input() { printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"}' "${SID:-S1}" "$TR" "$REPO"; }
# Claude Code passes the project dir in the environment; Codex only as the hook's cwd.
# exec: in a background pipeline $! must be the hook's own pid, not a subshell around it.
hook_env() { if [ "$HOST" = claude ]; then exec env CLAUDE_PROJECT_DIR="$REPO" "$@"; else exec env "$@"; fi; }
hook() { OUT="$(hook_input | (hook_env bash "$ROOT/scripts/stop-hook.sh"))"; }
decision() { printf '%s' "$OUT" | jq -r '.decision // "allow"'; }
reason_has() { printf '%s' "$OUT" | jq -r '(.reason // "") + (.systemMessage // "")' | grep -q -- "$1"; }
reason_has_text() { printf '%s' "$OUT" | grep -qF -- "$1"; }
phase() { jq -r .phase "$RC/state.json"; }
state_file() { if [ -f "$RC/state.json" ]; then echo "$RC/state.json"; else echo "$RC/last-state.json"; fi; }
respond() { printf 'F1 fixed\nF2 fixed\n' > "$RC/runs/$(jq -r .id "$RC/state.json")/response-$1.md"; }

echo "review-cycle tests — $HOST plugin (reviewer: fake $REVIEWER)"

# 1. no active loop → allow
new_repo none
hook
check "no state → allow" [ "$OUT" = "{}" ]

# 2. clean review → simplify → done (Codex plugin: no simplify step, done at once)
new_repo clean
start >/dev/null
if [ "$HOST" = codex ]; then
  FAKE=clean hook
  check "clean review → done, no simplify" [ "$(decision)" = allow ] && reason_has "review 1/3 clean"
  check "clean review → state removed, last-state kept" [ ! -f "$RC/state.json" -a -f "$RC/last-state.json" ]
  check "reviewer runs read-only (dontAsk, no edit tools)" bash -c "grep -q -- '--permission-mode dontAsk' '$FAKE_ARGS' && grep -q -- '--tools Read,Grep,Glob,Bash ' '$FAKE_ARGS'"
  check "loop dir is git-ignored" bash -c "[ -z \"\$(git -C '$REPO' status --porcelain -- .review-cycle)\" ]"
else
FAKE=clean hook
check "clean review blocks for simplify" [ "$(decision)" = block ]
check "clean review asks for the simplify skill" reason_has 'skill: "simplify"'
check "phase is simplifying" [ "$(phase)" = simplifying ]
hook
check "simplify not run → one nudge" reason_has "has not been run yet"
echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"simplify"}}]}}' >> "$TR"
hook
check "simplify detected → done" reason_has "done"
check "state removed, last-state kept" [ ! -f "$RC/state.json" -a -f "$RC/last-state.json" ]
fi

# 3. issues → fix → limit reached → resume
new_repo issues
start --max 2 --supervisor off >/dev/null
FAKE=issues hook
check "issues → block with findings" reason_has "Bug one"
check "phase fixing, iteration 1" [ "$(phase):$(jq .iteration "$RC/state.json")" = "fixing:1" ]
hook
check "missing response → nudge" reason_has "response-1.md"
respond 1
printf '%s\n' '- [round 1] keep the API as is — user choice' > "$RC/decisions.md"
FAKE=issues hook
check "review 2 runs and blocks" reason_has "review 2/2"
check "decisions reach the reviewer prompt" grep -q "keep the API as is" "$RC/runs/$(jq -r .id "$RC/state.json")/prompt-2.md"
check "previous response reaches the reviewer prompt" grep -q "$IMPL's response to review 1" "$RC/runs/$(jq -r .id "$RC/state.json")/prompt-2.md"
check "prompt names the implementer" grep -q "Another agent ($IMPL)" "$RC/runs/$(jq -r .id "$RC/state.json")/prompt-2.md"
respond 2
hook
check "limit reached → finish" reason_has "reached the limit of 2"
start --resume --max 3 >/dev/null
check "resume restores the loop with max 3" [ "$(jq -r '"\(.phase):\(.iteration):\(.max_iterations)"' "$RC/state.json")" = "fixing:2:3" ]
check "resume keeps decisions" [ -s "$RC/decisions.md" ]
FAKE=clean hook
check "resumed loop runs review 3" reason_has "review 3/3"

# 4. other session, hold file, corrupt state
new_repo misc
start >/dev/null
SID=OTHER hook
check "other session → allow, state untouched" [ "$OUT" = "{}" -a "$(phase)" = implementing ]
touch "$RC/hold"
hook
check "hold file → allow once and removed" [ "$OUT" = "{}" -a ! -f "$RC/hold" -a "$(phase)" = implementing ]
echo '{broken' > "$RC/state.json"
hook
check "corrupt state → allow and cleanup" [ "$(decision)" = allow -a ! -f "$RC/state.json" ]

# 5. reviewer failure: retry once, then stop
new_repo fail
start >/dev/null
FAKE=fail hook
check "first failure → block with retry" reason_has "will retry once"
FAKE=fail hook
check "second failure → finish" reason_has "failed twice"
if [ "$HOST" = codex ]; then
  new_repo noresult
  start >/dev/null
  FAKE=noresult hook
  check "claude without structured output → counted as a failure" reason_has "will retry once"
fi

# 5a. the reason of a failure reaches the agent and the user; --resume keeps the old limit
new_repo authfail
start --max 3 >/dev/null
FAKE=authfail hook
check "failure reason in the retry message" reason_has "LOGIN-EXPIRED"
FAKE=authfail hook
check "failure reason in the final message" reason_has "LOGIN-EXPIRED"
check "final message suggests --resume" reason_has "\-\-resume"
start --resume >/dev/null
check "resume after a failed first review keeps max 3" [ "$(jq -r '"\(.phase):\(.max_iterations)"' "$RC/state.json")" = "implementing:3" ]

# 5b. the reviewer runs this plugin's hook too (nested agent) → it must stay out of the way
new_repo nested
start >/dev/null
OUT="$(hook_input | (hook_env REVIEW_CYCLE_NESTED=1 bash "$ROOT/scripts/stop-hook.sh"))"
check "nested reviewer session → allow, loop untouched" [ "$OUT" = "{}" -a "$(phase)" = implementing ]

# 6. no changes vs base
new_repo nochange
git -C "$REPO" checkout -q a.txt
start >/dev/null
hook
check "no changes → finish" reason_has "nothing to review"

# 6b. untracked files that were there before the loop are not part of the change
new_repo preuntracked
git -C "$REPO" checkout -q a.txt
mkdir -p "$REPO/build" && printf 'old\n' > "$REPO/build/old.js"
start >/dev/null
hook
check "only pre-existing untracked files → nothing to review" reason_has "nothing to review"

new_repo untracked
mkdir -p "$REPO/build" && printf 'old\n' > "$REPO/build/old.js" && printf 'keep\n' > "$REPO/build/touched.js"
OUT="$(start)"
check "start reports pre-existing untracked files" reason_has_text "2 file(s) already there"
ID="$(jq -r .id "$RC/state.json")"; P="$RC/runs/$ID/prompt-1.md"
printf 'new\n' > "$REPO/new.txt"; printf 'changed more\n' > "$REPO/build/touched.js"
FAKE=clean hook
check "new untracked file listed as new" grep -qF -- "- new.txt (new, untracked)" "$P"
check "changed pre-existing untracked file listed" grep -qF "build/touched.js" "$P"
check "unchanged pre-existing untracked file not listed" bash -c "! grep -qF 'build/old.js' '$P'"
check "prompt says pre-existing untracked files are excluded" grep -qF "1 untracked file(s) already existed" "$P"
check "change size counts new untracked lines only" [ "$(jq '.history[0].lines' "$(state_file)")" = 3 ]

new_repo many
for i in 1 2 3 4 5; do printf 'x\n' > "$REPO/f$i.txt"; done
start >/dev/null
ID="$(jq -r .id "$RC/state.json")"
git -C "$REPO" add f1.txt f2.txt f3.txt f4.txt f5.txt   # now tracked, still uncommitted: part of the change
REVIEW_CYCLE_MAX_LISTED_FILES=3 FAKE=clean hook
check "huge change: the list in the prompt is cut" grep -qF "… and 3 more" "$RC/runs/$ID/prompt-1.md"
check "huge change: the full list is in files-1.txt" [ "$(grep -c . "$RC/runs/$ID/files-1.txt")" = 6 ]

# 7. supervisor: escalate pauses the loop, rethink grants a bonus round, stop reports
new_repo sup
start --max 3 >/dev/null
FAKE=issues hook; respond 1
FAKE=issues FAKE_SUP=escalate hook
check "escalate → question for the user" reason_has "Drop feature X?"
check "escalate → hold file" [ -f "$RC/hold" ]
hook
check "stop after asking → loop not advanced" [ "$OUT" = "{}" -a "$(jq .iteration "$RC/state.json")" = 2 ]

new_repo rethink
start --max 2 >/dev/null
FAKE=issues hook; respond 1
FAKE=issues FAKE_SUP=rethink hook
check "rethink → change-the-approach instructions" reason_has "SUPERVISOR: change the approach"
check "rethink → one bonus round" [ "$(jq .max_iterations "$RC/state.json")" = 3 ]

new_repo stop
start --max 3 >/dev/null
FAKE=issues hook; respond 1
FAKE=issues FAKE_SUP=stop hook
check "stop → reporting phase" [ "$(phase)" = reporting ]
hook
check "reporting → finish" reason_has "stopped by the supervisor"

new_repo supfail
start --max 3 >/dev/null
FAKE=issues hook; respond 1
FAKE=issues FAKE_SUP=fail hook
check "supervisor failure → plain fixing round" [ "$(decision)" = block -a "$(phase)" = fixing ]

# 8. a hanging Codex: the timeout stops it (even with SIGALRM ignored by the parent) and its child
alive() { local p; for p in $(cat "$FAKE_PIDS" 2>/dev/null); do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
export FAKE_PIDS="$TMP/codex.pids"
new_repo hang
start >/dev/null
OUT="$(hook_input | (hook_env FAKE=hang "$TIMEOUT_VAR=2" \
    perl -e '$SIG{ALRM} = "IGNORE"; exec @ARGV' bash "$ROOT/scripts/stop-hook.sh"))"
check "hanging reviewer → timed out, retry offered" reason_has "timed out after 2s"
sleep 1
check "hanging reviewer and its child are gone" bash -c "! { $(declare -f alive); FAKE_PIDS='$FAKE_PIDS' alive; }"

# 9. the hook itself is killed (Claude Code's hook timeout): codex stops, state is kept for --resume
new_repo killed
start --max 3 >/dev/null
FAKE=issues hook; respond 1
rm -f "$FAKE_PIDS"
hook_input | hook_env FAKE=hang bash "$ROOT/scripts/stop-hook.sh" > "$TMP/killed.out" &
HOOK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_PIDS" ] && break; sleep 0.5; done
kill -TERM "$HOOK_PID"; wait "$HOOK_PID"; sleep 1
OUT="$(cat "$TMP/killed.out")"
check "killed hook → valid JSON, stop allowed" [ "$OUT" = "{}" ]
check "killed hook → reviewer and its child are gone" bash -c "! { $(declare -f alive); FAKE_PIDS='$FAKE_PIDS' alive; }"
check "killed hook → state saved to last-state.json" [ ! -f "$RC/state.json" -a "$(jq .iteration "$RC/last-state.json")" = 1 ]
start --resume --max 3 >/dev/null
FAKE=clean hook
check "resume after a killed hook re-runs the lost review" reason_has "review 2/3"

new_repo killed0
start >/dev/null
rm -f "$FAKE_PIDS"
hook_input | hook_env FAKE=hang bash "$ROOT/scripts/stop-hook.sh" > /dev/null &
HOOK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_PIDS" ] && break; sleep 0.5; done
kill -TERM "$HOOK_PID"; wait "$HOOK_PID"
start --resume >/dev/null
check "resume after a killed first review → implementing" [ "$(phase)" = implementing ]
FAKE=clean hook
check "…and review 1 runs again" reason_has "review 1/"

# 9b. the host SIGKILLs the hook's whole process group (no trap runs): the reviewer still stops
new_repo groupkill
start >/dev/null
rm -f "$FAKE_PIDS"
hook_input | hook_env FAKE=hang perl -e 'setpgrp(0, 0); exec @ARGV' bash "$ROOT/scripts/stop-hook.sh" > /dev/null &
HOOK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_PIDS" ] && break; sleep 0.5; done
kill -KILL -- "-$HOOK_PID"; wait "$HOOK_PID" 2>/dev/null
for _ in 1 2 3 4 5 6; do alive || break; sleep 0.5; done
check "SIGKILLed hook group → reviewer and its child are gone" bash -c "! { $(declare -f alive); FAKE_PIDS='$FAKE_PIDS' alive; }"

# 10. /review-cycle:set on an active loop
new_repo set
start --max 2 >/dev/null
if [ "$HOST" = codex ]; then
  (cd "$REPO" && bash "$ROOT/scripts/set.sh" --max 5 --severity high) >/dev/null
  check "set refuses --simplify (no simplify step)" bash -c "! (cd '$REPO' && bash '$ROOT/scripts/set.sh' --simplify) 2>/dev/null"
else
  (cd "$REPO" && bash "$ROOT/scripts/set.sh" --max 5 --severity high --no-simplify) >/dev/null
fi
check "set changes max/severity/simplify" [ "$(jq -r '"\(.max_iterations):\(.min_severity):\(.simplify)"' "$RC/state.json")" = "5:high:false" ]
FAKE=issues hook; respond 1
check "set refuses an invalid value" bash -c "! (cd '$REPO' && bash '$ROOT/scripts/set.sh' --severity extreme)"
FAKE=clean hook
check "severity high + no simplify → clean finish" reason_has "review 2/5 clean"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
