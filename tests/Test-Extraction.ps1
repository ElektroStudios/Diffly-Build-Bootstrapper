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
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
function New-TestZip([string] $File,[string[]] $Names) {
    $z = [IO.Compression.ZipFile]::Open($File,[IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($n in $Names) {
            $e = $z.CreateEntry($n)
            if (-not $n.EndsWith('/')) {
                $w = [IO.StreamWriter]::new($e.Open())
                try { $w.Write($n) } finally { $w.Dispose() }
            }
        }
    } finally { $z.Dispose() }
}
$script:updates = @()
function Write-Progress($Id,$Activity,$Status,$PercentComplete,[switch]$Completed) {
    if ($Id -eq 31) {
        if ($ProgressPreference -ne 'Continue') { throw 'Progress not enabled locally' }
        if ($PercentComplete -eq 100) { $script:lastStatus = $Status }
        $script:updates += $(if ($Completed) { 'closed' } else { "$PercentComplete" })
    }
}
$ProgressPreference = 'SilentlyContinue'
$root = Join-Path ([IO.Path]::GetTempPath()) ('zip test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    $valid = Join-Path $root 'input.zip'
    $stage = Join-Path $root 'stage'
    New-TestZip $valid (@('empty/','nested/one.txt','two.txt') + @(1..100 | ForEach-Object { "nested/f$_.txt" }))
    if (@(Expand-ToolZip $valid $stage).Count) { throw 'Pipeline output leaked' }
    if ($script:updates[0] -ne '0' -or $script:updates[-2] -ne '100' -or $script:updates[-1] -ne 'closed' -or
        $ProgressPreference -ne 'SilentlyContinue') { throw 'Progress handling failed' }
    if ([IO.File]::ReadAllText("$stage/nested/one.txt") -ne 'nested/one.txt' -or
        -not [IO.Directory]::Exists("$stage/empty")) { throw 'Wrong extracted content' }
    Assert-Rejected { Expand-ToolZip $valid $stage } '.'
    if (-not [IO.File]::Exists("$stage/two.txt")) { throw 'Existing staging directory changed' }
    $deepZip = Join-Path $root 'deep.zip'
    $deepStage = Join-Path $root 'short'
    $longName = ('folder/' * 36) + 'file.txt'
    New-TestZip $deepZip @('first.txt',$longName)
    Assert-Rejected { Expand-ToolZip $deepZip $deepStage } 'Windows path too long'
    $deepFinal = Join-Path $root ('a' * 110)
    $nestedZip = Join-Path $root 'nested.zip'
    New-TestZip $nestedZip @(('b' * 135) + '.txt')
    Assert-Rejected { Expand-ToolZip $nestedZip $deepStage -FinalRoot $deepFinal } 'Windows path too long'
    if (Test-Path -LiteralPath $deepStage) { throw 'Preflight wrote a partial tree' }
    $many = Join-Path $root 'counts.zip'
    New-TestZip $many @(1..1001 | ForEach-Object { "dir$_/" })
    Expand-ToolZip $many (Join-Path $root 'counts')
    $formatted = (1001).ToString('N0')
    if (-not $script:lastStatus.Contains("$formatted / $formatted entries")) { throw 'Missing regional grouping in ZIP progress' }
    $retry = Join-Path $root 'retry'
    & {
        function Expand-ZipEntries {
            [IO.File]::WriteAllText("$retry/partial",'partial')
            throw [NotSupportedException]::new('Simulated extractor incompatibility')
        }
        Expand-ToolZip $valid $retry
    }
    if ([IO.File]::Exists("$retry/partial") -or [IO.File]::ReadAllText("$retry/nested/f100.txt") -ne 'nested/f100.txt') {
        throw 'Retry failed to isolate files'
    }
    function Expand-Archive { throw 'Unexpected retry' }
    function Expand-ZipEntries { throw [OperationCanceledException]::new('Cancelled') }
    Assert-Rejected { Expand-ToolZip $valid "$root/cancel" } 'Cancelled'
    $bad = Join-Path $root 'bad.zip'
    foreach ($name in @('../outside','..\outside','C:/outside','/absolute','file:stream','CON.txt','DUP','dir./child')) {
        New-TestZip $bad @('dup',$name)
        Assert-Rejected { Expand-ToolZip $bad "$root/reject" } 'Unsafe'
        if ([IO.Directory]::Exists("$root/reject")) { throw 'Validation should precede writes' }
        [IO.File]::Delete($bad)
    }
    [IO.File]::WriteAllText($bad,'broken')
    Assert-Rejected { Expand-ToolZip $bad "$root/broken" } '.'
    Write-Host 'PASS: ZIP extraction, progress, real fallback, isolation, cancellation and unsafe inputs'
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
