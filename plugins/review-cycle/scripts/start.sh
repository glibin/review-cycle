#!/usr/bin/env bash
# review-cycle — create the loop state. Called by the start command / skill.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

MAX="${REVIEW_CYCLE_MAX_ITERATIONS:-3}"
SEV="${REVIEW_CYCLE_MIN_SEVERITY:-medium}"
SIMPLIFY="${REVIEW_CYCLE_SIMPLIFY:-true}"
FINAL_CHECK="${REVIEW_CYCLE_FINAL_CHECK:-false}"
SUPERVISOR="${REVIEW_CYCLE_SUPERVISOR:-auto}"
MODEL="$RC_REVIEW_MODEL_DEFAULT"
BASE_REF="HEAD"
SESSION="$(rc_host_session_id)"
PROJECT="$PWD"
RESUME=false
MAX_SET=false

die() { echo "review-cycle: ERROR: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --max|-n)        MAX="${2:-}"; MAX_SET=true; shift 2 ;;
    --resume)        RESUME=true; shift ;;
    --severity)      SEV="${2:-}"; shift 2 ;;
    --no-simplify)   SIMPLIFY=false; shift ;;
    --final-check)   FINAL_CHECK=true; shift ;;
    --supervisor)    SUPERVISOR="${2:-}"; shift 2 ;;
    --no-supervisor) SUPERVISOR=off; shift ;;
    --base)          BASE_REF="${2:-}"; shift 2 ;;
    --model)         MODEL="${2:-}"; shift 2 ;;
    --session)       SESSION="${2:-}"; shift 2 ;;
    --project-dir)   PROJECT="${2:-}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done

# A literal, unsubstituted placeholder means "unknown": the hook will claim the session.
case "$SESSION" in *'${'*|*'$CLAUDE'*|*'$CODEX'*) SESSION="" ;; esac
[ "$RC_HAS_SIMPLIFY" = true ] || SIMPLIFY=false

[[ "$MAX" =~ ^[0-9]+$ ]] && [ "$MAX" -ge 1 ] && [ "$MAX" -le 20 ] || die "--max must be 1..20"
case "$SEV" in critical|high|medium|low) ;; *) die "--severity must be critical|high|medium|low" ;; esac
case "$SUPERVISOR" in auto|always|off) ;; *) die "--supervisor must be auto|always|off" ;; esac
command -v jq >/dev/null    || die "jq is required (brew install jq)"
missing="$(reviewer_check)" || die "$missing"
command -v perl >/dev/null  || die "perl is required"

cd "$PROJECT"

