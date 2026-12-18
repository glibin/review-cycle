# review-cycle for Codex: Claude reviews Codex's code

Codex implements a task, [Claude Code](https://claude.com/claude-code) reviews the change as an
independent second opinion, Codex fixes the findings, and the loop repeats up to N rounds until the review
is clean. A supervisor (a second Claude call that sees every round) steps in when the findings stop
shrinking.

```
codex plugin marketplace add glibin/review-cycle
codex plugin add review-cycle@review-cycle
```

Approve the plugin's Stop hook when Codex asks, then:

```
$review-cycle:start --max 3 Add rate limiting to the public API, with tests
```

Requires `claude` (logged in), `git`, `jq`, `perl`, `bash`. Full documentation:
https://github.com/glibin/review-cycle#for-codex-claude-reviews-codexs-code

The scripts, prompts and schemas here are copies of the shared core in `plugins/review-cycle`
(`tools/sync-shared.sh`); only `scripts/host.sh`, the skills and the manifests are specific to Codex.
