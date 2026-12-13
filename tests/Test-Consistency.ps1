#Requires -Version 5.1
param([switch] $CompareSiblings)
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
$root = Join-Path ([IO.Path]::GetTempPath()) ('build (1)-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$previousCulture = [Threading.Thread]::CurrentThread.CurrentCulture
try {
    $time = [datetime]::new(2026,12,13,0,9,7,564)
    foreach ($locale in @('es-ES','en-US','ar-SA')) {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($locale)
        $first = Get-BuildOutputPath $root $time
        if ([IO.Path]::GetFileName($first) -cne '2026∕12∕13 00∶09∶07') { throw "Invalid timestamp for $locale" }
    }
    [void][IO.Directory]::CreateDirectory($first)
    [IO.File]::WriteAllText("$first (2)",'keep')
    if ((Get-BuildOutputPath $root $time) -cne "$first (3)") { throw 'Duplicate timestamp not handled' }
    if ([IO.File]::ReadAllText("$first (2)") -cne 'keep') { throw 'Collision overwrote an existing file' }
} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture = $previousCulture
    [IO.Directory]::Delete($root,$true)
}
$script:responses = [Collections.Generic.Queue[string]]::new()
foreach ($value in @('',' ','3','1','0')) { $script:responses.Enqueue($value) }
$script:screen = [Collections.Generic.List[string]]::new()
function Read-Host($Prompt) {
    if ($Prompt -ne 'Select an option [0-2]') { throw "Bad prompt: $Prompt" }
    return $script:responses.Dequeue()
}
function Write-Host($Text,$ForegroundColor) { $script:screen.Add([string]$Text) }
foreach ($expected in @('1','0')) {
    if ((Read-BuildSelection @('One','Two')) -cne $expected -or $script:screen[-1] -ne '') { throw 'Menu selection or spacing' }
    if ($script:screen -notcontains "`n  [0] Exit`n") { throw 'Missing exit option' }
}
if ($script:responses.Count) { throw 'Unexpected menu default' }
Write-Output 'PASS: invariant local output names, collisions and explicit menu choices'

