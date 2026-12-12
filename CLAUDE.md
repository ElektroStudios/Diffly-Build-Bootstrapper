@AGENTS.md

Use `.claude/skills/diffly-build-bootstrapper/SKILL.md` for project work. Its contents and references must remain synchronized with the `.agents` copy.

## Repository layout

Maintain the standalone entry point at `src/diffly_build_bootstrapper.ps1`. Keep `tests/` at the root and run the PowerShell tests from there. Resolve standalone defaults beside the script, including when it lives in `src/`. Keep existing checkout behavior and explicit overrides.
