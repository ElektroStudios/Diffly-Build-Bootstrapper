<#PSScriptInfo
.VERSION 1.1
#>

# Copyright 2026 ElektroStudios

# SPDX-License-Identifier: MIT

#Requires -Version 5.1

<#
.SYNOPSIS
    Acquires, builds and packages Diffly for Windows.
.DESCRIPTION
    Uses the official svenbuild/diffly main branch or an explicitly selected checkout.
    Resolves Node.js requirements from upstream workflows and npm manifests.
    Packages locally without publishing or deleting previous distributions.
.PARAMETER RepoDir
    Existing Diffly checkout to build as-is.
.PARAMETER DistDir
    External timestamped output parent. Standalone default: diffly-build.
    Existing checkout default: release/.
.PARAMETER BaseDir
    Reusable Node.js, npm and Electron cache directory.
.PARAMETER NodeDir
    Explicit Node.js installation directory containing node.exe and bundled npm.
.PARAMETER Target
    Portable, Installer, Both, PortableDebug or Unpacked. Omit for an interactive menu.
.PARAMETER NoInstall
    Do not provision Git, Node.js or npm dependencies. Requires an existing dependency tree.
    Electron Builder may still retrieve its own packaging assets; this is not offline mode.
.PARAMETER ForceReinstall
    Recreate node_modules using npm ci, even if the existing installation is valid.
    Cannot be combined with -NoInstall.
.PARAMETER UpdateSource
    Fast-forward a clean official standalone checkout only.
.PARAMETER RunTests
    Run upstream npm test before compiling; type checking is always performed.
.PARAMETER AssumeYes
    Skip confirmation (requires an explicit Target).
.PARAMETER NoPause
    Do not wait for Enter on exit.
#>
[CmdletBinding()]
param(
    [string] $RepoDir = '',
    [string] $DistDir = '',
    [string] $BaseDir = '',
    [string] $NodeDir = '',
    [ValidateSet('Portable','Installer','Both','PortableDebug','Unpacked')]
    [string] $Target = '',
    [switch] $UpdateSource,
    [switch] $NoInstall,
    [switch] $ForceReinstall,
    [switch] $RunTests,
    [switch] $AssumeYes,
    [switch] $NoPause
)
$script:CurrentBuildStep = 'Initial checks'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$sourceUrl = 'https://github.com/svenbuild/diffly.git'
$originalTitle = $null
try { $originalTitle = $Host.UI.RawUI.WindowTitle } catch { Write-Verbose 'Console title unavailable.' }
$originalTls = [Net.ServicePointManager]::SecurityProtocol
$environmentNames = @('Path','NODE_OPTIONS','NODE_PATH','NODE_ENV','NPM_CONFIG_CACHE','NPM_CONFIG_PRODUCTION','NPM_CONFIG_OMIT','NPM_CONFIG_OFFLINE','ELECTRON_CACHE','ELECTRON_BUILDER_CACHE','CSC_IDENTITY_AUTO_DISCOVERY','GH_TOKEN','GITHUB_TOKEN','ELECTRON_SKIP_BINARY_DOWNLOAD','ELECTRON_MIRROR','ELECTRON_BUILDER_BINARIES_MIRROR')
$originalEnvironment = @{}
foreach ($name in $environmentNames) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
$workDir = ''
$publishStage = ''
$cacheLock = $null
$sourceLock = $null
$exitCode = 1
$cancelled = $false

