# shellcheck shell=bash
# review-cycle — supervisor: a meta-review of the whole loop (sourced by stop-hook.sh).
#
# Runs a separate Codex call that looks at ALL rounds (reviews + Claude's responses + trend)
# and decides: continue | rethink | escalate | stop.
#
# Triggered only when it is likely to help (mode "auto"):
#   - round >= 2 and blocking findings did not drop by at least 25% vs the previous round, or
#   - this is the last round (k == max).
# Mode "always": every round >= 2. Mode "off": never.
#
# Sets globals: SUP_DECISION (empty when not run / failed), SUP_SECTION (markdown for Claude),
# SUP_REASON (why it was triggered).

SUP_DECISION=""
SUP_SECTION=""
SUP_REASON=""

sup_mode() {
  local m
  m="$(st .supervisor)"
  m="${m:-${REVIEW_CYCLE_SUPERVISOR:-auto}}"
  case "$m" in auto|always|off) echo "$m" ;; *) echo auto ;; esac
}

# should_supervise <k> <blocking>
should_supervise() {
  local k="$1" blocking="$2" mode prev done_already
  mode="$(sup_mode)"
  [ "$mode" = off ] && return 1
  [ "$k" -ge 2 ] && [ "$k" -le "$MAX" ] || return 1
  done_already="$(jq --argjson k "$k" '[.supervisions[]? | select(.iteration == $k)] | length' "$STATE")"
  [ "$done_already" -eq 0 ] || return 1

  if [ "$mode" = always ]; then SUP_REASON="mode=always"; return 0; fi

  prev="$(jq '.history[-2].blocking // 0' "$STATE")"
  if [ $(( blocking * 4 )) -gt $(( prev * 3 )) ]; then
    SUP_REASON="blocking findings not dropping ($prev → $blocking)"
    return 0
  fi
  if [ "$k" -ge "$MAX" ]; then
    SUP_REASON="last round ($k/$MAX)"
    return 0
  fi
  return 1
}

