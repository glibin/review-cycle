# shellcheck shell=bash
# review-cycle host profile: Claude Code implements, Codex reviews.
# Everything else in scripts/ is shared with the Codex plugin (codex-plugins/review-cycle),
# which has its own host.sh. Keep host-specific behaviour in this file only.

RC_HOST=claude
RC_IMPLEMENTER=Claude
RC_REVIEWER=Codex
RC_REVIEWER_ID=codex                      # log file names: codex.log, codex-<k>.log
RC_DIR_REL=.claude/review-cycle
RC_HAS_SIMPLIFY=true                      # /simplify after a clean review
RC_CMD_START=/review-cycle:start
RC_CMD_SET=/review-cycle:set
RC_REVIEW_TIMEOUT="${REVIEW_CYCLE_CODEX_TIMEOUT:-1500}"
RC_REVIEW_MODEL_DEFAULT="${REVIEW_CYCLE_CODEX_MODEL:-}"

rc_host_project_dir() { printf '%s' "${CLAUDE_PROJECT_DIR:-${1:-$PWD}}"; }   # $1 = hook cwd
rc_host_session_id()  { printf '%s' "${CLAUDE_CODE_SESSION_ID:-}"; }

reviewer_check() {
  command -v codex >/dev/null 2>&1 && return 0
  echo "codex CLI not found on PATH. Install: npm i -g @openai/codex, then: codex login"
  return 1
}

# reviewer_argv <review|supervisor> <schema> <out_json> — the reviewer command line in REVIEWER_ARGV.
# Codex gets the prompt on stdin, runs in a read-only sandbox and writes the JSON to <out_json>.
reviewer_argv() {
  local kind="$1" schema="$2" out="$3" model extra
  REVIEWER_ARGV=(codex exec -s read-only --ephemeral --color never --output-schema "$schema" -o "$out")
  if [ "$kind" = supervisor ]; then
    model="${REVIEW_CYCLE_SUPERVISOR_MODEL:-$(st .model)}"
    extra="${REVIEW_CYCLE_SUPERVISOR_ARGS:--c model_reasoning_effort=\"high\"}"
  else
    model="$(st .model)"
    extra="${REVIEW_CYCLE_CODEX_ARGS:-}"
  fi
  [ -n "$model" ] && REVIEWER_ARGV+=(-m "$model")
  # shellcheck disable=SC2206  # intentional word splitting of user-provided extra args
  [ -n "$extra" ] && REVIEWER_ARGV+=($extra)
  REVIEWER_ARGV+=(-)
}

# reviewer_extract <log> <out_json> — Codex already wrote <out_json> itself.
reviewer_extract() { return 0; }

# reviewer_error <log> — why a run failed, in a few lines, for the user ("Error: Not logged in…",
# "ERROR: unexpected status 401…"); the end of the log when there is no error line.
reviewer_error() {
  local lines
  lines="$(grep -E '^(\[[^]]*\] )?(ERROR|Error)[:[:space:]]' "$1" 2>/dev/null | tail -n 3)"
  [ -n "$lines" ] || lines="$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 8)"
  printf '%s\n' "$lines" | cut -c1-300
}
