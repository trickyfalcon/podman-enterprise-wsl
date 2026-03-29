<#
.SYNOPSIS
    Restart vmcompute and LxssManager services at startup to prevent WSL logon failures.

.DESCRIPTION
    Called by the 'Fix WSL vmcompute' scheduled task at startup (with a 60s delay).
    Shuts down WSL, waits for vmcompute and LxssManager to be available, then
    restarts both services. Retries once on failure. Logs all actions to a local
    log file and sends a summary event via syslog.

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 1.1
    Last Updated : 2026-03-28
#>

#Requires -Version 5.1
#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

# ============================================================================
# CONFIGURATION
# ============================================================================

$LogDir  = "C:\ProgramData\PodmanOps\Logs"
$LogFile = Join-Path $LogDir "Fix-WslVmcompute-$(Get-Date -Format 'yyyyMMdd').log"

$SyslogServer  = "syslog.example.com"
$SyslogPort    = 5535
$SyslogFacility = 1
$SyslogAppName  = "podman-healthcheck"

# ============================================================================
# LOGGING
# ============================================================================

if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "[$ts] [$Level] $Message"
    Add-Content -Path $LogFile -Value $entry -ErrorAction SilentlyContinue
    Write-Output $entry
}

function Send-SyslogEvent {
    param([hashtable]$EventData)
    try {
        $json = $EventData | ConvertTo-Json -Compress
        $pri = $SyslogFacility * 8 + 6  # informational
        $ts  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $msg = "<$pri>1 $ts $($env:COMPUTERNAME) $SyslogAppName - - - $json"
        $udp = New-Object System.Net.Sockets.UdpClient
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
        $udp.Send($bytes, $bytes.Length, $SyslogServer, $SyslogPort) | Out-Null
        $udp.Close()
    }
    catch {
        Write-Log "Syslog send failed: $_" "WARNING"
    }
}

# ============================================================================
# MAIN
# ============================================================================

Write-Log "=== Fix-WslVmcompute startup task BEGIN ==="

$svcNames = @('vmcompute', 'LxssManager')
$results = @{}

# Shutdown WSL cleanly before restarting services
Write-Log "Shutting down WSL..."
try {
    $wslOut = wsl --shutdown 2>&1
    Write-Log "WSL shutdown complete"
}
catch {
    Write-Log "WSL shutdown warning: $_" "WARNING"
}

# Wait up to 60s for dependent services to be available
$timeout = (Get-Date).AddSeconds(60)
foreach ($svc in $svcNames) {
    Write-Log "Waiting for service '$svc' to be available..."
    while (-not (Get-Service $svc -ErrorAction SilentlyContinue)) {
        if ((Get-Date) -gt $timeout) {
            Write-Log "Timed out waiting for service '$svc'" "ERROR"
            $results[$svc] = "timeout"
            break
        }
        Start-Sleep -Seconds 5
    }
    if (-not $results.ContainsKey($svc)) {
        Write-Log "Service '$svc' is available"
    }
}

# Restart each service, retry once on failure
foreach ($svc in $svcNames) {
    if ($results[$svc] -eq "timeout") { continue }
    try {
        Write-Log "Restarting service '$svc'..."
        Restart-Service $svc -Force -ErrorAction Stop
        $results[$svc] = "restarted"
        Write-Log "Service '$svc' restarted successfully" "SUCCESS"
    }
    catch {
        Write-Log "First restart of '$svc' failed: $_ — retrying in 10s..." "WARNING"
        Start-Sleep -Seconds 10
        try {
            Restart-Service $svc -Force -ErrorAction Stop
            $results[$svc] = "restarted_retry"
            Write-Log "Service '$svc' restarted on retry" "SUCCESS"
        }
        catch {
            $results[$svc] = "failed"
            Write-Log "Service '$svc' restart FAILED after retry: $_" "ERROR"
        }
    }
}

$allOk = ($results.Values | Where-Object { $_ -match "^(restarted|restarted_retry)$" }).Count -eq $svcNames.Count
$overallStatus = if ($allOk) { "success" } else { "partial_failure" }

Write-Log "Results: $($results | ConvertTo-Json -Compress)"
Write-Log "=== Fix-WslVmcompute startup task END ($overallStatus) ==="

# Send summary syslog event
Send-SyslogEvent @{
    action        = "wsl_vmcompute_startup_fix"
    status        = $overallStatus
    hostname      = $env:COMPUTERNAME
    timestamp_utc = (Get-Date).ToUniversalTime().ToString("o")
    services      = $results
}
