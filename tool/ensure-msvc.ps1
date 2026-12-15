<#
.SYNOPSIS
    Keeps the Windows build on the newest installed MSVC toolset.

.DESCRIPTION
    Visual Studio updates replace the MSVC toolset (for example 14.51 -> 14.52)
    and remove the previous one. A build directory that CMake already configured
    keeps pointing at the old compiler, so `flutter build windows` then fails
    during generation with:

        CMAKE_CXX_COMPILER: ...cl.exe is not a full path to an existing
        compiler tool.

    This script finds the newest MSVC toolset that is actually installed and
    working, and if the CMake cache in the build directory was produced with an
    older or removed toolset, it deletes just the stale configure state
    (CMakeCache.txt and CMakeFiles). The next configure re-detects the newest
    MSVC on its own. Everything else in the build directory - the downloaded
    libmpv archives and the Rust/cargo artifacts - is left alone, so nothing has
    to be re-downloaded.

    It never fails the build: when MSVC cannot be detected, or anything else
    goes wrong, it leaves the cache untouched and reports that it skipped.

.PARAMETER BuildDir
    The CMake build directory to inspect. Defaults to app\build\windows\x64.
#>
[CmdletBinding()]
param(
    [string] $BuildDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'app\build\windows\x64')
)

$ErrorActionPreference = 'Stop'

function Get-LatestMsvcToolset {
    # Locate the Visual Studio install; vswhere knows instances on any drive.
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vsPath = $null
    if (Test-Path $vswhere) {
        $vsPath = & $vswhere -latest -property installationPath 2>$null | Select-Object -First 1
    }
    if (-not $vsPath -or -not (Test-Path $vsPath)) { return $null }

    $msvcRoot = Join-Path $vsPath 'VC\Tools\MSVC'
    if (-not (Test-Path $msvcRoot)) { return $null }

    # Highest versioned folder that still ships a working cl.exe.
    $best = $null
    foreach ($dir in Get-ChildItem $msvcRoot -Directory) {
        $cl = Join-Path $dir.FullName 'bin\Hostx64\x64\cl.exe'
        if (-not (Test-Path $cl)) { continue }
        $version = [version]::new()
        if (-not [version]::TryParse($dir.Name, [ref]$version)) { continue }
        if ($null -eq $best -or $version -gt $best.Version) {
            $best = [pscustomobject]@{ Version = $version; Path = $dir.FullName }
        }
    }
    return $best
}

function Invoke-MsvcCacheCheck {
    param([string] $Directory)

    $latest = Get-LatestMsvcToolset
    if ($null -eq $latest) {
        Write-Host 'MSVC: could not detect the newest toolset; leaving the build cache as is.'
        return
    }

    $cache = Join-Path $Directory 'CMakeCache.txt'
    if (-not (Test-Path $cache)) {
        # Nothing configured yet; the first configure will pick up the newest MSVC.
        return
    }

    # Which toolset did the cached configure use? The cache stores paths with
    # forward slashes, e.g. CMAKE_AR:FILEPATH=F:/VS/VC/Tools/MSVC/14.52.37025/...
    $cachedVersion = $null
    if ((Get-Content $cache -Raw) -match 'MSVC[\\/](\d+\.\d+(?:\.\d+)?)') {
        $parsed = [version]::new()
        if ([version]::TryParse($Matches[1], [ref]$parsed)) { $cachedVersion = $parsed }
    }

    if ($null -ne $cachedVersion -and $cachedVersion -eq $latest.Version) {
        Write-Host ('MSVC: build cache already uses the newest toolset ({0}).' -f $latest.Version)
        return
    }

    $used = if ($null -eq $cachedVersion) { 'an unknown toolset' } else { [string]$cachedVersion }
    Write-Host ('MSVC: cache used {0}, newest installed is {1}; clearing stale CMake state.' -f $used, $latest.Version)
    Remove-Item $cache -Force -ErrorAction SilentlyContinue
    $cmakeFiles = Join-Path $Directory 'CMakeFiles'
    if (Test-Path $cmakeFiles) { Remove-Item $cmakeFiles -Recurse -Force -ErrorAction SilentlyContinue }
}

try {
    Invoke-MsvcCacheCheck -Directory $BuildDir
} catch {
    Write-Host ('MSVC: cache check skipped ({0}).' -f $_.Exception.Message)
}