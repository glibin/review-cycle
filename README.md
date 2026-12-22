# review-cycle

[![tests](https://github.com/glibin/review-cycle/actions/workflows/tests.yml/badge.svg)](https://github.com/glibin/review-cycle/actions/workflows/tests.yml)
[![version](https://img.shields.io/github/v/tag/glibin/review-cycle?label=version)](CHANGELOG.md)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

![review-cycle: implement → Codex review → fix ↺ → /simplify](.github/assets/social-preview.png)

An automated **code review loop for Claude Code**. Claude implements a task, **OpenAI Codex reviews the
change** as an independent second opinion, Claude fixes the findings, and the loop repeats, up to N rounds,
until the review comes back clean. Then `/simplify` tidies the result.

```
/review-cycle:start --max 3 Add rate limiting to the public API, with tests
```

- **Cross-model review on autopilot:** no copy-pasting diffs between tools; every round is reviewed
  against the full history of earlier findings and fixes.
- **Long reviews work:** Codex runs inside a Stop hook, not the Bash tool, so 15-minute reviews complete.
- **A supervisor for loops that don't converge:** it spots recurring bug classes and proposes removing
  the cause (simpler design or smaller scope) instead of yet another patch.
- **Your decisions stick:** choices you make mid-loop are binding for every later review.
- **Adjustable while running:** add rounds, change the severity threshold, resume a finished loop.
- **Works the other way round too:** a [Codex plugin](#for-codex-claude-reviews-codexs-code) runs the same
  loop with Codex implementing and **Claude reviewing**.

Claude implements the task and ends its turn. A Stop hook then runs [Codex](https://github.com/openai/codex)
as an independent reviewer, hands blocking findings back to Claude, and repeats until the review is clean
or the round limit is reached. When the loop stops converging, a **supervisor** (a second Codex call that
sees every round) steps in and suggests changing the approach or cutting scope.

## Why

Asking an agent to "review your own work" rarely finds much. Sending the diff to a different model does, but
doing it by hand every round is tedious, and naive automations break in practice:

- **Long reviews.** A thorough Codex review of a real change takes 5–15 minutes, longer than the 10-minute
  limit of Claude's Bash tool. review-cycle runs Codex *inside the Stop hook* (hook timeout: 60 minutes),
  so long reviews finish instead of being silently dropped.
- **Loops that never converge.** Point fixes for an underlying design problem produce a new finding every
  round. The supervisor watches the trend (blocking findings and changed lines per round) and tells Claude
  to remove the root cause, or asks you for a product decision.
- **Your decisions get re-litigated.** Choices you make mid-loop are written to `decisions.md`, and both
  the reviewer and the supervisor treat them as binding.

## Requirements

- [Claude Code](https://claude.com/claude-code)
- [Codex CLI](https://github.com/openai/codex), logged in: `npm i -g @openai/codex && codex login`
- `git`, `jq`, `perl`, `bash` (macOS and Linux; works with the stock macOS bash 3.2)

## Install

```
/plugin marketplace add glibin/review-cycle
/plugin install review-cycle@review-cycle
```

The loop needs a few consecutive Stop-hook blocks per round. Claude Code allows 8 in a row by default; for
`--max` above 4, raise the cap in `settings.json`:

```json
{ "env": { "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP": "30" } }
```

If you also use another plugin with a review Stop hook, disable it so the two don't fight.

## Commands

```
/review-cycle:start [options] <task>     start a loop; Claude implements <task>, then reviews begin
/review-cycle:start [options]            review the work already in the tree (no task text)
/review-cycle:start --resume [--max N]   continue the last finished loop
/review-cycle:status                     phase, round, per-round history, supervisor decisions
/review-cycle:set [options]              change settings of the running loop
/review-cycle:cancel                     stop the loop (artifacts are kept)
```

| option | default | |
|---|---|---|
| `--max N` | 3 | review rounds (1–20) |
| `--severity S` | medium | lowest severity that blocks: `critical`, `high`, `medium`, `low` |
| `--no-simplify` | | skip `/simplify` after a clean review |
| `--final-check` | | after the last fix round, run one more review; `/simplify` only if it is clean |
| `--supervisor M` | auto | `auto`, `always` or `off` (`--no-supervisor`) |
| `--base REF` | HEAD | review everything since the branch point with `REF` (`git merge-base REF HEAD`) |
| `--model M` | | Codex model (`codex exec -m`) |

The reviewed change is `git diff <base>` plus untracked files: committed, staged and unstaged work, and new
files. With `--base main` you get the whole branch, including uncommitted changes. Untracked files that
already existed when the loop started (build output or dependencies that are not git-ignored) are left out
unless they change during the loop, and a huge change lists only its first 200 files in the prompt
(`REVIEW_CYCLE_MAX_LISTED_FILES`), with the full list in a file next to it.

## How it works

1. `start` records the base commit in `.claude/review-cycle/state.json`, and Claude writes a short task
   description with acceptance criteria to `task.md` for the reviewer.
2. Claude implements the task and ends its turn.
3. The Stop hook runs `codex exec -s read-only --output-schema …`. Codex reviews the diff in a read-only
   sandbox and answers with structured JSON (`schemas/review.schema.json`).
4. The hook counts findings at or above the severity threshold:
   - **none**: Claude is asked to run `/simplify`. The hook confirms in the transcript that it did, then the
     loop ends.
   - **some**: Claude gets the findings and decides for each one whether it is real. It fixes the real ones
     and writes `response-K.md` (`fixed: …` / `rejected: …`). The next reviewer sees every previous round
     and Claude's responses, so it verifies fixes and does not re-raise rejected findings without a new
     argument.
   - **round limit reached**: the loop ends without `/simplify`, because the last fixes were not reviewed.
     Use `--final-check` to get one more review, or `--resume` to continue.

With `--max 3`: implement → review → fix → review → fix → review → fix. A clean review at any point goes
straight to `/simplify`.

## The supervisor

A separate Codex call with fresh context. It does not review code line by line. It judges the loop:
all reviews and responses, the per-round trend of blocking findings and **changed lines**, its own
earlier decisions, and your decisions.

Its main lens is **complexity**. It groups the findings of all rounds by the feature or interaction they
involve and, for groups that keep coming back, looks for a simplification in this order:

1. `scope_cut`: disallow the combination, disable a rarely used interaction, drop a mode;
2. `removal`: delete a mechanism, fallback or check that a simpler invariant makes unnecessary;
3. `architecture`: change the representation or data flow so the bug class cannot occur.

If the code keeps growing while findings stay flat, another guard is the wrong answer.

| decision | what happens |
|---|---|
| `continue` | a normal fix round |
| `rethink` | Claude must remove the root cause with less code and fewer states, and explain how in its response. Grants one extra round per loop. |
| `escalate` | the best fix changes what users can do, so it is your call. The loop pauses; Claude presents the options, what each one removes and costs, and a recommendation. |
| `stop` | more rounds won't help. Claude writes a final report; `/simplify` is skipped. |

In `auto` mode it runs from round 2 when blocking findings dropped by less than 25%, and on the last round.
If it fails or times out, the loop carries on without it.

## Your decisions: `decisions.md`

When you make a call during the loop (answer a question, "keep X", "drop Y"), Claude appends a line to
`.claude/review-cycle/decisions.md`:

```
- [round 4] No drag-and-drop inside the editor; text moves by cut and paste — simplest reliable option
```

Reviewers stop reporting "this should have been decided differently" and instead tie real bugs to the
decision that causes them. The supervisor never reverses a decision through `rethink`; if it thinks one is
wrong, it escalates and asks. The file is cleared by a fresh `start` (kept by `--resume`) and you can edit
it by hand.

## Changing a running loop

- `/review-cycle:set --max 6` gives a long loop more rounds; `--severity high` lets it converge on what
  matters. The hook re-reads the state on every stop, so changes apply from the next step.
- `/review-cycle:start --resume --max N` continues a loop that already hit its limit: same history,
  decisions and task. Useful when the last fixes were never reviewed.
- To give Claude a direction mid-loop, just send a message. It is recorded in `decisions.md`.

## Settings

Environment variables (for example in `settings.json` → `"env"`). Command options override them.

| variable | default | |
|---|---|---|
| `REVIEW_CYCLE_MAX_ITERATIONS` | 3 | review rounds (1–20) |
| `REVIEW_CYCLE_MIN_SEVERITY` | medium | lowest blocking severity |
| `REVIEW_CYCLE_SIMPLIFY` | true | run `/simplify` after a clean review |
| `REVIEW_CYCLE_FINAL_CHECK` | false | one more review after the last fix round |
| `REVIEW_CYCLE_CODEX_MODEL` | | `-m` for Codex |
| `REVIEW_CYCLE_CODEX_ARGS` | | extra Codex args, e.g. `-c model_reasoning_effort="high"` |
| `REVIEW_CYCLE_CODEX_TIMEOUT` | 1500 | seconds per review (the whole hook is capped at 3600) |
| `REVIEW_CYCLE_SUPERVISOR` | auto | `auto`, `always`, `off` |
| `REVIEW_CYCLE_SUPERVISOR_MODEL` | | supervisor model (defaults to the review model) |
| `REVIEW_CYCLE_SUPERVISOR_ARGS` | `-c model_reasoning_effort="high"` | extra supervisor args |
| `REVIEW_CYCLE_SUPERVISOR_TIMEOUT` | 600 | seconds for the supervisor |
| `REVIEW_CYCLE_MAX_LISTED_FILES` | 200 | changed files listed in the review prompt (the rest go to `runs/<id>/files-<k>.txt`) |
| `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` | 8 | Claude Code's limit on consecutive Stop-hook blocks |

## Files

Everything lives in `.claude/review-cycle/` in your project. The folder adds its own `.gitignore` and is
excluded from the reviewed diff.

- `review-cycle.log`: state transitions and Codex timings
- `codex.log`: live output of the running review (`tail -f`)
- `task.md`, `decisions.md`: what the reviewer and the supervisor are told
- `runs/<id>/`: `prompt-K.md`, `review-K.json/.md`, `response-K.md`, `codex-K.log`, `supervisor-K.*`

## Reliability

- The hook always prints valid JSON. On any internal error it lets Claude stop and drops the loop state
  (fail-open), so you are never trapped.
- Codex runs under a watchdog: on `REVIEW_CYCLE_CODEX_TIMEOUT` its whole process group is stopped, and so
  it is when the hook dies, even by SIGKILL. If it fails or times out, the hook retries once, then stops
  with the path to the log.
- If the hook itself fails or is killed, the loop is saved to `last-state.json`; continue it with
  `/review-cycle:start --resume`.
- A loop belongs to the session that started it; other Claude sessions in the same project are not affected.
- Before asking you a question mid-round, Claude creates `.claude/review-cycle/hold`, so that stop does not
  advance the loop.
- Codex runs in a read-only sandbox and cannot run builds that write files. It may say it relied on
  existing logs: run your full test suite before merging.
- `/simplify` may finish its edits after the loop has ended. Those edits are not reviewed by Codex.

## What a run looks like

An excerpt of `.claude/review-cycle/review-cycle.log` from a real loop on a large, tricky change (a rich-text
editor on two platforms), where the round limit was raised along the way:

```
review 1/3: codex exit=0 elapsed=457s
review 1/3: blocking=9 total=9
review 2/3: blocking=10 total=10
review 3/5: blocking=8 total=8
review 4/5: blocking=8 total=8
supervisor 4: decision=rethink (58s)     ← same bug class every round: remove its cause
…
review 9/10: blocking=7 total=7
supervisor 9: decision=escalate (102s)   ← the best fix is a scope cut: Claude asks you
…
set: {"max_iterations":13,"min_severity":"high"}
review 13/13: blocking=0 total=5
finish: review-cycle: ✅ done — 13 review round(s), last one clean, /simplify applied.
```

The follow-up changes, scoped by the decisions from that loop, were clean after three rounds and after two.

## FAQ

**Why Codex and not another Claude?** A different model family has different blind spots, which is the
point of a second opinion. The reviewer runs in a read-only sandbox, so it cannot change your code.

**What does it cost?** Each round is one `codex exec` call (plus an occasional supervisor call) on your own
Codex account. Claude's fixes use your Claude Code session as usual.

**How long does a round take?** Codex reviews take roughly 2–15 minutes depending on the size of the
change; the status line shows that the hook is working, and `tail -f .claude/review-cycle/codex.log` shows
live output.

**Does it work on an existing branch?** Yes: `/review-cycle:start --base main` with no task text reviews
everything since the branch point, including uncommitted work.

**Can I stop it?** `/review-cycle:cancel` at any time. If anything goes wrong inside the hook, it lets
Claude stop rather than trapping the session.

## For Codex: Claude reviews Codex's code

The same loop is available as a **Codex plugin**, with the roles swapped: Codex implements the task and
fixes the findings, and [Claude Code](https://claude.com/claude-code) (`claude -p`) is the independent
reviewer and the supervisor.

Requirements: Codex CLI with plugin hooks (0.178 or later), Claude Code installed and logged in (`claude`
on `PATH`), plus `git`, `jq`, `perl`, `bash`.

```
codex plugin marketplace add glibin/review-cycle
codex plugin add review-cycle@review-cycle
```

Codex runs plugin hooks only after you approve them: approve the review-cycle Stop hook when Codex asks
(it asks again after each plugin update, because the plugin's files changed). Then, in a Codex session:

```
$review-cycle:start --max 3 Add rate limiting to the public API, with tests
```

Skills: `$review-cycle:start`, `$review-cycle:status`, `$review-cycle:set`, `$review-cycle:cancel`, with the
same options as the Claude Code commands above (`--resume`, `--max`, `--severity`, `--final-check`,
`--base`, `--model`, `--supervisor`).

Differences from the Claude Code plugin:

- The loop lives in `.review-cycle/` in the project root (git-ignored by its own `.gitignore`); the live
  review stream is `.review-cycle/claude.log` (stream-JSON).
- Claude reviews with read-only tools only: `Read`, `Grep`, `Glob` and read-only `git` and shell commands;
  everything else is denied (`--permission-mode dontAsk`). It does not run your tests unless you allow it
  with `REVIEW_CYCLE_CLAUDE_ALLOW`.
- There is no `/simplify` step: the loop ends on the first clean review.
- Settings: `REVIEW_CYCLE_CLAUDE_MODEL` (default: your Claude Code default model),
  `REVIEW_CYCLE_CLAUDE_ALLOW` (more permission rules for the reviewer, separated by `;`, for example
  `Bash(npm test:*);Bash(pytest:*)` to let it run tests), `REVIEW_CYCLE_CLAUDE_ARGS` (extra `claude`
  arguments, split on spaces, for example `--effort high`), `REVIEW_CYCLE_CLAUDE_TIMEOUT` (default 1500 s). The supervisor runs
  with `--effort high` unless `REVIEW_CYCLE_SUPERVISOR_ARGS` says otherwise. The other `REVIEW_CYCLE_*`
  settings are shared. Set them in the environment you start Codex from.

## Development

```
claude --plugin-dir ./plugins/review-cycle    # run Claude Code with the local copy
bash tests/run.sh                             # state-machine tests for both plugins (fake reviewers)
bash tools/sync-shared.sh                     # copy the shared core into the Codex plugin
```

Both plugins share one core (`scripts/`, `prompts/`, `schemas/`). The source of truth is
`plugins/review-cycle`; `tools/sync-shared.sh` copies it to `codex-plugins/review-cycle`, and CI fails if the
copies differ. Everything host-specific (who reviews, paths, command names) is in each plugin's
`scripts/host.sh`.

After editing the plugin, run `/reload-plugins` in Claude Code.

## License

MIT
