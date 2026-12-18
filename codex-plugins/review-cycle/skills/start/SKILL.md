---
name: start
description: Start a review cycle — implement a task (or take the current changes), then loop Claude review → fix up to N rounds. Use only when the user explicitly asks for a review cycle / review loop or invokes $review-cycle:start.
---

# Start a review cycle

`<skill-dir>` is this SKILL.md's directory. The plugin's scripts are in `<skill-dir>/../../scripts/`.

The user's message holds optional **options** and the **task text**:

- options: `--resume`, `--max N`, `--severity critical|high|medium|low`, `--final-check`,
  `--base REF`, `--model M` (Claude model for the reviews), `--supervisor auto|always|off`,
  `--no-supervisor`;
- task text: everything else.

## 1. Start the loop

**Resume mode.** If the options contain `--resume`, run
`bash "<skill-dir>/../../scripts/start.sh" --resume --session "$CODEX_THREAD_ID" [--max N]`,
show its output and skip step 2 (`task.md` and `decisions.md` are kept). If it says the response
file is MISSING, write it first (what was fixed in the last round, per finding). Then end your
turn: the next Claude review starts with the full history of the previous rounds.

Otherwise run exactly this from the project root, appending only the options you found (each
value as a separate, quoted shell word). Never put the task text on the command line:

```bash
bash "<skill-dir>/../../scripts/start.sh" --session "$CODEX_THREAD_ID" <options>
```

If it fails, report the error to the user and stop — do not continue without a loop.

## 2. Describe the task for the reviewer

Write a short (3–10 lines) description of what is being built and the acceptance criteria into
`.review-cycle/task.md`. If no task text was given, describe the change that is already in the
working tree / since `--base`, from the conversation context.

## 3. Do the work

- If a task was given: implement it completely — code, tests, run the tests.
- If no task was given: the work is already done; just end your turn so the review starts.

Then **end your turn**. The plugin's Stop hook takes over from there:

1. It runs a Claude review inside the hook (may take 5–20 min).
2. If there are blocking findings, they come back to you as the next prompt: fix what is real,
   write `.review-cycle/runs/<id>/response-<k>.md`, end your turn → next review.
3. If the loop stops converging, a Claude **supervisor** looks at all rounds and may tell you to
   change the approach (follow it and explain how in the response file), to ask the user a
   question (the loop pauses), or to stop with a final report.
4. On a clean review the loop ends; give the user a short summary.

Rules:
- Do not run Claude yourself: the hook does it.
- Do not end your turn with half-done work: every end of turn triggers the next review step.
- Whenever the user makes a decision or gives a direction during the cycle (an answer to your
  question, a change of approach, "keep X", "drop Y"), append one line to
  `.review-cycle/decisions.md`: `- [round K] <decision> — <why>`. The reviewers and the
  supervisor treat this file as binding, so a later round won't undo the user's choice.
- If you genuinely must ask the user a question mid-way, first run `touch .review-cycle/hold` —
  the next stop then won't advance the loop.
- The hook only runs if the user has approved this plugin's hook in Codex. If nothing happens
  after you end your turn, tell the user to approve the review-cycle hook (Codex asks at startup,
  and again after each plugin update).
