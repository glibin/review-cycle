# Changelog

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
