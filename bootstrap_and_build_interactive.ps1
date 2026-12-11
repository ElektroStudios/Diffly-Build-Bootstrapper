<#PSScriptInfo
.VERSION 1.0
#>

# Copyright 2026 ElektroStudios

# SPDX-License-Identifier: MIT

#Requires -Version 5.1

<#
.SYNOPSIS
    Acquires, builds and packages Diffly for x64 Windows.
.DESCRIPTION
    Uses the official svenbuild/diffly main branch or an explicitly selected checkout.
    Resolves Node.js requirements from upstream workflows and npm manifests.
    Packages locally without publishing or deleting previous distributions.
.PARAMETER RepoDir
    Existing Diffly checkout to build as-is.
.PARAMETER DistDir
    Parent directory for timestamped distributions.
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
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$PSNativeCommandUseErrorActionPreference = $false
$sourceUrl = 'https://github.com/svenbuild/diffly.git'
$originalTls = [Net.ServicePointManager]::SecurityProtocol
$environmentNames = @('Path','NODE_OPTIONS','NODE_PATH','NODE_ENV','NPM_CONFIG_CACHE','NPM_CONFIG_PRODUCTION','NPM_CONFIG_OMIT','NPM_CONFIG_OFFLINE','ELECTRON_CACHE','ELECTRON_BUILDER_CACHE','CSC_IDENTITY_AUTO_DISCOVERY','GH_TOKEN','GITHUB_TOKEN','ELECTRON_SKIP_BINARY_DOWNLOAD','ELECTRON_MIRROR','ELECTRON_BUILDER_BINARIES_MIRROR')
$originalEnvironment = @{}
foreach ($name in $environmentNames) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
$workDir = ''
$cloneStage = ''
$publishStage = ''
$cacheLock = $null
$sourceLock = $null
$exitCode = 1
$cancelled = $false

function Step([string] $Message) {
    Write-Host "`n=== $Message ===" -ForegroundColor Cyan
}