$hostGit = $path -notlike '*avidemux-build-bootstrapper.ps1'
$code = $ast.Extent.Text
if ($code -notmatch "New-StagingPath [^\r\n]+ '\.staging-'" -or $code -match "'(_package_|_build_|\.stage-|\.export-|\.bootstrap\.lock)'") {
    throw 'Unexpected temporary naming convention'
}
if ($hostGit -and ($code -notmatch '\$sourceLock = Get-SourceLock ' -or $code -notmatch '\$cacheLock = Acquire-Lock ' -or
    $code -notmatch '(?m)^ +New-StandaloneCheckout ' -or $code -notmatch '(?m)^ +Update-StandaloneCheckout ')) {
    throw 'Missing checkout or lock call'
}
$base = Join-Path ([IO.Path]::GetTempPath()) ('build [a] (2)-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($base)
try {
    $partial = New-DownloadStagingPath (Join-Path $base 'archive.zip')
    if ([IO.Path]::GetDirectoryName($partial) -cne $base -or [IO.Path]::GetFileName($partial) -cnotmatch '^\.dl-[a-f0-9]{12}\.part$') { throw 'Unsafe download path' }
    [IO.File]::WriteAllText($partial,'fixture')
    Clear-BuildTemporaryPath $partial
    if ([IO.File]::Exists($partial)) { throw 'Partial survived cleanup' }
    if ($hostGit) {
        $previousLocal = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $base
        try {
            $checkout = Join-Path $base 'source'
            $handle = Get-SourceLock $checkout 'fixture'
            try {
                $busy = $false
                try { (Get-SourceLock $checkout.ToUpperInvariant() 'fixture').Dispose() }
                catch { if ($_.Exception.Message -notlike '*exclusive lock*') { throw }; $busy = $true }
                if (-not $busy) { throw 'Concurrent access allowed' }
            } finally { $handle.Dispose() }
            (Get-SourceLock $checkout 'fixture').Dispose()
        } finally { $env:LOCALAPPDATA = $previousLocal }
        function Run($Exe,$Arguments) {
            if ($Arguments[0] -ne 'clone' -or $Arguments[-1] -notlike '*.clone-*') { throw 'Unexpected git operation' }
            [IO.File]::WriteAllText((Join-Path $Arguments[-1] 'file'),'fixture')
        }
        try {
            New-StandaloneCheckout git $checkout fixture main { throw 'Rejected checkout' }
            throw 'Invalid checkout accepted'
        } catch { if ($_.Exception.Message -ne 'Rejected checkout') { throw } }
        if ([IO.Directory]::Exists($checkout) -or [IO.Directory]::GetDirectories($base,'.clone-*').Length) { throw 'Failed clone left files behind' }
        New-StandaloneCheckout git $checkout fixture main { param($g,$folder)
            if (-not [IO.File]::Exists((Join-Path $folder 'file'))) { throw 'Validation ran too early' }
        }
        if (-not [IO.File]::Exists((Join-Path $checkout 'file'))) { throw 'Checkout was not published' }
        function Capture { ' M file' }
        try { Update-StandaloneCheckout git $checkout main; throw 'Dirty checkout accepted' }
        catch { if ($_.Exception.Message -notlike '*local changes*') { throw } }
    }
} finally { Remove-OwnedTree $base }
Write-Output 'PASS: temporary paths and applicable checkout safeguards'

if ($CompareSiblings) {
    $shared = @('Assert-WindowsFilePath','Get-CompactCacheFile','New-StagingPath','New-DownloadStagingPath',
        'Remove-OwnedTree','Clear-BuildTemporaryPath','Get-BuildOutputPath','Wait-BuildExit','Read-BuildSelection',
        'Read-MenuChoice','Quote-NativeArgument','Refresh-FallbackPath','Find-WorkingWinGet','Register-ExistingAppInstaller','Step','Install-WinGetClient','Ensure-WinGet','Join-NativeArguments','Write-BuildFailure')
    $windows = @('Acquire-Lock','Get-SourceLock','Update-StandaloneCheckout','New-StandaloneCheckout',
        'Run','Capture','Assert-PortableDirectory','Test-PortableTool','Install-FallbackPackage','Test-ToolUnavailable',
        'Stop-MissingAsset','Get-PortableTool','Find-Git','Ensure-Git','Expand-ZipEntries')
    $parent = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $reference = @{}
    foreach ($name in @('Avidemux','Diffly','Nyrna','OpenHashTab','Picocrypt-NG','SMPlayer')) {
        $dir = Join-Path $parent "$name-Build-Bootstrapper/src"
        if ($name -eq 'Avidemux') { $dir = Join-Path $dir 'Windows' }
        $files = @(Get-ChildItem -LiteralPath $dir -Filter $(if ($name -eq 'Avidemux') {'avidemux-build-bootstrapper.ps1'} else {'*_build_bootstrapper.ps1'}) -File)
        if ($files.Count -ne 1) { throw "Expected one bootstrapper in $dir" }
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($files[0].FullName,[ref]$null,[ref]$errors)
        if ($errors.Count) { throw ($errors | Out-String) }
        $required = $shared
        if ($name -ne 'Avidemux') { $required = $shared + $windows }
        $definitions = @{}
        foreach ($node in $tree.EndBlock.Statements) {
            if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $required) {
                if ($definitions.ContainsKey($node.Name)) { throw "Duplicate function in $name - $($node.Name)" }
                $definitions[$node.Name] = $node.Extent.Text.Replace("`r`n","`n")
            }
        }
        foreach ($key in $required) {
            if (-not $definitions.ContainsKey($key)) { throw "Missing $key in $name" }
            if (-not $reference.ContainsKey($key)) { $reference[$key] = $definitions[$key] }
            if ($reference[$key] -cne $definitions[$key]) { throw "Function differs in $name - $key" }
        }
    }
    Write-Output "PASS: $($shared.Count) shared helpers across six scripts and $($windows.Count) across five Windows toolchains"
}
