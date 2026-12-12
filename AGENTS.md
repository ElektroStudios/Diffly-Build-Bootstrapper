# Repository instructions

Use the `diffly-build-bootstrapper` skill in `.agents/skills/diffly-build-bootstrapper/SKILL.md` for all changes. Read its linked reference before implementation. This repository maintains a standalone Windows PowerShell 5.1 bootstrapper, not Diffly itself.

- The official upstream is `svenbuild/diffly`, branch `main`; never silently substitute a fork.
- Extract requirements from the checkout being built. Do not hardcode versions already specified by upstream CI, package manifests or lockfiles.
- Prefer compatible installed tools, then verified caches, then official downloads. Validate actual executables and preserve lockfile integrity.
- Keep standalone and existing-checkout modes, interactive target selection, explicit updates, and installation restrictions. Never reset source changes, overwrite previous distributions, publish releases or enable implicit signing.
- Write English identifiers, comments, console messages and documentation. Use explicit error handling, checked native exit codes and clear console spacing. Keep PowerShell 5.1 compatibility.
- Update README and both skill copies with functional changes. Do not claim Windows testing unless actually performed. Deliver requested changes as ZIP files; do not make commits, branches, tags or releases on behalf of the maintainer.

## Repository layout

Maintain the standalone entry point at `src/diffly_build_bootstrapper.ps1`. Keep `tests/` at the root and run the PowerShell tests from there. Resolve standalone defaults beside the script, including when it lives in `src/`. Keep existing checkout behavior and explicit overrides.
