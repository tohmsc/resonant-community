param(
    [switch]$SkipWebUI,
    [switch]$DebugBuild
)

$ErrorActionPreference = "Stop"

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][scriptblock]$Command
    )
    $global:LASTEXITCODE = 0
    & $Command
    if ($LASTEXITCODE -ne 0) {
        throw "$Label failed with exit code $LASTEXITCODE"
    }
}

$WinDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WinDir
$WebUIDir = Join-Path $RepoRoot "WebUI"
$Profile = if ($DebugBuild) { "debug" } else { "release" }
$TargetDir = Join-Path $WinDir "target\$Profile"
$DistDir = Join-Path $WinDir "dist\Resonant"

$EnvLocalPath = Join-Path $RepoRoot ".env.local"
if (Test-Path $EnvLocalPath) {
    foreach ($rawLine in Get-Content $EnvLocalPath) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        if ($line.StartsWith("export ")) { $line = $line.Substring(7).Trim() }
        $eq = $line.IndexOf("=")
        if ($eq -le 0) { continue }
        $key = $line.Substring(0, $eq).Trim()
        $val = $line.Substring($eq + 1).Trim()
        if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
            if ($val.Length -ge 2) { $val = $val.Substring(1, $val.Length - 2) }
        }
        if ([string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($key, "Process"))) {
            [Environment]::SetEnvironmentVariable($key, $val, "Process")
        }
    }
}

if (-not $DebugBuild -and [string]::IsNullOrWhiteSpace($env:RESONANT_POSTHOG_API_KEY)) {
    $requirePostHog = "$($env:RESONANT_REQUIRE_POSTHOG_API_KEY)".ToLowerInvariant()
    if ($requirePostHog -in @("1", "true", "yes")) {
        throw "Missing RESONANT_POSTHOG_API_KEY. Export it or set it in .env.local for release builds."
    }
    Write-Warning "Building Windows release binary without RESONANT_POSTHOG_API_KEY; PostHog product analytics will be disabled at runtime."
}

if (-not $SkipWebUI) {
    Write-Host "Building WebUI single-file bundle..."
    Push-Location $WebUIDir
    try {
        Invoke-Checked "WebUI typecheck" { npm run typecheck }
        Invoke-Checked "WebUI tests" { npm test }
        Invoke-Checked "WebUI build" { npm run build }
    } finally {
        Pop-Location
    }
}

Write-Host "Building Resonant for Windows ($Profile)..."
Push-Location $WinDir
try {
    if ($DebugBuild) {
        Invoke-Checked "cargo build" { cargo build }
    } else {
        Invoke-Checked "cargo build --release" { cargo build --release }
    }
} finally {
    Pop-Location
}

# Wipe staging directory so a stale artifact can never survive into packaging.
if (Test-Path $DistDir) {
    Remove-Item $DistDir -Recurse -Force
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
if (-not (Test-Path $DmlSrc)) {
    throw "Required DirectML.dll not found alongside binary or in ort cache."
}
Copy-Item $DmlSrc (Join-Path $DistDir "DirectML.dll") -Force

# App-local Visual C++ Redistributable desktop x64 CRT DLLs (exclude OneCore
# and never fall back to an arbitrarily older System32 copy).
$RequiredCrtDlls = @(
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "msvcp140.dll",
    "msvcp140_1.dll"
)
$RedistCandidates = @(
    Get-ChildItem "C:\Program Files\Microsoft Visual Studio", "C:\Program Files (x86)\Microsoft Visual Studio" -Recurse -Filter "vcruntime140.dll" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.FullName -match "\\x64\\Microsoft\.VC14\d\.CRT\\" -and
            $_.FullName -notmatch "\\onecore\\"
        } |
        Sort-Object FullName -Descending
)
if ($RedistCandidates.Count -eq 0) {
    throw "Desktop x64 MSVC Redistributable CRT folder (x64\Microsoft.VC14x.CRT) not found under Visual Studio. Refusing to fall back to System32."
}
$CrtSourceDir = $RedistCandidates[0].DirectoryName
Write-Host "Bundling desktop x64 VC++ CRT DLLs from: $CrtSourceDir"
foreach ($dll in $RequiredCrtDlls) {
    $dllSrc = Join-Path $CrtSourceDir $dll
    if (-not (Test-Path $dllSrc)) {
        throw "Required VC++ runtime DLL '$dll' missing from '$CrtSourceDir'."
    }
    Copy-Item $dllSrc (Join-Path $DistDir $dll) -Force
}

