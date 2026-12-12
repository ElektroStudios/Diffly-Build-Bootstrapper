#Requires -Version 5.1
# Load definitions only. No bootstrapper entry point, network, BITS service or installation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/diffly_build_bootstrapper.ps1'
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
# Run the real path assignment in a fixture with a README and tests beside src.
$project = Split-Path -Parent $PSScriptRoot
$assignment = $ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$bootstrapRoot' -and $node.Right.Extent.Text.Contains('$PSScriptRoot')
},$true)
if ($assignment.Count -ne 1) { throw 'Expected a script-relative default' }
$fixture = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
    [void][IO.Directory]::CreateDirectory((Join-Path $fixture 'tests'))
    [IO.File]::WriteAllText((Join-Path $fixture 'README.md'),'fixture')
    foreach ($folder in @((Join-Path $fixture 'src'),(Join-Path $fixture 'download'))) {
        [void][IO.Directory]::CreateDirectory($folder)
        $probe = Join-Path $folder 'probe.ps1'
        $code = '$DistDir = ""' + "`n" + $assignment[0].Extent.Text + "`n" + '$bootstrapRoot'
        [IO.File]::WriteAllText($probe,$code)
        $expected = $folder
        if ((& $probe) -ne $expected) { throw "Incorrect standalone path for $folder" }
    }
} finally { Remove-Item -LiteralPath $fixture -Recurse -Force }
if ((Get-Content -LiteralPath (Join-Path $project '.sonarcloud.properties')) -cnotcontains 'sonar.inclusions=src/diffly_build_bootstrapper.ps1') { throw 'SonarCloud target mismatch' }
if (Test-Path -LiteralPath (Join-Path $project 'diffly_build_bootstrapper.ps1')) { throw 'Obsolete root entry point' }
Write-Host 'PASS: repository layout, standalone paths and SonarCloud scope'

foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $fn.Name -in @('New-StagingPath','Assert-WindowsFilePath')) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$parentPath = [IO.Path]::Combine([IO.Path]::GetTempPath(),'Nueva carpeta')
$first = New-StagingPath $parentPath '.stage-'
$second = New-StagingPath $parentPath '.stage-'
if ($first -eq $second -or [IO.Path]::GetDirectoryName($first) -ne $parentPath -or
    [IO.Path]::GetFileName($first) -cnotmatch '^\.stage-[A-Za-z0-9_-]{22}$') { throw 'Invalid temporary path' }
$boundary = 'C:\' + ('a' * 120) + '\' + ('b' * 123)
Assert-WindowsFilePath ($boundary + '\12345678901')
foreach ($bad in @(($boundary + '\123456789012'),($boundary + 'c\x'))) {
    try { Assert-WindowsFilePath $bad; throw 'Long path accepted' }
    catch { if ($_.Exception.Message -notmatch 'Windows path too long') { throw } }
}
