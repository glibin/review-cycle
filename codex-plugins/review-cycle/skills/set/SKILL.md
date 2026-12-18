---
name: set
description: Change settings of the active review cycle (max rounds, severity threshold, final check, supervisor). Use only when the user asks to change the running review cycle or invokes $review-cycle:set.
---

# Change the review cycle settings

`<skill-dir>` is this SKILL.md's directory. Options from the user's message: `--max N`,
`--severity critical|high|medium|low`, `--final-check`, `--no-final-check`,
`--supervisor auto|always|off`, `--no-supervisor`.

Run from the project root, passing only those options as separate shell words (nothing else).
With no options the script just prints the current settings:

```bash
bash "<skill-dir>/../../scripts/set.sh" <options>
```

Show the script output to the user as is. Do not change anything else and do not start new
work; if a review cycle is in progress, continue exactly what you were doing before.
