<#
.SYNOPSIS
    Build a self-contained deployment package for the desktop packaging team.

.DESCRIPTION
    Copies all required files into a single folder that can be zipped and handed
    off to desktop packaging (SCCM, Intune, MDT, etc.).

    The output folder contains:
      - Install.ps1           : Single entry point (calls Deploy-Podman.ps1)
      - Uninstall.ps1         : Clean removal script
      - scripts\              : All PowerShell scripts
      - config\               : registries.conf
      - assets\               : MSI installers + SHA256 checksums
      - DEPLOYMENT-README.md  : One-page runbook for the packaging team

    Desktop packaging just needs to:
      1. Copy the folder to a network share or package it
      2. Run: pwsh -NoProfile -ExecutionPolicy Bypass -File Install.ps1
      3. Done

.PARAMETER OutputPath
    Where to create the package folder. Default: .\build\PodmanDeployment

.PARAMETER PodmanMsiPath
    Path to the Podman MSI to include. Default: assets\podman-installer-windows-amd64-5.8.1.msi

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 1.0
    Last Updated : 2026-03-28
#>

param(
    [string]$OutputPath = (Join-Path $PSScriptRoot "build\PodmanDeployment"),
    [string]$PodmanMsiPath = (Join-Path $PSScriptRoot "assets\podman-installer-windows-amd64-5.8.1.msi")
)

$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "  Podman Deployment Packager" -ForegroundColor Cyan
Write-Host "  =========================" -ForegroundColor DarkGray
Write-Host ""

# Clean output
if (Test-Path $OutputPath) {
    Remove-Item $OutputPath -Recurse -Force
}

# Create structure
$dirs = @("scripts", "config", "assets", "docs")
foreach ($d in $dirs) {
    New-Item -ItemType Directory -Path (Join-Path $OutputPath $d) -Force | Out-Null
}

# Copy scripts
$scripts = @(
    "scripts\Deploy-Podman.ps1",
    "scripts\podman-DailyHealthCheck.ps1",
    "scripts\Fix-WslVmcompute.ps1",
    "scripts\Reset-PodmanEnvironment.ps1"
)
foreach ($s in $scripts) {
    $src = Join-Path $PSScriptRoot $s
    if (Test-Path $src) {
        Copy-Item $src (Join-Path $OutputPath $s) -Force
        Write-Host "  + $s" -ForegroundColor Green
    }
    else {
        Write-Host "  ! MISSING: $s" -ForegroundColor Red
    }
}

# Copy config
$configSrc = Join-Path $PSScriptRoot "config\registries.conf"
if (Test-Path $configSrc) {
    Copy-Item $configSrc (Join-Path $OutputPath "config\registries.conf") -Force
    Write-Host "  + config\registries.conf" -ForegroundColor Green
}

# Copy assets
if (Test-Path $PodmanMsiPath) {
    Copy-Item $PodmanMsiPath (Join-Path $OutputPath "assets\$(Split-Path $PodmanMsiPath -Leaf)") -Force
    Write-Host "  + assets\$(Split-Path $PodmanMsiPath -Leaf)" -ForegroundColor Green
}
else {
    Write-Host "  ! Podman MSI not found at $PodmanMsiPath" -ForegroundColor Yellow
    Write-Host "    Package will still work if Podman is pre-installed on target" -ForegroundColor DarkGray
}

$defenderMsi = Get-ChildItem (Join-Path $PSScriptRoot "assets\defenderplugin-*.msi") -ErrorAction SilentlyContinue | Select-Object -First 1
if ($defenderMsi) {
    Copy-Item $defenderMsi.FullName (Join-Path $OutputPath "assets\$($defenderMsi.Name)") -Force
    Write-Host "  + assets\$($defenderMsi.Name)" -ForegroundColor Green
}

$sha256 = Join-Path $PSScriptRoot "assets\SHA256SUMS"
if (Test-Path $sha256) {
    Copy-Item $sha256 (Join-Path $OutputPath "assets\SHA256SUMS") -Force
    Write-Host "  + assets\SHA256SUMS" -ForegroundColor Green
}

# Copy docs
$docSrc = Join-Path $PSScriptRoot "docs\tech-support-guide.md"
if (Test-Path $docSrc) {
    Copy-Item $docSrc (Join-Path $OutputPath "docs\tech-support-guide.md") -Force
    Write-Host "  + docs\tech-support-guide.md" -ForegroundColor Green
}

$runbook = Join-Path $PSScriptRoot "docs\DEPLOYMENT-README.md"
if (Test-Path $runbook) {
    # Place runbook at package root for immediate visibility
    Copy-Item $runbook (Join-Path $OutputPath "DEPLOYMENT-README.md") -Force
    Write-Host "  + DEPLOYMENT-README.md (root)" -ForegroundColor Green
}

# Create Install.ps1 (single entry point)
$installScript = @'
<#
.SYNOPSIS
    Podman for Windows - Enterprise Deployment
    Run this script as Administrator to install and configure Podman.

.DESCRIPTION
    Single entry point for SCCM / Intune / MDT deployment.
    Must be run with PowerShell 7 (pwsh.exe) as Administrator.

    Exit codes:
      0 = Success
      1 = Failed (check logs)
      2 = Wrong PowerShell version (needs PS 7)
      3 = Not running as Administrator

.EXAMPLE
    # Interactive install
    pwsh -NoProfile -ExecutionPolicy Bypass -File Install.ps1

    # Silent install (no reboot prompt)
    pwsh -NoProfile -ExecutionPolicy Bypass -File Install.ps1 -SkipReboot

    # SCCM command line
    pwsh.exe -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -SkipReboot -SkipDefenderPlugin
