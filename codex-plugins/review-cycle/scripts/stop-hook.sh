#!/usr/bin/env bash
# review-cycle — Stop hook (shared by the Claude Code and the Codex plugin; see host.sh).
#
# State machine (state lives in <RC_DIR>/state.json):
#
#   implementing --stop--> [review 1] --clean--> simplifying --stop--> done   (no simplify: done)
#                                     \-issues-> fixing(1)
#   fixing(k)    --stop--> k < max: [review k+1] -> (clean -> simplifying | issues -> fixing(k+1))
#                          k = max: final_check ? [final review] : done (limit reached)
#
# The reviewer (Codex for Claude Code, Claude for Codex) runs INSIDE this hook (hook timeout
# 3600s, review timeout 1500s by default), so it is not subject to the agent's tool time limits.
#
# Supervisor (supervisor.sh): when the loop is not converging, a second reviewer call looks at all
# rounds and decides continue | rethink (change approach) | escalate (ask user) | stop.
#
# Contract: always print exactly one JSON object to stdout; on unexpected errors fail open
# (allow the stop) and remove the state so the user is never trapped.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=supervisor.sh
source "$SCRIPT_DIR/supervisor.sh"
HOOK_STARTED=$(date +%s)

# The reviewer runs inside this hook; if it is itself an agent with this plugin, stay out of its way.
[ -n "${REVIEW_CYCLE_NESTED:-}" ] && { echo '{}'; exit 0; }

command -v jq >/dev/null 2>&1 || { echo '{}'; exit 0; }

INPUT="$(cat)"
HOOK_SID="$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)"
TRANSCRIPT="$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)"
HOOK_CWD="$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)"
rc_init_paths "$(rc_host_project_dir "$HOOK_CWD")"

# ── output helpers ──────────────────────────────────────────────────────────
EMITTED=0
allow() {
  EMITTED=1
  if [ -n "${1:-}" ]; then
    jq -n --arg m "$1" '{systemMessage:$m}' 2>/dev/null || echo '{}'
  else
    echo '{}'
  fi
  exit 0
}

block() {
  # $1 = reason (to the implementing agent), $2 = systemMessage (to user)
  EMITTED=1
  jq -n --arg r "$1" --arg s "${2:-review-cycle}" '{decision:"block", reason:$r, systemMessage:$s}' 2>/dev/null \
    || printf '{"decision":"block","reason":"review-cycle: read %s/ for the latest review and continue."}\n' "$RC_DIR_REL"
  exit 0
}

finish() {
  # $1 = message for the user. Keeps runs/ for history, removes the active state.
  log "finish: $1"
  # Keep the final state so the loop can be resumed: <start> --resume --max N
  jq --arg m "$1" '.finished_at = (now | todate) | .finish_message = $m' "$STATE" > "$RC_DIR/last-state.json" 2>/dev/null || true
  rm -f "$STATE" "$HOLD"
  allow "$1"
}

# Fail open: if we ever exit without a decision, allow the stop and drop the active state,
# but keep a copy in last-state.json so the loop can be continued with --resume.
fail_open() {
  [ "$EMITTED" = 1 ] && return
  EMITTED=1
  log "ERROR: exited without a decision — failing open"
  if [ -f "$STATE" ] && jq --arg m "review-cycle: the hook failed or was stopped (round $(st .iteration) done); continue with $RC_CMD_START --resume" \
      '.finished_at = (now | todate) | .finish_message = $m' "$STATE" > "$RC_DIR/last-state.json.tmp" 2>/dev/null; then
    mv "$RC_DIR/last-state.json.tmp" "$RC_DIR/last-state.json"
    log "state saved to last-state.json — continue with: $RC_CMD_START --resume"
  fi
  rm -f "$STATE" "$RC_DIR/last-state.json.tmp"
  echo "{}"
}
trap fail_open EXIT

