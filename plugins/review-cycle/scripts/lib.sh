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

# Untracked, non-ignored files outside the loop dir, one "<size>:<mtime> <path>" line each
# ("-" when the file cannot be stat'ed).
untracked_fingerprints() {
  git -C "$PROJECT_DIR" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null \
    | awk -v p="$RC_DIR_REL/" 'index($0, p) != 1' \
    | ( cd "$PROJECT_DIR" && perl -MTime::HiRes=lstat -ne \
        'chomp; my @s = lstat($_); print((@s ? "$s[7]:$s[9]" : "-"), " $_\n")' )
}

# Untracked files that are part of the change: start.sh snapshots the untracked files of the
# project (untracked-at-start.txt), and those still unchanged (same size and mtime) are left out,
# so build output or dependencies that were already lying around are not reviewed.
new_untracked() {
  local snap
  snap="$(run_dir)/untracked-at-start.txt"
  if [ -s "$snap" ]; then
    untracked_fingerprints | awk 'NR == FNR { seen[$0] = 1; next } !($0 in seen) { sub(/^[^ ]* /, ""); print }' "$snap" -
  else
    untracked_fingerprints | sed 's/^[^ ]* //'
  fi
}

# Number of untracked files that existed unchanged when the loop started.
preexisting_untracked_count() {
  local snap
  snap="$(run_dir)/untracked-at-start.txt"
  [ -s "$snap" ] || { echo 0; return; }
  untracked_fingerprints | awk 'NR == FNR { seen[$0] = 1; next } ($0 in seen) { n++ } END { print n + 0 }' "$snap" -
}

# Files changed vs base: committed + staged + unstaged + new untracked (outside the loop dir).
changed_files() {
  local base="$1"
  {
    git -C "$PROJECT_DIR" -c core.quotePath=false diff --name-only "$base" 2>/dev/null \
      | awk -v p="$RC_DIR_REL/" 'index($0, p) != 1'
    new_untracked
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