# Read a complete line so users can edit the choice before pressing Enter.
function Assert-WindowsFilePath([string] $FilePath, [switch] $Directory) {
    # Count UTF-16 code units before legacy APIs try to normalize the path.
    $parentLength = [Math]::Max($FilePath.LastIndexOf('/'),$FilePath.LastIndexOf('\'))
    if ($Directory) { $parentLength = $FilePath.TrimEnd([char[]]'\/').Length }
    if ($FilePath.Length -ge 260 -or $parentLength -ge 248) {
        throw "Windows path too long for legacy tools ($($FilePath.Length.ToString('N0')) characters, directory $($parentLength.ToString('N0'))). Use a shorter workspace. Path: $FilePath"
    }
}

# The short key names the file only. Callers must verify the complete published digest.
function Get-CompactCacheFile([string] $Directory, [string] $Digest, [string] $Suffix, [string] $Prefix = '') {
    if ($Digest -notmatch '^(?:[a-f0-9]{40}|[a-f0-9]{64}|[a-f0-9]{128})$') { throw 'Invalid cache digest.' }
    $short = [IO.Path]::Combine($Directory,($Prefix + $Digest.Substring(0,16) + $Suffix))
    $old = [IO.Path]::Combine($Directory,($Prefix + $Digest + $Suffix))
    if (-not [IO.File]::Exists($short) -and $old.Length -lt 260 -and [IO.File]::Exists($old)) { return $old }
    return $short
}

function New-StagingPath(
    [string] $Parent,
    [ValidatePattern('^\.[a-z]+(?:-[a-z]+)*-$|^\.f$')][string] $Prefix,
    [ValidateRange(8,12)][int] $TokenLength = 12
) {
    # Keep a short random suffix and reject collisions before creating anything.
    $token = [guid]::NewGuid().ToString('N').Substring(0,$TokenLength)
    $candidate = [IO.Path]::Combine($Parent,($Prefix + $token))
    Assert-WindowsFilePath $candidate -Directory
    if (Test-Path -LiteralPath $candidate) { throw "Staging path already exists: $candidate" }
    return $candidate
}

function New-DownloadStagingPath([string]$FinalPath) {
    # Keep the digest in the verified cache filename, not in the temporary name.
    # Windows curl can misreport long output paths as 'bad output glob' (exit 3).
    if ($FinalPath.Length -ge 260) { throw 'Download cache path is too long for legacy Windows tools. Use a shorter toolchain path; existing cache files are preserved.' }
    $directory = [IO.Path]::GetDirectoryName($FinalPath)
    if ([string]::IsNullOrWhiteSpace($directory)) { throw 'Expected an absolute download cache path.' }
    $temporary = [IO.Path]::Combine($directory,('.dl-' + [Guid]::NewGuid().ToString('N').Substring(0,12) + '.part'))
    if ($temporary.Length -ge 260) { throw 'Download staging path is too long. Use a shorter toolchain path.' }
    if ([IO.File]::Exists($temporary) -or [IO.Directory]::Exists($temporary)) { throw 'Download staging path already exists; preserved.' }
    $temporary
}

# Only pass private paths created by this run. Never descend into links or junctions.
function Remove-OwnedTree([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $pending = [Collections.Generic.Stack[string]]::new()
    $directories = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Path)
    while ($pending.Count) {
        $current = $pending.Pop()
        $attributes = [IO.File]::GetAttributes($current)
        $directory = $attributes -band [IO.FileAttributes]::Directory
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($directory) { [IO.Directory]::Delete($current,$false) }
            else { [IO.File]::Delete($current) }
            continue
        }
        if ($attributes -band [IO.FileAttributes]::ReadOnly) {
            [IO.File]::SetAttributes($current,($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
        }
        if ($directory) {
            $directories.Push($current)
            foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($current)) { $pending.Push($child) }
        } else { [IO.File]::Delete($current) }
    }
    while ($directories.Count) { [IO.Directory]::Delete($directories.Pop(),$false) }
}

function Clear-BuildTemporaryPath([string] $Path) {
    if (-not $Path) { return }
    try { Remove-OwnedTree $Path }
    catch { Write-Warning "Could not remove temporary path '$Path'. $($_.Exception.Message)" }
}

function Acquire-Lock([string] $Path) {
    if (Test-Path -LiteralPath $Path) { if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unsafe lock file: $Path" } }
    try { return [IO.File]::Open($Path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
    catch { throw "Could not acquire exclusive lock: $Path. Another build may be running. $($_.Exception.Message)" }
}

function Get-SourceLock([string] $Source, [string] $Project) {
    $directory = Join-Path $env:LOCALAPPDATA "$Project\locks"
    Assert-PortableDirectory $directory
    [void][IO.Directory]::CreateDirectory($directory)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Source.TrimEnd('\').ToUpperInvariant())
        $key = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')
    } finally { $sha.Dispose() }
    return Acquire-Lock (Join-Path $directory "$key.lock")
}

function Update-StandaloneCheckout([string] $Git, [string] $Directory, [string] $Branch) {
    if (Capture $Git @('-C',$Directory,'status','--porcelain','--untracked-files=normal')) {
        throw "Cannot update a checkout with local changes. Commit or move them first. Source: $Directory"
    }
    Step 'Updating the official checkout'
    Run $Git @('-C',$Directory,'fetch','--tags','origin',$Branch)
    Run $Git @('-C',$Directory,'merge-base','--is-ancestor','HEAD','FETCH_HEAD')
    Run $Git @('-C',$Directory,'merge','--ff-only','FETCH_HEAD')
    Run $Git @('-C',$Directory,'submodule','update','--init','--recursive')
}

function New-StandaloneCheckout([string] $Git, [string] $Destination, [string] $Url, [string] $Branch, [scriptblock] $Validate) {
    Step "Cloning official sources ($Branch)"
    $stage = New-StagingPath ([IO.Path]::GetDirectoryName($Destination)) '.clone-'
    New-Item -ItemType Directory -Path $stage -ErrorAction Stop | Out-Null
    try {
        Run $Git @('clone','--branch',$Branch,'--recurse-submodules','--',$Url,$stage)
        & $Validate $Git $stage
        [IO.Directory]::Move($stage,$Destination)
        $stage = ''
    } finally { Clear-BuildTemporaryPath $stage }
}

# Local publication time. Division slash (U+2215) and ratio sign (U+2236) are literal filename characters.
function Get-BuildOutputPath([string] $Root, [datetime] $Time = [datetime]::Now) {
    $label = $Time.ToString('yyyy∕MM∕dd HH∶mm∶ss', [Globalization.CultureInfo]::InvariantCulture)
    $path = Join-Path $Root $label
    $index = 1
    while (Test-Path -LiteralPath $path) {
        $index++
        $path = Join-Path $Root ('{0} ({1})' -f $label,$index)
    }
    return $path
}

function Write-BuildFailure([System.Management.Automation.ErrorRecord] $Failure) {
    Write-Host "`n[ERROR] [$script:CurrentBuildStep] $($Failure.Exception.Message)" -ForegroundColor Red
    if ($Failure.ScriptStackTrace) { Write-Host $Failure.ScriptStackTrace -ForegroundColor DarkGray }
}

function Wait-BuildExit([bool] $Skip) {
    if ($Skip -or [Console]::IsInputRedirected) { return }
    try { [void](Read-Host 'Press Enter to exit') }
    catch { Write-Verbose 'Interactive pause unavailable.' }
}

function Read-BuildSelection([string[]] $Options) {
    Write-Host "`nSelect build target:`n" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Options.Count; $i++) {
        Write-Host ('  [{0}] {1}' -f ($i + 1),$Options[$i])
    }
    Write-Host "`n  [0] Exit`n"
    return (Read-MenuChoice "Select an option [0-$($Options.Count)]" ([string[]](0..$Options.Count)))
}

function Read-MenuChoice([string] $Prompt, [string[]] $Allowed) {
    while ($true) {
        $line = Read-Host $Prompt
        if ($null -eq $line) { throw 'Input ended before a choice was submitted.' }
        $choice = $line.Trim()
        Write-Host ''
        if ($choice -in $Allowed) {
            $script:MenuGapWritten = $true
            return $choice
        }
        Write-Host ("Enter one of the following options: {0}." -f ($Allowed -join ', ')) -ForegroundColor Yellow
    }
}

function Step([string] $Message) {
    $script:CurrentBuildStep = $Message
    # The prompt already printed the separator before the next stage.
    if (-not (Get-Variable -Name MenuGapWritten -Scope Script -ValueOnly -ErrorAction Ignore)) { Write-Host '' }
    $script:MenuGapWritten = $false
    Write-Host "=== $Message ===" -ForegroundColor Cyan
}

# Native stdout is displayed rather than leaked into a function's return value.
function Run([string] $Exe, [string[]] $Arguments, [int[]] $Accepted = @(0)) {
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Executable not found: $Exe" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Exe @Arguments | Out-Host
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($Accepted -notcontains $code) { throw "Command failed ($code): $Exe $($Arguments -join ' ')" }
}
function Capture([string] $Exe, [string[]] $Arguments, [int[]] $Accepted = @(0)) {
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Executable not found: $Exe" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $Exe @Arguments 2>$null)
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($Accepted -notcontains $code) { throw "Command failed ($code): $Exe $($Arguments -join ' ')" }
    return ($output -join "`n").Trim()
}
function Find-Exe([string] $Name) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) { return $cmd.Source }
    return ''
}
function Quote-NativeArgument([string]$Value) {
    # Windows CommandLineToArgvW/CRT-compatible quoting, including trailing backslashes.
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $b = [System.Text.StringBuilder]::new()
    [void]$b.Append('"'); $slashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $slashes++; continue }
        if ($ch -eq '"') { [void]$b.Append(('\' * (2 * $slashes + 1))); [void]$b.Append('"') }
        else { [void]$b.Append(('\' * $slashes)); [void]$b.Append($ch) }
        $slashes = 0
    }
    [void]$b.Append(('\' * (2 * $slashes))); [void]$b.Append('"'); $b.ToString()
}
function Join-NativeArguments([string[]]$Arguments) { (($Arguments | ForEach-Object { Quote-NativeArgument $_ }) -join ' ') }
function Get-DownloadCurl {
    # Prefer the Windows-provided executable. Never resolve PowerShell's curl alias.
    $systemCurl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if ([IO.File]::Exists($systemCurl)) { return $systemCurl }
    # An elevated bootstrapper must not execute a user-controlled PATH binary.
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return $null }
    } finally { $identity.Dispose() }
    $command = Get-Command -Name 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $command) { return $command.Source }
    return $null
}
function Invoke-CurlDownload([string]$Curl,[string]$Uri,[string]$Path) {
    # Ignore .curlrc. Use the directory and leaf separately to avoid Windows output glob errors.
    $arguments = @('--disable','--globoff','--fail','--location','--proto','=https','--proto-redir','=https',
        '--connect-timeout','30','--speed-limit','1','--speed-time','120','--retry','2')
    $arguments += @('--output',[IO.Path]::GetFileName($Path),'--url',$Uri)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Curl
    $info.WorkingDirectory = [IO.Path]::GetDirectoryName($Path)
    $info.Arguments = Join-NativeArguments $arguments
    $info.UseShellExecute = $false
    # Inherit stdout/stderr so the native meter is visible and never enters a PS pipeline.
    $process = [Diagnostics.Process]::new(); $process.StartInfo = $info
    $started = $false
    try {
        if (-not $process.Start()) { throw 'Unable to start curl.exe.' }
        $started = $true
        while (-not $process.WaitForExit(250)) { }
        if ($process.ExitCode -ne 0) { throw "curl.exe download failed (exit $($process.ExitCode))." }
    } finally {
        # Cancel only this operation's own process, never other curl sessions.
        if ($started -and -not $process.HasExited) {
            try { $process.Kill(); $process.WaitForExit() } catch { if (-not $process.HasExited) { throw } }
        }
        $process.Dispose()
    }
}
function Invoke-BitsDownload([string]$Uri,[string]$Path) {
    $job = $null
    try {
        Import-Module BitsTransfer -ErrorAction Stop
        $job = Start-BitsTransfer -Source $Uri -Destination $Path -Priority Foreground -Asynchronous -DisplayName ('Bootstrapper-download-'+[Guid]::NewGuid().ToString('N')) -ErrorAction Stop
        $lastBytes = [uint64]0; $idle = [Diagnostics.Stopwatch]::StartNew()
        do {
            try { $state = Get-BitsTransfer -JobId $job.JobId -ErrorAction Stop }
            catch {
                if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { throw [OperationCanceledException]::new('BITS job no longer exists.') }
                throw
            }
            if ($null -eq $state) { throw [OperationCanceledException]::new('BITS job no longer exists.') }
            $job = $state
            switch ([string]$job.JobState) {
                'Transferred' { Complete-BitsTransfer -BitsJob $job -ErrorAction Stop | Out-Null; $job = $null; return }
                'Error' { throw "BITS transfer failed: $($job.ErrorDescription)" }
                'TransientError' { throw "BITS transient transfer error: $($job.ErrorDescription)" }
                { $_ -in @('Cancelled','Canceled') } { throw [OperationCanceledException]::new('BITS transfer was cancelled.') }
                'Suspended' { throw [OperationCanceledException]::new('BITS transfer was suspended.') }
                'Acknowledged' { throw 'BITS transfer ended unexpectedly.' }
            }
            $received = [uint64]$job.BytesTransferred
            if ($received -ne $lastBytes) { $lastBytes = $received; $idle.Restart() }
            if ($idle.Elapsed.TotalSeconds -ge 120) { throw 'BITS transfer made no progress for 120 seconds.' }
            if ($job.BytesTotal -gt 0 -and $job.BytesTotal -ne [uint64]::MaxValue) {
                Write-Host ('  BITS: {0:N1} / {1:N1} MiB ({2:N1}%)' -f ($received/1MB),($job.BytesTotal/1MB),(100.0*$received/$job.BytesTotal))
            } else { Write-Host ('  BITS: {0:N1} MiB received' -f ($received/1MB)) }
            Start-Sleep -Seconds 5
        } while ($true)
    } finally {
        if ($null -ne $job) { Remove-BitsTransfer -BitsJob $job -Confirm:$false -ErrorAction SilentlyContinue }
    }
}
# Public HTTPS files only. The caller owns staging, verification, promotion and cleanup.
function Receive-DownloadFile([string]$Uri,[string]$Path,[int]$TimeoutSec=900) {
    if (-not [IO.Path]::IsPathRooted($Path) -or $Path.Length -ge 260) { throw 'Use a shorter, absolute download path.' }
    if (-not ([uri]$Uri).IsAbsoluteUri -or ([uri]$Uri).Scheme -ne 'https') { throw 'Only HTTPS downloads are supported.' }
    if (Test-Path -LiteralPath $Path) { throw 'Download destination already exists; refusing to overwrite it.' }
    $curl = Get-DownloadCurl
    if ($curl) {
        Write-Host 'Download transport: curl.exe'
        try { Invoke-CurlDownload $curl $Uri $Path }
        catch {
            if ($_.Exception.Message -notmatch '^curl\.exe download failed \(exit (5|6|7|16|18|22|28|52|55|56|92)\)\.$') { throw }
            Write-Warning "$($_.Exception.Message) Trying another HTTPS transport."
            if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
            $curl = $null
        }
    }
    if (-not $curl) {
        $completed = $false
        if (Get-Command -Name Start-BitsTransfer -ErrorAction SilentlyContinue) {
            Write-Host 'Download transport: BITS (foreground)'
            try { Invoke-BitsDownload $Uri $Path; $completed = $true }
            catch {
                if ($_.Exception -is [System.Management.Automation.PipelineStoppedException] -or $_.Exception -is [OperationCanceledException]) { throw }
                Write-Warning "BITS failed: $($_.Exception.Message). Falling back to Invoke-WebRequest."
                if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
            }
        }
        if (-not $completed) {
            Write-Host 'Download transport: Invoke-WebRequest (console progress disabled)'
            # Local preference only: avoid the Windows PowerShell 5.1 rendering bottleneck.
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -UseBasicParsing -Uri $Uri -TimeoutSec $TimeoutSec -OutFile $Path -ErrorAction Stop
        }
    }
    if (-not [IO.File]::Exists($Path) -or (Get-Item -LiteralPath $Path -Force).Length -le 0) { throw 'Download did not produce a nonempty file.' }
}

function Assert-PortableDirectory([string] $Directory) {
    $item = [IO.DirectoryInfo]::new($Directory)
    while ($null -ne $item) {
        if ((Test-Path -LiteralPath $item.FullName) -and
            (-not $item.Exists -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "Unsafe tool directory: $($item.FullName)"
        }
        $item = $item.Parent
    }
}

function Test-PortableTool([string] $Exe, [string] $VersionPattern) {
    if (-not [IO.File]::Exists($Exe)) { return $false }
    Assert-PortableDirectory ([IO.Path]::GetDirectoryName($Exe))
    if ([IO.File]::GetAttributes($Exe) -band [IO.FileAttributes]::ReparsePoint) { throw "Linked executable: $Exe" }
    return ((Capture $Exe @('--version')) -match $VersionPattern)
}

function Refresh-FallbackPath {
    $entries = @($env:Path -split ';') + @([Environment]::GetEnvironmentVariable('Path','Machine') -split ';') + @([Environment]::GetEnvironmentVariable('Path','User') -split ';')
    $env:Path = (($entries | Where-Object { $_ } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } | Select-Object -Unique) -join ';')
}

# A command alias may exist without a working App Installer registration.
# Probe the actual executable and also check the standard per-user alias path
# when the current console inherited an old PATH.
function Find-WorkingWinGet {
    $candidates = @(Get-Command 'winget.exe' -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
    if ($localAppData) {
        $aliasPath = Join-Path $localAppData 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $aliasPath -PathType Leaf) { $candidates += $aliasPath }
    }
    foreach ($candidate in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        try { $version = & $candidate --version 2>$null; if ($LASTEXITCODE -ne 0) { continue } } catch { continue }
        if ($version -match '(?m)^v?\d+\.\d+') { return $candidate }
    }
    return $null
}

# Register an existing/provisioned App Installer without downloading an update.
# This is a recovery probe, not a mandatory prerequisite: a clean Windows image
# may have no package to register yet.
function Register-ExistingAppInstaller {
    $command = Get-Command 'Add-AppxPackage' -ErrorAction SilentlyContinue
    if ($null -eq $command -or -not $command.Parameters.ContainsKey('RegisterByFamilyName')) { return }
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop | Out-Null
    } catch {
        Write-Warning "App Installer registration did not succeed: $($_.Exception.Message)"
    }
}

function Install-WinGetClient {
    if ($NoInstall) { throw 'WinGet setup disabled by -NoInstall.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if ([Environment]::OSVersion.Version.Build -lt 17763) {
        throw 'WinGet requires Windows 10 version 1809 (build 17763) or a newer supported Windows release.'
    }
    Step 'Bootstrapping WinGet using Microsoft.WinGet.Client'
    try {
        $module = Get-Module -ListAvailable -Name 'Microsoft.WinGet.Client' | Sort-Object Version -Descending | Select-Object -First 1
        if ($null -eq $module) {
            # Older Windows PowerShell installations may lack the NuGet provider.
            # TLS 1.2 has already been enabled by the main script.
            $provider = Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' } | Select-Object -First 1
            if ($null -eq $provider) {
                Write-Host 'Installing NuGet package provider (current user)...'
                Install-PackageProvider -Name NuGet -MinimumVersion '2.8.5.201' -Scope CurrentUser -Force -ErrorAction Stop | Out-Null
            }
            $gallery = Get-PSRepository -Name PSGallery -ErrorAction Stop
            if ($gallery.SourceLocation.TrimEnd('/') -notin @('https://www.powershellgallery.com/api/v2','https://powershellgallery.com/api/v2')) {
                throw "PSGallery does not point to the official PowerShell Gallery: $($gallery.SourceLocation)"
            }
            Write-Host 'Installing Microsoft.WinGet.Client from PSGallery (current user)...'
            Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope CurrentUser -Force -Confirm:$false -ErrorAction Stop
            $module = Get-Module -ListAvailable -Name 'Microsoft.WinGet.Client' | Sort-Object Version -Descending | Select-Object -First 1
        }
        if ($null -eq $module) { throw 'Microsoft.WinGet.Client could not be located after installation.' }
        Import-Module -Name $module.Path -ErrorAction Stop
        $repair = Get-Command 'Microsoft.WinGet.Client\Repair-WinGetPackageManager' -ErrorAction Stop
        if (-not $repair.Parameters.ContainsKey('Latest')) { throw 'The installed Microsoft.WinGet.Client module does not support -Latest. Update the module before retrying.' }
        Write-Host 'Installing or repairing the stable WinGet client for the current user...'
        # Do not use -Force: it can terminate a running WinGet client.
        & $repair -Latest -ErrorAction Stop | Out-Host
    } catch {
        throw "WinGet bootstrap failed: $($_.Exception.Message). AppX deployment, PowerShell Gallery and GitHub release downloads must be available. See https://learn.microsoft.com/windows/package-manager/winget/ for supported setup methods."
    }
}

function Ensure-WinGet {
    $ProgressPreference = 'SilentlyContinue'
    Refresh-FallbackPath
    $winget = Find-WorkingWinGet
    if ($winget) { return $winget }
    if ($NoInstall) { throw 'WinGet is unavailable; installation disabled by -NoInstall.' }

    Step 'Checking App Installer registration'
    Register-ExistingAppInstaller
    Refresh-FallbackPath
    $winget = Find-WorkingWinGet
    if ($winget) { return $winget }

    Install-WinGetClient

    Refresh-FallbackPath
    $winget = Find-WorkingWinGet
    if (-not $winget) {
        Register-ExistingAppInstaller
        Refresh-FallbackPath
        $winget = Find-WorkingWinGet
    }
    if (-not $winget) {
        throw 'WinGet bootstrap completed but winget.exe is still unavailable or cannot run. Check the App Installer execution alias, AppX deployment logs and applicable Windows policies, then rerun the script.'
    }
    Write-Host "WinGet available: $winget" -ForegroundColor Green
    return $winget
}

function Install-FallbackPackage([string] $Id, [string] $Version = '', [switch] $AutoArchitecture) {
    if ($NoInstall) { throw "Missing prerequisite: $Id. Installation disabled by -NoInstall." }
    $winget = Ensure-WinGet
    Step "Installing $Id"
    $arguments = @('install','--id',$Id,'--exact','--source','winget','--silent','--disable-interactivity','--accept-package-agreements','--accept-source-agreements')
    if (-not $AutoArchitecture) { $arguments += @('--architecture','x64') }
    if ($Version) { $arguments += @('--version',$Version) }
    # Never force an upgrade or downgrade of a developer's existing tools.
    $arguments += '--no-upgrade'
    # PACKAGE_ALREADY_INSTALLED is acceptable only if the subsequent tool check succeeds.
    # WinGet emits UTF-8 and redraws its progress in the native console.
    # Do not route its stdout through the PowerShell object pipeline.
    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        Write-Host "> $winget $($arguments -join ' ')" -ForegroundColor DarkGray
        # The arguments above are whitespace-free switches, package IDs and versions.
        $process = Start-Process -FilePath $winget -ArgumentList $arguments -NoNewWindow -Wait -PassThru
        $code = $process.ExitCode
        if (@(0,-1978335135) -notcontains $code) {
            throw "$winget failed with exit code $code (0x$('{0:X8}' -f $code))."
        }
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }
    Refresh-FallbackPath
}

function Test-ToolUnavailable([Exception] $Failure) {
    # Only availability failures may switch providers or start an installer.
    while ($null -ne $Failure) {
        if ($Failure -is [OperationCanceledException] -or $Failure -is [System.Management.Automation.PipelineStoppedException]) { return $false }
        if ($Failure -is [Net.WebException]) {
            return ($Failure.Status.ToString() -in @('NameResolutionFailure','ProxyNameResolutionFailure','ConnectFailure','ConnectionClosed','ProtocolError','Timeout','ReceiveFailure','SendFailure','KeepAliveFailure'))
        }
        if ($Failure -is [TimeoutException] -or $Failure -is [Net.Sockets.SocketException] -or
            $Failure.GetType().Name -eq 'HttpResponseException' -or $Failure.Data['MissingReleaseAsset']) { return $true }
        $Failure = $Failure.InnerException
    }
    return $false
}

function Stop-MissingAsset([string] $Name) {
    $failure = [InvalidOperationException]::new("No compatible portable release for $Name.")
    $failure.Data['MissingReleaseAsset'] = $true
    throw $failure
}

function Get-PortableTool([string] $Root, [string] $Name, [string] $Repository,
                          [string] $AssetPattern, [string] $RelativeExe, [string] $VersionPattern) {
    $destination = Join-Path $Root $Name
    $exe = Join-Path $destination $RelativeExe
    Assert-PortableDirectory $destination
    if (Test-Path -LiteralPath $destination) {
        if (Test-PortableTool $exe $VersionPattern) { return $exe }
        throw "Incomplete $Name cache. Inspect or move it aside: $destination"
    }
    if ($NoInstall) { throw "$Name unavailable (-NoInstall)." }
    Step "Resolving portable $Name for Windows x64"
    $ProgressPreference = 'SilentlyContinue'
    try { $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/latest" -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Windows-Build-Bootstrapper' } }
    catch {
        if ($Name -ne 'MinGit' -or -not (Test-ToolUnavailable $_.Exception)) { throw }
        Write-Warning 'GitHub release API unavailable. Checking MinGit metadata from Scoop Main.'
        $manifest = Invoke-RestMethod -Uri 'https://raw.githubusercontent.com/ScoopInstaller/Main/master/bucket/mingit.json' -UseBasicParsing -TimeoutSec 60
        $entry = $manifest.architecture.'64bit'
        if ($entry.url -cnotmatch '^https://github\.com/git-for-windows/git/releases/download/(v[0-9.]+windows\.[0-9]+)/(MinGit-[0-9.]+-64-bit\.zip)$') { throw 'Unexpected MinGit manifest URL.' }
        $release = [pscustomobject]@{tag_name=$Matches[1];draft=$false;prerelease=$false;assets=@(
            [pscustomobject]@{name=$Matches[2];browser_download_url=$entry.url;digest="sha256:$($entry.hash)"}
        )}
    }
    $assets = @($release.assets | Where-Object { $_.name -cmatch $AssetPattern })
    if (-not $release.draft -and -not $release.prerelease -and $assets.Count -eq 0) { Stop-MissingAsset $Name }
    if ($release.draft -or $release.prerelease -or $assets.Count -ne 1) { throw "Expected one stable $Name x64 ZIP." }
    $asset = $assets[0]
    $tag = $release.tag_name
    $url = "https://github.com/$Repository/releases/download/$tag/$($asset.name)"
    if ($tag -cnotmatch '^v?[0-9][0-9A-Za-z.-]*$' -or $asset.browser_download_url -cne $url -or
        -not $asset.PSObject.Properties['digest'] -or $asset.digest -notmatch '^sha256:([a-f0-9]{64})$') {
        throw "Missing or invalid official $Name release URL or SHA-256."
    }
    $hash = $Matches[1]
    $downloads = Join-Path $Root 'downloads'
    Assert-PortableDirectory $downloads
    $archive = Get-CompactCacheFile $downloads $hash '.zip' "$Name-"
    Assert-WindowsFilePath $archive
    [void][IO.Directory]::CreateDirectory($downloads)
    if (-not (Test-Path -LiteralPath $archive)) {
        $partial = New-DownloadStagingPath $archive
        try {
            Write-Host "Downloading: $url"
            Receive-DownloadFile -Uri $url -Path $partial
            if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ine $hash) { throw "$Name SHA-256 mismatch." }
            [IO.File]::Move($partial,$archive)
        } finally {
            if ([IO.File]::Exists($partial)) { [IO.File]::Delete($partial) }
        }
    } elseif (([IO.File]::GetAttributes($archive) -band [IO.FileAttributes]::ReparsePoint) -or
              (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $hash) {
        throw "Unsafe or corrupt cached ZIP: $archive"
    }
    $stage = New-StagingPath $Root '.kit-'
    try {
        Expand-ToolZip $archive $stage -FinalRoot $destination
        if (-not (Test-PortableTool (Join-Path $stage $RelativeExe) $VersionPattern)) { throw "Invalid portable $Name executable." }
        [IO.Directory]::Move($stage,$destination)
    } finally {
        Clear-BuildTemporaryPath $stage
    }
    if (-not (Test-PortableTool $exe $VersionPattern)) { throw "$Name failed validation at $exe" }
    return $exe
}

function Find-Git {
    $candidates = @(Get-Command 'git.exe' -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    foreach ($root in @($env:ProgramFiles,$env:LOCALAPPDATA)) {
        if ($root) { $candidates += Join-Path $root 'Git/cmd/git.exe'; $candidates += Join-Path $root 'Programs/Git/cmd/git.exe' }
    }
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if ([IO.File]::Exists($candidate)) {
            try { if ((Capture $candidate @('--version')) -match '^git version \d+\.') { return $candidate } }
            catch { Write-Verbose $_.Exception.Message }
        }
    }
    return ''
}

function Ensure-Git([string] $Root) {
    $exe = Find-Git
    if (-not $exe) {
        try { $exe = Get-PortableTool $Root 'MinGit' 'git-for-windows/git' '^MinGit-[0-9]+(?:\.[0-9]+)+-64-bit\.zip$' 'cmd/git.exe' '^git version \d+\.' }
        catch {
            if ($NoInstall -or -not (Test-ToolUnavailable $_.Exception)) { throw }
            Write-Warning $_.Exception.Message
            Install-FallbackPackage 'Git.Git'
            $exe = Find-Git
            if (-not $exe) { throw 'Git unavailable after WinGet installation.' }
        }
    }
    # Expose Git to subprocesses only. The outer finally restores PATH.
    $env:Path = [IO.Path]::GetDirectoryName($exe) + [IO.Path]::PathSeparator + $env:Path
    Write-Host "Git: $exe"
    return $exe
}

function Test-Source([string] $Path) {
    foreach ($relative in @('package.json','package-lock.json','electron.vite.config.ts','src-electron\main.ts','src','build\icons\icon.ico')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Path $relative))) { return $false }
    }
    return $true
}
function Assert-Standalone([string] $Git, [string] $Path) {
    if (-not (Test-Source $Path)) { throw "Incomplete Diffly checkout: $Path" }
    $top = Capture $Git @('-C',$Path,'rev-parse','--show-toplevel')
    if ([IO.Path]::GetFullPath($top) -ne [IO.Path]::GetFullPath($Path)) { throw "Not a Git repository root: $Path" }
    $origin = Capture $Git @('-C',$Path,'remote','get-url','origin')
    if ($origin -notmatch '^https://github\.com/svenbuild/diffly(?:\.git)?/?$') { throw "Unexpected standalone origin: $origin. Use -RepoDir to build a different checkout." }
    if ((Capture $Git @('-C',$Path,'symbolic-ref','--short','HEAD')) -cne 'main') { throw 'Standalone checkout must be on main. Use -RepoDir for another branch.' }
}
function Get-Property($Object, [string] $Name) {
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}
function Read-NodeSelector([string] $Root) {
    # Support the literal setup-node selectors used by upstream; fail closed on new YAML formats.
    $selectors = @()
    foreach ($relative in @('.github\workflows\ci.yml','.github\workflows\release.yml')) {
        $file = Join-Path $Root $relative
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing workflow: $relative" }
        $yaml = Get-Content -LiteralPath $file -Raw
        $matchesFound = [regex]::Matches($yaml,'(?m)^\s*node-version\s*:\s*([^\r\n#]+)')
        if ($matchesFound.Count -eq 0) { throw "No node-version selector in $relative" }
        foreach ($match in $matchesFound) {
            $selector = $match.Groups[1].Value.Trim().Trim([char[]]@('"',"'"))
            if ($selector -notmatch '^\d+(?:\.\d+){0,2}$') { throw "Unsupported node-version selector '$selector' in $relative. Review upstream requirements." }
            $selectors += $selector
        }
    }
    $selectors = @($selectors | Select-Object -Unique)
    if ($selectors.Count -ne 1) { throw "Conflicting CI/release Node.js selectors: $($selectors -join ', ')" }
    return $selectors[0]
}
function Test-Selector([string] $Version, [string] $Selector) {
    return ($Version -eq $Selector -or $Version.StartsWith("$Selector.",[StringComparison]::Ordinal))
}
function Test-Node([string] $Directory) {
    $exe = Join-Path $Directory 'node.exe'
    $npmCli = Join-Path $Directory 'node_modules\npm\bin\npm-cli.js'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or -not (Test-Path -LiteralPath $npmCli -PathType Leaf)) { return $false }
    try {
        $info = Capture $exe @('-p','JSON.stringify({version:process.versions.node,arch:process.arch,platform:process.platform})') | ConvertFrom-Json
        if ($info.arch -cne 'x64' -or $info.platform -cne 'win32' -or -not (Test-Selector $info.version $nodeSelector)) { return $false }
        $null = Capture $exe @($npmCli,'--version')
        Run $exe @($checker,$RepoDir,$Directory,'engines')
        return $true
    } catch { Write-Host "Rejected Node.js at ${Directory}: $($_.Exception.Message)" -ForegroundColor Yellow; return $false }
}
function Find-Node {
    if ($NodeDir) {
        if (Test-Node $NodeDir) { return $NodeDir }
        throw "The specified -NodeDir is not a compatible Node.js installation: $NodeDir"
    }
    $candidates = @(Get-Command 'node.exe' -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { Split-Path -Parent $_.Source })
    $candidates += (Join-Path $env:ProgramFiles 'nodejs')
    $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\nodejs')
    if ($env:NVM_SYMLINK) { $candidates += $env:NVM_SYMLINK }
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (Test-Node $candidate) { return $candidate }
    }
    $cached = @(Get-ChildItem -LiteralPath $BaseDir -Directory -Filter 'node-v*-win-x64' | Where-Object { $_.Name -match '^node-v\d+\.\d+\.\d+-win-x64$' } | Sort-Object { [version]($_.Name -replace '^node-v','' -replace '-win-x64$','') } -Descending)
    foreach ($candidate in $cached) {
        if (Test-Node $candidate.FullName) { return $candidate.FullName }
    }
    return ''
}
# The caller has verified SHA-256 and owns the staging path. Validate every
# entry before either extractor runs. Keep the input read-locked across retries.
function Expand-ToolZip([string] $Archive, [string] $Stage, [string] $FinalRoot = '') {
    $ProgressPreference = 'Continue'
    $activity = 'Extracting ' + [IO.Path]::GetFileName($Archive)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    $stream = [IO.File]::OpenRead($Archive)
    $zip = $null
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read,$true)
        $total = $zip.Entries.Count
        if (-not $total) { throw "Empty ZIP: $Archive" }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $paths = [Collections.Generic.List[string]]::new($total)
        $separator = [IO.Path]::DirectorySeparatorChar
        $prefix = [IO.Path]::GetFullPath($Stage) + $separator
        $longestPrefix = $prefix
        if ($FinalRoot) {
            $published = [IO.Path]::GetFullPath($FinalRoot) + $separator
            if ($published.Length -gt $prefix.Length) { $longestPrefix = $published }
        }
        $attributesAvailable = $null -ne $zip.Entries[0].PSObject.Properties['ExternalAttributes']
        Write-Progress -Id 31 -Activity $activity -Status ('Checking {0:N0} entries' -f $total) -PercentComplete 0
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\','/')
            $directory = $name.EndsWith('/')
            if ($name -match '(^/|//|[\x00-\x1f:<>|?*"]|[ .](/|$)|(^|/)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|/|$))' -or
                -not $name -or ($directory -and $entry.Length) -or
                ($attributesAvailable -and (($entry.ExternalAttributes -band 0x400) -or
                    (($entry.ExternalAttributes -shr 16) -band 0xF000) -eq 0xA000))) {
                throw "Unsafe ZIP entry: $name"
            }
            # Check the deeper tree before writing anything or trying either extractor.
            if ($longestPrefix.Length + $name.Length -ge 248) {
                Assert-WindowsFilePath ($longestPrefix + $name) -Directory:$directory
            }
            $path = [IO.Path]::GetFullPath($prefix + $name.Replace([char]'/',$separator))
            if (-not $path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or
                -not $seen.Add($path.TrimEnd($separator))) { throw "Unsafe or duplicate ZIP entry: $name" }
            $paths.Add($path)
        }
        New-Item -ItemType Directory -Path $Stage -ErrorAction Stop | Out-Null
        try {
            Expand-ZipEntries $zip $paths $activity
        } catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [OperationCanceledException] -or $cause -is [Management.Automation.PipelineStoppedException] -or
                $cause -is [IO.InvalidDataException] -or $cause -is [UnauthorizedAccessException] -or
                $cause -is [Security.SecurityException] -or $cause -is [IO.PathTooLongException] -or
                ($cause.HResult -band 65535) -in @(39,112)) { throw }
            Write-Warning ".NET extraction failed: $($cause.Message). Retrying with Expand-Archive."
            [IO.Directory]::Delete($Stage,$true)
            New-Item -ItemType Directory -Path $Stage -ErrorAction Stop | Out-Null
            Write-Progress -Id 31 -Activity $activity -Status 'Retrying with Expand-Archive' -PercentComplete -1
            & {
                $ProgressPreference = 'SilentlyContinue'
                Expand-Archive -LiteralPath $Archive -DestinationPath $Stage -ErrorAction Stop
            }
            # Older module versions can skip entries. Check the complete retry.
            for ($i = 0; $i -lt $total; $i++) {
                $path = $paths[$i]
                if ($path.EndsWith([string]$separator)) {
                    [void][IO.Directory]::CreateDirectory($path)
                } elseif (-not [IO.File]::Exists($path) -or [IO.FileInfo]::new($path).Length -ne $zip.Entries[$i].Length) {
                    throw "Incomplete Expand-Archive output: $path"
                }
            }
        }
        Write-Host ('Extracted {0:N0} entries in {1:N1} s.' -f $total,$clock.Elapsed.TotalSeconds)
    } finally {
        if ($null -ne $zip) { $zip.Dispose() }
        $stream.Dispose()
        Write-Progress -Id 31 -Activity $activity -Completed
    }
}

