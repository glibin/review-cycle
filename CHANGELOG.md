# Changelog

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
