#!/usr/bin/env bash
# review-cycle — change settings of the ACTIVE loop. Called by the set command / skill.
# The Stop hook re-reads state.json on every stop, so changes apply from the next step.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

die() { echo "review-cycle: ERROR: $*" >&2; exit 1; }

PROJECT="$PWD"
FILTER='.'
ARGS=()
CHANGED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --max|-n)
      [[ "${2:-}" =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] && [ "$2" -le 20 ] || die "--max must be 1..20"
      ARGS+=(--argjson max "$2"); FILTER="$FILTER | .max_iterations = \$max"; CHANGED=1; shift 2 ;;
    --severity)
      case "${2:-}" in critical|high|medium|low) ;; *) die "--severity must be critical|high|medium|low" ;; esac
      ARGS+=(--arg sev "$2"); FILTER="$FILTER | .min_severity = \$sev"; CHANGED=1; shift 2 ;;
    --supervisor)
      case "${2:-}" in auto|always|off) ;; *) die "--supervisor must be auto|always|off" ;; esac
      ARGS+=(--arg sup "$2"); FILTER="$FILTER | .supervisor = \$sup"; CHANGED=1; shift 2 ;;
    --no-supervisor)  FILTER="$FILTER | .supervisor = \"off\""; CHANGED=1; shift ;;
    --simplify|--no-simplify)
      [ "$RC_HAS_SIMPLIFY" = true ] || die "$1 is not available here (there is no simplify step)"
      FILTER="$FILTER | .simplify = $( [ "$1" = --simplify ] && echo true || echo false )"; CHANGED=1; shift ;;
    --final-check)    FILTER="$FILTER | .final_check = true"; CHANGED=1; shift ;;
    --no-final-check) FILTER="$FILTER | .final_check = false"; CHANGED=1; shift ;;
    --project-dir)    PROJECT="${2:-}"; shift 2 ;;
    *) die "unknown option: $1 (use --max N, --severity S, --[no-]simplify, --[no-]final-check, --supervisor auto|always|off)" ;;
  esac
done

rc_init_paths "$PROJECT"
[ -f "$STATE" ] || die "no active review cycle in $PROJECT"
jq -e . "$STATE" >/dev/null 2>&1 || die "state file is corrupt: $STATE"

summary() {
  jq -r --argjson s "$( [ "$RC_HAS_SIMPLIFY" = true ] && echo true || echo false )" '"  phase:       \(.phase)\n  round:       \(.iteration)/\(.max_iterations)\n  blocking at: \(.min_severity)+\n\(if $s then "  simplify:    \(.simplify)\n" else "" end)  final check: \(.final_check)\n  supervisor:  \(.supervisor // "auto")\(if (.supervisions // []) | length > 0 then " — " + ([.supervisions[] | "r\(.iteration): \(.decision)"] | join(", ")) else "" end)"' "$STATE"
}

if [ "$CHANGED" -eq 0 ]; then
  echo "review-cycle: current settings"
  summary
  exit 0
fi

ITER="$(jq -r '.iteration // 0' "$STATE")"
NEW_MAX="$(jq -r ${ARGS[@]+"${ARGS[@]}"} "$FILTER | .max_iterations" "$STATE")"
if [ "$NEW_MAX" -lt "$ITER" ]; then
  die "--max $NEW_MAX is below the round already completed ($ITER)"
fi

# Atomic replace. The hook's own updates re-read the file, so they keep this change.
TMP="$STATE.tmp.set.$$"
jq ${ARGS[@]+"${ARGS[@]}"} "$FILTER" "$STATE" > "$TMP" && mv "$TMP" "$STATE"
log "set: $(jq -c '{max_iterations, min_severity, simplify, final_check}' "$STATE")"

echo "review-cycle: settings updated (apply from the next step)"
summary

if pgrep -f "$PLUGIN_ROOT/scripts/stop-hook.sh" >/dev/null 2>&1; then
  echo "  note: a $RC_REVIEWER review is running right now; its status text may still show the old values."
fi

PHASE="$(jq -r .phase "$STATE")"
if [ "$PHASE" = "fixing" ] && [ "$NEW_MAX" -eq "$ITER" ]; then
  if [ "$(jq -r .final_check "$STATE")" = "true" ]; then
    echo "  note: round $ITER is the last fix round — after the current fixes one final check review runs."
  else
    echo "  note: round $ITER is the last one now — after the current fixes the cycle ends."
  fi
fi

[ "$RC_HOST" = claude ] || exit 0
cap="${CLAUDE_CODE_STOP_HOOK_BLOCK_CAP:-8}"
need=$(( NEW_MAX + 4 ))
if [ "$need" -gt "$cap" ]; then
  echo "  WARNING: up to $need Stop-hook blocks may be needed (CLAUDE_CODE_STOP_HOOK_BLOCK_CAP=$cap)."
  echo "           If the loop stops early, raise it in settings.json \"env\"."
fi
