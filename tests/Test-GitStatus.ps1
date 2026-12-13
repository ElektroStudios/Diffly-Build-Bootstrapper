#Requires -Version 5.1
# Exercise the bootstrapper repository's ignore rules in an isolated Git tree.
$ErrorActionPreference = 'Stop'
$git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$root = Join-Path ([IO.Path]::GetTempPath()) ('bootstrap-git-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    & $git -C $root init -q
    if ($LASTEXITCODE) { throw 'git init failed' }
    Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) '.gitignore') -Destination $root
    $paths = @('diffly/release/app.exe', 'diffly-toolchain/tools', 'diffly-build/2026∕12∕13 00∶09∶07/build-info.txt', 'commit.txt', 'release notes.md')
    $paths += @($paths | Where-Object { $_ -match '/' } | ForEach-Object { 'src/' + $_ })
    foreach ($relative in $paths) {
        $path = Join-Path $root $relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllText($path,'fixture')
        $match = & $git -C $root check-ignore -v -- $relative
        if ($LASTEXITCODE -or $match -notmatch '^\.gitignore:') { throw "Missing repository exclusion: $relative" }
    }
    [IO.File]::WriteAllText((Join-Path $root 'src/user-edit.ps1'),'keep')
    $status = @(& $git -C $root status --porcelain --untracked-files=all)
    if ($LASTEXITCODE -or $status.Count -ne 2 -or $status -notcontains '?? src/user-edit.ps1' -or
        $status -notcontains '?? .gitignore') { throw "Unexpected Git status: $status" }
    Write-Host 'PASS: ignored local artifacts and visible user edits'
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
