#Requires -Version 5.1
# Load definitions only. No bootstrapper entry point, network, BITS service or installation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/diffly_build_bootstrapper.ps1'
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [System.Management.Automation.Language.FunctionDefinitionAst]) { . ([scriptblock]::Create($fn.Extent.Text)) }
}
function Assert-Rejected([scriptblock]$Action,[string]$Pattern) {
    try { & $Action } catch { if ($_.Exception.Message -match $Pattern) { return }; throw }
    throw "Expected an error matching $Pattern"
}
if ((Get-Command Ensure-Git).Definition -notmatch 'Test-ToolUnavailable') { throw 'Missing Git fallback guard' }
$dir = Join-Path ([IO.Path]::GetTempPath()) ('Git test ' + [guid]::NewGuid().ToString('N'))
$script:localGit = ''
$script:queries = 0
$script:transfers = 0
$before = $env:Path
function Find-Git { return $script:localGit }
function Capture($Exe,$Arguments) {
    if ([IO.File]::ReadAllText($Exe) -ne 'fixture' -or $Arguments[0] -ne '--version') { throw 'Unexpected probe' }
    return 'git version 2.50.0.windows.1'
}
function Invoke-RestMethod {
    $script:queries++
    return [pscustomobject]@{draft=$false;prerelease=$false;tag_name='v2.50.0.windows.1';assets=@($asset)}
}
function Receive-DownloadFile($Uri,$Path) {
    $script:transfers++
    [IO.File]::Copy($fixture,$Path)
}
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $source = Join-Path $dir 'source'
    [void][IO.Directory]::CreateDirectory((Join-Path $source 'cmd'))
    [IO.File]::WriteAllText((Join-Path $source 'cmd/git.exe'),'fixture')
    $fixture = Join-Path $dir 'official.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($source,$fixture)
    $cache = Join-Path $dir 'local kit'
    $asset = [pscustomobject]@{
        name='MinGit-2.50.0-64-bit.zip'
        browser_download_url='https://github.com/git-for-windows/git/releases/download/v2.50.0.windows.1/MinGit-2.50.0-64-bit.zip'
        digest='sha256:' + (Get-FileHash -LiteralPath $fixture -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $NoInstall = $true
    $script:localGit = Join-Path $source 'cmd/git.exe'
    if ((Ensure-Git $cache) -ne $script:localGit) { throw 'Existing Git ignored' }
    $script:localGit = ''
    Assert-Rejected { Ensure-Git $cache } 'NoInstall'
    if ($script:queries -or (Test-Path -LiteralPath $cache)) { throw 'Unexpected provisioning' }
    $NoInstall = $false
    $exe = Ensure-Git $cache
    if ($exe -ne (Join-Path $cache 'MinGit/cmd/git.exe') -or -not $env:Path.StartsWith([IO.Path]::GetDirectoryName($exe))) { throw 'Git unavailable to subprocesses' }
    $NoInstall = $true
    if ((Ensure-Git $cache) -ne $exe -or $script:queries -ne 1) { throw 'Cache reuse performed a network request' }
    $NoInstall = $false
    Remove-Item -LiteralPath (Join-Path $cache 'MinGit') -Force -Recurse
    if ((Ensure-Git $cache) -ne $exe -or $script:transfers -ne 1) { throw 'Archive downloaded again' }
    $asset.digest = 'sha256:' + ('0' * 64)
    $other = Join-Path $dir 'other'
    Assert-Rejected { Ensure-Git $other } 'SHA-256 mismatch'
    if (Test-Path -LiteralPath (Join-Path $other 'MinGit')) { throw 'Corrupt kit published' }
    $asset.digest = ''
    Assert-Rejected { Ensure-Git $other } 'invalid official'
    if ($script:transfers -ne 2) { throw 'Unverified download attempted' }
    Write-Host 'PASS: existing Git, NoInstall, portable provisioning, warm kit, ZIP reuse and SHA-256'
} finally {
    $env:Path = $before
    if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir,$true) }
}