#>
param(
    [switch]$SkipReboot,
    [switch]$SkipDefenderPlugin,
    [string]$ScheduleTime = "08:00"
)

# Pre-flight: PowerShell version
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "ERROR: This script requires PowerShell 7 (pwsh.exe)." -ForegroundColor Red
    Write-Host "Current version: $($PSVersionTable.PSVersion)" -ForegroundColor Red
    Write-Host ""
    Write-Host "Run with: pwsh -NoProfile -ExecutionPolicy Bypass -File Install.ps1" -ForegroundColor Yellow
    exit 2
}

# Pre-flight: Administrator
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ERROR: This script must be run as Administrator." -ForegroundColor Red
    exit 3
}

# Find the deployment script
$deployScript = Join-Path $PSScriptRoot "scripts\Deploy-Podman.ps1"
if (-not (Test-Path $deployScript)) {
    Write-Host "ERROR: Deploy-Podman.ps1 not found at $deployScript" -ForegroundColor Red
    exit 1
}

# Find the MSI (auto-detect from assets folder)
$msi = Get-ChildItem (Join-Path $PSScriptRoot "assets\podman-*.msi") -ErrorAction SilentlyContinue | Select-Object -First 1
$msiParam = @{}
if ($msi) { $msiParam["PodmanMsiPath"] = $msi.FullName }

# Run deployment
$params = @{
    ScheduleTime = $ScheduleTime
}
if ($SkipReboot)          { $params["SkipReboot"] = $true }
if ($SkipDefenderPlugin)  { $params["SkipDefenderPlugin"] = $true }

& $deployScript @params @msiParam

exit $LASTEXITCODE
'@

Set-Content -Path (Join-Path $OutputPath "Install.ps1") -Value $installScript -Encoding UTF8
Write-Host "  + Install.ps1 (entry point)" -ForegroundColor Green

# Create Uninstall.ps1
$uninstallScript = @'
<#
.SYNOPSIS
    Remove Podman deployment from this machine.
    Must be run as Administrator with PowerShell 7 (pwsh.exe).
#>

if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "ERROR: Requires PowerShell 7 (pwsh.exe)." -ForegroundColor Red
    exit 2
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ERROR: Must be run as Administrator." -ForegroundColor Red
    exit 3
}

Write-Host ""
Write-Host "  Podman Uninstall" -ForegroundColor Cyan
Write-Host "  ================" -ForegroundColor DarkGray
Write-Host ""

# Remove scheduled tasks
foreach ($t in @("Podman Daily Health Check", "Fix WSL vmcompute")) {
    $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $t -Confirm:$false
        Write-Host "  Removed task: $t" -ForegroundColor Green
    }
}

# Destroy podman machine
$podman = Get-Command podman -ErrorAction SilentlyContinue
if ($podman) {
    & podman machine reset -f 2>&1 | Out-Null
    Write-Host "  Podman machine reset" -ForegroundColor Green
}

# Remove files
$removePaths = @(
    "$env:ProgramFiles\PodmanOps",
    "$env:ProgramData\PodmanOps",
    "$env:ProgramData\containers\registries.conf"
)
foreach ($p in $removePaths) {
    if (Test-Path $p) {
        Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  Removed: $p" -ForegroundColor Green
    }
}

# Remove PodmanOps from PATH
$machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
if ($machinePath -match 'PodmanOps') {
    $newPath = ($machinePath -split ';' | Where-Object { $_ -notmatch 'PodmanOps' }) -join ';'
    [System.Environment]::SetEnvironmentVariable("Path", $newPath, "Machine")
    Write-Host "  Removed PodmanOps from system PATH" -ForegroundColor Green
}

Write-Host ""
Write-Host "  Uninstall complete." -ForegroundColor Green
Write-Host "  To uninstall Podman CLI itself, use Add/Remove Programs or:" -ForegroundColor DarkGray
Write-Host '  Get-CimInstance Win32_Product | Where-Object { $_.Name -match "Podman" } | ForEach-Object { $_.Uninstall() }' -ForegroundColor DarkGray
Write-Host ""
'@

Set-Content -Path (Join-Path $OutputPath "Uninstall.ps1") -Value $uninstallScript -Encoding UTF8
Write-Host "  + Uninstall.ps1" -ForegroundColor Green

# Generate file manifest with hashes
Write-Host ""
Write-Host "  Generating manifest..." -ForegroundColor DarkGray
$manifest = @()
Get-ChildItem $OutputPath -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($OutputPath.Length + 1)
    $hash = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
    $manifest += "$hash  $rel"
}
$manifest | Set-Content (Join-Path $OutputPath "MANIFEST.sha256") -Encoding UTF8
Write-Host "  + MANIFEST.sha256" -ForegroundColor Green

# Summary
$fileCount = (Get-ChildItem $OutputPath -Recurse -File).Count
$sizeKB = [math]::Round((Get-ChildItem $OutputPath -Recurse -File | Measure-Object -Property Length -Sum).Sum / 1KB)

Write-Host ""
Write-Host "  Package created: $OutputPath" -ForegroundColor Green
Write-Host "  Files: $fileCount | Size: ${sizeKB} KB" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  To deploy:" -ForegroundColor Cyan
Write-Host "    pwsh -NoProfile -ExecutionPolicy Bypass -File `"$OutputPath\Install.ps1`" -SkipReboot" -ForegroundColor White
Write-Host ""
