param(
    [string]$Version,
    [string]$R2Bucket = "resonant-downloads",
    [string]$CdnBase = "https://downloads.onresonant.com",
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

$WinDir = Split-Path -Parent $PSScriptRoot
$CargoTomlPath = Join-Path $WinDir "Cargo.toml"
$ReleaseDir = Join-Path $WinDir "release"

$cargoMatch = Select-String -Path $CargoTomlPath -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1
if (-not $cargoMatch) {
    throw "Could not parse version from $CargoTomlPath"
}
$CargoVersion = $cargoMatch.Matches[0].Groups[1].Value

if ($Version -and $Version -ne $CargoVersion) {
    throw "Requested -Version '$Version' does not match Windows/Cargo.toml version '$CargoVersion'."
}
$Version = $CargoVersion

if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot "package_windows.ps1") -Version $Version
}

$VersionedName = "Resonant-$Version-x64-setup.exe"
$LatestName = "Resonant-latest-x64-setup.exe"
$VersionedPath = Join-Path $ReleaseDir $VersionedName

if (-not (Test-Path $VersionedPath)) {
    throw "Missing installer at $VersionedPath. Run package_windows.ps1 first."
}

$expectedSize = (Get-Item $VersionedPath).Length
$expectedHash = (Get-FileHash -Path $VersionedPath -Algorithm SHA256).Hash.ToLowerInvariant()

# Always upload $VersionedPath under both keys so a stale local -latest- file can never ship.
Write-Host "Uploading $VersionedName to R2 bucket '$R2Bucket'..."
$global:LASTEXITCODE = 0
npx --yes wrangler r2 object put "$R2Bucket/$VersionedName" `
    --file $VersionedPath `
    --content-type "application/vnd.microsoft.portable-executable" `
    --cache-control "public, max-age=31536000, immutable" `
    --remote
if ($LASTEXITCODE -ne 0) { throw "Failed uploading $VersionedName" }

Write-Host "Uploading $LatestName alias to R2 bucket '$R2Bucket'..."
$global:LASTEXITCODE = 0
npx --yes wrangler r2 object put "$R2Bucket/$LatestName" `
    --file $VersionedPath `
    --content-type "application/vnd.microsoft.portable-executable" `
    --cache-control "no-cache, no-store, must-revalidate" `
    --remote
if ($LASTEXITCODE -ne 0) { throw "Failed uploading $LatestName" }

Write-Host "Verifying live CDN URLs (size + SHA-256)..."
foreach ($name in @($VersionedName, $LatestName)) {
    $url = "$CdnBase/$name"
    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) "verify-$name"
    try {
        Invoke-WebRequest -Uri $url -OutFile $tmpFile -UseBasicParsing -ErrorAction Stop
        $actualSize = (Get-Item $tmpFile).Length
        $actualHash = (Get-FileHash -Path $tmpFile -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualSize -ne $expectedSize -or $actualHash -ne $expectedHash) {
            throw "Verification mismatch for $url (size=$actualSize/$expectedSize, sha256=$actualHash/$expectedHash)"
        }
        Write-Host "  OK $url ($actualSize bytes, sha256=$actualHash)"
    } finally {
        Remove-Item $tmpFile -ErrorAction SilentlyContinue
    }
}
