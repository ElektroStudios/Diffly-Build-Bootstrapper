![Diffly — Modern code diff & comparison viewer](./images/banner.png)

# Diffly Build Bootstrapper

## Overview

This repository provides [`src/diffly_build_bootstrapper.ps1`](src/diffly_build_bootstrapper.ps1), a standalone, interactive PowerShell script designed to automate the entire [Diffly](https://github.com/svenbuild/diffly) build process for 64-bit Windows, from obtaining the source code, preparing the build environment and installing missing dependencies to compiling the application and generating portable executables and NSIS installers.

You can download and run the script on its own: it automatically clones the official Diffly `main` branch if no local source checkout is available beside it. Alternatively, place it in an existing Diffly repository root or specify `-RepoDir` to build that particular checkout.

It complements the official build commands defined in [`package.json`](https://github.com/svenbuild/diffly/blob/main/package.json) and follows the Windows build and packaging configuration used by the upstream [CI](https://github.com/svenbuild/diffly/blob/main/.github/workflows/ci.yml) and [release](https://github.com/svenbuild/diffly/blob/main/.github/workflows/release.yml) workflows.

## Dependency recovery

Public file transfers can switch from `curl.exe` to foreground BITS and then `Invoke-WebRequest` on recoverable network or HTTP errors. Cancellation and failed integrity checks do not authorize installation.

Reuse working Git or cached MinGit first. If the GitHub API is unavailable, read MinGit metadata from Scoop Main and verify the official GitHub archive. If portable acquisition is unavailable, install Git for Windows via WinGet.

The Git fallback applies only when source acquisition needs Git. Node.js selection still follows the upstream workflow and engine constraints.

When a package requires WinGet, the script checks the client, tries to register App Installer, then uses `Microsoft.WinGet.Client` to install or repair WinGet and verifies it again. This may install the NuGet provider and the module from PowerShell Gallery for the current user. `-NoInstall` blocks these changes. Windows policies or missing AppX components can prevent setup.

## Motivation

I wanted to build Diffly from the latest commits without having to wait for another official release or remember the environment setup and packaging commands every time.

Rather than manually setting up Node.js, resolving dependencies and running the individual build commands, I developed this script to automate the entire process and keep previous builds separate from the source checkout.

My goal is a convenient and repeatable build experience: select the desired distribution, let the script handle the necessary setup and compilation, and obtain the resulting executables without manually installing the build tools.

See also my other [Build Bootstrapper projects](https://github.com/ElektroStudios?tab=repositories&q=Bootstrapper) for a similar approach to Windows build automation.

## Screenshots

<p align="center">
  <img src="./images/screenshot_01.png" width="48%" alt="01" />
  <img src="./images/screenshot_02.png" width="48%" alt="02" />
</p>

<p align="center">
  <img src="./images/screenshot_03.png" width="48%" alt="03" />
  <img src="./images/screenshot_04.png" width="48%" alt="04" />
</p>

## Features

### Automatic source acquisition

- **Standalone mode:** Clones the official `https://github.com/svenbuild/diffly.git` repository at the `main` branch into a `diffly` subdirectory alongside the script, preserving Git history, tags and submodules.
- **Existing checkout mode:** Builds the checkout containing the separately downloaded script or the checkout specified with `-RepoDir`, without automatically updating or changing its branch.
- **Explicit source updates:** Reuses the standalone checkout by default. `-UpdateSource` fetches and fast-forwards a clean official clone without resetting, discarding changes or switching branches.

### Interactive build configuration

The script checks workspace paths before target selection. Type the option number and press **Enter**. Enter **0** to exit. Confirm with **Y** or **N** followed by **Enter**. Empty or invalid input repeats the prompt.

| Target | Output |
| --- | --- |
| Portable | Portable executable, using the upstream uncompressed packaging configuration. |
| Installer | NSIS installer. |
| Both | Portable executable and NSIS installer. |
| PortableDebug | Portable executable with the upstream debug build mode (unminified renderer). |
| Unpacked | Unpacked Electron application directory. |

- Displays the configuration and requests Y/N confirmation before provisioning tools or obtaining source code.
- Supports explicit `-Target`, `-AssumeYes` and `-NoPause` for automation.
- Always runs the upstream type checks; optionally runs unit tests with `-RunTests`.

### Automatic dependency detection and installation

| Dependency | Resolution |
| --- | --- |
| Git | Reuses working Git or caches verified [MinGit](https://github.com/git-for-windows/git/releases) in the toolchain directory when required. |
| Node.js | Reads the literal Node.js version selector from upstream CI and release workflows. Reuses compatible x64 installations or cached distributions; otherwise retrieves a versioned Windows x64 ZIP from nodejs.org and verifies its published SHA-256 before extraction. |
| npm | Uses the npm bundled with the selected Node.js distribution. Checks Node.js and npm engine constraints in the source manifest and platform-applicable lockfile entries using npm's bundled semver implementation. |
| Electron, Electron Vite, Electron Builder and other npm packages | Reuses validated installed dependencies or installs them with `npm ci` using the exact upstream lockfile and cached downloads. If the Electron executable is missing, runs the locked Electron package's installer without unnecessarily reinstalling the npm dependency tree, unless `-NoInstall` is specified. |
| NSIS and packaging helpers | Resolved by Electron Builder; cached downloads are reused. |

The current upstream selects Node.js 22.x, with a minimum of 22.12.0 imposed by several locked dependencies. These values are not hardcoded in the bootstrapper. Unsupported or conflicting workflow selectors and incompatible engines fail explicitly. The automatic Node download starts with the newest official release matching the numeric workflow selector and validates its actual executable and all applicable engines. If the newest release is incompatible, its verified bundled semver implementation selects an alternative official release using the declared Node.js and npm engines; the selected executable is validated again. An explicit compatible installation can also be selected with `-NodeDir`. The script does not install Visual Studio, Python, CMake or a native compiler toolchain for the current upstream configuration.

### Automated compilation and application deployment

- Uses the upstream `check`, `test` and `build` npm scripts, as applicable. The debug path uses the upstream Electron Vite debug mode.
- Invokes the locked local Electron Builder CLI with the upstream Windows packaging configuration and `--publish never`.
- Preserves the upstream packaging hooks and does not invoke its release-cleanup script.
- In standalone mode or with `-DistDir`, publishes a new timestamped output directory only after checking the expected executable files and recording their SHA-256 checksums in `build-info.txt`.
- Publishes `win-unpacked` only for **Unpacked** (option 5). For options 1–4, Electron Builder uses that folder temporarily. The bootstrapper removes it from the private stage after validating the executables. Generated metadata and existing output folders are preserved.
- Keeps npm from changing the console title during builds. A temporary Node.js preload applies the title guard only to npm and npx. The bootstrapper restores the original environment on exit.

### Download progress

Verified ZIP files are extracted with .NET. The progress bar counts entries and refreshes at most twice per second, plus completion. If the extractor encounters a recoverable error, the script clears its temporary output and retries once using Windows PowerShell's `Expand-Archive`. The retry displays a status message without per-file updates. Cancellation, rejected archive paths and checksum failures stop extraction.

The script prefers `curl.exe` for the Node.js distribution ZIP. Its progress meter shows transfer speed and, when the total size is known, an estimated time remaining. If curl is unavailable, the script tries foreground BITS and then `Invoke-WebRequest` with its progress display disabled locally. A curl error is reported without restarting the transfer through another tool.

The script verifies the Node.js ZIP against the official SHA-256 manifest before extraction. npm and Electron Builder continue to manage their own downloads.

### Reliability and minimal side effects

- Reuses the Node.js, npm, Electron and Electron Builder caches in `diffly-toolchain/` by default.
- Reuses an existing `node_modules` installation when both npm manifests, Node.js/npm versions, platform and ABI match the recorded installation state and the locked package versions, recorded optional package presence and executable entry points are valid. Runs `npm ci` only for missing, unrecorded or invalid installations, changed requirements, or an explicit `-ForceReinstall`. The first run with dependencies installed by an older bootstrapper performs one clean installation to establish the state. The state file is stored inside `node_modules/`. Existing developer checkouts must not contain irreplaceable files inside generated directories.
- Uses unique temporary directories and per-source/cache locks to avoid overlapping bootstrapper runs. Cleans its own staging directories on exit without deleting previous distributions.
- Keeps selected PATH, npm and Electron environment changes in the running process and restores them on exit. Package installation may modify the user or system environment.
- Checks native process exit codes and verifies that the npm manifests have not changed during the build.
- Supports `-NoInstall` to prevent Git/Node.js provisioning and npm dependency installation. A compatible runtime, complete installed dependency tree and Electron executable must already exist. If an installation state file exists, it must also pass validation. Missing or invalid dependencies or an incompatible recorded state cause the build to fail without reinstalling packages. Electron Builder may still fetch packaging assets; this option is not a network sandbox or an offline guarantee.

### Generated dependency metadata

The following files inside the `node_modules/` directory of the selected Diffly checkout are generated locally and should not be committed:

- **`.diffly-bootstrapper-state.json`**
  - **Generated by:** The bootstrapper.
  - **Purpose:** Records manifest hashes, Node.js/npm identity and installed optional packages so validated dependencies can be reused. Includes a self-describing `_documentation` object.
  - **Effect of deletion:** Safe to delete, but the next normal build runs `npm ci` to re-establish the installation state. With `-NoInstall`, existing dependencies are validated without recreating the file.

- **`.package-lock.json`**
  - **Generated by:** npm.
  - **Purpose:** Hidden lockfile used to avoid repeatedly scanning installed dependency metadata.
  - **Effect of deletion:** Safe to delete; npm can rebuild its metadata when it next updates the dependency tree. Deletion alone does not remove packages or invalidate the bootstrapper state.

JSON does not support standard comments. The bootstrapper uses a valid JSON documentation object in its own state file and never inserts comments or custom metadata into npm's hidden lockfile.

Existing validated state files are automatically updated with the documentation metadata during normal builds, without reinstalling dependencies or changing their recorded identity. Unchanged state files are not rewritten; `-NoInstall` does not update the state file.

Do not confuse npm's hidden lockfile with the upstream `package-lock.json` at the repository root, which is required for locked installation and must be preserved. See [npm's hidden lockfile documentation](https://docs.npmjs.com/cli/v11/configuring-npm/package-lock-json/#hidden-lockfiles).

### Optional command-line parameters

| Parameter&emsp;&emsp;&emsp;&emsp;&emsp;&emsp; | Description |
| --- | --- |
| `-RepoDir <path>` | Build an existing Diffly checkout. |
| `-DistDir <path>` | External timestamped output parent. Standalone default is `diffly-build` beside the source. Existing checkout default is `release/` inside the source. |
| `-BaseDir <path>` | Reusable toolchain/cache directory. Defaults to `diffly-toolchain` beside the source. |
| `-NodeDir <path>` | Select an existing compatible Node.js directory containing node.exe and bundled npm. |
| `-Target <name>` | Portable, Installer, Both, PortableDebug or Unpacked. |
| `-UpdateSource` | Fast-forward the clean official standalone checkout. |
| `-NoInstall` | Disable Git, Node.js and npm dependency provisioning; does not guarantee offline packaging. |
| `-ForceReinstall` | Force a clean npm installation. Cannot be combined with `-NoInstall`. |
| `-RunTests` | Execute upstream npm test instead of the default type-check-only validation. |
| `-AssumeYes` | Skip confirmation; requires `-Target`. |
| `-NoPause` | Skip the final pause. |

## Requirements

- 64-bit Windows 10 or Windows 11 on x64, with Windows PowerShell 5.1. Upstream Node.js and Electron releases must support the host OS.
- A writable source, cache and output location. Short local paths are recommended.
- Internet access for the initial source checkout, missing dependencies and packaging assets.
- Sufficient free disk space for the source, npm dependency tree, reusable caches and build artifacts.

Git and Node.js do not need to be manually installed beforehand on a supported environment. No separate installation of PowerShell 7 or NSIS is required by the current build configuration.

## Usage

### Windows output folders

Each new run under `-build` uses local time, for example `2026∕12∕13 00∶59∶43`. The division slash (U+2215) and ratio sign (U+2236) are part of a single folder name. If that name already exists, the next run uses `2026∕12∕13 00∶59∶43 (2)`. Earlier builds stay intact.

When the script runs inside Diffly, the application files still go to `release/`. Reports and backups use the same date format under `diffly-build/`.

### Portable dependencies

The first MinGit download uses the latest stable x64 ZIP and verifies its SHA-256 using the official GitHub release or Scoop Main metadata. Later runs use the local executable without a release lookup. `-NoInstall` allows existing tools only. Portable acquisition does not require WinGet.

### Windows path length

New cache names for MinGit archives use 16 hexadecimal digits of the digest. The bootstrapper checks the full digest and can reuse existing files with longer names.

Build paths remain in the selected checkout and toolchain directories.

Use a short `-BaseDir` for Node.js. Keep the checkout shallow too, since npm creates nested paths inside `node_modules`. Quote paths containing spaces. Temporary folders use compact identifiers. Checked paths must stay below 260 characters for files and 248 for directories. External tools can create additional files.

### Checkout output and Node.js cache

Existing checkouts use the Electron Builder output declared in `package.json`. The supported directory is `release/`. If the manifest changes, review the path or supply -DistDir.

Standalone builds and explicit `-DistDir` overrides keep their timestamped directories. In an existing checkout, the script stages packages outside the source and stores `build-info.txt` and any displaced artifacts in the sibling `diffly-build/2026∕12∕13 00∶59∶43/` directory. Backups are under `previous/`. The configuration shows the history root. Failed publication attempts to restore the previous files. Older reports and backups are left untouched.

The bootstrapper checks the cached Node.js ZIP against its official SHA-256 before reuse and respects the upstream Node.js version selector.

### Option 1 — Run the standalone script (recommended)

**Full repository** — Clone or extract this repository to a short writable path, such as `C:\Diffly-Build-Bootstrapper`. Open a 64-bit Windows PowerShell console in the repository root and run

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\src\diffly_build_bootstrapper.ps1"
```

**Single file** — Download [`diffly_build_bootstrapper.ps1`](https://raw.githubusercontent.com/ElektroStudios/Diffly-Build-Bootstrapper/main/src/diffly_build_bootstrapper.ps1) and run this command from the folder containing the file

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\diffly_build_bootstrapper.ps1"
```

The examples below use the repository layout. For a separate download, omit `src\` from the script path. In standalone mode the script uses its own directory as the base for default paths, regardless of the current working directory. In a full clone or ZIP this is `src/`.

Select the desired target, review the configuration and select Y to proceed. The script will obtain the official source and missing compilation dependencies, then compile and package Diffly.

The resulting directory structure will be similar to:

```text
Diffly-Build-Bootstrapper/src/
├── diffly_build_bootstrapper.ps1
├── diffly/
│   ├── .git/
│   ├── node_modules/
│   ├── out/
│   ├── package.json
│   └── package-lock.json
├── diffly-toolchain/
│   ├── node-v<version>-win-x64/ (if downloaded)
│   ├── npm-cache/
│   ├── electron-cache/
│   └── electron-builder-cache/
└── diffly-build/
    └── 2026∕12∕13 00∶59∶43/
        ├── Diffly <version>.exe
        ├── Diffly Setup <version>.exe
        ├── build-info.txt
        └── ...
```

### Build a newer revision later

By default, the script reuses the existing standalone checkout. To obtain newer official commits, run:

```powershell
.\src\diffly_build_bootstrapper.ps1 -UpdateSource
```

This update is fast-forward-only and requires a clean checkout on the official `main` branch. Divergent history and local changes are not discarded.

### Option 2 — Build an existing Diffly checkout

Place the script in the root of your existing Diffly checkout, or specify the source path explicitly:

```powershell
.\src\diffly_build_bootstrapper.ps1 -RepoDir 'D:\Projects\diffly'
```

The existing source is built as-is, without cloning, fetching, pulling or switching branches. Existing dependencies are reused when validated; `node_modules` is recreated only when a clean installation is necessary or requested. Generated build files may be recreated by upstream tools.

### Unattended build

```powershell
.\src\diffly_build_bootstrapper.ps1 -Target Both -AssumeYes -NoPause
```

### Portable debug build with tests

```powershell
.\src\diffly_build_bootstrapper.ps1 -Target PortableDebug -RunTests
```

### Reuse an existing installation without npm provisioning

```powershell
.\src\diffly_build_bootstrapper.ps1 -Target Portable -NoInstall -AssumeYes -NoPause
```

### Force a clean dependency installation

```powershell
.\src\diffly_build_bootstrapper.ps1 -ForceReinstall
```

The bootstrapper normally reuses a validated dependency installation. Use this option to repair damaged packages or deliberately reinstall the locked dependency tree.

## AI Agent Support

This repository includes project-specific instructions and skills for AI-assisted development, code review, maintenance, documentation and testing.

- [`AGENTS.md`](AGENTS.md): shared engineering instructions and mandatory project skill for Codex and compatible agents.
- [`CLAUDE.md`](CLAUDE.md): Claude Code entry point for the same shared instructions.
- [`.agents/skills/diffly-build-bootstrapper/`](.agents/skills/diffly-build-bootstrapper/): project skill and technical references for Codex and compatible agents.
- [`.claude/skills/diffly-build-bootstrapper/`](.claude/skills/diffly-build-bootstrapper/): synchronized equivalent skill for Claude Code.

The guidance covers Windows PowerShell compatibility, source acquisition, dynamic Node.js and npm version resolution, semantic version and engine compatibility, locked npm dependency restoration, dependency installation state validation and reuse, Electron and Electron Vite compilation, Electron Builder and NSIS packaging, cache and download integrity, build and deployment, regression verification, and release preparation.

Future toolchain design requirements are distinguished from implemented features. Both skill copies must be kept synchronized.

These files are for contributors and AI agents only. They are not required to run the standalone build script and do not introduce additional runtime dependencies.

## Testing & Known Limitations

- **Architecture:** Targets x64 only; macOS, Linux, x86 and ARM64 packaging are outside the current scope.
- **Upstream changes:** Only literal numeric Node.js workflow selectors and the current Electron packaging layout are supported. More complex workflow expressions or changes to native dependency requirements, entry points or artifact naming require review; the script fails instead of guessing.
- **Node.js downloads:** SHA-256 is checked against the official HTTPS checksum manifest, not an independently verified signature. Existing local tools and caches are trusted and checked for compatibility, not fully rehashed on every run.
- **Packaging:** The bootstrapper does not sign releases or publish them to GitHub. It preserves the upstream app configuration, including its updater; executing the resulting app may contact upstream services.
- **Validation:** Tested on Windows x64, covering dependency provisioning and reuse, application compilation and distribution packaging. The bootstrapper validates the recorded dependency state, locked package versions, optional package presence and executable entry points. Generated executables are checked for presence and basic executable headers (MZ), and their SHA-256 checksums are recorded in `build-info.txt`. Dependency reuse checks package metadata rather than rehashing every installed file; use `-ForceReinstall` to repair suspected dependency corruption.
- **Network access:** Electron Builder can retrieve additional helper assets even with `-NoInstall`; missing or damaged caches may require normal online provisioning. Third-party fallback mirrors are not automatically enabled by the bootstrapper.
- **Windows support:** Stripped-down Windows or Windows Server Core installations may not support Electron.

Further testing and contributions are welcome.

## Disclaimer

This is an independent community tool created to provide an optional, convenient way to build Diffly locally. It is not officially affiliated with, endorsed by, or maintained by the Diffly project. Diffly and its third-party dependencies remain the property of their respective authors and are subject to their own licenses.

The script is provided as-is. Review it and the source revision before running it: npm lifecycle scripts and upstream build hooks execute code on your system. Any redistribution of compiled Diffly binaries must comply with the applicable upstream and third-party license terms.

## License

This project is licensed under the **MIT License** (`MIT`). See the [LICENSE](LICENSE) file for details.

The Diffly banner (`images/banner.png`) was generated using generative AI with the [official Diffly application icon](https://github.com/svenbuild/diffly/blob/main/build/icons/app-icon-128x128.ico) as a visual reference. The upstream [Diffly project](https://github.com/svenbuild/diffly) is licensed under the [GNU General Public License v3.0](https://github.com/svenbuild/diffly/blob/main/LICENSE). This repository's MIT license does not supersede any applicable third-party artwork, copyright, trademark or licensing rights.
