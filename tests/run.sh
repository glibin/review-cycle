#!/usr/bin/env bash
# review-cycle — end-to-end tests of the Stop-hook state machine with a fake `codex`.
# Usage: bash tests/run.sh        (needs bash, git, jq, perl; no network, no real Codex)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../plugins/review-cycle" && pwd)"
unset CLAUDE_PLUGIN_ROOT CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID REVIEW_CYCLE_SUPERVISOR
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

# ── fake codex: FAKE=clean|issues|fail for reviews, FAKE_SUP=<decision>|fail for the supervisor ──
mkdir -p "$TMP/bin"
cat > "$TMP/bin/codex" <<'FAKE_EOF'
#!/usr/bin/env bash
out=""; schema=""
while [ $# -gt 0 ]; do
  [ "$1" = "-o" ] && out="$2"; [ "$1" = "--output-schema" ] && schema="$2"; shift
done
cat > /dev/null
if [[ "$schema" == *supervisor* ]]; then
  [ "${FAKE_SUP:-continue}" = fail ] && exit 4
  q=""; [ "${FAKE_SUP:-continue}" = escalate ] && q="Drop feature X?"
  jq -n --arg d "${FAKE_SUP:-continue}" --arg q "$q" '{decision:$d, confidence:"high", pattern:"p",
    complexity_assessment:"c", root_cause:"r", simplifications:[{kind:"scope_cut", proposal:"cut X",
    eliminates:"F1 class", user_impact:"no X"}], recommendation:"do Y", question_for_user:$q, rationale:"why"}' > "$out"
  exit 0
fi
case "${FAKE:-clean}" in
  clean)  echo '{"verdict":"approve","summary":"ok","findings":[{"severity":"low","file":"a.txt","line":1,"title":"nit","details":"d","suggested_fix":"f"}]}' > "$out" ;;
  issues) echo '{"verdict":"needs_changes","summary":"bugs","findings":[{"severity":"high","file":"a.txt","line":1,"title":"Bug one","details":"d","suggested_fix":"f"},{"severity":"medium","file":"a.txt","line":2,"title":"Bug two","details":"d","suggested_fix":"f"}]}' > "$out" ;;
  fail)   echo "boom" >&2; exit 3 ;;
  hang)   # like the npm launcher: a wrapper whose real work runs in a child process
          sleep 300 & echo "$! $$" > "$FAKE_PIDS"; wait ;;
esac
FAKE_EOF
chmod +x "$TMP/bin/codex"
export PATH="$TMP/bin:$PATH"

# ── helpers ──
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { # check <name> <command...>
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name" "${OUT:0:300}"; fi
}

new_repo() {
  REPO="$TMP/repo-$1"; RC="$REPO/.claude/review-cycle"; TR="$TMP/transcript-$1.jsonl"
  mkdir -p "$REPO" && : > "$TR"
  git -C "$REPO" init -q && git -C "$REPO" config user.email t@t && git -C "$REPO" config user.name t
  printf 'one\n' > "$REPO/a.txt" && git -C "$REPO" add . && git -C "$REPO" commit -qm init
  printf 'one\ntwo\n' > "$REPO/a.txt"   # an uncommitted change to review
}
start() { (cd "$REPO" && bash "$ROOT/scripts/start.sh" --session S1 "$@"); }
hook() {
  OUT="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"}' "${SID:-S1}" "$TR" "$REPO" \
    | CLAUDE_PROJECT_DIR="$REPO" bash "$ROOT/scripts/stop-hook.sh")"
}
decision() { printf '%s' "$OUT" | jq -r '.decision // "allow"'; }
reason_has() { printf '%s' "$OUT" | jq -r '(.reason // "") + (.systemMessage // "")' | grep -q -- "$1"; }
phase() { jq -r .phase "$RC/state.json"; }
respond() { printf 'F1 fixed\nF2 fixed\n' > "$RC/runs/$(jq -r .id "$RC/state.json")/response-$1.md"; }

echo "review-cycle tests"

# 1. no active loop → allow
new_repo none
hook
check "no state → allow" [ "$OUT" = "{}" ]

