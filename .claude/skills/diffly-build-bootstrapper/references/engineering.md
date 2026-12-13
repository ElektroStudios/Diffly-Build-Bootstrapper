# Engineering contracts and validation

The standalone entry point is `src/diffly_build_bootstrapper.ps1`. Keep the dependency state generator name, README examples and regression test paths synchronized with it.

## Requirements and toolchain

- Inspect the selected checkout's `package.json`, `package-lock.json`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`, Electron Vite configuration and packaging hooks. CI Node.js selectors and package engines are different constraints: honor both, including npm and platform-applicable transitive engines. Use real semver semantics, not lexical comparisons. Fail closed on unsupported expressions or incompatible configurations. The initial script supports consistent literal numeric selectors; future enhancements should handle other upstream formats without guessing.
- Reuse compatible installed Node.js/npm or cached versioned distributions before downloading. Check actual Node.js version, platform and architecture, and npm compatibility. Use official Node.js distributions and published SHA-256 manifests; for future GitHub release downloads use an official asset digest where available. Do not weaken integrity or certificate validation. Cache identities should reflect verified tool versions/architecture. Avoid overwriting an incompatible cache.
- Use npm ci and the selected checkout's lockfile, without rewriting it, upgrading packages, or fetching an unpinned CLI via npx. Preserve npm integrity checks. Reuse a validated installed dependency tree by default; compare the recorded SHA-256 hashes of both npm manifests, actual Node/npm versions, platform, architecture and Node ABI, and validate locked package versions, recorded optional package presence and executable entry points. Run npm ci only when the state is missing, invalid or changed, or when -ForceReinstall is explicitly requested. Record state inside node_modules only after successful provisioning and validation. Keep the state self-describing with a valid JSON `_documentation` object naming the generating script, purpose and deletion consequences; document older validated states without reinstalling or changing their recorded identity. Never insert comments or custom metadata into npm-owned `node_modules/.package-lock.json` or modify the upstream root lockfile. Explain the distinct purposes and deletion effects in README.md. Unrecorded installations require one clean installation to establish the state; -NoInstall must not perform it. Reject -NoInstall combined with -ForceReinstall. Reuse npm, Electron and Electron Builder caches. Handle native dependency requirements only if upstream declares them. Do not introduce Qt, GCC, Binutils, WinLibs, Visual Studio, UPX or Python without evidence of need.
- Respect -NoInstall: currently it disables Git, Node and npm provisioning, requires existing dependencies and Electron binary, but is not an offline guarantee for Electron Builder helper downloads. Do not misrepresent this limitation; if implementing a strict offline mode, enforce it across all child processes and validate cache completeness. Any future installation mechanism must respect the documented restriction.

## Source and packaging

- Official origin: https://github.com/svenbuild/diffly.git, branch main. Reuse standalone source by default, validate origin and branch, update only when explicitly requested and fast-forwardable with a clean checkout. Existing checkout mode builds as-is. Do not reset, switch branches, force pull or delete source files. npm ci may recreate generated node_modules, and upstream build outputs may be overwritten.
- Preserve the five targets: portable, NSIS installer, both, debug portable, unpacked. Match actual upstream build scripts and debug semantics. Use locked local Electron Builder and explicit --publish never, preserving upstream hooks. Never invoke the upstream cleanup script against a user's previous distributions. Isolate output, validate expected executables, generate build-info.txt and publish locally only after success. No implicit release publishing or credential use.
- Keep cache and external output separate from source. Allow only the documented native checkout destination inside source. Clean only owned unique staging directories. Preserve previously completed distributions. Avoid unsafe wildcard deletion, reparse-point traversal and concurrent writes. Restore process environment and TLS settings; do not modify user npm settings or global PATH unnecessarily.

## Coding and testing

- Windows PowerShell 5.1 compatibility, strict mode, terminating errors, explicit native exit code checks, descriptive diagnostics, and consistent blank lines between console stages. Do not silently ignore failures. Prefer absolute executable paths and process-scoped changes.
- Test clean Windows 10/11 x64 VM, existing source, existing compatible Node, incompatible Node, cache reuse, damaged cache, hash mismatch, NoInstall missing requirements, fast-forward and dirty source rejection, all five packaging modes, no-pause and cancellation. Verify previous builds remain intact, no upstream publication, manifests unchanged, output hashes, and actual app launch/installer behavior. Test requirements parser against current and synthetic incompatible manifests. Cover first installation, second-run reuse, missing/corrupt state, changed manifests, changed Node/npm identity, missing packages or entry points, failed installation, forced reinstall, and NoInstall/ForceReinstall conflict. Preserve temporary UTF-8 console output and restore the original encoding in finally; do not reintroduce redundant publication notices. Never claim these tests passed unless executed.
- Update README, AGENTS.md and synchronized skill copies as applicable. Keep user-facing descriptions accurate. Do not create Git commits, branches, tags or releases; deliver a ZIP and English commit suggestion.

## Verified ZIP extraction

Keep `Expand-ToolZip` self-contained. Verify SHA-256 first, validate paths before writing and use a fresh, owned staging directory. Use .NET extraction with local progress enabled even inside a quiet metadata request. Refresh at 500 ms intervals and on completion. Never retry cancellation, unsafe paths or failed integrity checks. For recoverable extraction errors clear only the owned stage, retry once with `Expand-Archive` and check the result. Preserve executable probes before cache reuse. Run `tests/Test-Extraction.ps1` and `tests/Test-Downloads.ps1` offline.

