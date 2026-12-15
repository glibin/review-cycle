# shellcheck shell=bash
# Shared helpers for review-cycle scripts.

PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

rc_init_paths() {
  # $1 = project dir
  PROJECT_DIR="$1"
  RC_DIR="$PROJECT_DIR/.claude/review-cycle"
  STATE="$RC_DIR/state.json"
  LOG="$RC_DIR/review-cycle.log"
  CODEX_LOG="$RC_DIR/codex.log"
  HOLD="$RC_DIR/hold"
}

log() {
  mkdir -p "$RC_DIR" 2>/dev/null || return 0
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null || true
}

st() { jq -r "$1 // empty" "$STATE"; }

st_update() {
  # $@ = jq args, last arg is the filter
  local tmp="$STATE.tmp.$$"
  jq "$@" "$STATE" > "$tmp" && mv "$tmp" "$STATE"
}

run_dir() { printf '%s/runs/%s' "$RC_DIR" "$(st .id)"; }

severity_rank() {
  case "$1" in critical) echo 4 ;; high) echo 3 ;; medium) echo 2 ;; low) echo 1 ;; *) echo 2 ;; esac
}

# Files changed vs base: committed + staged + unstaged + untracked.
changed_files() {
  local base="$1"
  {
    git -C "$PROJECT_DIR" diff --name-only "$base" 2>/dev/null
    git -C "$PROJECT_DIR" ls-files --others --exclude-standard 2>/dev/null
  } | sort -u
}

# run_codex <timeout_s> <schema> <out_json> <prompt_file> <log_file> [extra codex args...]
# Read-only sandbox, prompt via stdin, structured output. Returns codex's exit code
# (142 = timed out, 143 = stopped because the hook was killed).
# Codex runs under watchdog.pl in its own process group, in the background, so that the hook's
# signal trap can stop it at once (bash runs traps only after a foreground child exits).
CODEX_PID=""
run_codex() {
  local timeout="$1" schema="$2" out="$3" prompt="$4" logf="$5" rc=0
  shift 5
  rm -f "$out"
  (
    cd "$PROJECT_DIR" &&
      GIT_OPTIONAL_LOCKS=0 exec perl "$PLUGIN_ROOT/scripts/watchdog.pl" "$timeout" \
        codex exec -s read-only --ephemeral --color never \
        --output-schema "$schema" -o "$out" "$@" - < "$prompt" > "$logf" 2>&1
  ) &
  CODEX_PID=$!
  wait "$CODEX_PID" || rc=$?
  CODEX_PID=""
  return "$rc"
}

# hook_time_left — seconds left before Claude Code kills this hook (hooks.json timeout),
# keeping a margin to write the result.
hook_time_left() {
  echo $(( ${REVIEW_CYCLE_HOOK_TIMEOUT:-1800} - ($(date +%s) - HOOK_STARTED) - 90 ))
}

# decisions_section <review|supervisor> — binding user decisions made during the loop.
# Claude appends them to .claude/review-cycle/decisions.md; reviewers and the supervisor read them.
decisions_section() {
  [ -s "$RC_DIR/decisions.md" ] || return 0
  printf '## Binding user decisions (made during this loop)\n\n%s\n\n' "$(cat "$RC_DIR/decisions.md")"
  if [ "$1" = supervisor ]; then
    printf '%s\n' 'These are the user'"'"'s explicit choices. Never recommend reversing one under `rethink`.
If you are convinced a decision must be reversed, choose `escalate` and explain the conflict in
`question_for_user`. A `stop` or `continue` must also be consistent with them.'
  else
    printf '%s\n' 'Treat them as requirements. Do not report a finding whose only point is that one of these
decisions should have been made differently. If a decision causes a concrete bug, report the bug
and name the decision it comes from.'
  fi
}