# The host kills the hook on its timeout: stop the reviewer (the watchdog takes its whole process
# group down) and fail open through the EXIT trap.
on_signal() {
  log "hook got SIG$1 (hook timeout or cancel) — stopping the reviewer"
  [ -n "${REVIEWER_PID:-}" ] && kill -TERM "$REVIEWER_PID" 2>/dev/null
  exit 143
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP

# ── guards ──────────────────────────────────────────────────────────────────
[ -f "$STATE" ] || allow

if ! jq -e . "$STATE" >/dev/null 2>&1; then
  log "ERROR: corrupt state file, removing"
  rm -f "$STATE"
  allow "review-cycle: state file was corrupt, loop stopped."
fi

STATE_SID="$(st .session_id)"
if [ -z "$STATE_SID" ] && [ -n "$HOOK_SID" ]; then
  st_update --arg s "$HOOK_SID" '.session_id = $s'
  log "claimed session $HOOK_SID"
elif [ -n "$HOOK_SID" ] && [ "$STATE_SID" != "$HOOK_SID" ]; then
  allow   # another agent session in the same project — not our loop
fi

if [ -f "$HOLD" ]; then
  rm -f "$HOLD"
  log "hold file present — letting $RC_IMPLEMENTER stop without advancing (phase=$(st .phase))"
  allow
fi

PHASE="$(st .phase)"
ITER="$(st .iteration)"; ITER="${ITER:-0}"
MAX="$(st .max_iterations)"; MAX="${MAX:-3}"
MIN_SEV="$(st .min_severity)"; MIN_SEV="${MIN_SEV:-medium}"
SIMPLIFY="$(st .simplify)"
FINAL_CHECK="$(st .final_check)"
BASE="$(st .base)"
RUN_DIR="$(run_dir)"
mkdir -p "$RUN_DIR"
SIMPLIFY_SKIPPED_NOTE="" SIMPLIFY_OFF_NOTE=""
if [ "$RC_HAS_SIMPLIFY" = true ]; then
  SIMPLIFY_SKIPPED_NOTE=", simplify skipped"
  SIMPLIFY_OFF_NOTE=" Simplify disabled."
fi

# ── review ─────────────────────────────────────────────────────────────
# Size of the change now: insertions + deletions vs base, plus lines of new (untracked) files.
diff_lines() {
  local tracked untracked
  tracked=$(git -C "$PROJECT_DIR" diff --numstat "$BASE" 2>/dev/null | awk -v p="$RC_DIR_REL/" '$1 != "-" && index($3, p) != 1 {s += $1 + $2} END {print s + 0}')
  untracked=$(new_untracked | ( cd "$PROJECT_DIR" && perl -ne \
    'chomp; next unless -f $_ && open(my $fh, "<", $_); $n++ while <$fh>; END { print $n + 0 }' ))
  echo $(( tracked + ${untracked:-0} ))
}

reviewable_files() { changed_files "$BASE"; }

# The "Changed files" list of the review prompt. A huge change is cut to the first
# REVIEW_CYCLE_MAX_LISTED_FILES entries; the full list goes to <run dir>/files-<k>.txt.
changed_files_section() {
  local k="$1" all n limit="${REVIEW_CYCLE_MAX_LISTED_FILES:-200}" pre untracked
  untracked="$(new_untracked)"
  all="$(
    {
      git -C "$PROJECT_DIR" -c core.quotePath=false diff --name-only "$BASE" 2>/dev/null \
        | awk -v p="$RC_DIR_REL/" 'index($0, p) != 1'
      [ -n "$untracked" ] && printf '%s\n' "$untracked" | sed 's/$/ (new, untracked)/'
    } | sort -u
  )"
  n=$(printf '%s\n' "$all" | grep -c .)
  if [ "$n" -gt "$limit" ]; then
    printf '%s\n' "$all" > "$RUN_DIR/files-$k.txt"
    printf '%s\n' "$all" | head -n "$limit" | sed 's/^/  - /'
    printf '  - … and %s more: the full list is in %s\n' "$((n - limit))" "$RUN_DIR/files-$k.txt"
  else
    printf '%s\n' "$all" | sed 's/^/  - /'
  fi
  pre="$(preexisting_untracked_count)"
  [ "$pre" -gt 0 ] && printf '\n%s untracked file(s) already existed, unchanged, when the loop started: they are not part of\nthe change and are not listed. Do not review them.\n' "$pre"
  return 0
}

build_prompt() {
  local k="$1" out="$2" files history="" j
  files="$(changed_files_section "$k")"

  local task_section=""
  if [ -s "$RC_DIR/task.md" ]; then
    task_section="## Task the change is supposed to implement

$(cat "$RC_DIR/task.md")
"
  fi

  if [ "$k" -gt 1 ]; then
    history="## Previous review rounds

Check that findings marked \"fixed\" are really fixed and that the fixes did not introduce new
problems. Do NOT re-raise findings $RC_IMPLEMENTER rejected unless its reasoning is wrong — then say
explicitly why in the finding details.
"
    for ((j = 1; j < k; j++)); do
      [ -f "$RUN_DIR/review-$j.md" ] && history="$history
### Review $j findings
$(cat "$RUN_DIR/review-$j.md")
"
      [ -f "$RUN_DIR/response-$j.md" ] && history="$history
### $RC_IMPLEMENTER's response to review $j
$(cat "$RUN_DIR/response-$j.md")
"
    done
  fi

  T_BASE="$BASE" T_CHANGED_FILES="$files" T_TASK_SECTION="$task_section" \
  T_DECISIONS_SECTION="$(decisions_section review)" \
  T_HISTORY_SECTION="$history" T_ITERATION="$k" T_MAX="$MAX" \
    perl -pe 's/\{\{(\w+)\}\}/exists $ENV{"T_$1"} ? $ENV{"T_$1"} : "{{$1}}"/ge' \
    "$PLUGIN_ROOT/prompts/review.md" > "$out"
}

