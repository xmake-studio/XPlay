<#
.SYNOPSIS
    Installs the Android SDK pieces XPlay needs, without Android Studio.

.DESCRIPTION
    Downloads the Android command line tools, accepts the SDK licenses, and
    installs platform-tools, a platform and matching build-tools. Then persists
    ANDROID_HOME / JAVA_HOME and puts flutter + adb on PATH for the current user.

    Safe to re-run: existing packages are left alone.

.PARAMETER SdkRoot
    Where to install the SDK. Defaults to D:\dev\android-sdk.

.PARAMETER FlutterBin
    Flutter's bin directory, added to PATH. Defaults to D:\dev\flutter\bin.
#>
[CmdletBinding()]
param(
    [string] $SdkRoot = 'D:\dev\android-sdk',
    [string] $FlutterBin = 'D:\dev\flutter\bin'
)

$ErrorActionPreference = 'Stop'

function Write-Step([string] $Message) {
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# --- Locate a JDK 17+ -------------------------------------------------------
Write-Step 'Locating JDK'
$javaHome = $null
foreach ($root in @("$env:ProgramFiles\Microsoft", "$env:ProgramFiles\Eclipse Adoptium", "$env:ProgramFiles\Java")) {
    if (-not (Test-Path $root)) { continue }
    $candidate = Get-ChildItem $root -Directory |
        Where-Object { $_.Name -match 'jdk-(1[7-9]|2[0-9])' } |
        Sort-Object Name -Descending |
        Select-Object -First 1
    if ($candidate) { $javaHome = $candidate.FullName; break }
}
if (-not $javaHome) {
    throw "No JDK 17+ found. Install one first: winget install --id Microsoft.OpenJDK.17 -e"
}
Write-Host "    JAVA_HOME = $javaHome"
$env:JAVA_HOME = $javaHome

# --- Download command line tools -------------------------------------------
$cmdlineDir = Join-Path $SdkRoot 'cmdline-tools\latest'
if (Test-Path (Join-Path $cmdlineDir 'bin\sdkmanager.bat')) {
    Write-Step 'Command line tools already present, skipping download'
}
else {
    Write-Step 'Downloading Android command line tools'
    # Google does not publish a stable "latest" alias, so try known builds
    # newest-first and take whichever still resolves.
    $urls = @(
        'https://dl.google.com/android/repository/commandlinetools-win-13114758_latest.zip',
        'https://dl.google.com/android/repository/commandlinetools-win-12266719_latest.zip',
        'https://dl.google.com/android/repository/commandlinetools-win-11076708_latest.zip'
    )
    $zipPath = Join-Path $env:TEMP 'xplay-android-cmdline-tools.zip'
    $downloaded = $false
    foreach ($url in $urls) {
        try {
            Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
            Write-Host "    got $url"
            $downloaded = $true
            break
        }
        catch {
            Write-Host "    unavailable: $url"
        }
    }
    if (-not $downloaded) { throw 'Could not download the Android command line tools.' }

    $staging = Join-Path $env:TEMP ('xplay-cmdline-' + [Guid]::NewGuid().ToString('N'))
    Expand-Archive -Path $zipPath -DestinationPath $staging -Force
    New-Item -ItemType Directory -Force (Join-Path $SdkRoot 'cmdline-tools') | Out-Null
    Move-Item (Join-Path $staging 'cmdline-tools') $cmdlineDir
}

$env:ANDROID_HOME = $SdkRoot
$env:ANDROID_SDK_ROOT = $SdkRoot
$sdkManager = Join-Path $cmdlineDir 'bin\sdkmanager.bat'

# --- Licenses ---------------------------------------------------------------
# Google's SDK licence must be accepted by a person, interactively. Piping "y"
# into sdkmanager looks like it works but silently skips every package, so this
# checks for the acceptance records instead and stops with instructions.
$licenseDir = Join-Path $SdkRoot 'licenses'
$hasLicenses = (Test-Path $licenseDir) -and
    ((Get-ChildItem $licenseDir -File -ErrorAction SilentlyContinue).Count -gt 0)

if (-not $hasLicenses) {
    Write-Host ''
    Write-Host 'Android SDK licences have not been accepted yet.' -ForegroundColor Yellow
    Write-Host 'Run this and answer y to each prompt, then re-run this script:' -ForegroundColor Yellow
    Write-Host ''
    Write-Host "    $sdkManager --licenses --sdk_root=`"$SdkRoot`"" -ForegroundColor White
    Write-Host ''
    throw 'Stopping: SDK licences must be accepted interactively.'
}
Write-Step 'SDK licences already accepted'

# --- Packages ---------------------------------------------------------------
# Try the newest API level first; fall back if Google has not published it yet.
$attempts = @(
    @('platform-tools', 'platforms;android-36', 'build-tools;36.0.0'),
    @('platform-tools', 'platforms;android-35', 'build-tools;35.0.0'),
    @('platform-tools', 'platforms;android-34', 'build-tools;34.0.0')
)
$installed = $false
foreach ($packages in $attempts) {
    Write-Step "Installing $($packages -join ', ')"
    & $sdkManager --sdk_root=$SdkRoot @packages
    # sdkmanager exits 0 even when it skips packages, so verify on disk rather
    # than trusting the exit code.
    $platform = $packages | Where-Object { $_ -like 'platforms;*' }
    $platformDir = Join-Path $SdkRoot ($platform -replace ';', '\')
    if ((Test-Path $platformDir) -and (Test-Path (Join-Path $SdkRoot 'platform-tools'))) {
        $installed = $true
        break
    }
    Write-Host '    not available, trying an older API level'
}
if (-not $installed) {
    throw 'No Android platform was installed. Check the licence step above.'
}

# --- Persist environment ----------------------------------------------------
Write-Step 'Persisting user environment variables'
[Environment]::SetEnvironmentVariable('ANDROID_HOME', $SdkRoot, 'User')
[Environment]::SetEnvironmentVariable('ANDROID_SDK_ROOT', $SdkRoot, 'User')
[Environment]::SetEnvironmentVariable('JAVA_HOME', $javaHome, 'User')

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath) { $userPath = '' }
foreach ($entry in @($FlutterBin, (Join-Path $SdkRoot 'platform-tools'))) {
    if ($userPath.Split(';') -notcontains $entry) {
        $userPath = ($userPath.TrimEnd(';') + ';' + $entry).TrimStart(';')
    }
}
[Environment]::SetEnvironmentVariable('Path', $userPath, 'User')

Write-Step 'Done'
Write-Host "    SDK root: $SdkRoot"
Get-ChildItem $SdkRoot -Directory | ForEach-Object { Write-Host "    - $($_.Name)" }
Write-Host ''
Write-Host 'Open a new terminal so the PATH change takes effect.' -ForegroundColor Yellow
