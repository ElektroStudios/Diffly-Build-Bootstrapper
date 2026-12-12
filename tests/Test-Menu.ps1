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
$script:answers = [Collections.Generic.Queue[string]]::new()
function Read-Host([string] $Prompt) { return $script:answers.Dequeue() }
foreach ($answer in @('',' ','11','x',' 1 ','','yn',' n ','Y','0')) { $script:answers.Enqueue($answer) }
if ((Read-MenuChoice 'Select' @('0','1')) -ne '1' -or
    (Read-MenuChoice 'Continue?' @('Y','N')) -ine 'N' -or
    (Read-MenuChoice 'Continue?' @('Y','N')) -ine 'Y' -or
    (Read-MenuChoice 'Select' @('0','1')) -ne '0' -or $script:answers.Count) { throw 'Invalid menu response' }
Write-Host 'PASS: explicit selection, confirmation and cancellation'
