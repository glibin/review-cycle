---
name: cancel
description: Cancel the active review cycle. Use only when the user asks to cancel or stop the review cycle, or invokes $review-cycle:cancel.
---

# Cancel the review cycle

Run `test -f .review-cycle/state.json && cat .review-cycle/state.json || echo NONE`.

If a state exists, note its `phase`, `iteration`/`max_iterations` and `id`, then run
`rm -f .review-cycle/state.json .review-cycle/hold` and report
"Review cycle cancelled (phase X, round K/N, id Y). Review artifacts kept in .review-cycle/runs/Y/."

Otherwise report "No active review cycle."