render_findings_md() {
  # $1 = review json, $2 = threshold rank
  jq -r --argjson t "$2" '
    def rank: {"critical":4,"high":3,"medium":2,"low":1}[.severity] // 2;
    "**Verdict:** \(.verdict)\n\n**Summary:** \(.summary)\n",
    ( .findings | sort_by(-rank) | to_entries[] |
      .value as $f |
      "#### F\(.key + 1). [\($f.severity | ascii_upcase)\(if ($f | rank) >= $t then "" else ", optional" end)] \($f.title)\n" +
      "`\($f.file)\(if $f.line > 0 then ":\($f.line)" else "" end)`\n\n\($f.details)\n\n**Suggested fix:** \($f.suggested_fix)\n" )
  ' "$1"
}

# Runs review number $1. Never returns: always ends with block/allow.
run_review() {
  local k="$1" LBL prompt json md rc=0 started elapsed thr blocking total

  LBL="$k/$MAX"; [ "$k" -gt "$MAX" ] && LBL="final check"

  if [ -z "$(reviewable_files)" ]; then
    finish "review-cycle: no changes vs ${BASE:0:10} — nothing to review, loop finished."
  fi

  local missing
  if ! missing="$(reviewer_check)"; then
    finish "review-cycle: $missing — loop stopped."
  fi

  prompt="$RUN_DIR/prompt-$k.md"
  json="$RUN_DIR/review-$k.json"
  md="$RUN_DIR/review-$k.md"
  build_prompt "$k" "$prompt"

  # Never outlive the hook: the host kills it at its timeout and the round would be lost.
  local timeout left
  timeout="$RC_REVIEW_TIMEOUT"
  left="$(hook_time_left)"
  if [ "$left" -lt "$timeout" ]; then
    timeout="$left"
    [ "$timeout" -lt 60 ] && timeout=60
  fi

  log "review $LBL: starting $RC_REVIEWER_ID (base=$BASE, timeout ${timeout}s)"
  started=$(date +%s)
  run_reviewer "$timeout" review "$PLUGIN_ROOT/schemas/review.schema.json" \
    "$json" "$prompt" "$REVIEWER_LOG" || rc=$?
  elapsed=$(( $(date +%s) - started ))
  cp "$REVIEWER_LOG" "$RUN_DIR/$RC_REVIEWER_ID-$k.log" 2>/dev/null || true
  log "review $LBL: $RC_REVIEWER_ID exit=$rc elapsed=${elapsed}s"

  if [ "$rc" -ne 0 ] || ! jq -e '(.findings | type == "array") and (.verdict | type == "string")' "$json" >/dev/null 2>&1; then
    local failures
    failures=$(( $(st .failures | sed 's/^$/0/') + 1 ))
    st_update --argjson f "$failures" '.failures = $f'
    local reason
    reason="$(reviewer_error "$REVIEWER_LOG")"
    [ -n "$reason" ] || reason="(no output)"
    [ "$rc" -eq 142 ] && reason="timed out after ${timeout}s
$reason"
    log "review $LBL: failure: $(printf '%s' "$reason" | tr '\n' ' ' | cut -c1-500)"
    if [ "$failures" -ge 2 ]; then
      finish "review-cycle: $RC_REVIEWER review $k failed twice (exit $rc) — loop stopped.
$reason
Log: $RUN_DIR/$RC_REVIEWER_ID-$k.log
Fix the cause, then continue with: $RC_CMD_START --resume"
    fi
    block "review-cycle: $RC_REVIEWER review $LBL failed (exit $rc, ${elapsed}s):

$reason

Do not try to run $RC_REVIEWER yourself. Reply with one short line (include the error above, so the user sees it) and stop — the hook will retry once automatically." \
      "review-cycle: $RC_REVIEWER review $k failed, will retry once: $(printf '%s' "$reason" | head -n 1 | cut -c1-200)"
  fi

  thr=$(severity_rank "$MIN_SEV")
  blocking=$(jq --argjson t "$thr" '[.findings[] | select(({"critical":4,"high":3,"medium":2,"low":1}[.severity] // 2) >= $t)] | length' "$json")
  total=$(jq '.findings | length' "$json")
  render_findings_md "$json" "$thr" > "$md"

  st_update --argjson k "$k" --argjson b "$blocking" --argjson n "$total" --argjson e "$elapsed" \
    --argjson l "$(diff_lines)" \
    '.iteration = $k | .failures = 0 | .nudges = 0 | .history += [{iteration: $k, blocking: $b, total: $n, seconds: $e, lines: $l}]'
  log "review $LBL: blocking=$blocking total=$total"

  # ── clean review → simplify (or done)
  if [ "$blocking" -eq 0 ]; then
    if [ "$RC_HAS_SIMPLIFY" = true ] && [ "$SIMPLIFY" = "true" ]; then
      local lines=0
      [ -f "$TRANSCRIPT" ] && lines=$(wc -l < "$TRANSCRIPT" | tr -d ' ')
      st_update --argjson l "$lines" '.phase = "simplifying" | .simplify_from_line = $l'
      block "review-cycle: $RC_REVIEWER review $LBL found no blocking issues (threshold: $MIN_SEV+; $total optional finding(s), see $md).

Final step: invoke the \`simplify\` skill NOW via the Skill tool (skill: \"simplify\") to clean up the changed code. Do not start any other work. When simplify is finished, give a short summary of the whole review cycle and stop." \
        "review-cycle: review $k clean ✅ → running /simplify"
    fi
    finish "review-cycle: ✅ review $LBL clean ($total optional finding(s)).$SIMPLIFY_OFF_NOTE Reviews: $RUN_DIR"
  fi

  # ── issues on the extra final-check review → report only, no more fixing
  if [ "$k" -gt "$MAX" ]; then
    finish "review-cycle: ⚠️ final check still found $blocking blocking issue(s) after $MAX fix round(s)$SIMPLIFY_SKIPPED_NOTE. See $md"
  fi

  # ── issues → ask the supervisor when the loop looks stuck
  local sup_note="" sup_step=""
  if should_supervise "$k" "$blocking"; then
    run_supervisor "$k" || true
  fi

  case "$SUP_DECISION" in
    escalate)
      st_update '.phase = "fixing"'
      touch "$HOLD"   # the next stop (after asking the user) must not advance the loop
      block "review-cycle: $RC_REVIEWER review $LBL — $blocking blocking finding(s). The loop SUPERVISOR (a meta-review of all rounds) needs a decision from the user before more fixing.

$SUP_SECTION

Latest review: $md

What to do now:
1. Do NOT change code yet. Present the supervisor's analysis and its question to the user in a few lines, in the user's language, with the options and the supervisor's recommendation.
2. End your turn and wait for the answer. The loop is paused, so this stop will not start a review.
3. After the user answers: append the decision to $RC_DIR/decisions.md (\"- [round $k] <decision> — <why>\"), apply it, fix the findings accordingly, write $RUN_DIR/response-$k.md (first how the decision was applied, then F1…Fn), and end your turn. Then review $((k + 1)) starts." \
        "review-cycle: supervisor → escalate: $RC_IMPLEMENTER will ask you a question"
      ;;
    stop)
      st_update '.phase = "reporting"'
      block "review-cycle: $RC_REVIEWER review $LBL — $blocking blocking finding(s). The loop SUPERVISOR decided to STOP the cycle: more rounds are unlikely to add value.

$SUP_SECTION

Latest review: $md

What to do now: do not change code any more. Give the user a short final report: rounds done, what was fixed, which findings stay open and why, and the supervisor's verdict. Then end your turn: the cycle finishes$( [ "$RC_HAS_SIMPLIFY" = true ] && printf ' (/simplify is skipped because blocking findings remain)')." \
        "review-cycle: supervisor → stop"
      ;;
    rethink)
      if [ "$(st .bonus_round)" != "true" ]; then
        MAX=$((MAX + 1))
        st_update --argjson m "$MAX" '.max_iterations = $m | .bonus_round = true'
        sup_note=" (the supervisor granted one extra round: max is now $MAX)"
      fi
      sup_step="
0. FIRST read the SUPERVISOR section: the findings share a root cause and point fixes are not converging. In this round, remove the root cause with the recommended simplification (or a simpler one you can justify) instead of patching findings one by one. The goal is LESS code and fewer states: delete workarounds, fallbacks and special cases that become unnecessary, and do not add a new guard layer on top."
      SUP_SECTION="
## SUPERVISOR: change the approach

$SUP_SECTION
"
      ;;
    *) SUP_SECTION="" ;;
  esac

  # ── issues → fixing round k
  st_update '.phase = "fixing"'
  local next
  if [ "$k" -lt "$MAX" ]; then
    next="After you stop, the hook automatically runs $RC_REVIEWER review $((k + 1))/$MAX."
  elif [ "$FINAL_CHECK" = "true" ]; then
    next="This was the last fix round: after you stop, $RC_REVIEWER runs one final check$( [ "$RC_HAS_SIMPLIFY" = true ] && printf '; /simplify runs only if it is clean')."
  else
    next="This was the LAST review round: after you stop the cycle ends (these fixes will not be re-reviewed$( [ "$RC_HAS_SIMPLIFY" = true ] && printf ' and /simplify will be skipped'))."
  fi

  block "review-cycle: $RC_REVIEWER review $LBL — $blocking blocking finding(s) (threshold: $MIN_SEV+), $total total$sup_note.
$SUP_SECTION
$(cat "$md")

What to do now:$sup_step
1. For each blocking finding decide independently whether it is real — $RC_REVIEWER can be wrong. Do not blindly accept.
2. Fix the real ones and run the relevant tests / linters.
3. If the user gives you a direction or makes a choice during this round, append it to $RC_DIR/decisions.md (\"- [round $k] <decision> — <why>\"). Reviewers and the supervisor treat that file as binding.
4. Write $RUN_DIR/response-$k.md: $( [ -n "$sup_step" ] && printf 'start with how you handled the supervisor recommendation (adopted / adapted / rejected and why), then ')one line per finding (F1, F2, …) — \"fixed: <what changed>\" or \"rejected: <why>\". The next reviewer reads it. Optional findings: fix only if trivial.
5. End your turn. $next
Do not run $RC_REVIEWER yourself$( [ "$RC_HAS_SIMPLIFY" = true ] && printf ' and do not invoke /simplify') in this round." \
    "review-cycle: review $LBL → $blocking blocking issue(s)$( [ -n "$sup_step" ] && printf ', supervisor: rethink the approach'), $RC_IMPLEMENTER is fixing"
}

# ── state machine ───────────────────────────────────────────────────────────
case "$PHASE" in
  implementing)
    run_review 1
    ;;

  fixing)
    if [ ! -s "$RUN_DIR/response-$ITER.md" ] && [ "$(st .nudges | sed 's/^$/0/')" -eq 0 ]; then
      st_update '.nudges = 1'
      block "review-cycle: before the next step, write $RUN_DIR/response-$ITER.md (F1, F2, … — fixed: … / rejected: …) for $RC_REVIEWER review $ITER, then stop again." \
        "review-cycle: waiting for $RC_IMPLEMENTER's response file"
    fi
    if [ "$ITER" -lt "$MAX" ]; then
      run_review $((ITER + 1))
    elif [ "$FINAL_CHECK" = "true" ] && [ "$ITER" -eq "$MAX" ]; then
      run_review $((MAX + 1))
    else
      finish "review-cycle: ⚠️ reached the limit of $MAX review round(s); last fixes were not re-reviewed$SIMPLIFY_SKIPPED_NOTE. Reviews: $RUN_DIR"
    fi
    ;;

  reporting)
    finish "review-cycle: ⏹ stopped by the supervisor after $(st '.history | length') round(s)$SIMPLIFY_SKIPPED_NOTE. Reviews: $RUN_DIR"
    ;;

  simplifying)
    FROM="$(st .simplify_from_line)"; FROM="${FROM:-0}"
    if [ -f "$TRANSCRIPT" ] && ! tail -n +"$((FROM + 1))" "$TRANSCRIPT" \
        | grep -Eq '"skill" *: *"([A-Za-z0-9_-]+:)?simplify"|<command-name>/?simplify</command-name>'; then
      if [ "$(st .nudges | sed 's/^$/0/')" -eq 0 ]; then
        st_update '.nudges = 1'
        block "review-cycle: /simplify has not been run yet. Invoke the Skill tool with skill \"simplify\" now, then summarize and stop." \
          "review-cycle: reminding Claude to run /simplify"
      fi
      finish "review-cycle: ✅ reviews clean, but /simplify was not detected in the transcript. Reviews: $RUN_DIR"
    fi
    finish "review-cycle: ✅ done — $(st '.history | length') review round(s), last one clean, /simplify applied. Reviews: $RUN_DIR"
    ;;

  *)
    log "unknown phase '$PHASE', cleaning up"
    finish "review-cycle: unknown phase '$PHASE', loop stopped."
    ;;
esac