# Native stdout is displayed rather than leaked into a function's return value.
function Run([string] $Exe, [string[]] $Arguments) {
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Executable not found: $Exe" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Exe @Arguments | Out-Host
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Command failed ($code): $Exe $($Arguments -join ' ')" }
}
function Capture([string] $Exe, [string[]] $Arguments) {
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Executable not found: $Exe" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $Exe @Arguments 2>$null)
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Command failed ($code): $Exe $($Arguments -join ' ')" }
    return ($output -join "`n").Trim()
}
function Find-Exe([string] $Name) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) { return $cmd.Source }
    return ''
}
function Refresh-Path {
    $parts = @($env:Path, [Environment]::GetEnvironmentVariable('Path','Machine'), [Environment]::GetEnvironmentVariable('Path','User'))
    $env:Path = (($parts -join ';') -split ';' | Where-Object { $_ } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } | Select-Object -Unique) -join ';'
}
function Find-WorkingWinGet {
    $candidates = @(Get-Command 'winget.exe' -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    $candidates += (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe')
    foreach ($exe in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        try {
            if ((Capture $exe @('--version')) -match '(?m)^v?\d+\.\d+') { return $exe }
        } catch { Write-Verbose $_.Exception.Message }
    }
    return ''
}
function Register-AppInstaller {
    $cmd = Get-Command Add-AppxPackage -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Parameters.ContainsKey('RegisterByFamilyName')) {
        try {
            Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop | Out-Null
        } catch { Write-Verbose $_.Exception.Message }
    }
}
function Ensure-WinGet {
    Refresh-Path
    $exe = Find-WorkingWinGet
    if ($exe) { return $exe }
    if ($NoInstall) { throw 'WinGet is unavailable; installation is disabled by -NoInstall.' }
    if ([Environment]::OSVersion.Version.Build -lt 17763) { throw 'WinGet requires a supported Windows release (Windows 10 1809 or later).' }
    Step 'Checking App Installer registration'
    Register-AppInstaller
    Refresh-Path
    $exe = Find-WorkingWinGet
    if ($exe) { return $exe }
    Step 'Bootstrapping WinGet using Microsoft.WinGet.Client'
    $module = Get-Module -ListAvailable -Name Microsoft.WinGet.Client | Sort-Object Version -Descending | Select-Object -First 1
    if ($null -eq $module) {
        $gallery = Get-PSRepository -Name PSGallery -ErrorAction Stop
        if ($gallery.SourceLocation.TrimEnd('/') -notin @('https://www.powershellgallery.com/api/v2','https://powershellgallery.com/api/v2')) {
            throw 'PSGallery does not point to the official PowerShell Gallery.'
        }
        $provider = Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' } | Select-Object -First 1
        if ($null -eq $provider) { Install-PackageProvider -Name NuGet -MinimumVersion '2.8.5.201' -Scope CurrentUser -Force | Out-Null }
        Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope CurrentUser -Force -Confirm:$false
        $module = Get-Module -ListAvailable -Name Microsoft.WinGet.Client | Sort-Object Version -Descending | Select-Object -First 1
    }
    if ($null -eq $module) { throw 'Microsoft.WinGet.Client could not be located.' }
    Import-Module $module.Path -ErrorAction Stop
    $repair = Get-Command 'Microsoft.WinGet.Client\Repair-WinGetPackageManager' -ErrorAction Stop
    if (-not $repair.Parameters.ContainsKey('Latest')) { throw 'Microsoft.WinGet.Client does not support -Latest; update the module and retry.' }
    & $repair -Latest -ErrorAction Stop | Out-Host
    Refresh-Path
    $exe = Find-WorkingWinGet
    if (-not $exe) { Register-AppInstaller; Refresh-Path; $exe = Find-WorkingWinGet }
    if (-not $exe) { throw 'WinGet is still unavailable. Check App Installer, AppX deployment, network and Windows policies.' }
    return $exe
}
function Install-WinGetPackage([string] $Id) {
    if ($NoInstall) { throw "Missing prerequisite: $Id. Installation disabled by -NoInstall." }
    $exe = Ensure-WinGet
    Step "Installing $Id"
    $arguments = @('install','--id',$Id,'--exact','--source','winget','--architecture','x64','--silent','--disable-interactivity','--accept-package-agreements','--accept-source-agreements','--no-upgrade')
    $process = Start-Process -FilePath $exe -ArgumentList $arguments -NoNewWindow -Wait -PassThru
    if ($process.ExitCode -notin @(0,-1978335135)) { throw "WinGet failed for $Id ($($process.ExitCode))." }
    Refresh-Path
}
function Find-Git {
    foreach ($candidate in @((Find-Exe 'git.exe'), (Join-Path $env:ProgramFiles 'Git\cmd\git.exe'), (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'))) {
        if ($candidate) {
            try { if ((Capture $candidate @('--version')) -match '^git version ') { return $candidate } }
            catch { Write-Verbose $_.Exception.Message }
        }
    }
    return ''
}
function Ensure-Git {
    Refresh-Path
    $exe = Find-Git
    if (-not $exe) { Install-WinGetPackage 'Git.Git'; $exe = Find-Git }
    if (-not $exe) { throw 'Git was not found or cannot run after provisioning.' }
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
function Get-NodeDistribution([string] $Version) {
    $folder = "node-$Version-win-x64"
    $archive = "$folder.zip"
    $destination = Join-Path $BaseDir $folder
    if (Test-Path -LiteralPath $destination) { throw "Existing Node.js cache is incompatible or incomplete: $destination. Move it aside and retry." }
    $url = "https://nodejs.org/dist/$Version"
    $sums = (Invoke-WebRequest -Uri "$url/SHASUMS256.txt" -UseBasicParsing).Content
    $hashMatches = [regex]::Matches($sums,('(?m)^([a-fA-F0-9]{64})\s+\*?'+[regex]::Escape($archive)+'\s*$'))
    if ($hashMatches.Count -ne 1) { throw "No unique published SHA-256 for $archive" }
    $expectedHash = $hashMatches[0].Groups[1].Value
    $archivePath = Join-Path $workDir $archive
    Write-Host "Downloading $archive"
    Invoke-WebRequest -Uri "$url/$archive" -OutFile $archivePath -UseBasicParsing
    if ((Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash -ine $expectedHash) { throw "SHA-256 mismatch: $archive" }
    Write-Host 'SHA-256 verified.' -ForegroundColor Green
    Expand-Archive -LiteralPath $archivePath -DestinationPath $workDir
    $extracted = Join-Path $workDir $folder
    if ((Capture (Join-Path $extracted 'node.exe') @('--version')) -cne $Version) { throw 'Extracted Node.js version differs from the selected release.' }
    return $extracted
}
function Install-Node {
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
    Write-Host "`nSelect build target:" -ForegroundColor Cyan
    Write-Host '  [1] Portable'
    Write-Host '  [2] Installer'
    Write-Host '  [3] Portable + Installer'
    Write-Host '  [4] Portable (Debug)'
    Write-Host '  [5] Unpacked application'
    Write-Host "`n  [0] Exit"
    do { $choice = Read-Host 'Select an option [0-5]' } while ($choice -notmatch '^[0-5]$')
    return @('Exit','Portable','Installer','Both','PortableDebug','Unpacked')[[int]$choice]
}
function Confirm-Build {
    if ($AssumeYes) { return $true }
    do { $answer = Read-Host 'Continue? [Y/N]' } while ($answer -notmatch '^[YN]$')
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
    if (-not $Target) { $Target = Select-Target }
    if ($Target -eq 'Exit') { $cancelled = $true; exit 0 }
    $standalone = $false
    if ($RepoDir) { $RepoDir = Get-FullPath $RepoDir }
    elseif (Test-Source $PSScriptRoot) { $RepoDir = $PSScriptRoot }
    else {
        if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'package.json')) { throw 'Incomplete source beside script. Specify -RepoDir or move the script outside the checkout.' }
        $RepoDir = Join-Path $PSScriptRoot 'diffly'
        $standalone = $true
    }
    $RepoDir = Get-FullPath $RepoDir
    if (-not $standalone -and $UpdateSource) { throw '-UpdateSource is available only in standalone mode.' }
    if (-not $DistDir) { $DistDir = Join-Path (Split-Path -Parent $RepoDir) 'diffly-build' }
    if (-not $BaseDir) { $BaseDir = Join-Path (Split-Path -Parent $RepoDir) 'diffly-toolchain' }
    $DistDir = Get-FullPath $DistDir
    $BaseDir = Get-FullPath $BaseDir
    if ($NodeDir) { $NodeDir = Get-FullPath $NodeDir }
    if ((Test-Within $RepoDir $DistDir) -or (Test-Within $DistDir $RepoDir) -or
        (Test-Within $RepoDir $BaseDir) -or (Test-Within $BaseDir $RepoDir) -or
        (Test-Within $DistDir $BaseDir) -or (Test-Within $BaseDir $DistDir)) {
        throw 'Source, output and cache directories must be separate, non-nested paths.'
    }
    foreach ($path in @($RepoDir,$DistDir,$BaseDir)) { Assert-SafeDirectory $path }
    $mode = if ($standalone) { 'Standalone' } else { 'Existing checkout' }
    Step 'Diffly - Build configuration'
    Write-Host "Source      : $RepoDir"
    Write-Host "Source mode : $mode"
    Write-Host "Toolchain   : $BaseDir"
    Write-Host "Output      : $DistDir"
    Write-Host "Target      : $Target (x64)"
    Write-Host "Update      : $([bool]$UpdateSource)"
    Write-Host "Install     : $(-not $NoInstall)"
    if ($ForceReinstall) { Write-Host 'Reinstall   : True' }
    Write-Host "Tests       : $([bool]$RunTests)"
    if (-not (Confirm-Build)) { $cancelled = $true; exit 0 }
    [IO.Directory]::CreateDirectory($BaseDir) | Out-Null
    [IO.Directory]::CreateDirectory($DistDir) | Out-Null
    $cacheLock = [IO.File]::Open((Join-Path $BaseDir '.bootstrapper.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $workDir = Join-Path $BaseDir ('_build_'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $workDir | Out-Null
    # Lock by canonical source path, independent of the selected cache directory.
    $lockDir = Join-Path $env:LOCALAPPDATA 'Diffly-Build-Bootstrapper\locks'
    [IO.Directory]::CreateDirectory($lockDir) | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $sourceKey = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($RepoDir.TrimEnd('\').ToUpperInvariant()))).Replace('-','') } finally { $sha.Dispose() }
    $sourceLock = [IO.File]::Open((Join-Path $lockDir "$sourceKey.lock"),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $git = ''
    if ($standalone) {
        $git = Ensure-Git
        if (-not (Test-Path -LiteralPath $RepoDir)) {
            Step 'Cloning official Diffly main branch'
            $cloneStage = Join-Path (Split-Path -Parent $RepoDir) ('.diffly-clone-'+[guid]::NewGuid().ToString('N'))
            Run $git @('clone','--branch','main','--recurse-submodules','--',$sourceUrl,$cloneStage)
            Assert-Standalone $git $cloneStage
            Move-Item -LiteralPath $cloneStage -Destination $RepoDir
            $cloneStage = ''
        } else {
            Assert-Standalone $git $RepoDir
            if ($UpdateSource) {
                Step 'Updating the official checkout'
                if (Capture $git @('-C',$RepoDir,'status','--porcelain','--untracked-files=normal')) { throw 'Cannot update a dirty checkout. No changes were discarded.' }
                Run $git @('-C',$RepoDir,'fetch','--tags','origin','main')
                Run $git @('-C',$RepoDir,'merge-base','--is-ancestor','HEAD','FETCH_HEAD')
                Run $git @('-C',$RepoDir,'merge','--ff-only','FETCH_HEAD')
                Run $git @('-C',$RepoDir,'submodule','update','--init','--recursive')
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
  generatedBy: 'bootstrap_and_build_interactive.ps1 (Diffly Build Bootstrapper)',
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
        $publishStage = Join-Path $DistDir ('_package_'+[guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $publishStage | Out-Null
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
    $npmVersion = Capture $node @($npm,'--version')
    $manifest = @("Diffly: $($package.version)","Source: $RepoDir","Git commit: $commit","Target: $Target","Architecture: x64","Node.js: $nodeVersion","npm: $npmVersion","package-lock.json SHA-256: $lockHash")
    foreach ($artifact in $artifacts) { $manifest += "$($artifact.Name) SHA-256: $((Get-FileHash -LiteralPath $artifact.FullName -Algorithm SHA256).Hash)" }
    $manifest | Set-Content -LiteralPath (Join-Path $publishStage 'build-info.txt') -Encoding UTF8
    $final = Join-Path $DistDir ("$($package.version)-$Target-"+(Get-Date -Format 'yyyy-MM-dd_HH-mm-ss-fff'))
    if (Test-Path -LiteralPath $final) { throw "Output already exists: $final" }
    Move-Item -LiteralPath $publishStage -Destination $final
    $publishStage = ''
    Step 'Build completed'
    Write-Host "Output: $final" -ForegroundColor Green
    $exitCode = 0
} catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    foreach ($temporary in @($cloneStage,$publishStage,$workDir)) {
        if ($temporary -and (Test-Path -LiteralPath $temporary)) {
            try { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Stop } catch { Write-Warning "Could not remove temporary directory: $temporary" }
        }
    }
    if ($null -ne $sourceLock) { $sourceLock.Dispose() }
    if ($null -ne $cacheLock) { $cacheLock.Dispose() }
    foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name,$originalEnvironment[$name],'Process') }
    [Net.ServicePointManager]::SecurityProtocol = $originalTls
    if (-not $NoPause -and -not $cancelled -and -not [Console]::IsInputRedirected) { $null = Read-Host 'Press Enter to exit' }
}
exit $exitCode
