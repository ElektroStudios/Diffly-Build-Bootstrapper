![Diffly — Modern code diff & comparison viewer](./images/banner.png)

# Diffly Build Bootstrapper

## Overview

This repository provides [`src/diffly_build_bootstrapper.ps1`](src/diffly_build_bootstrapper.ps1), a standalone, interactive PowerShell script designed to automate the entire [Diffly](https://github.com/svenbuild/diffly) build process for 64-bit Windows, from obtaining the source code, preparing the build environment and installing missing dependencies to compiling the application and generating portable executables and NSIS installers.

## Motivation

I wanted to build Diffly from the latest commits without having to wait for another official release or remember the environment setup and packaging commands every time.

Rather than manually setting up Node.js, resolving dependencies and running the individual build commands, I developed this script to automate the entire process and keep previous builds separate from the source checkout.

My goal is a convenient and repeatable build experience: select the desired distribution, let the script handle the necessary setup and compilation, and obtain the resulting executables without manually installing the build tools.

See also my other [Build Bootstrapper projects](https://github.com/ElektroStudios?tab=repositories&q=Bootstrapper&type=public&sort=name) for a similar approach to Windows build automation.

## Screenshots

_These screenshots may show an earlier version of the script._

<p align="center">
  <img src="./images/screenshot_01.png" width="48%" alt="01" />
  <img src="./images/screenshot_02.png" width="48%" alt="02" />
</p>

<p align="center">
  <img src="./images/screenshot_03.png" width="48%" alt="03" />
  <img src="./images/screenshot_04.png" width="48%" alt="04" />
</p>

## Build targets

| # | Target | Output |
|---|---|---|
| 1 | `Portable` | Portable EXE |
| 2 | `Installer` | NSIS setup EXE and update metadata |
| 3 | `Both` | Portable EXE and installer |
| 4 | `PortableDebug` | Portable EXE with an unminified renderer |
| 5 | `Unpacked` | Runnable `win-unpacked/` folder |

Only **Unpacked** keeps `win-unpacked/`. Installer builds retain update metadata such as `latest.yml` and `.blockmap` files.

## Requirements

- **System:** Windows 10 or 11 (x64) with 64-bit Windows PowerShell 5.1.
- **Workspace:** A short, writable local directory path for the source, dependencies and build output.
- **Network:** Internet access for the first build and any uncached dependencies.

## Automatic setup

The script obtains Git when needed, selects a compatible Node.js version from the upstream workflows and restores npm dependencies from the lockfile. Electron Builder handles NSIS packaging, so a separate NSIS installation is unnecessary.

The script reuses compatible tools and cached downloads. It can install WinGet automatically if a package needs it.

## Usage

### Run the standalone script

Save [diffly_build_bootstrapper.ps1](https://raw.githubusercontent.com/ElektroStudios/Diffly-Build-Bootstrapper/main/src/diffly_build_bootstrapper.ps1) in a writable folder, review it and open PowerShell there. If you cloned this repository, open PowerShell in `src/`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\diffly_build_bootstrapper.ps1"
```

Type a menu number and press **Enter**. Review the configuration, then enter **Y** to start or **N** to cancel. Choose **0** to exit the menu.

The script builds the official `main` branch by default. To test local changes, point `-RepoDir` at your Diffly checkout. Add `-DistDir` if you want to keep packages outside that checkout.

| Folder beside the standalone script | Contents |
| --- | --- |
| `diffly/` | Reusable source checkout |
| `diffly-toolchain/` | Build tools and cached downloads |
| `diffly-build/` | A new dated folder for each successful build |

In an existing checkout, packages go to `release/`. Reports and backups stay in `diffly-build/`.

The script checks the manifests and tool versions before reusing `node_modules/`. Deleting `.diffly-bootstrapper-state.json` triggers a clean dependency install on the next normal build. Leave npm’s own `.package-lock.json` intact.

### Examples

Run these commands from the folder containing the script.

```powershell
# Build the installer from a local checkout
.\diffly_build_bootstrapper.ps1 -RepoDir 'D:\Projects\diffly' -Target Installer

# Run the upstream tests and build a debug portable EXE
.\diffly_build_bootstrapper.ps1 -Target PortableDebug -RunTests

# Build both packages without the menu or final pause
.\diffly_build_bootstrapper.ps1 -Target Both -AssumeYes -NoPause
```

## Command-line options

| Parameter | Description |
| --- | --- |
| `-Target <name>` | Select `Portable`, `Installer`, `Both`, `PortableDebug`, `Unpacked`. Omit for the menu. |
| `-RepoDir <path>` | Build an existing source checkout. |
| `-BaseDir <path>` | Choose a separate toolchain cache. |
| `-DistDir <path>` | Publish to dated folders under an external directory. |
| `-NodeDir <path>` | Use a compatible Node.js directory with bundled npm. |
| `-RunTests` | Run the upstream test script instead of the default check. |
| `-ForceReinstall` | Run a clean `npm ci`. Incompatible with `-NoInstall`. |
| `-UpdateSource` | Update the managed source by fast-forward only. Local changes block the update. |
| `-NoInstall` | Disable automatic installation of missing prerequisites, including WinGet. |
| `-AssumeYes` | Skip the main confirmation with an explicit `-Target`. |
| `-NoPause` | Skip the final Enter prompt. |

## Known Limitations

- **Source branch:** The managed checkout must stay on `main`. Other branches are supported only in an existing checkout.

## AI Agent Support

Contributors can use [AGENTS.md](AGENTS.md) or [CLAUDE.md](CLAUDE.md) for project guidance and [tests/](tests/) for regression checks. These files are optional when running the standalone script.

## Disclaimer

**The script is provided as-is. Use it at your own risk.** Review the selected source revision before running the build. npm lifecycle scripts and Electron Builder hooks execute code on your computer.

This independent community project is unaffiliated with the upstream developers. Redistribution of compiled binaries is subject to the applicable upstream and third-party licenses.

## License

This project is licensed under the **MIT License** (`MIT`). See the [LICENSE](LICENSE) file for details.

The Diffly banner (`images/banner.png`) was generated using generative AI with the [official Diffly application icon](https://github.com/svenbuild/diffly/blob/main/build/icons/app-icon-128x128.ico) as a visual reference. The upstream [Diffly project](https://github.com/svenbuild/diffly) is licensed under the [GNU General Public License v3.0](https://github.com/svenbuild/diffly/blob/main/LICENSE). This repository's MIT license does not supersede any applicable third-party artwork, copyright, trademark or licensing rights.
