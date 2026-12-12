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
$script:mode = 'curl'
$script:calls = ''
$script:removed = 0
function Get-DownloadCurl { if ($script:mode -like 'curl*') { return 'fixture.exe' } }
function Invoke-CurlDownload($Curl,$Uri,$Path) {
    $script:calls += 'C'
    if ($script:mode -eq 'curl-error') { throw 'Fixture curl failure' }
    [IO.File]::WriteAllText($Path,'ok')
}
function Import-Module { }
function Start-BitsTransfer($Source,$Destination,$Priority,[switch]$Asynchronous) {
    $script:calls += 'B'
    $script:target = $Destination
    [pscustomobject]@{ JobId = 'owned' }
}
function Get-BitsTransfer($JobId) {
    if ($JobId -ne 'owned') { throw 'Unexpected job' }
    [pscustomobject]@{ JobId=$JobId; JobState=$script:mode; ErrorDescription='fixture' }
}
function Complete-BitsTransfer($BitsJob) { [IO.File]::WriteAllText($script:target,'ok') }
function Remove-BitsTransfer($BitsJob) {
    if ($BitsJob.JobId -ne 'owned') { throw 'Unexpected cleanup' }
    $script:removed++
}
function Invoke-WebRequest($Uri,$OutFile) {
    if ($ProgressPreference -ne 'SilentlyContinue') { throw 'Web progress enabled' }
    $script:calls += 'W'
    [IO.File]::WriteAllText($OutFile,'ok')
}
$dir = Join-Path ([IO.Path]::GetTempPath()) ('download [test] '+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
$url = 'https://example.invalid/file'
$ProgressPreference = 'Continue'
try {
    $file = Join-Path $dir 'first.part'
    Assert-Rejected { Receive-DownloadFile 'http://example.invalid/file' $file } 'HTTPS'
    Receive-DownloadFile $url $file
    Assert-Rejected { Receive-DownloadFile $url $file } 'already exists'
    $script:mode = 'curl-error'
    Assert-Rejected { Receive-DownloadFile $url (Join-Path $dir 'failed.part') } 'Fixture curl failure'
    foreach ($script:mode in @('Transferred','Error')) {
        Receive-DownloadFile $url (Join-Path $dir "$script:mode.part")
    }
    $script:mode = 'Cancelled'
    Assert-Rejected { Receive-DownloadFile $url (Join-Path $dir 'cancel.part') } 'cancelled'
    if ($script:calls -cne 'CCBBWB' -or $script:removed -ne 2 -or $ProgressPreference -ne 'Continue') {
        throw "Unexpected transfer order, cleanup or preference change ($script:calls)"
    }
    $script:mode = 'curl'
    $script:calls = ''
    $digest = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    $BaseDir = $dir
    $workDir = $dir
    function Invoke-WebRequest { [pscustomobject]@{Content=(('0' * 64) + '  node-v1.2.3-win-x64.zip')} }
    Assert-Rejected { Get-NodeDistribution 'v1.2.3' } 'SHA-256 mismatch'
    if ($script:calls -ne 'C') { throw 'Unexpected Node.js archive request count' }
    if ([IO.Directory]::GetFiles($dir,'download-*.part').Length) { throw 'Staging file left behind' }
    Write-Host 'PASS: download selection, failure, cancellation, cleanup and local progress'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force }
