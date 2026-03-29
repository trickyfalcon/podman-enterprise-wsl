<#
.SYNOPSIS
    Developer self-service: trigger a full Podman environment reset.

.DESCRIPTION
    Runs the Podman Daily Health Check script directly in the current user's
    session. The health check performs a full Podman machine health check,
    reset, and re-init from the Nexus image.

    This script does NOT require administrator privileges. The health check
    script lives in C:\Program Files\PodmanOps (read-only for users) so
    the logic cannot be tampered with. It:
      - Verifies registries.conf integrity (SHA256 tamper detection)
      - Audits WSL distro compliance
      - Resets the Podman machine from the configured image registry
      - Re-applies shell lockdown (blocks interactive WSL/SSH access)
      - Logs everything via syslog + local log file

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 2.0
    Last Updated : 2026-03-28

.EXAMPLE
    Reset-PodmanEnvironment
#>

#Requires -Version 5.1

$HealthCheckScript = "$env:ProgramFiles\PodmanOps\podman-DailyHealthCheck.ps1"
$LogDir            = "C:\ProgramData\PodmanOps\Logs"

Write-Host ""
Write-Host "  Podman Environment Reset" -ForegroundColor Cyan
Write-Host "  ========================" -ForegroundColor DarkGray
Write-Host ""

# Verify the health check script exists
if (-not (Test-Path $HealthCheckScript)) {
    Write-Host "  ERROR: Health check script not found at:" -ForegroundColor Red
    Write-Host "    $HealthCheckScript" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  The Podman deployment may not have been run on this machine." -ForegroundColor Yellow
    exit 1
}

Write-Host "  Running health check & reset..." -ForegroundColor White
Write-Host "  (This may take a few minutes if the machine needs to be re-created)" -ForegroundColor DarkGray
Write-Host ""

# Run the health check script directly in the user's session
# The script is in Program Files (read-only) so users cannot modify it
& $HealthCheckScript

$exitCode = $LASTEXITCODE

Write-Host ""
if ($exitCode -eq 0) {
    Write-Host "  RESET COMPLETE" -ForegroundColor Green
    Write-Host "  Your Podman environment has been reset and is ready to use." -ForegroundColor White
}
else {
    Write-Host "  RESET FINISHED (exit code: $exitCode)" -ForegroundColor Yellow
    Write-Host "  Check logs above and in the log file for details." -ForegroundColor Yellow
}

# Point to logs
$todayLog = Join-Path $LogDir "podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log"
if (Test-Path $todayLog) {
    Write-Host ""
    Write-Host "  Log file: $todayLog" -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "  Verify with: podman machine list" -ForegroundColor Cyan
Write-Host ""

exit $exitCode
