param(
    [switch]$SkipWebUI,
    [switch]$DebugBuild
)

$ErrorActionPreference = "Stop"

$WinDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WinDir
$WebUIDir = Join-Path $RepoRoot "WebUI"
$Profile = if ($DebugBuild) { "debug" } else { "release" }
$TargetDir = Join-Path $WinDir "target\$Profile"
$DistDir = Join-Path $WinDir "dist\Resonant"

if (-not $SkipWebUI) {
    Write-Host "Building WebUI single-file bundle..."
    Push-Location $WebUIDir
    try {
        npm run typecheck
        npm test
        npm run build
    } finally {
        Pop-Location
    }
}

Write-Host "Building Resonant for Windows ($Profile)..."
Push-Location $WinDir
try {
    if ($DebugBuild) {
        cargo build
    } else {
        cargo build --release
    }
} finally {
    Pop-Location
}

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $DistDir "assets") | Out-Null

$ExeSrc = Join-Path $TargetDir "resonant.exe"
if (-not (Test-Path $ExeSrc)) {
    throw "Expected binary missing at $ExeSrc"
}
Copy-Item $ExeSrc (Join-Path $DistDir "resonant.exe") -Force

$DmlSrc = Join-Path $TargetDir "DirectML.dll"
if (-not (Test-Path $DmlSrc)) {
    $FoundDml = Get-ChildItem "$env:LOCALAPPDATA\ort.pyke.io\dfbin\x86_64-pc-windows-msvc" -Recurse -Filter "DirectML.dll" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($FoundDml) { $DmlSrc = $FoundDml.FullName }
}
if (Test-Path $DmlSrc) {
    Copy-Item $DmlSrc (Join-Path $DistDir "DirectML.dll") -Force
}

$AssetsSrc = Join-Path $WinDir "assets"
if (Test-Path $AssetsSrc) {
    Copy-Item "$AssetsSrc\*" (Join-Path $DistDir "assets") -Recurse -Force
}

Write-Host "Packaged Windows bundle at: $DistDir"
Get-ChildItem $DistDir | Select-Object Name, Length
