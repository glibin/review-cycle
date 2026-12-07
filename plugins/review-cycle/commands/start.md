---
description: "Implement a task, then loop Codex review → fix up to N times, then /simplify on a clean review"
argument-hint: "[--resume] [--max N] [--severity S] [--no-simplify] [--final-check] [--supervisor auto|always|off] [--base REF] [--model M] [task]"
---

You are starting a **review cycle**. Raw arguments:

<arguments>
$ARGUMENTS
</arguments>

## 1. Start the loop

**Resume mode.** If the arguments contain `--resume`, run
`bash "${CLAUDE_PLUGIN_ROOT}/scripts/start.sh" --resume --session "${CLAUDE_SESSION_ID}" [--max N]`,
show its output, and skip step 2 (task.md and decisions.md are kept). If it says the response file
is MISSING, write it first (what was fixed in the last round, per finding). Then end your turn:
the next Codex review starts with the full history of the previous rounds.

Otherwise, split the arguments into **options** (`--max N`, `--severity S`, `--no-simplify`, `--final-check`,
`--base REF`, `--model M`, `--supervisor auto|always|off`, `--no-supervisor`) and the **task text** (everything else). Then run exactly this with the
Bash tool, appending only the options you found (each value as a separate, quoted shell word).
Never put the task text on the command line:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/start.sh" --session "${CLAUDE_SESSION_ID}" <options>
```

If it fails, report the error to the user and stop — do not continue without a loop.

## 2. Describe the task for the reviewer

Write a short (3–10 lines) description of what is being built and the acceptance criteria into
`.claude/review-cycle/task.md` (use the Write tool). If no task text was given, describe the
change that is already in the working tree / since `--base` from the conversation context.

## 3. Do the work

- If a task was given: implement it completely — code, tests, run the tests.
- If no task was given: the work is already done; just end your turn so the review starts.

Then **end your turn**. The Stop hook takes over from there:

1. It runs a Codex review inside the hook (may take 5–20 min, the user sees a status line).
2. If there are blocking findings, you get them as the hook's message: fix what is real, write
   `.claude/review-cycle/runs/<id>/response-<k>.md`, end your turn → next review.
3. If the loop stops converging, a Codex **supervisor** looks at all rounds and may tell you to
   change the approach (follow it and explain how in the response file), to ask the user a
   question (the loop pauses), or to stop with a final report.
4. On a clean review you will be asked to invoke the `simplify` skill; then summarize and stop.

Rules:
- Do not run Codex yourself and do not invoke `simplify` until the hook tells you to.
- Do not end your turn with half-done work: every end of turn triggers the next review step.
- Whenever the user makes a decision or gives a direction during the cycle (an answer to your
  question, a change of approach, "keep X", "drop Y"), append one line to
  `.claude/review-cycle/decisions.md`: `- [round K] <decision> — <why>`. Codex reviewers and the
  supervisor treat this file as binding, so a later round won't undo the user's choice.
- If you genuinely must ask the user a question mid-way, first run
  `touch .claude/review-cycle/hold` — the next stop then won't advance the loop.
