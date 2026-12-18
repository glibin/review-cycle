# shellcheck shell=bash
# Shared helpers for review-cycle scripts.

# Always from this file's location: CLAUDE_PLUGIN_ROOT in the environment may belong to another plugin.
PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=host.sh
source "$PLUGIN_ROOT/scripts/host.sh"
# Names for the prompt templates ({{IMPLEMENTER}}, {{REVIEWER}}).
export T_IMPLEMENTER="$RC_IMPLEMENTER" T_REVIEWER="$RC_REVIEWER" T_TOOLS_NOTE="${RC_REVIEWER_TOOLS_NOTE:-}"

rc_init_paths() {
  # $1 = project dir
  PROJECT_DIR="$1"
  RC_DIR="$PROJECT_DIR/$RC_DIR_REL"
  STATE="$RC_DIR/state.json"
  LOG="$RC_DIR/review-cycle.log"
  REVIEWER_LOG="$RC_DIR/$RC_REVIEWER_ID.log"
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

# run_reviewer <timeout_s> <review|supervisor> <schema> <out_json> <prompt_file> <log_file>
# Runs the reviewer CLI (host.sh: reviewer_argv) with the prompt on stdin and a structured JSON
# answer in <out_json>. Returns its exit code (142 = timed out, 143 = stopped because the hook
# was killed). It runs under watchdog.pl, in the background, so that the hook's signal trap can
# stop it at once (bash runs traps only after a foreground child exits).
REVIEWER_PID=""
run_reviewer() {
  local timeout="$1" kind="$2" schema="$3" out="$4" prompt="$5" logf="$6" rc=0
  rm -f "$out"
  reviewer_argv "$kind" "$schema" "$out"
  (
    cd "$PROJECT_DIR" &&
      REVIEW_CYCLE_NESTED=1 GIT_OPTIONAL_LOCKS=0 exec perl "$PLUGIN_ROOT/scripts/watchdog.pl" "$timeout" \
        "${REVIEWER_ARGV[@]}" < "$prompt" > "$logf" 2>&1
  ) &
  REVIEWER_PID=$!
  wait "$REVIEWER_PID" || rc=$?
  REVIEWER_PID=""
  if [ "$rc" -eq 0 ]; then reviewer_extract "$logf" "$out" || rc=1; fi
  return "$rc"
}

# hook_time_left — seconds left before the host (Claude Code / Codex) kills this hook (hooks.json timeout),
# keeping a margin to write the result.
hook_time_left() {
  echo $(( ${REVIEW_CYCLE_HOOK_TIMEOUT:-1800} - ($(date +%s) - HOOK_STARTED) - 90 ))
}

# decisions_section <review|supervisor> — binding user decisions made during the loop.
# The implementer appends them to <RC_DIR>/decisions.md; reviewers and the supervisor read them.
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
