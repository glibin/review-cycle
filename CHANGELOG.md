# Changelog

## 0.6.1 — 2026-12-22

Fixes found in real use (Codex plugin, Claude reviewer with an expired login):

- When a review fails, the agent and the user now see why: the reviewer's error (for example
  `Failed to authenticate… Run claude auth login` or `Error: Not logged in`) is in the retry message,
  in the final message and in `review-cycle.log`. Before, the final message only said "failed twice
  (exit 1)" and the reason was buried in a JSON log.
- `--resume` after a loop that stopped early (the reviewer failed, the hook was killed) keeps the old
  round limit; after a loop that used up its rounds it still adds one round.
- Untracked files that already exist when the loop starts (build output, dependencies that are not
  git-ignored) are no longer part of the reviewed change unless they change during the loop. A folder
  like `node_modules` had put more than 11,000 paths into the review prompt.
- The file list in the review prompt is capped at 200 entries (`REVIEW_CYCLE_MAX_LISTED_FILES`); the
  full list goes to `runs/<id>/files-<k>.txt`. New untracked files are marked as such.

## 0.6.0 — 2026-12-18

- **Codex plugin** (`codex-plugins/review-cycle`): the same loop with the roles swapped. Codex implements,
  Claude (`claude -p`, read-only tools) reviews and supervises. Install with
  `codex plugin marketplace add glibin/review-cycle`; skills `$review-cycle:start|status|set|cancel`.
- Both plugins share one core; host-specific behaviour is in `scripts/host.sh`. `tools/sync-shared.sh`
  keeps the copies in sync, and CI checks it.
- The watchdog now also stops the reviewer when the hook dies without running its traps (for example
  when the host SIGKILLs the hook's process group).
- A reviewer that is itself an agent with this plugin installed no longer runs the loop's Stop hook
  (`REVIEW_CYCLE_NESTED`).
- Scripts find the plugin from their own location instead of `CLAUDE_PLUGIN_ROOT`, which may belong to
  another plugin.

## 0.5.1 — 2026-12-15

Fixes found in real use:

- The review timeout (`REVIEW_CYCLE_CODEX_TIMEOUT`) did not stop Codex: the npm `codex` launcher can
  run the native binary as a child process that survives `alarm`, and an inherited ignored SIGALRM
  turns `alarm` into a no-op. Codex now runs under `scripts/watchdog.pl`, which stops its whole
  process group with TERM, then KILL. A hung review no longer runs into Claude Code's one-hour hook
  timeout.
- The review timeout is capped by the time left in the hook, so the hook finishes before Claude Code
  would kill it.
- If the hook fails or is killed anyway, it stops Codex and saves the loop to `last-state.json`, so
  `/review-cycle:start --resume` continues it. Before, the state was deleted.
- `--resume` after a loop that was stopped during its first review restarts that review.

## 0.5.0 — 2026-12-07

First public release.

- Implement → Codex review → fix loop driven by a Stop hook; Codex runs inside the hook, so reviews longer
  than the 10-minute Bash tool limit complete.
- Configurable rounds (`--max`, 1–20), severity threshold, `--final-check`, `/simplify` on a clean review.
- Supervisor: a second Codex call that watches the trend across rounds and decides
  `continue` / `rethink` / `escalate` / `stop`, with a complexity lens (scope cuts, removals,
  architecture changes).
- `decisions.md`: user decisions made mid-loop are binding for the reviewer and the supervisor.
- `/review-cycle:set` changes a running loop; `/review-cycle:start --resume` continues a finished one.
- State-machine test suite with a fake `codex`.