build_supervisor_prompt() {
  local k="$1" out="$2" j trend history="" task_section="" diffstat
  trend="$(jq -r '"| round | blocking | total | changed lines |\n|---|---|---|---|", (.history[] | "| \(.iteration) | \(.blocking) | \(.total) | \(.lines // "?") |")' "$STATE")"

  local sups="" sj
  for ((sj = 1; sj < k; sj++)); do
    [ -f "$RUN_DIR/supervisor-$sj.md" ] && sups="$sups
### Supervisor after review $sj
$(cat "$RUN_DIR/supervisor-$sj.md")
"
  done
  [ -n "$sups" ] && sups="## Your previous decisions in this loop

Claude's responses below say how each was handled.
$sups"

  for ((j = 1; j <= k; j++)); do
    [ -f "$RUN_DIR/review-$j.md" ] && history="$history
### Review $j
$(cat "$RUN_DIR/review-$j.md")
"
    [ -f "$RUN_DIR/response-$j.md" ] && history="$history
### Claude's response to review $j
$(cat "$RUN_DIR/response-$j.md")
"
  done

  [ -s "$RC_DIR/task.md" ] && task_section="## Task

$(cat "$RC_DIR/task.md")"

  diffstat="$(git -C "$PROJECT_DIR" diff --stat "$BASE" 2>/dev/null | tail -n 40)
untracked files: $(git -C "$PROJECT_DIR" ls-files --others --exclude-standard 2>/dev/null | { grep -vc '^\.claude/review-cycle/' || true; })"

  T_BASE="$BASE" T_TASK_SECTION="$task_section" T_TREND="$trend" T_DIFFSTAT="$diffstat" \
  T_DECISIONS_SECTION="$(decisions_section supervisor)" \
  T_HISTORY="$history" T_ITERATION="$k" T_MAX="$MAX" T_SUPERVISIONS_SECTION="$sups" \
    perl -pe 's/\{\{(\w+)\}\}/exists $ENV{"T_$1"} ? $ENV{"T_$1"} : "{{$1}}"/ge' \
    "$PLUGIN_ROOT/prompts/supervisor.md" > "$out"
}

# run_supervisor <k> — returns 0 and sets SUP_* on success, 1 when skipped/failed (non-fatal).
run_supervisor() {
  local k="$1" prompt json md rc=0 started elapsed remaining timeout args=()

  # Stay inside the hook's own time budget (old sessions may still run with the 1800s timeout).
  remaining=$(( ${REVIEW_CYCLE_HOOK_TIMEOUT:-1800} - ($(date +%s) - HOOK_STARTED) - 60 ))
  timeout="${REVIEW_CYCLE_SUPERVISOR_TIMEOUT:-600}"
  [ "$remaining" -lt "$timeout" ] && timeout="$remaining"
  if [ "$timeout" -lt 120 ]; then
    log "supervisor $k: skipped, only ${remaining}s left in the hook budget"
    return 1
  fi

  prompt="$RUN_DIR/supervisor-prompt-$k.md"
  json="$RUN_DIR/supervisor-$k.json"
  md="$RUN_DIR/supervisor-$k.md"
  build_supervisor_prompt "$k" "$prompt"

  if [ -n "${REVIEW_CYCLE_SUPERVISOR_MODEL:-}" ]; then
    args+=(-m "$REVIEW_CYCLE_SUPERVISOR_MODEL")
  elif [ -n "$(st .model)" ]; then
    args+=(-m "$(st .model)")
  fi
  # shellcheck disable=SC2206  # intentional word splitting of user-provided extra args
  args+=(${REVIEW_CYCLE_SUPERVISOR_ARGS:--c model_reasoning_effort=\"high\"})

  log "supervisor $k: starting codex ($SUP_REASON, timeout ${timeout}s)"
  started=$(date +%s)
  run_codex "$timeout" "$PLUGIN_ROOT/schemas/supervisor.schema.json" "$json" "$prompt" "$CODEX_LOG" "${args[@]}" || rc=$?
  elapsed=$(( $(date +%s) - started ))
  cp "$CODEX_LOG" "$RUN_DIR/supervisor-$k.log" 2>/dev/null || true

  if [ "$rc" -ne 0 ] || ! jq -e '.decision | IN("continue","rethink","escalate","stop")' "$json" >/dev/null 2>&1; then
    log "supervisor $k: failed (exit $rc, ${elapsed}s) — continuing without it"
    return 1
  fi

  SUP_DECISION="$(jq -r .decision "$json")"
  jq -r '"**Supervisor decision:** \(.decision) (confidence: \(.confidence))\n",
         "**Pattern across rounds:** \(.pattern)\n",
         (if (.complexity_assessment // "") != "" then "**Complexity:** \(.complexity_assessment)\n" else empty end),
         (if .root_cause != "" then "**Root cause:** \(.root_cause)\n" else empty end),
         (if ((.simplifications // []) | length) > 0 then
            "**Simplifications (best first):**\n" +
            ([.simplifications | to_entries[] | "\(.key + 1). [\(.value.kind)] \(.value.proposal)\n   - eliminates: \(.value.eliminates)\n   - user impact: \(.value.user_impact)"] | join("\n")) + "\n"
          else empty end),
         (if .recommendation != "" then "**Recommended approach:** \(.recommendation)\n" else empty end),
         (if .question_for_user != "" then "**Question for the user:** \(.question_for_user)\n" else empty end),
         "**Rationale:** \(.rationale)"' "$json" > "$md"
  SUP_SECTION="$(cat "$md")"

  st_update --argjson k "$k" --arg d "$SUP_DECISION" --arg c "$(jq -r .confidence "$json")" \
    --arg r "$SUP_REASON" --argjson e "$elapsed" \
    '.supervisions += [{iteration: $k, decision: $d, confidence: $c, trigger: $r, seconds: $e}]'
  log "supervisor $k: decision=$SUP_DECISION (${elapsed}s)"
  return 0
}
