param(
    [switch]$SkipWebUI,
    [switch]$SkipTests,
    [string]$Version
)

$ErrorActionPreference = "Stop"

$WinDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WinDir
$CargoTomlPath = Join-Path $WinDir "Cargo.toml"
$InfoPlistPath = Join-Path $RepoRoot "Sources\Resonant\Info.plist"
$IssPath = Join-Path $WinDir "installer\resonant.iss"
$DistDir = Join-Path $WinDir "dist\Resonant"
$ReleaseDir = Join-Path $WinDir "release"

# Resolve version from Cargo.toml and reject mismatched -Version overrides.
$cargoMatch = Select-String -Path $CargoTomlPath -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1
if (-not $cargoMatch) {
    throw "Could not parse package version from $CargoTomlPath"
}
$CargoVersion = $cargoMatch.Matches[0].Groups[1].Value

if ($Version -and $Version -ne $CargoVersion) {
    throw "Requested -Version '$Version' does not match Windows/Cargo.toml version '$CargoVersion'. Update Cargo.toml first."
}
$Version = $CargoVersion

if (Test-Path $InfoPlistPath) {
    $plistRaw = Get-Content -Path $InfoPlistPath -Raw
    if ($plistRaw -match '<key>CFBundleShortVersionString</key>\s*<string>([^<]+)</string>') {
        $MacVersion = $Matches[1]
        if ($MacVersion -ne $Version) {
            Write-Warning "Windows version ($Version) differs from macOS Info.plist ($MacVersion)."
        }
    }
}

# Locate Inno Setup Compiler (ISCC.exe)
$IsccCandidates = @(
    (Get-Command iscc -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue),
    "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
    "C:\Program Files\Inno Setup 6\ISCC.exe",
    (Join-Path $env:LOCALAPPDATA "Programs\Inno Setup 6\ISCC.exe")
) | Where-Object { $_ -and (Test-Path $_) }

$Iscc = $IsccCandidates | Select-Object -First 1
if (-not $Iscc) {
    throw "Inno Setup 6 (ISCC.exe) not found. Install via: winget install --id JRSoftware.InnoSetup --exact"
}

if (-not $SkipTests) {
    Write-Host "Running Windows Rust tests..."
    Push-Location $WinDir
    try {
        $global:LASTEXITCODE = 0
        cargo test -- --test-threads=1
        if ($LASTEXITCODE -ne 0) {
            throw "Windows Rust tests failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}

Write-Host "Building Resonant for Windows v$Version..."
$buildArgs = @{}
if ($SkipWebUI) { $buildArgs["SkipWebUI"] = $true }
& (Join-Path $PSScriptRoot "build_windows.ps1") @buildArgs

# Verify the staged binary's version metadata matches Cargo.toml.
$stagedExe = Join-Path $DistDir "resonant.exe"
$fileVersion = (Get-Item $stagedExe).VersionInfo.ProductVersion
if ($fileVersion -and ($fileVersion -notlike "$Version*")) {
    throw "Staged resonant.exe ProductVersion '$fileVersion' does not match expected '$Version'."
}

New-Item -ItemType Directory -Force -Path $ReleaseDir | Out-Null

Write-Host "Compiling Inno Setup installer using $Iscc..."
$global:LASTEXITCODE = 0
& $Iscc "/DAppVersion=$Version" "/DDistDir=$DistDir" "/DOutputDir=$ReleaseDir" $IssPath
if ($LASTEXITCODE -ne 0) {
    throw "ISCC failed with exit code $LASTEXITCODE"
}

$VersionedExe = Join-Path $ReleaseDir "Resonant-$Version-x64-setup.exe"
$LatestExe = Join-Path $ReleaseDir "Resonant-latest-x64-setup.exe"
if (-not (Test-Path $VersionedExe)) {
    throw "Expected installer not produced at $VersionedExe"
}

Copy-Item $VersionedExe $LatestExe -Force

$hash = (Get-FileHash -Path $VersionedExe -Algorithm SHA256).Hash.ToLowerInvariant()
$size = (Get-Item $VersionedExe).Length
$sumsPath = Join-Path $ReleaseDir "SHA256SUMS.txt"
"$hash  Resonant-$Version-x64-setup.exe" | Set-Content -Path $sumsPath -Encoding ascii

Write-Host ""
Write-Host "Windows installer ready:"
Write-Host "  Versioned: $VersionedExe ($size bytes)"
Write-Host "  Latest:    $LatestExe"
Write-Host "  SHA-256:   $hash"
