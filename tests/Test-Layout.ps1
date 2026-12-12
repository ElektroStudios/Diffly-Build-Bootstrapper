#Requires -Version 5.1
# Load definitions only. No bootstrapper entry point, network, BITS service or installation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/diffly_build_bootstrapper.ps1'
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$resolver = $ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-BootstrapperRoot'
}
. ([scriptblock]::Create($resolver.Extent.Text))

# Exercise both the complete repository and a single downloaded script.
$project = Split-Path -Parent $PSScriptRoot
$entry = Join-Path $project 'src/diffly_build_bootstrapper.ps1'
if ((Get-BootstrapperRoot (Split-Path -Parent $entry)) -ne $project) { throw 'Incorrect repository root' }
$single = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
foreach ($folder in @($single,(Join-Path $single 'src'))) {
    if ((Get-BootstrapperRoot $folder) -ne $folder) { throw 'Changed standalone base directory' }
}
if ((Get-Content -LiteralPath (Join-Path $project '.sonarcloud.properties')) -cnotcontains 'sonar.inclusions=src/diffly_build_bootstrapper.ps1') { throw 'SonarCloud target mismatch' }
if (Test-Path -LiteralPath (Join-Path $project 'diffly_build_bootstrapper.ps1')) { throw 'Obsolete root entry point' }
Write-Host 'PASS: repository layout, standalone paths and SonarCloud scope'
