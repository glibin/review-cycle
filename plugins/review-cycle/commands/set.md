---
description: "Change settings of the active review cycle (max rounds, severity, simplify, final check)"
argument-hint: "[--max N] [--severity critical|high|medium|low] [--simplify|--no-simplify] [--final-check|--no-final-check] [--supervisor auto|always|off]"
---

Run with the Bash tool, passing the options from the arguments below as separate shell words
(nothing else). With no arguments the script just prints the current settings:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/set.sh" <options>
```

<arguments>
$ARGUMENTS
</arguments>

Show the script output to the user as is. Do not change anything else and do not start new
work; if a review cycle is in progress, continue exactly what you were doing before.
