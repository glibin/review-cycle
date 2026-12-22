# shellcheck shell=bash
# review-cycle host profile: Codex implements, Claude (Claude Code CLI) reviews.
# Everything else in scripts/ is a copy of the Claude Code plugin's shared scripts
# (plugins/review-cycle/scripts), synced by tools/sync-shared.sh. Keep host-specific
# behaviour in this file only.

RC_HOST=codex
RC_IMPLEMENTER=Codex
RC_REVIEWER=Claude
RC_REVIEWER_ID=claude                     # log file names: claude.log, claude-<k>.log
RC_DIR_REL=.review-cycle
RC_HAS_SIMPLIFY=false
RC_CMD_START='$review-cycle:start'
RC_CMD_SET='$review-cycle:set'
RC_REVIEW_TIMEOUT="${REVIEW_CYCLE_CLAUDE_TIMEOUT:-1500}"
RC_REVIEW_MODEL_DEFAULT="${REVIEW_CYCLE_CLAUDE_MODEL:-}"

rc_host_project_dir() { printf '%s' "${1:-$PWD}"; }    # $1 = hook cwd
rc_host_session_id()  { printf '%s' "${CODEX_THREAD_ID:-}"; }

reviewer_check() {
  command -v claude >/dev/null 2>&1 && return 0
  echo "claude CLI not found on PATH. Install Claude Code (https://claude.com/claude-code) and log in once with: claude"
  return 1
}

# Read-only tools for the reviewer: file reading/search and read-only git commands.
# Anything else is denied (permission mode dontAsk). REVIEW_CYCLE_CLAUDE_ALLOW adds permission
# rules, separated by ";", e.g. REVIEW_CYCLE_CLAUDE_ALLOW='Bash(npm test:*);Bash(pytest:*)'.
RC_CLAUDE_READONLY=(Read Grep Glob
  "Bash(git diff:*)" "Bash(git log:*)" "Bash(git show:*)" "Bash(git status:*)"
  "Bash(git ls-files:*)" "Bash(git blame:*)" "Bash(git grep:*)" "Bash(git rev-parse:*)")
RC_CLAUDE_EXTRA=""
if [ -n "${REVIEW_CYCLE_CLAUDE_ALLOW:-}" ]; then
  IFS=';' read -r -a _rc_allow <<< "$REVIEW_CYCLE_CLAUDE_ALLOW"
  for _r in "${_rc_allow[@]}"; do
    _r="${_r#"${_r%%[![:space:]]*}"}"; _r="${_r%"${_r##*[![:space:]]}"}"
    [ -n "$_r" ] || continue
    RC_CLAUDE_READONLY+=("$_r")
    RC_CLAUDE_EXTRA="${RC_CLAUDE_EXTRA:+$RC_CLAUDE_EXTRA, }\`$_r\`"
  done
  unset _rc_allow _r
fi
RC_REVIEWER_TOOLS_NOTE="
Your tools: Read, Grep and Glob, plus read-only \`git\` commands and simple read-only shell commands
(\`cat\`, \`ls\`, …)${RC_CLAUDE_EXTRA:+, and also $RC_CLAUDE_EXTRA}. Other commands are denied,
so reason about the behaviour from the code; do not spend turns retrying denied commands.
"

# reviewer_argv <review|supervisor> <schema> <out_json> — the reviewer command line in REVIEWER_ARGV.
# Claude gets the prompt on stdin and streams JSON events to the log; reviewer_extract pulls the
# structured answer out of the final "result" event.
reviewer_argv() {
  local kind="$1" schema="$2" model extra
  REVIEWER_ARGV=(claude -p --output-format stream-json --verbose
    --json-schema "$(cat "$schema")"
    --tools "Read,Grep,Glob,Bash" --allowedTools "${RC_CLAUDE_READONLY[@]}"
    --permission-mode dontAsk --no-session-persistence)
  if [ "$kind" = supervisor ]; then
    model="${REVIEW_CYCLE_SUPERVISOR_MODEL:-$(st .model)}"
    extra="${REVIEW_CYCLE_SUPERVISOR_ARGS:---effort high}"
  else
    model="$(st .model)"
    extra="${REVIEW_CYCLE_CLAUDE_ARGS:-}"
  fi
  [ -n "$model" ] && REVIEWER_ARGV+=(--model "$model")
  # shellcheck disable=SC2206  # intentional word splitting of user-provided extra args
  [ -n "$extra" ] && REVIEWER_ARGV+=($extra)
  return 0
}

# reviewer_extract <log> <out_json>
reviewer_extract() {
  local result
  result="$(jq -R -c 'fromjson? | select(type == "object" and .type == "result")' "$1" 2>/dev/null | tail -n 1)"
  [ -n "$result" ] || { echo "[review-cycle] no result event from claude" >> "$1"; return 1; }
  if ! printf '%s' "$result" | jq -e '.is_error != true and (.structured_output | type == "object")' >/dev/null 2>&1; then
    printf '[review-cycle] claude returned no structured output: %s\n' "$(printf '%s' "$result" | jq -c '{subtype, is_error, result}' 2>/dev/null | cut -c1-600)" >> "$1"
    return 1
  fi
  printf '%s' "$result" | jq '.structured_output' > "$2"
}

# reviewer_error <log> — why a run failed, in a few lines, for the user: reviewer_extract's
# diagnosis, else the error text of the "result" event ("Failed to authenticate…"), else the end
# of the non-JSON output (stderr).
reviewer_error() {
  local msg
  msg="$(grep -F '[review-cycle]' "$1" 2>/dev/null | tail -n 1)"
  [ -n "$msg" ] || msg="$(jq -R -r 'fromjson? | select(type == "object" and .type == "result" and .is_error == true)
    | (.result // .subtype // "error") | tostring | gsub("\n"; " ")' "$1" 2>/dev/null | tail -n 1)"
  [ -n "$msg" ] || msg="$(grep -v '^{' "$1" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 8)"
  printf '%s\n' "$msg" | cut -c1-500
}
