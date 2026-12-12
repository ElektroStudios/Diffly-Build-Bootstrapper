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
$NoInstall = $false
$script:trace = ''
$script:status = 28
function Get-DownloadCurl { 'curl' }
function Invoke-CurlDownload($Curl,$Uri,$Path) {
    $script:trace += 'C'
    [IO.File]::WriteAllText($Path,'partial')
    throw "curl.exe download failed (exit $script:status)."
}
function Start-BitsTransfer { throw 'Unexpected real transfer' }
function Invoke-BitsDownload($Uri,$Path) {
    $script:trace += 'B'
    if (Test-Path -LiteralPath $Path) { $script:trace += '!' }
    throw 'Service unavailable'
}
function Invoke-WebRequest($OutFile) {
    $script:trace += 'W'
    [IO.File]::WriteAllText($OutFile,'done')
}
$targetPath = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
    Receive-DownloadFile 'https://example.invalid/file' $targetPath
    if ($script:trace -ne 'CBW') { throw "Transport order: $script:trace" }
    foreach ($status in @(60,42,23)) {
        [IO.File]::Delete($targetPath)
        $script:trace = ''
        Assert-Rejected { Receive-DownloadFile 'https://example.invalid/file' $targetPath } 'curl.exe download failed'
        if ($script:trace -ne 'C') { throw 'Retried cancellation, TLS or local write error.' }
    }
} finally { [IO.File]::Delete($targetPath) }
$script:trace = ''
function Install-WinGetClient { throw "Unexpected repair" }
function Refresh-Path {}
function Refresh-FallbackPath {}
function Step {}
function Write-Stage {}
function Find-WorkingWinGet {
    if ($script:trace -eq 'R') { return 'registered' }
}
function Register-ExistingAppInstaller { $script:trace += 'R' }
$NoInstall = $true
Assert-Rejected { Ensure-WinGet } 'NoInstall'
if ($script:trace) { throw 'WinGet registration disabled.' }
$NoInstall = $false
if ((Ensure-WinGet) -ne 'registered' -or $script:trace -ne 'R') { throw 'Registration was not retried.' }
function Register-ExistingAppInstaller { $script:trace += '!' }
if ((Ensure-WinGet) -ne 'registered' -or $script:trace -ne 'R') { throw 'Working client ignored.' }
Write-Host 'PASS: transfer order, fatal errors, WinGet reuse and registration'
$script:trace = ''
$script:failure = [TimeoutException]::new('timeout')
function Find-Git { if ($script:trace -eq 'Git.Git') { return $targetPath } }
function Get-PortableTool { throw $script:failure }
function Install-FallbackPackage($Id) { $script:trace += $Id }
$old = $env:PATH
try {
    $NoInstall = $true
    Assert-Rejected { Ensure-Git 'unused' } 'timeout'
    $NoInstall = $false
    foreach ($failure in @([OperationCanceledException]::new('cancel'),[IO.IOException]::new('disk'),[Exception]::new('checksum'))) {
        Assert-Rejected { Ensure-Git 'unused' } 'cancel|disk|checksum'
    }
    if ($script:trace) { throw 'Unexpected installation' }
    $script:failure = [Net.WebException]::new('offline',[Net.WebExceptionStatus]::ConnectFailure)
    if ((Ensure-Git 'unused') -ne $targetPath -or $script:trace -ne 'Git.Git') { throw 'Missing Git fallback' }
} finally { $env:PATH = $old }
Write-Host 'PASS: Git fallback, cancellation, integrity and NoInstall'

$script:trace = ''
function Find-WorkingWinGet {
    $script:trace += 'P'
    if ($script:trace -eq 'PRPIP') { return 'repaired' }
}
function Register-ExistingAppInstaller { $script:trace += 'R' }
function Install-WinGetClient { $script:trace += 'I' }
if ((Ensure-WinGet) -ne 'repaired' -or $script:trace -ne 'PRPIP') { throw 'WinGet setup order or verification failed.' }
function Find-WorkingWinGet { return $null }
Assert-Rejected { Ensure-WinGet } 'still unavailable'
Write-Host 'PASS: missing WinGet repair and mandatory verification'
