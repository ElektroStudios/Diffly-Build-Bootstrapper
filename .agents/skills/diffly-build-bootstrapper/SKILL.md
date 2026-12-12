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
