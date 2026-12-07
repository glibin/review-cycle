---
description: "Cancel the active review cycle"
allowed-tools: Bash(test -f .claude/review-cycle/state.json*), Bash(cat .claude/review-cycle/state.json), Bash(rm -f .claude/review-cycle/state.json .claude/review-cycle/hold)
---

Run `test -f .claude/review-cycle/state.json && cat .claude/review-cycle/state.json || echo NONE`.

If a state exists, note its `phase`, `iteration`/`max_iterations` and `id`, then run
`rm -f .claude/review-cycle/state.json .claude/review-cycle/hold` and report
"Review cycle cancelled (phase X, round K/N, id Y). Review artifacts kept in .claude/review-cycle/runs/Y/."

Otherwise report "No active review cycle."
