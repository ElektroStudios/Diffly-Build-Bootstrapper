#Requires -Version 5.1
# Load definitions only. No bootstrapper entry point, network, BITS service or installation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'diffly_build_bootstrapper.ps1'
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
$root = Join-Path ([IO.Path]::GetTempPath()) ('publish-' + [guid]::NewGuid().ToString('N'))
$dest = Join-Path $root 'output'
$stage = Join-Path $dest '.stage'
try {
    $checkout = Join-Path $root 'checkout'
    [void][IO.Directory]::CreateDirectory($checkout)
    $json = Join-Path $checkout 'package.json'
    [IO.File]::WriteAllText($json,'{"build":{"directories":{"output":"release"}}}')
    $local = Resolve-BuildOutput $checkout $root $false ''
    if (-not $local.InCheckout -or $local.Path -ne (Join-Path $checkout 'release')) { throw 'Wrong checkout output' }
    [IO.File]::WriteAllText($json,'{"build":{"directories":{"output":"../other"}}}')
    Assert-Rejected { Resolve-BuildOutput $checkout $root $false '' } 'Unrecognized'
    $managed = Resolve-BuildOutput $checkout $root $true ''
    if ($managed.InCheckout -or $managed.Path -ne (Join-Path $root 'diffly-build')) { throw 'Wrong standalone output' }
    foreach ($mode in @($true,$false)) {
        $custom = Resolve-BuildOutput $checkout $root $mode $dest
        if ($custom.InCheckout -or $custom.Path -ne $dest) { throw 'Ignored -DistDir' }
    }
    [void][IO.Directory]::CreateDirectory($stage)
    [IO.File]::WriteAllText((Join-Path $dest 'keep.txt'),'keep')
    [IO.File]::WriteAllText((Join-Path $dest 'app.exe'),'old')
    [IO.File]::WriteAllText((Join-Path $stage 'app.exe'),'new')
    Publish-CheckoutFiles $stage $dest
    $prior = @(Get-ChildItem -LiteralPath $dest -Force -Directory -Filter '.previous-*')
    if ($prior.Count -ne 1 -or [IO.File]::ReadAllText((Join-Path $prior[0].FullName 'app.exe')) -ne 'old' -or
        [IO.File]::ReadAllText((Join-Path $dest 'app.exe')) -ne 'new' -or
        [IO.File]::ReadAllText((Join-Path $dest 'keep.txt')) -ne 'keep') { throw 'Publication lost files' }
    [IO.File]::WriteAllText((Join-Path $stage 'app.exe'),'next')
    [void][IO.Directory]::CreateDirectory((Join-Path $stage 'keep.txt'))
    Assert-Rejected { Publish-CheckoutFiles $stage $dest } 'Incompatible output'
    if ([IO.File]::ReadAllText((Join-Path $dest 'app.exe')) -ne 'new') { throw 'Rollback failed' }
    Write-Host 'PASS: checkout publication, collisions and rollback'
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
