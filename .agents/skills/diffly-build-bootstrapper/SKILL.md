---
name: diffly-build-bootstrapper
description: Maintain and review the standalone Diffly Windows PowerShell build bootstrapper, upstream requirement resolution, npm dependency provisioning and Electron packaging.
---

# Diffly Build Bootstrapper

Read `references/engineering.md` before changing the script or its documentation. Inspect the actual source and upstream configuration, then implement the smallest coherent change and validate it. Preserve all documented source modes, packaging targets and safety contracts. Keep instructions in both agent directories identical. Use English for code, messages and repository documentation.

## Dependency recovery

Public file transfers can switch from `curl.exe` to foreground BITS and then `Invoke-WebRequest` on recoverable network or HTTP errors. Cancellation and failed integrity checks do not authorize installation.

Reuse working Git or cached MinGit first. If the GitHub API is unavailable, read MinGit metadata from Scoop Main and verify the official GitHub archive. If portable acquisition is unavailable, install Git for Windows via WinGet.

The Git fallback applies only when source acquisition needs Git. Node.js selection still follows the upstream workflow and engine constraints.

When a package requires WinGet, the script checks the client, tries to register App Installer, then uses `Microsoft.WinGet.Client` to install or repair WinGet and verifies it again. This may install the NuGet provider and the module from PowerShell Gallery for the current user. `-NoInstall` blocks these changes. Windows policies or missing AppX components can prevent setup.

Run `tests/Test-Fallbacks.ps1` offline and test setup on a disposable Windows VM.

## Windows menus and publication

Check target-independent workspace paths before the menu. Use `Read-BuildSelection` and `Read-MenuChoice` for line input with Enter, no default, `[0] Exit` and a blank line after each response. Keep configuration labels aligned. Format displayed counts with regional N0 and fractional measurements with N1. Preserve exact versions, hashes, native tool output and machine input.

Use `Get-BuildOutputPath` for Windows publication folders. The invariant local format is `yyyy∕MM∕dd HH∶mm∶ss` with U+2215 and U+2236. Use the first free name, adding ` (2)` only on collision, then ` (3)` and so on. Never overwrite previous results or include build options, random IDs or milliseconds in the folder name. Keep private staging names unique. Run `tests/Test-Consistency.ps1` and the project-specific publication tests.

Use the same timestamp for checkout history. Keep upstream artifacts in the native release directory when building in place.


## Cross-project consistency

Keep each script self-contained. Run `tests/Test-Consistency.ps1` locally and add `-CompareSiblings` when all six projects share a parent. Update matching functions and their callers together. Use `.staging-` for publication, `.work-` for source snapshots, `.kit-` for extracted tools and `.dl-*.part` for transfers. Keep temporary names private. Clean up only owned paths and never follow directory links.
Lock the toolchain and source before modifying them. Validate a new checkout under `.clone-` before moving it into place. Only update a clean checkout by fast-forward.

## Diffly publication and console

Run `tests/Test-DifflyPackaging.ps1` for all five targets. Preserve the console title across direct and nested npm calls. Publish `win-unpacked` only for Unpacked. Keep previous outputs untouched.