## Windows download transport

Use `Receive-DownloadFile` for direct HTTPS transfers. Prefer System32 `curl.exe`. Only unelevated processes may search PATH if that copy is missing. Keep `--disable` first, disable globbing, restrict curl redirects to HTTPS and pass the output leaf in its parent working directory. Keep the native meter attached to the console. Limit curl to two transient retries and detect stalls without imposing a short deadline on large files. Report nonzero exit codes and switch transports only for recognized recoverable failures.

When curl is unavailable or reports a recoverable transfer error, try foreground BITS for public files. Poll real byte counts, bound inactivity and clean up only the owned job. Propagate cancellation. If BITS is missing or fails, remove any owned partial file before using `Invoke-WebRequest -UseBasicParsing` with local progress suppression. Keep metadata parsing separate. Never change profiles, bypass integrity checks, replace existing caches or intercept package manager downloads.

Run `tests/Test-Downloads.ps1` for offline dispatch and cancellation checks. On Windows PowerShell 5.1, also exercise real curl, BITS and web transfers, a stalled connection, Ctrl+C, corrupt files and cache reuse.

The script verifies the Node.js ZIP against the official SHA-256 manifest before extraction. npm and Electron Builder continue to manage their own downloads.

## Console input

Read an entire line with `Read-Host`. Wait for Enter before acting on a menu selection or Y/N confirmation. Reject blank input and invalid or multiple choices. Never use a default or act on a single keystroke. Keep 0 as an explicit exit. Print one blank line after each response and avoid a second separator when a stage follows. Test the menu in a terminal, including editing a choice before pressing Enter.

## Output, dependencies and verification

Use the Electron Builder output declared in package.json for existing checkouts. The supported directory is release. If the manifest changes, review the path or supply -DistDir.

Standalone builds and explicit `-DistDir` overrides keep their timestamped directories. In an existing checkout, the script stages packages outside the source and stores `build-info.txt` and any displaced artifacts in the sibling `diffly-build/2026∕12∕13 00∶59∶43/` directory. Backups are under `previous/`. The configuration shows the history root. Failed publication attempts to restore the previous files. Older reports and backups are left untouched.

Reuse a cached Node.js ZIP after checking its SHA-256 against the official checksum. Keep the upstream Node.js version selector.

Use regional grouping for displayed counts and sizes. Keep versions, checksums, identifiers and machine inputs literal. Run the offline scripts in `tests/` individually with `-NoProfile` (`Test-Downloads.ps1`, `Test-Extraction.ps1`, `Test-Menu.ps1`, `Test-Output.ps1`, `Test-Requirements.ps1`).

## Git working tree

Keep bootstrapper reports, backups and private packaging stages outside the upstream checkout. Never edit upstream Git ignore rules, index or tracked files to hide generated artifacts. Compare Git status before and after a repeated build, including untracked files. Preserve pre-existing changes and recovery files. Preserve the Electron Builder release directory for packaged outputs. Save reports and displaced artifacts in the sibling diffly-build directory. Verify Git status, collisions and rollback in an isolated checkout. Run `tests/Test-GitStatus.ps1` with Git available.

## Repository layout

Keep `src/diffly_build_bootstrapper.ps1` self-contained and keep `tests/` at the repository root. Update README links, test paths and `.sonarcloud.properties` together. Run `tests/Test-Layout.ps1` after layout changes. Anchor standalone paths to the script directory even inside `src/`. Never use the presence of tests or a README to select the parent directory. Preserve explicit overrides and upstream checkout behavior. Preserve the release asset filename.

## Windows path regression checks

Shorten Node.js extraction, clone and packaging paths. Check every ZIP entry before creating the extraction directory. Use a short `-BaseDir` for Node.js. Keep the checkout shallow too, since npm creates nested paths inside `node_modules`. Quote paths containing spaces. Exercise `tests/Test-Layout.ps1` at the 259/260 file and 247/248 directory boundaries. Keep staging under the selected parent and use a 12-digit random hexadecimal suffix with collision checks.

Run `tests/Test-Extraction.ps1` and reject excessive paths before writing any entry. Never retry a path violation with `Expand-Archive`.

## Portable dependency regression checks

Reuse an existing Git executable or a validated MinGit cache. Download the official Git for Windows x64 MinGit ZIP only when needed. Require the full release or Scoop Main SHA-256 before extraction and restore the process PATH on exit. Existing local sources can still build without acquiring Git. Run `tests/Test-PortableGit.ps1` offline.

## Compact paths and cache reuse

New cache names for MinGit archives use 16 hexadecimal digits of the digest. The bootstrapper checks the full digest and can reuse existing files with longer names. Run `tests/Test-Layout.ps1` for legacy cache reuse and path limits. Build paths remain in the selected checkout and toolchain directories.

## Electron Builder intermediates

Allow Electron Builder to finish packaging before removing `win-unpacked` from the owned stage for Portable, PortableDebug, Installer and Both. Filter before either publication path. Preserve installer update metadata. Never clean the user's release directory. Scope the temporary Node preload to the build process tree, intercept title writes only for npm/npx and restore NODE_OPTIONS and the host title on exit.
