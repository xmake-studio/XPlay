<#
.SYNOPSIS
    Builds the Windows release and copies it somewhere findable.

.DESCRIPTION
    `flutter build windows` leaves its output buried in
    app\build\windows\x64\runner\Release. This builds it and copies the whole
    bundle to dist\windows, which is what you actually hand to someone or make
    a shortcut to.

    The bundle is self-contained: xplay.exe plus its DLLs and the data folder.
    Copy the whole directory, not just the exe.

.PARAMETER SkipBuild
    Copy the existing build instead of rebuilding.

.PARAMETER Version
    Version to stamp into the exe, like 0.2.0. The one in pubspec.yaml if left out.
#>
[CmdletBinding()]
param([switch] $SkipBuild, [string] $Version)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $repoRoot 'app'
$releaseDir = Join-Path $appDir 'build\windows\x64\runner\Release'
$distDir = Join-Path $repoRoot 'dist\windows'

if (-not $SkipBuild) {
    # smtc_windows is a Rust plugin, so cargo has to be reachable.
    $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
    if (Test-Path $cargoBin) { $env:PATH = "$cargoBin;$env:PATH" }

    # The browser engine's plugin shells out to nuget for the WebView2 headers.
    # winget puts it on the user PATH, but a shell opened before that install
    # still has the old one, and the failure that causes names MSBuild rather
    # than the tool that is actually missing.
    $nugetLinks = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    if ((-not (Get-Command nuget -ErrorAction SilentlyContinue)) -and
        (Test-Path (Join-Path $nugetLinks 'nuget.exe'))) {
        $env:PATH = "$nugetLinks;$env:PATH"
    }
    if (-not (Get-Command nuget -ErrorAction SilentlyContinue)) {
        throw 'nuget is missing. Install it with: winget install --id Microsoft.NuGet -e'
    }

    # A Visual Studio update can leave the CMake cache pointing at a removed
    # MSVC toolset, which makes the build fail to generate. Clear stale state so
    # the build re-detects the newest toolset (see tool\ensure-msvc.ps1).
    & (Join-Path $PSScriptRoot 'ensure-msvc.ps1') -BuildDir (Join-Path $appDir 'build\windows\x64')

    Write-Host '==> Building Windows release' -ForegroundColor Cyan
    Push-Location $appDir
    try {
        $stamp = if ($Version) { @('--build-name', $Version) } else { @() }
        & flutter build windows --release @stamp
        if ($LASTEXITCODE -ne 0) { throw 'flutter build failed' }
    }
    finally { Pop-Location }
}

if (-not (Test-Path (Join-Path $releaseDir 'xplay.exe'))) {
    throw "No build found at $releaseDir. Run without -SkipBuild."
}

Write-Host '==> Copying bundle' -ForegroundColor Cyan
if (Test-Path $distDir) { Remove-Item $distDir -Recurse -Force }
New-Item -ItemType Directory -Force $distDir | Out-Null
Copy-Item "$releaseDir\*" $distDir -Recurse -Force

# The browser extension ships beside the app; Settings - Browser extension
# installs it from there.
Copy-Item (Join-Path $repoRoot 'extension') $distDir -Recurse -Force
Remove-Item (Join-Path $distDir 'extension\smoke.mjs'), (Join-Path $distDir 'extension\README.md')

$size = (Get-ChildItem $distDir -Recurse -File | Measure-Object -Property Length -Sum).Sum
Write-Host ''
Write-Host ('Ready: {0}' -f (Join-Path $distDir 'xplay.exe')) -ForegroundColor Green
Write-Host ('Bundle size: {0:N1} MB' -f ($size / 1MB))
Write-Host ''
Write-Host 'Copy the whole dist\windows folder to move the app; the exe needs'
Write-Host 'the DLLs and data folder beside it.'
