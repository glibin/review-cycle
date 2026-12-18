---
name: status
description: Show the state of the review cycle (phase, round, findings per round, supervisor decisions). Use when the user asks about the review cycle's progress or invokes $review-cycle:status.
---

# Review cycle status

Run `cat .review-cycle/state.json` and `tail -n 20 .review-cycle/review-cycle.log`.

Summarize in a few lines: phase, round K/N, severity threshold, and per-round history
(blocking/total findings, review duration), supervisor mode and its decisions (`supervisions`;
details in `.review-cycle/runs/<id>/supervisor-K.md`). If there is no state file, say no cycle is
active and show the last log lines. Mention `tail -f .review-cycle/claude.log` for the live
Claude review stream.