$AssetsSrc = Join-Path $WinDir "assets"
if (Test-Path $AssetsSrc) {
    Get-ChildItem $AssetsSrc -File | Where-Object { $_.Name -ne "app.manifest" } | ForEach-Object {
        Copy-Item $_.FullName (Join-Path (Join-Path $DistDir "assets") $_.Name) -Force
    }
}

# Stage pinned transcribe.cpp v0.6.0 Windows native runtime (transcribe.dll + ggml*.dll + licenses).
$TranscribeVersion = "0.6.0"
$TranscribeUrl = "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/transcribe-native-0.6.0-windows-x86_64-cpu-vulkan.tar.gz"
$TranscribeSha256 = "d30604227513b5b6545544940806379b5d4e2349efd47265d4db6611cdab453f"
$TranscribeCacheRoot = Join-Path $WinDir ".cache\transcribe-$TranscribeVersion"
$TranscribeArchive = Join-Path $TranscribeCacheRoot "transcribe-native-$TranscribeVersion-windows-x86_64-cpu-vulkan.tar.gz"
$TranscribeExtracted = Join-Path $TranscribeCacheRoot "transcribe-native-windows-x86_64-cpu-vulkan"
$TranscribeDest = Join-Path $DistDir "transcribe"

New-Item -ItemType Directory -Force -Path $TranscribeCacheRoot | Out-Null
$needsDownload = $true
if (Test-Path $TranscribeArchive) {
    $existingHash = (Get-FileHash -Path $TranscribeArchive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($existingHash -eq $TranscribeSha256) {
        $needsDownload = $false
    } else {
        Remove-Item $TranscribeArchive -Force
    }
}
if ($needsDownload) {
    Write-Host "Downloading transcribe.cpp v$TranscribeVersion Windows runtime..."
    $tmpArchive = "$TranscribeArchive.partial"
    Remove-Item $tmpArchive -Force -ErrorAction SilentlyContinue
    Invoke-WebRequest -Uri $TranscribeUrl -OutFile $tmpArchive -UseBasicParsing -ErrorAction Stop
    $downloadedHash = (Get-FileHash -Path $tmpArchive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($downloadedHash -ne $TranscribeSha256) {
        Remove-Item $tmpArchive -Force -ErrorAction SilentlyContinue
        throw "transcribe.cpp archive SHA-256 mismatch (expected $TranscribeSha256, got $downloadedHash)"
    }
    Move-Item $tmpArchive $TranscribeArchive -Force
}

$TranscribeMarker = "$TranscribeExtracted.ok"
$ExistingMarker = if (Test-Path $TranscribeMarker) { (Get-Content $TranscribeMarker -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
if ($ExistingMarker -ne $TranscribeSha256 -or -not (Test-Path (Join-Path $TranscribeExtracted "transcribe.dll")) -or -not (Test-Path (Join-Path $TranscribeExtracted "licenses\LICENSE"))) {
    $TranscribeStaging = Join-Path $TranscribeCacheRoot ".extract-$PID"
    Remove-Item $TranscribeStaging, $TranscribeExtracted, $TranscribeMarker -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $TranscribeStaging | Out-Null
    $TarExe = Join-Path $env:SystemRoot "System32\tar.exe"
    Invoke-Checked "Extract transcribe.cpp runtime" { & $TarExe -xzf $TranscribeArchive -C $TranscribeStaging }
    $StagedPayload = Join-Path $TranscribeStaging "transcribe-native-windows-x86_64-cpu-vulkan"
    if (-not (Test-Path (Join-Path $StagedPayload "transcribe.dll"))) {
        throw "Expected transcribe.dll missing under $StagedPayload"
    }
    if (-not (Test-Path (Join-Path $StagedPayload "licenses\LICENSE"))) {
        throw "Expected transcribe.cpp LICENSE missing under $StagedPayload\licenses"
    }
    Move-Item $StagedPayload $TranscribeExtracted -Force
    Remove-Item $TranscribeStaging -Recurse -Force -ErrorAction SilentlyContinue
    Set-Content -Path $TranscribeMarker -Value $TranscribeSha256 -Encoding ASCII -NoNewline
}
New-Item -ItemType Directory -Force -Path $TranscribeDest | Out-Null
Copy-Item (Join-Path $TranscribeExtracted "*") $TranscribeDest -Recurse -Force

Write-Host "Packaged Windows bundle at: $DistDir"
Get-ChildItem $DistDir | Select-Object Name, Length