function Expand-ZipEntries($Zip, $Paths, [string] $Activity) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $total = $Zip.Entries.Count
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $parents = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $done = 0
    foreach ($entry in $Zip.Entries) {
        $path = $Paths[$done]
        if ($path.EndsWith([string][IO.Path]::DirectorySeparatorChar)) {
            [void][IO.Directory]::CreateDirectory($path)
        } else {
            $parent = [IO.Path]::GetDirectoryName($path)
            if ($parents.Add($parent)) { [void][IO.Directory]::CreateDirectory($parent) }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$path,$false)
        }
        $done++
        if ($timer.ElapsedMilliseconds -ge 500 -or $done -eq $total) {
            $percent = [Math]::Floor(100.0 * $done / $total)
            Write-Progress -Id 31 -Activity $Activity -Status ('{0}% ({1:N0} / {2:N0} entries)' -f $percent,$done,$total) -PercentComplete $percent
            $timer.Restart()
        }
    }
}

function Get-NodeDistribution([string] $Version) {
    $ProgressPreference = 'SilentlyContinue'
    $folder = "node-$Version-win-x64"
    $archive = "$folder.zip"
    $destination = Join-Path $BaseDir $folder
    if (Test-Path -LiteralPath $destination) { throw "Existing Node.js cache is incompatible or incomplete: $destination. Move it aside and retry." }
    $url = "https://nodejs.org/dist/$Version"
    $sums = (Invoke-WebRequest -Uri "$url/SHASUMS256.txt" -UseBasicParsing).Content
    $hashMatches = [regex]::Matches($sums,('(?m)^([a-fA-F0-9]{64})\s+\*?'+[regex]::Escape($archive)+'\s*$'))
    if ($hashMatches.Count -ne 1) { throw "No unique published SHA-256 for $archive" }
    $expectedHash = $hashMatches[0].Groups[1].Value
    $downloads = Join-Path $BaseDir 'downloads'
    Assert-SafeDirectory $downloads
    [void][IO.Directory]::CreateDirectory($downloads)
    $archivePath = Join-Path $downloads $archive
    if (Test-Path -LiteralPath $archivePath) {
        $cachedZip = Get-Item -LiteralPath $archivePath -Force
        if ($cachedZip.PSIsContainer -or ($cachedZip.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash -ine $expectedHash) {
            throw "SHA-256 mismatch or unsafe cached archive: $archivePath"
        }
        Write-Host "Reusing verified $archive"
    } else {
        $partial = New-DownloadStagingPath $archivePath
        try {
            Write-Host "Downloading $archive"
            Receive-DownloadFile -Uri "$url/$archive" -Path $partial
            if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ine $expectedHash) { throw "SHA-256 mismatch: $archive" }
            [IO.File]::Move($partial,$archivePath)
            $partial = ''
        } finally { Clear-BuildTemporaryPath $partial }
    }
    Write-Host 'SHA-256 verified.' -ForegroundColor Green
    $stage = Join-Path $workDir $Version
    Expand-ToolZip $archivePath $stage
    $extracted = Join-Path $stage $folder
    if ((Capture (Join-Path $extracted 'node.exe') @('--version')) -cne $Version) { throw 'Extracted Node.js version differs from the selected release.' }
    return $extracted
}
function Install-Node {
    $ProgressPreference = 'SilentlyContinue'
    if ($NoInstall) { throw 'No compatible Node.js installation found; -NoInstall forbids provisioning.' }
    Step 'Resolving an official Node.js distribution'
    $releases = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -UseBasicParsing
    $candidates = @($releases | Where-Object { $_.version -match '^v\d+\.\d+\.\d+$' -and (Test-Selector $_.version.Substring(1) $nodeSelector) -and $_.files -contains 'win-x64-zip' } | Sort-Object { [version]($_.version.Substring(1)) } -Descending)
    if ($candidates.Count -eq 0) { throw "No official Windows x64 ZIP satisfies the workflow selector $nodeSelector." }
    $version = $candidates[0].version
    $extracted = Get-NodeDistribution $version
    if (-not (Test-Node $extracted)) {
        # The verified first distribution supplies semver even when its own version
        # does not satisfy the project's engines. Resolve an older compatible release.
        $index = Join-Path $workDir 'node-candidates.json'
        ConvertTo-Json -InputObject @($candidates | ForEach-Object { @{ version = $_.version; npm = $_.npm } }) -Depth 4 | Set-Content -LiteralPath $index -Encoding UTF8
        $selected = Capture (Join-Path $extracted 'node.exe') @($checker,$RepoDir,$extracted,'select',$index)
        if (-not $selected -or $selected -eq $version -or $selected -notin @($candidates | ForEach-Object { $_.version })) { throw 'No alternative official Node.js release satisfies the declared engines. Review requirements or specify -NodeDir.' }
        $version = $selected
        $extracted = Get-NodeDistribution $version
        if (-not (Test-Node $extracted)) { throw "Selected Node.js $version failed actual compatibility validation." }
    }
    $destination = Join-Path $BaseDir "node-$version-win-x64"
    if (Test-Path -LiteralPath $destination) { throw "Node.js cache already exists: $destination" }
    Move-Item -LiteralPath $extracted -Destination $destination
    return $destination
}
function Select-Target {
    if ([Console]::IsInputRedirected) { throw 'Specify -Target for noninteractive input.' }
    $choice = Read-BuildSelection @('Portable','Installer','Both','Portable (Debug)','Unpacked application')
    return @('Exit','Portable','Installer','Both','PortableDebug','Unpacked')[[int]$choice]
}
function Confirm-Build {
    if ($AssumeYes) { return $true }
    if ([Console]::IsInputRedirected) { throw 'Specify -Target and -AssumeYes for noninteractive input.' }
    $answer = Read-MenuChoice 'Continue? [Y/N]' @('Y','N')
    return ($answer -ieq 'Y')
}
function Assert-SafeDirectory([string] $Path) {
    if (Test-Path -LiteralPath $Path) {
        $item = Get-Item -LiteralPath $Path -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Expected an ordinary directory: $Path" }
    }
}
function Get-FullPath([string] $Path) {
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}
function Resolve-BuildOutput([string] $SourceRoot, [string] $Parent, [bool] $Standalone, [string] $Override) {
    if ($Override) { return [pscustomobject]@{ InCheckout=$false; Path=(Get-FullPath $Override) } }
    if ($Standalone) { return [pscustomobject]@{ InCheckout=$false; Path=(Join-Path $Parent 'diffly-build') } }
    $manifest = Get-Content -LiteralPath (Join-Path $SourceRoot 'package.json') -Raw | ConvertFrom-Json
    if ($manifest.build.directories.output -cne 'release') { throw 'Unrecognized Electron Builder output. Review package.json or supply -DistDir.' }
    return [pscustomobject]@{ InCheckout=$true; History=(Join-Path $Parent 'diffly-build'); Path=(Join-Path $SourceRoot 'release') }
}