# ── --resume: continue the last finished loop (same run dir, history, decisions, task) ──
if [ "$RESUME" = true ]; then
  rc_init_paths "$PROJECT"
  [ -f "$STATE" ] && die "a review cycle is already active — use $RC_CMD_SET to change it"
  LAST="$RC_DIR/last-state.json"
  [ -f "$LAST" ] || die "nothing to resume: $LAST not found"
  ITER="$(jq -r '.iteration // 0' "$LAST")"
  # Default: one more round after a loop that used up its rounds; the old limit after one that
  # stopped early (the reviewer failed, the hook was killed).
  PREV_MAX="$(jq -r '.max_iterations // 0' "$LAST")"
  if [ "$MAX_SET" != true ]; then
    if [ "$ITER" -lt "$PREV_MAX" ]; then MAX="$PREV_MAX"; else MAX=$(( ITER + 1 )); fi
  fi
  [ "$MAX" -gt "$ITER" ] || die "--max must be greater than the rounds already done ($ITER)"
  jq --arg sid "$SESSION" --argjson max "$MAX" \
    '.phase = (if (.iteration // 0) == 0 then "implementing" else "fixing" end)
     | .max_iterations = $max | .failures = 0 | .nudges = 0
     | .session_id = (if $sid == "" then .session_id else $sid end)
     | .resumed = ((.resumed // 0) + 1) | del(.finished_at, .finish_message)' "$LAST" > "$STATE"
  ID="$(jq -r .id "$STATE")"
  log "resume id=$ID after round $ITER, max=$MAX"
  RESP="$RC_DIR/runs/$ID/response-$ITER.md"
  DONE="none"
  [ "$ITER" -gt 0 ] && DONE="$ITER round(s): $(jq -r '[.history[] | .blocking] | map(tostring) | join(" → ")' "$STATE") blocking"
  RESP_LINE=""
  [ "$ITER" -gt 0 ] && RESP_LINE="
  response:    $RESP $( [ -s "$RESP" ] && echo "(exists)" || echo "(MISSING — write it first)")"
  cat <<EOF
review-cycle resumed
  id:          $ID
  done so far: $DONE
  next:        $RC_REVIEWER review $(( ITER + 1 ))/$MAX when you end your turn${RESP_LINE}
  decisions:   $RC_DIR/decisions.md (kept)
EOF
  exit 0
fi

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git repository: $PROJECT"
# Use the branch point, not the tip of BASE_REF: commits that landed on main after we
# branched must not show up as (reverse) changes in the review.
BASE=""
if git rev-parse --verify --quiet "$BASE_REF^{commit}" >/dev/null; then
  BASE="$(git merge-base "$BASE_REF" HEAD 2>/dev/null || git rev-parse "$BASE_REF^{commit}")"
fi
if [ -z "$BASE" ]; then
  # Fresh repo without commits: review against the empty tree.
  [ "$BASE_REF" = "HEAD" ] || die "cannot resolve --base $BASE_REF"
  BASE="$(git hash-object -t tree /dev/null)"
fi

rc_init_paths "$PROJECT"
mkdir -p "$RC_DIR/runs"
printf '*\n' > "$RC_DIR/.gitignore"   # keep loop artifacts out of git and out of the reviewed diff

if [ -f "$STATE" ]; then
  echo "review-cycle: replacing previous loop state (phase: $(jq -r '.phase // "?"' "$STATE" 2>/dev/null))"
  rm -f "$STATE"
fi
rm -f "$HOLD" "$RC_DIR/task.md" "$RC_DIR/decisions.md"

ID="$(date +%Y%m%d-%H%M%S)-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
mkdir -p "$RC_DIR/runs/$ID"

jq -n \
  --arg id "$ID" --arg sid "$SESSION" --arg base "$BASE" --arg sev "$SEV" --arg model "$MODEL" --arg sup "$SUPERVISOR" \
  --argjson max "$MAX" --argjson simplify "$SIMPLIFY" --argjson final "$FINAL_CHECK" \
  --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{version: 1, id: $id, session_id: $sid, phase: "implementing", iteration: 0,
    max_iterations: $max, min_severity: $sev, simplify: $simplify, final_check: $final,
    supervisor: $sup, supervisions: [],
    base: $base, model: $model, failures: 0, nudges: 0, history: [], started_at: $started}' \
  > "$STATE"
log "start id=$ID max=$MAX severity=$SEV simplify=$SIMPLIFY final_check=$FINAL_CHECK supervisor=$SUPERVISOR base=$BASE session=${SESSION:-<claim>}"
# Untracked files lying around now are not part of the change (unless they change): see new_untracked.
untracked_fingerprints > "$RC_DIR/runs/$ID/untracked-at-start.txt"
PRE_UNTRACKED=$(grep -c . "$RC_DIR/runs/$ID/untracked-at-start.txt" || true)

SIMPLIFY_LINE=""
[ "$RC_HAS_SIMPLIFY" = true ] && SIMPLIFY_LINE="  simplify:    $SIMPLIFY (only after a clean review)
"
UNTRACKED_LINE=""
[ "${PRE_UNTRACKED:-0}" -gt 0 ] && UNTRACKED_LINE="  untracked:   $PRE_UNTRACKED file(s) already there — not reviewed unless they change
"
cat <<EOF
review-cycle started
  id:          $ID
  base:        ${BASE:0:12} ($BASE_REF)
  iterations:  up to $MAX review → fix round(s)
  blocking at: $SEV and above
${SIMPLIFY_LINE}  final check: $FINAL_CHECK
  supervisor:  $SUPERVISOR (auto = when blocking findings stop dropping, and on the last round)
  task file:   $RC_DIR/task.md
  decisions:   $RC_DIR/decisions.md (user choices made during the loop; binding for reviewers)
  artifacts:   $RC_DIR/runs/$ID/
${UNTRACKED_LINE}  reviewer:    $RC_REVIEWER — live log: tail -f $REVIEWER_LOG
EOF

[ "$RC_HOST" = claude ] || exit 0
blocks=$(( MAX + 4 ))
cap="${CLAUDE_CODE_STOP_HOOK_BLOCK_CAP:-8}"
if [ "$blocks" -gt "$cap" ]; then
  echo "  WARNING: up to $blocks Stop-hook blocks may be needed but CLAUDE_CODE_STOP_HOOK_BLOCK_CAP=$cap."
  echo "           Set it higher in settings.json \"env\", or use a smaller --max."
fi