# 2. clean review → simplify → done
new_repo clean
start >/dev/null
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
check "previous response reaches the reviewer prompt" grep -q "Claude's response to review 1" "$RC/runs/$(jq -r .id "$RC/state.json")/prompt-2.md"
respond 2
hook
check "limit reached → finish" reason_has "reached the limit of 2"
start --resume --max 3 >/dev/null
check "resume restores the loop with max 3" [ "$(jq -r '"\(.phase):\(.iteration):\(.max_iterations)"' "$RC/state.json")" = "fixing:2:3" ]
check "resume keeps decisions" [ -s "$RC/decisions.md" ]
FAKE=clean hook
check "resumed loop runs review 3" reason_has "review 3/3 found no blocking"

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

# 5. Codex failure: retry once, then stop
new_repo fail
start >/dev/null
FAKE=fail hook
check "first failure → block with retry" reason_has "will retry once"
FAKE=fail hook
check "second failure → finish" reason_has "failed twice"

# 6. no changes vs base
new_repo nochange
git -C "$REPO" checkout -q a.txt
start >/dev/null
hook
check "no changes → finish" reason_has "nothing to review"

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
OUT="$(printf '{"session_id":"S1","transcript_path":"%s","cwd":"%s"}' "$TR" "$REPO" \
  | FAKE=hang REVIEW_CYCLE_CODEX_TIMEOUT=2 CLAUDE_PROJECT_DIR="$REPO" \
    perl -e '$SIG{ALRM} = "IGNORE"; exec @ARGV' bash "$ROOT/scripts/stop-hook.sh")"
check "hanging codex → timed out, retry offered" reason_has "timed out after 2s"
sleep 1
check "hanging codex and its child are gone" bash -c "! { $(declare -f alive); FAKE_PIDS='$FAKE_PIDS' alive; }"

# 9. the hook itself is killed (Claude Code's hook timeout): codex stops, state is kept for --resume
new_repo killed
start --max 3 >/dev/null
FAKE=issues hook; respond 1
rm -f "$FAKE_PIDS"
printf '{"session_id":"S1","transcript_path":"%s","cwd":"%s"}' "$TR" "$REPO" \
  | FAKE=hang CLAUDE_PROJECT_DIR="$REPO" bash "$ROOT/scripts/stop-hook.sh" > "$TMP/killed.out" &
HOOK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_PIDS" ] && break; sleep 0.5; done
kill -TERM "$HOOK_PID"; wait "$HOOK_PID"; sleep 1
OUT="$(cat "$TMP/killed.out")"
check "killed hook → valid JSON, stop allowed" [ "$OUT" = "{}" ]
check "killed hook → codex and its child are gone" bash -c "! { $(declare -f alive); FAKE_PIDS='$FAKE_PIDS' alive; }"
check "killed hook → state saved to last-state.json" [ ! -f "$RC/state.json" -a "$(jq .iteration "$RC/last-state.json")" = 1 ]
start --resume --max 3 >/dev/null
FAKE=clean hook
check "resume after a killed hook re-runs the lost review" reason_has "review 2/3 found no blocking"

new_repo killed0
start >/dev/null
rm -f "$FAKE_PIDS"
printf '{"session_id":"S1","transcript_path":"%s","cwd":"%s"}' "$TR" "$REPO" \
  | FAKE=hang CLAUDE_PROJECT_DIR="$REPO" bash "$ROOT/scripts/stop-hook.sh" > /dev/null &
HOOK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$FAKE_PIDS" ] && break; sleep 0.5; done
kill -TERM "$HOOK_PID"; wait "$HOOK_PID"
start --resume >/dev/null
check "resume after a killed first review → implementing" [ "$(phase)" = implementing ]
FAKE=clean hook
check "…and review 1 runs again" reason_has "review 1/"

# 10. /review-cycle:set on an active loop
new_repo set
start --max 2 >/dev/null
(cd "$REPO" && bash "$ROOT/scripts/set.sh" --max 5 --severity high --no-simplify) >/dev/null
check "set changes max/severity/simplify" [ "$(jq -r '"\(.max_iterations):\(.min_severity):\(.simplify)"' "$RC/state.json")" = "5:high:false" ]
FAKE=issues hook; respond 1
check "set refuses an invalid value" bash -c "! (cd '$REPO' && bash '$ROOT/scripts/set.sh' --severity extreme)"
FAKE=clean hook
check "severity high + no-simplify → clean finish" reason_has "Simplify disabled"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
