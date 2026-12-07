---
description: "Show the state of the review cycle"
allowed-tools: Bash(cat .claude/review-cycle/state.json), Bash(tail -n 20 .claude/review-cycle/review-cycle.log), Bash(ls .claude/review-cycle/runs*)
---

Run `cat .claude/review-cycle/state.json` and `tail -n 20 .claude/review-cycle/review-cycle.log`.
Summarize in a few lines: phase, round K/N, severity threshold, simplify on/off, and per-round
history (blocking/total findings, Codex duration), supervisor mode and its decisions
(`supervisions`; details in `.claude/review-cycle/runs/<id>/supervisor-K.md`). If there is no state file, say no cycle is
active and show the last log lines. Mention `tail -f .claude/review-cycle/codex.log` for live Codex output.
