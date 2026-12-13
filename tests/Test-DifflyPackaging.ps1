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
$root = Join-Path ([IO.Path]::GetTempPath()) ('Diffly (1) [test] ' + [guid]::NewGuid().ToString('N'))
$previous = $env:NODE_OPTIONS
try {
    [void][IO.Directory]::CreateDirectory($root)
    foreach ($target in 'Portable','Installer','Both','PortableDebug','Unpacked') {
        $stage = New-StagingPath $root '.staging-'
        $directory = Join-Path $stage 'win-unpacked'
        [void][IO.Directory]::CreateDirectory($directory)
        [IO.File]::WriteAllText((Join-Path $directory 'Diffly.exe'),'MZ')
        $files = @('builder-debug.yml')
        if ($target -in 'Installer','Both') { $files += @('Diffly Setup.exe','Diffly Setup.exe.blockmap','latest.yml') }
        if ($target -in 'Portable','PortableDebug','Both') { $files += 'Diffly.exe' }
        foreach ($file in $files) { [IO.File]::WriteAllText((Join-Path $stage $file),'fixture') }
        Complete-DifflyStage $stage $target
        if ([IO.File]::Exists((Join-Path $directory 'Diffly.exe')) -ne ($target -eq 'Unpacked')) { throw "Wrong output for $target" }
        if ($target -ne 'Unpacked' -and [IO.Directory]::Exists($directory)) { throw "Intermediate published for $target" }
        foreach ($file in $files) { if (-not [IO.File]::Exists((Join-Path $stage $file))) { throw "Missing $file" } }
    }
    try { Complete-DifflyStage $root Installer; throw 'Unsafe cleanup allowed' }
    catch { if ($_.Exception.Message -notlike '*private build stage*') { throw } }
    Write-Output 'PASS: all five targets and publication boundary'
    $node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($node) {
        Set-NpmTitleGuard $root
        $probe = Join-Path $root 'npm-cli.js'
        $parent = Join-Path $root 'build.cjs'
        [IO.File]::WriteAllText($probe,@'
const assert = require('node:assert');
assert.equal(typeof Object.getOwnPropertyDescriptor(process, 'title').set, 'function');
process.title = 'npm list';
assert.equal(process.title, 'npm list');
'@)
        [IO.File]::WriteAllText($parent,@'
const assert = require('node:assert');
assert.equal(Object.getOwnPropertyDescriptor(process, 'title').set, undefined);
require('node:child_process').execFileSync(process.execPath, [process.argv[2]]);
'@)
        Run $node.Source @($probe)
        Run $node.Source @($parent,$probe)
        Write-Output 'PASS: direct npm and nested npm, unrelated Node entry unaffected'
    } else { Write-Output 'SKIP: Node.js unavailable' }
} finally {
    [Environment]::SetEnvironmentVariable('NODE_OPTIONS',$previous,'Process')
    Remove-OwnedTree $root
}
