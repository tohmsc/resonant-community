# One-time setup for Windows/scripts/e2e_webui.mjs on a dev box or nightly runner.
#
# Playwright stays out of WebUI/package-lock.json (CI installs it next to the job
# the same way). This installs the pinned version into %LOCALAPPDATA%\resonant-pw,
# which e2e_webui.mjs looks up by default, and downloads Chromium only if the
# matching build isn't already in %LOCALAPPDATA%\ms-playwright.
#
# Usage:  powershell -ExecutionPolicy Bypass -File Windows\scripts\setup_e2e.ps1

$ErrorActionPreference = "Stop"
$Version = "1.64.1"  # keep in step with .github/workflows/ci.yml (webui-e2e)
$Prefix = Join-Path $env:LOCALAPPDATA "resonant-pw"

New-Item -ItemType Directory -Force $Prefix | Out-Null
npm install --no-save --no-audit --no-fund --prefix $Prefix "playwright@$Version"
if ($LASTEXITCODE -ne 0) { throw "npm install playwright@$Version failed" }

& (Join-Path $Prefix "node_modules\.bin\playwright.cmd") install chromium
if ($LASTEXITCODE -ne 0) { throw "playwright install chromium failed" }

Write-Host "Playwright $Version ready in $Prefix. Run: node Windows/scripts/e2e_webui.mjs"
