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
$root = Join-Path ([IO.Path]::GetTempPath()) ('node-' + [guid]::NewGuid().ToString('N'))
$BaseDir = $root
$workDir = Join-Path $root 'stage'
try {
    foreach ($rel in @('.github/workflows','downloads','stage')) { [void][IO.Directory]::CreateDirectory((Join-Path $root $rel)) }
    foreach ($file in 'ci','release') { [IO.File]::WriteAllText("$root/.github/workflows/$file.yml",'node-version: 24') }
    if ((Read-NodeSelector $root) -ne '24') { throw 'Unexpected selector' }
    [IO.File]::WriteAllText("$root/.github/workflows/release.yml",'node-version: 25')
    Assert-Rejected { Read-NodeSelector $root } 'Conflicting'
    $zip = Join-Path $root 'downloads/node-v1.2.3-win-x64.zip'
    [IO.File]::WriteAllText($zip,'fixture')
    $digest = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    function Invoke-WebRequest { [pscustomobject]@{Content="$digest  node-v1.2.3-win-x64.zip"} }
    function Receive-DownloadFile { throw 'Unexpected download' }
    function Expand-ToolZip { throw 'Reached extraction' }
    Assert-Rejected { Get-NodeDistribution 'v1.2.3' } 'Reached extraction'
    [IO.File]::WriteAllText($zip,'corrupt')
    Assert-Rejected { Get-NodeDistribution 'v1.2.3' } 'SHA-256 mismatch'
    Write-Host 'PASS: Node.js workflow consistency and verified archive reuse'
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