function Set-NpmTitleGuard([string] $Directory) {
    # npm sets process.title even on --version. Nested npm commands inherit NODE_OPTIONS.
    $guard = Join-Path $Directory 'npm-title.cjs'
    Assert-WindowsFilePath $guard
    $source = @'
const entry = require('node:path').basename(process.argv[1] || '');
if (/^(?:npm|npx)(?:-cli)?(?:\.js)?$/i.test(entry)) {
  // Retain npm's JS title without forwarding assignments to the console.
  let title = process.title;
  Object.defineProperty(process, 'title', {
    configurable: true,
    enumerable: true,
    get() { return title; },
    set(value) { title = String(value); }
  });
}
'@
    [IO.File]::WriteAllText($guard,$source,[Text.UTF8Encoding]::new($false))
    $env:NODE_OPTIONS = '--require="' + $guard.Replace('\','/') + '"'
}

function Complete-DifflyStage([string] $Stage, [string] $Target) {
    # Electron Builder needs win-unpacked to assemble EXEs. Only option 5 publishes it.
    if ($Target -eq 'Unpacked') { return }
    if ($Target -notin @('Portable','PortableDebug','Installer','Both')) { throw "Unknown target: $Target" }
    if ([IO.Path]::GetFileName($Stage) -cnotmatch '^\.staging-[0-9a-f]{12}$') { throw 'Expected a private build stage.' }
    Assert-SafeDirectory $Stage
    $unpacked = Join-Path $Stage 'win-unpacked'
    if (Test-Path -LiteralPath $unpacked) {
        Remove-OwnedTree $unpacked
        if (Test-Path -LiteralPath $unpacked) { throw 'Could not remove the intermediate win-unpacked directory.' }
    }
}

# Only move validated, staged artifacts. Never clean the checkout's output
# directory. Preserve colliding names and roll the batch back on failure.
function Publish-CheckoutFiles([string] $Stage, [string] $Directory) {
    # Staging and history share the external build root, outside the source.
    $parent = Split-Path -Parent $Stage
    Assert-SafeDirectory $parent
    $history = Get-BuildOutputPath $parent
    $manifest = Join-Path $Stage 'build-info.txt'
    $report = Join-Path $history 'build-info.txt'
    $previous = Join-Path $history 'previous'
    $info = Get-Item -LiteralPath $manifest -Force -ErrorAction Stop
    if ($info.PSIsContainer -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid build manifest.' }
    New-Item -ItemType Directory -Path $history -ErrorAction Stop | Out-Null
    $moves = [Collections.Generic.Stack[object]]::new()
    try {
        foreach ($item in @(Get-ChildItem -LiteralPath $Stage -Force)) {
            if ($item.Name -eq 'build-info.txt') { continue }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unexpected link: $($item.FullName)" }
            $folder = $Directory
            Assert-SafeDirectory $folder
            [void][IO.Directory]::CreateDirectory($folder)
            $dest = Join-Path $folder $item.Name
            if (Test-Path -LiteralPath $dest) {
                $prior = Get-Item -LiteralPath $dest -Force
                if ($prior.PSIsContainer -ne $item.PSIsContainer -or ($prior.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw "Incompatible output path: $dest"
                }
                [void][IO.Directory]::CreateDirectory($previous)
                $saved = Join-Path $previous $item.Name
                if ($item.PSIsContainer) { [IO.Directory]::Move($dest,$saved) } else { [IO.File]::Move($dest,$saved) }
                $moves.Push(@{ From=$saved; To=$dest; Folder=$item.PSIsContainer })
            }
            if ($item.PSIsContainer) { [IO.Directory]::Move($item.FullName,$dest) } else { [IO.File]::Move($item.FullName,$dest) }
            $moves.Push(@{ From=$dest; To=$item.FullName; Folder=$item.PSIsContainer })
        }
        [IO.File]::Move($manifest,$report)
    } catch {
        while ($moves.Count) {
            $move = $moves.Pop()
            try {
                if ($move.Folder) { [IO.Directory]::Move($move.From,$move.To) } else { [IO.File]::Move($move.From,$move.To) }
            } catch { Write-Warning "Could not restore $($move.To) from $($move.From): $($_.Exception.Message)" }
        }
        throw
    }
    Write-Host "Build report: $report"
    if (Test-Path -LiteralPath $previous) { Write-Host "Previous files: $previous" }
}

function Test-Within([string] $Child, [string] $Parent) {
    $c = [IO.Path]::GetFullPath($Child).TrimEnd('\')
    $p = [IO.Path]::GetFullPath($Parent).TrimEnd('\')
    return ($c -ieq $p -or $c.StartsWith($p+'\',[StringComparison]::OrdinalIgnoreCase))
}

try {
    if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Use 64-bit PowerShell on x64 Windows.' }
    if ($AssumeYes -and -not $Target) { throw '-AssumeYes requires -Target.' }
    if ($NoInstall -and $ForceReinstall) { throw '-ForceReinstall cannot be combined with -NoInstall.' }
    [Net.ServicePointManager]::SecurityProtocol = $originalTls -bor [Net.SecurityProtocolType]::Tls12
    $standalone = $false
    $bootstrapRoot = $PSScriptRoot
    if ($RepoDir) { $RepoDir = Get-FullPath $RepoDir }
    elseif (Test-Source $bootstrapRoot) { $RepoDir = $bootstrapRoot }
    else {
        if (Test-Path -LiteralPath (Join-Path $bootstrapRoot 'package.json')) { throw 'Incomplete source beside script. Specify -RepoDir or move the script outside the checkout.' }
        $RepoDir = Join-Path $bootstrapRoot 'diffly'
        $standalone = $true
    }
    $RepoDir = Get-FullPath $RepoDir
    if (-not $standalone -and $UpdateSource) { throw '-UpdateSource is available only in standalone mode.' }
    $layout = Resolve-BuildOutput $RepoDir (Split-Path -Parent $RepoDir) $standalone $DistDir
    $checkoutOutput = $layout.InCheckout
    $DistDir = $layout.Path
    if (-not $BaseDir) { $BaseDir = Join-Path (Split-Path -Parent $RepoDir) 'diffly-toolchain' }
    $BaseDir = Get-FullPath $BaseDir
    if ($NodeDir) { $NodeDir = Get-FullPath $NodeDir }
    if ((Test-Within $RepoDir $DistDir) -or (-not $checkoutOutput -and (Test-Within $DistDir $RepoDir)) -or
        (Test-Within $RepoDir $BaseDir) -or (Test-Within $BaseDir $RepoDir) -or
        (Test-Within $DistDir $BaseDir) -or (Test-Within $BaseDir $DistDir)) {
        throw 'Source, output and cache directories must be separate, non-nested paths.'
    }
    foreach ($path in @($RepoDir,$DistDir,$BaseDir)) { Assert-SafeDirectory $path }
    $stageParent = $DistDir
    if ($checkoutOutput) {
        $stageParent = $layout.History
        Assert-SafeDirectory $stageParent
        foreach ($other in @($RepoDir,$BaseDir)) {
            if ((Test-Within $stageParent $other) -or (Test-Within $other $stageParent)) {
                throw "Checkout history must be separate from source and toolchain: $stageParent"
            }
        }
    }
    if (-not $Target) { $Target = Select-Target }
    if ($Target -eq 'Exit') { $cancelled = $true; exit 0 }
    $mode = if ($standalone) { 'Standalone' } else { 'Existing checkout' }
    Step 'Diffly - Build configuration'
    Write-Host "Source        : $RepoDir"
    Write-Host "Source mode   : $mode"
    Write-Host "Toolchain     : $BaseDir"
    Write-Host "Output        : $DistDir"
    if ($checkoutOutput) { Write-Host "History       : $stageParent" }
    Write-Host "Target        : $Target (x64)"
    Write-Host "Update        : $([bool]$UpdateSource)"
    Write-Host "Install       : $(-not $NoInstall)"
    if (-not $NoInstall) { Write-Host 'Fallback      : WinGet if portable tools are unavailable (includes WinGet setup if needed).' }
    if ($ForceReinstall) { Write-Host 'Reinstall     : True' }
    Write-Host "Tests         : $([bool]$RunTests)"
    if (-not (Confirm-Build)) { Write-Host 'Build cancelled.'; $cancelled = $true; exit 0 }
    [IO.Directory]::CreateDirectory($BaseDir) | Out-Null
    [IO.Directory]::CreateDirectory($DistDir) | Out-Null
    $cacheLock = Acquire-Lock (Join-Path $BaseDir '.bootstrapper.lock')
    $workDir = New-StagingPath $BaseDir '.work-'
    New-Item -ItemType Directory -Path $workDir | Out-Null
    # Lock by canonical source path, independent of the selected cache directory.
    $sourceLock = Get-SourceLock $RepoDir 'Diffly-Build-Bootstrapper'
    $git = ''
    if ($standalone) {
        $git = Ensure-Git $BaseDir
        if (-not (Test-Path -LiteralPath $RepoDir)) {
            New-StandaloneCheckout $git $RepoDir $sourceUrl 'main' { param($g,$checkout) Assert-Standalone $g $checkout }
        } else {
            Assert-Standalone $git $RepoDir
            if ($UpdateSource) {
                Update-StandaloneCheckout $git $RepoDir 'main'
                Assert-Standalone $git $RepoDir
            } else { Write-Host "Reusing checkout: $RepoDir" }
        }
    } else { $git = Find-Git }
    if (-not (Test-Source $RepoDir)) { throw "Incomplete Diffly checkout: $RepoDir" }
    Step 'Reading upstream requirements'
    $packagePath = Join-Path $RepoDir 'package.json'
    $lockPath = Join-Path $RepoDir 'package-lock.json'
    $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
    $lockHash = (Get-FileHash -LiteralPath $lockPath -Algorithm SHA256).Hash
    $packageHash = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash
    if ($package.name -cne 'diffly' -or $package.version -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { throw 'Unexpected package identity/version.' }
    foreach ($name in @('build','check')) {
        if (-not (Get-Property $package.scripts $name)) { throw "Missing upstream npm script: $name" }
    }
    if ($RunTests -and -not (Get-Property $package.scripts 'test')) { throw 'Missing upstream npm test script.' }
    if ($package.build.productName -cne 'Diffly' -or $package.main -cne 'out/main/main.cjs') { throw 'Upstream product name or Electron entry point changed; review packaging assumptions.' }
    $winTargets = @($package.build.win.target)
    if (@($winTargets | Where-Object { $_ -isnot [string] }).Count -gt 0 -or 'nsis' -notin $winTargets -or 'portable' -notin $winTargets) { throw 'Unsupported upstream Windows packaging configuration.' }
    if ($package.build.npmRebuild -ne $false) { throw 'Upstream native rebuild settings changed; review compiler requirements.' }
    if ($Target -eq 'PortableDebug' -and (Get-Property $package.scripts 'electron:portable:debug') -notmatch '^electron-vite build --mode debug\s+&&') { throw 'Upstream debug build command changed.' }
    $nodeSelector = Read-NodeSelector $RepoDir
    Write-Host "Diffly version : $($package.version)"
    Write-Host "Node.js selector: $nodeSelector (CI and release workflows)"
    # Use npm's bundled semver implementation instead of a partial PowerShell range parser.
    $checker = Join-Path $workDir 'check-requirements.cjs'
    @'
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const [root, nodeDir, mode, candidateFile] = process.argv.slice(2);
const read = file => JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
const npmDir = path.join(nodeDir, 'node_modules', 'npm');
const semver = require(path.join(npmDir, 'node_modules', 'semver'));
const npmVersion = read(path.join(npmDir, 'package.json')).version;
const pkg = read(path.join(root, 'package.json'));
const lock = read(path.join(root, 'package-lock.json'));
const statePath = path.join(root, 'node_modules', '.diffly-bootstrapper-state.json');
const sha256 = file => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
// JSON does not support comments; use a descriptive metadata object instead.
const stateDocumentation = {
  generatedBy: 'diffly_build_bootstrapper.ps1 (Diffly Build Bootstrapper)',
  purpose: 'Records a validated npm dependency installation to avoid reinstalling node_modules on every build.',
  contents: 'SHA-256 hashes of package.json and package-lock.json, Node.js and npm versions, Node ABI, platform, architecture, and installed optional packages.',
  safeToDelete: true,
  deletionEffect: 'Deleting this file does not delete installed packages. The next normal build runs npm ci to recreate node_modules and establish a new installation state. With -NoInstall, existing dependencies are validated without reinstalling or recreating this file.',
  maintenance: 'Generated automatically. Do not edit or commit this file. Use -ForceReinstall to request a clean installation.',
};
function writeDocumentedState(state) {
  const { _documentation, ...data } = state;
  const documented = { _documentation: stateDocumentation, ...data };
  const content = JSON.stringify(documented, null, 2) + '\n';
  if (fs.existsSync(statePath) && fs.readFileSync(statePath, 'utf8') === content) return;
  const temporary = `${statePath}.${crypto.randomUUID()}.tmp`;
  try {
    fs.writeFileSync(temporary, content, { flag: 'wx' });
    fs.renameSync(temporary, statePath);
  } finally {
    if (fs.existsSync(temporary)) fs.unlinkSync(temporary);
  }
}
// Only invoked after an existing installation has passed reuse validation.
// Preserve its recorded values; do not silently establish a new state.
if (mode === 'document') {
  writeDocumentedState(read(statePath));
  process.exit(0);
}
function dependencyState() {
  return {
    schema: 1,
    packageHash: sha256(path.join(root, 'package.json')),
    lockHash: sha256(path.join(root, 'package-lock.json')),
    node: process.versions.node,
    npm: npmVersion,
    abi: process.versions.modules,
    platform: process.platform,
    arch: process.arch,
    optionalPackages: presentOptional.sort(),
  };
}
function validateState() {
  if (!fs.existsSync(statePath)) throw Error('No recorded npm installation state.');
  const saved = read(statePath);
  for (const [key, value] of Object.entries(dependencyState())) {
    if (JSON.stringify(saved[key]) !== JSON.stringify(value)) throw Error(`npm installation state changed: ${key}.`);
  }
}
const validateInstalled = ['installed', 'reuse', 'record'].includes(mode);
const presentOptional = [];
if (![2, 3].includes(lock.lockfileVersion) || !lock.packages || !lock.packages['']) throw Error('Unsupported npm lockfile structure.');
if (lock.packages[''].version && lock.packages[''].version !== pkg.version) throw Error('Package and lockfile versions differ.');
function platformMatches(values, actual) {
  if (!values || !values.length) return true;
  if (values.includes('!' + actual)) return false;
  const positive = values.filter(v => !v.startsWith('!'));
  return !positive.length || positive.includes(actual);
}
function checkEngines(name, engines, nodeVersion = process.versions.node, npm = npmVersion) {
  for (const [kind, actual] of [['node', nodeVersion], ['npm', npm]]) {
    if (!engines || engines[kind] == null) continue;
    if (!semver.validRange(engines[kind]) || !semver.satisfies(actual, engines[kind]))
      throw Error(`${name}: ${kind} ${actual} does not satisfy ${engines[kind]}`);
  }
}
if (mode === 'select') {
  const candidates = read(candidateFile);
  for (const release of candidates) {
    const version = semver.valid(release.version);
    if (!version || !semver.valid(release.npm)) continue;
    try {
      checkEngines('Diffly', pkg.engines, version, release.npm);
      for (const [name, entry] of Object.entries(lock.packages)) {
        if (!platformMatches(entry.os, process.platform) || !platformMatches(entry.cpu, process.arch)) continue;
        checkEngines(name || 'lockfile root', entry.engines, version, release.npm);
      }
      console.log(release.version);
      process.exit(0);
    } catch (error) { /* Candidate does not satisfy the declared ranges. */ }
  }
  throw Error('No matching official release satisfies the declared Node.js and npm engines.');
}
if (mode === 'reuse' && !fs.existsSync(statePath)) throw Error('No recorded npm installation state.');
checkEngines('npm', read(path.join(npmDir, 'package.json')).engines);
checkEngines('Diffly', pkg.engines);
for (const [name, entry] of Object.entries(lock.packages)) {
  if (!platformMatches(entry.os, process.platform) || !platformMatches(entry.cpu, process.arch)) continue;
  checkEngines(name || 'lockfile root', entry.engines);
  if (validateInstalled && name) {
    if (!name.startsWith('node_modules/') || name.split('/').includes('..') || name.includes('\\') || entry.link)
      throw Error(`Unsupported package path in lockfile: ${name}`);
    const manifest = path.join(root, name, 'package.json');
    if (entry.optional && !fs.existsSync(manifest)) continue;
    const installed = read(manifest);
    if (entry.optional) presentOptional.push(name);
    if (installed.version !== entry.version) throw Error(`${name}: installed ${installed.version}, expected ${entry.version}`);
    // Check installed executable entry points as well as manifest versions.
    const bin = typeof installed.bin === 'string' ? [installed.bin] : Object.values(installed.bin || {});
    for (const relative of bin) {
      if (typeof relative !== 'string' || !fs.existsSync(path.resolve(path.dirname(manifest), relative)))
        throw Error(`${name}: missing executable entry point ${relative}`);
    }
  }
}
for (const name of ['electron', 'electron-vite', 'electron-builder']) {
  const entry = lock.packages['node_modules/' + name];
  if (!entry || !semver.valid(entry.version)) throw Error(`Missing locked ${name} version.`);
  console.log(`${name}: ${entry.version}`);
}
if (validateInstalled) {
  const shims = ['electron-vite', 'svelte-check', 'tsc', 'vitest'].map(name => '.bin/' + name + (process.platform === 'win32' ? '.cmd' : ''));
  for (const relative of ['electron/install.js', 'electron-vite/bin/electron-vite.js', 'electron-builder/cli.js', ...shims]) {
    const file = path.join(root, 'node_modules', relative);
    if (!fs.existsSync(file) || !fs.statSync(file).isFile()) throw Error(`Missing build tool: ${relative}`);
  }
}
if (mode === 'reuse' || (mode === 'installed' && fs.existsSync(statePath))) validateState();
if (mode === 'record') writeDocumentedState(dependencyState());
console.log(`Node.js ${process.versions.node}, npm ${npmVersion}: requirements satisfied.`);
'@ | Set-Content -LiteralPath $checker -Encoding UTF8
    # Node's CommonJS loader accepts a UTF-8 BOM.
    foreach ($name in @('NODE_OPTIONS','NODE_PATH','NODE_ENV','NPM_CONFIG_PRODUCTION','NPM_CONFIG_OMIT','NPM_CONFIG_OFFLINE','GH_TOKEN','GITHUB_TOKEN','ELECTRON_SKIP_BINARY_DOWNLOAD','ELECTRON_MIRROR','ELECTRON_BUILDER_BINARIES_MIRROR')) { [Environment]::SetEnvironmentVariable($name,$null,'Process') }
    Set-NpmTitleGuard $workDir
    $nodeHome = Find-Node
    if (-not $nodeHome) { $nodeHome = Install-Node }
    $node = Join-Path $nodeHome 'node.exe'
    $npm = Join-Path $nodeHome 'node_modules\npm\bin\npm-cli.js'
    $env:Path = "$nodeHome;$env:Path"
    $env:NPM_CONFIG_CACHE = Join-Path $BaseDir 'npm-cache'
    $env:ELECTRON_CACHE = Join-Path $BaseDir 'electron-cache'
    $env:ELECTRON_BUILDER_CACHE = Join-Path $BaseDir 'electron-builder-cache'
    $env:CSC_IDENTITY_AUTO_DISCOVERY = 'false'
    Write-Host "Node.js path: $nodeHome"
    $previousConsoleOutputEncoding = [Console]::OutputEncoding
    Push-Location -LiteralPath $RepoDir
    try {
        # Node.js and Electron Builder emit UTF-8 native output.
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $installedNow = $false
        $reuse = $false
        Step 'Checking npm dependencies'
        if ($NoInstall) {
            Run $node @($checker,$RepoDir,$nodeHome,'installed')
            Write-Host 'Reusing existing npm dependencies.'
        } else {
            if ($ForceReinstall) {
                Write-Host 'A clean npm installation was requested.'
            } else {
                try {
                    $null = Capture $node @($checker,$RepoDir,$nodeHome,'reuse')
                    $reuse = $true
                } catch {
                    Write-Host 'Existing npm installation is missing, unrecorded or no longer valid.'
                    Write-Verbose $_.Exception.Message
                }
            }
            if ($reuse) {
                Write-Host 'Reusing existing npm dependencies.'
            } else {
                Step 'Installing locked npm dependencies'
                # npm ci removes node_modules, including any previous installation state.
                Run $node @($npm,'ci','--include=dev','--engine-strict','--ignore-scripts=false','--prefer-offline','--no-audit','--no-fund')
                $installedNow = $true
            }
        }
        $electron = Join-Path $RepoDir 'node_modules\electron\dist\electron.exe'
        $builder = Join-Path $RepoDir 'node_modules\electron-builder\cli.js'
        $vite = Join-Path $RepoDir 'node_modules\electron-vite\bin\electron-vite.js'
        if (-not (Test-Path -LiteralPath $electron -PathType Leaf)) {
            if ($NoInstall) { throw 'Electron runtime is missing; -NoInstall forbids installing it.' }
            Step 'Installing the locked Electron runtime'
            Run $node @((Join-Path $RepoDir 'node_modules\electron\install.js'))
        }
        if (-not (Test-Path -LiteralPath $electron -PathType Leaf)) { throw 'Electron installation did not provide electron.exe.' }
        if ($installedNow) {
            if ((Get-FileHash -LiteralPath $lockPath -Algorithm SHA256).Hash -cne $lockHash -or (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -cne $packageHash) { throw 'Upstream npm manifests changed during dependency installation.' }
            Run $node @($checker,$RepoDir,$nodeHome,'record')
        } elseif ($reuse) {
            # Document a previously validated state without reinstalling dependencies.
            $null = Capture $node @($checker,$RepoDir,$nodeHome,'document')
        }
        Step 'Checking TypeScript and Svelte'
        if ($RunTests) { Run $node @($npm,'run','test') } else { Run $node @($npm,'run','check') }
        Step 'Compiling Diffly'
        if ($Target -eq 'PortableDebug') { Run $node @($vite,'build','--mode','debug') } else { Run $node @($npm,'run','build') }
        if (-not (Test-Path -LiteralPath (Join-Path $RepoDir $package.main) -PathType Leaf)) { throw 'Expected Electron entry point was not generated.' }
        Step 'Packaging local Windows distribution'
        Assert-SafeDirectory $stageParent
        [void][IO.Directory]::CreateDirectory($stageParent)
        $newStage = New-StagingPath $stageParent '.staging-'
        New-Item -ItemType Directory -Path $newStage -ErrorAction Stop | Out-Null
        $publishStage = $newStage
        $builderArgs = @($builder,'--win')
        switch ($Target) {
            'Portable' { $builderArgs += @('portable','--config.win.compression=store') }
            'PortableDebug' { $builderArgs += @('portable','--config.win.compression=store') }
            'Installer' { $builderArgs += 'nsis' }
            'Both' { $builderArgs += @('nsis','portable') }
            'Unpacked' { $builderArgs += 'dir' }
        }
        $builderArgs += @('--x64','--publish','never','--config.npmRebuild=false',"--config.directories.output=$publishStage")
        Run $node $builderArgs
    } finally {
        try { [Console]::OutputEncoding = $previousConsoleOutputEncoding }
        finally { Pop-Location }
    }
    if ((Get-FileHash -LiteralPath $lockPath -Algorithm SHA256).Hash -cne $lockHash -or (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -cne $packageHash) { throw 'Upstream npm manifests changed during the build; distribution not published.' }
    $artifacts = @(Get-ChildItem -LiteralPath $publishStage -File -Filter '*.exe')
    $product = $package.build.productName
    $portableExe = "$product $($package.version).exe"
    $installerExe = "$product Setup $($package.version).exe"
    if ($Target -in @('Portable','PortableDebug','Both') -and $portableExe -notin @($artifacts | ForEach-Object { $_.Name })) { throw "Missing expected portable artifact: $portableExe" }
    if ($Target -in @('Installer','Both') -and $installerExe -notin @($artifacts | ForEach-Object { $_.Name })) { throw "Missing expected installer artifact: $installerExe" }
    if ($Target -eq 'Unpacked' -and -not (Test-Path -LiteralPath (Join-Path $publishStage "win-unpacked\$product.exe") -PathType Leaf)) { throw 'Missing unpacked application executable.' }
    if ($Target -eq 'Unpacked') { $artifacts = @(Get-Item -LiteralPath (Join-Path $publishStage "win-unpacked\$product.exe")) }
    foreach ($artifact in $artifacts) {
        if ($artifact.Length -lt 2) { throw "Empty or truncated executable: $($artifact.FullName)" }
        $stream = [IO.File]::OpenRead($artifact.FullName)
        try { if ($stream.ReadByte() -ne 0x4D -or $stream.ReadByte() -ne 0x5A) { throw "Invalid executable header: $($artifact.FullName)" } } finally { $stream.Dispose() }
    }
    $commit = 'Unavailable (non-Git source)'
    if ($git -and (Test-Path -LiteralPath (Join-Path $RepoDir '.git'))) { $commit = Capture $git @('-C',$RepoDir,'rev-parse','HEAD') }
    $nodeVersion = Capture $node @('--version')
    Complete-DifflyStage $publishStage $Target
    $npmVersion = Capture $node @($npm,'--version')
    $manifest = @("Diffly: $($package.version)","Source: $RepoDir","Git commit: $commit","Target: $Target","Architecture: x64","Node.js: $nodeVersion","npm: $npmVersion","package-lock.json SHA-256: $lockHash")
    foreach ($artifact in $artifacts) { $manifest += "$($artifact.Name) SHA-256: $((Get-FileHash -LiteralPath $artifact.FullName -Algorithm SHA256).Hash)" }
    $manifest | Set-Content -LiteralPath (Join-Path $publishStage 'build-info.txt') -Encoding UTF8
    if ($checkoutOutput) {
        Publish-CheckoutFiles $publishStage $DistDir
        $final = $DistDir
    } else {
        $final = Get-BuildOutputPath $DistDir
        if (Test-Path -LiteralPath $final) { throw "Output already exists: $final" }
        [IO.Directory]::Move($publishStage,$final)
        $publishStage = ''
    }
    Step 'Build completed'
    Write-Host "Output: $final" -ForegroundColor Green
    $exitCode = 0
} catch {
    Write-BuildFailure $_
} finally {
    if ($null -ne $originalTitle) {
        try {
            if ($Host.UI.RawUI.WindowTitle -cne $originalTitle) { $Host.UI.RawUI.WindowTitle = $originalTitle }
        } catch { Write-Verbose 'Console title restoration unavailable.' }
    }
    foreach ($temporary in @($publishStage,$workDir)) { Clear-BuildTemporaryPath $temporary }
    if ($null -ne $sourceLock) { $sourceLock.Dispose() }
    if ($null -ne $cacheLock) { $cacheLock.Dispose() }
    foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name,$originalEnvironment[$name],'Process') }
    [Net.ServicePointManager]::SecurityProtocol = $originalTls
    Wait-BuildExit ($NoPause -or $cancelled)
}
exit $exitCode
