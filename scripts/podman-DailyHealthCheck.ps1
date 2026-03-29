<#
.SYNOPSIS
    Daily Podman Machine Health Check & Reset Script
    Scheduled to run early morning to ensure Podman is in a clean, working state.

.DESCRIPTION
    This script runs as a scheduled task each morning before developers start work.
    It performs a comprehensive health check covering three areas:

    1. registries.conf integrity — SHA256 tamper detection, auto-restore
    2. WSL distro compliance     — name + OS fingerprint allowlist audit
    3. Podman machine health     — responsive check, auto-reset from Nexus

    Flow:
      1. Verify registries.conf not tampered (restore if needed)
      2. Audit all users' WSL distros against allowlist (log violations)
      3. Check if Podman machine exists and is responsive
      4. If healthy -> verify registry config, log success, exit
      5. If unhealthy/stuck -> reset, re-init from Nexus, start, verify
      6. Log all actions via syslog (UDP)

    Designed to run as a Windows Scheduled Task under the logged-in user context.
    The script lives in C:\Program Files\PodmanOps (read-only for users) so the
    logic cannot be tampered with. Users can only trigger, not modify.

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 2.1
    Last Updated : 2026-03-28
#>

#Requires -Version 5.1

# ============================================================================
# CONFIGURATION
# ============================================================================

$MachineName     = "podman-machine-default"
$MachineImage    = "https://registry.example.com/repository/raw-releases/bin/podman/machine-os-wsl/latest/podman-machine.x86_64.wsl.tar.zst"
$MachineCPUs     = 2
$MachineMemory   = 2048
$MachineDisk     = 15

# Health check settings
$HealthCheckTimeoutSec = 30
$StartTimeoutSec       = 120
$MaxRetries            = 2

# Syslog (UDP)
$SyslogServer = "syslog.example.com"
$SyslogPort   = 5535
$SyslogFacility = 1   # user-level
$SyslogAppName  = "podman-healthcheck"

# Logging — use ProgramData (writable by standard users, persists across profiles)
$LogDir  = "C:\ProgramData\PodmanOps\Logs"
$LogFile = "$LogDir\podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log"

# Registries.conf integrity check paths
$PodmanCliDir      = "$env:ProgramFiles\PodmanOps"
$SysRegistriesConf = "$env:ProgramData\containers\registries.conf"
$RefRegistriesConf = "$PodmanCliDir\registries.conf"
$RefRegistriesHash = "$PodmanCliDir\registries.conf.sha256"

# WSL distro allowlist (name + OS fingerprint)
$AllowedDistroPatterns = @(
    "podman-machine-*",
    "CentOS*",
    "centos*"
)
$ApprovedOSFingerprints = @(
    @{ NamePattern = "podman-machine-*"; RequiredID = "fedora" },
    @{ NamePattern = "CentOS*";          RequiredID = "centos"; RequiredVerID = "9" },
    @{ NamePattern = "centos*";          RequiredID = "centos"; RequiredVerID = "9" }
)

# ============================================================================
# FUNCTIONS
# ============================================================================

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "[$timestamp] [$Level] $Message"

    # Console
    $color = switch ($Level) {
        "INFO"    { "Cyan" }
        "SUCCESS" { "Green" }
        "WARNING" { "Yellow" }
        "ERROR"   { "Red" }
        default   { "White" }
    }
    Write-Host $entry -ForegroundColor $color

    # File
    if (-not (Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }
    Add-Content -Path $LogFile -Value $entry -ErrorAction SilentlyContinue
}

function Send-SyslogEvent {
    <#
    .SYNOPSIS
        Send a structured syslog message (RFC 5424 / CEF-style) via UDP.
        No secrets required — the syslog server collects based on source IP.
    #>
    param([hashtable]$Event)
    try {
        $json = $Event | ConvertTo-Json -Depth 4 -Compress
        # RFC 5424 priority = facility * 8 + severity (6=informational)
        $pri = $SyslogFacility * 8 + 6
        $ts  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        $msg = "<$pri>1 $ts $env:COMPUTERNAME $SyslogAppName - - - $json"

        $udpClient = [System.Net.Sockets.UdpClient]::new()
        $bytes     = [System.Text.Encoding]::UTF8.GetBytes($msg)
        $udpClient.Send($bytes, $bytes.Length, $SyslogServer, $SyslogPort) | Out-Null
        $udpClient.Close()
    }
    catch { Write-Log "Syslog send failed: $($_.Exception.Message)" "WARNING" }
}

function Test-PodmanAvailable {
    $podman = Get-Command podman -ErrorAction SilentlyContinue
    if (-not $podman) {
        Write-Log "Podman binary not found in PATH" "ERROR"
        return $false
    }
    return $true
}

function Test-RegistriesConfIntegrity {
    <#
    .SYNOPSIS
        Compare SHA256 of the live registries.conf against the known-good hash
        saved during deployment.  If tampered, restore from the reference copy
        and report via syslog.
        Returns: "ok", "restored", or "skipped"
    #>
    if (-not (Test-Path $RefRegistriesHash) -or -not (Test-Path $RefRegistriesConf)) {
        Write-Log "Reference hash or reference copy not found in $PodmanCliDir — skipping integrity check" "WARNING"
        return "skipped"
    }

    if (-not (Test-Path $SysRegistriesConf)) {
        Write-Log "registries.conf missing from $env:ProgramData\containers — restoring from reference" "WARNING"
        try {
            Copy-Item $RefRegistriesConf $SysRegistriesConf -Force -ErrorAction Stop
            Write-Log "registries.conf restored" "SUCCESS"
            return "restored"
        }
        catch {
            Write-Log "Cannot restore registries.conf (insufficient permissions) — alerting via syslog" "ERROR"
            return "missing"
        }
    }

    $expectedHash = (Get-Content $RefRegistriesHash -ErrorAction SilentlyContinue).Trim()
    $currentHash  = (Get-FileHash -Path $SysRegistriesConf -Algorithm SHA256).Hash

    if ($currentHash -eq $expectedHash) {
        Write-Log "registries.conf integrity OK (SHA256 match)"
        return "ok"
    }

    Write-Log "registries.conf TAMPERED — expected $expectedHash, got $currentHash" "WARNING"
    Write-Log "Restoring from reference copy..." "WARNING"

    try {
        # Back up the tampered file for forensic review
        $backupPath = "$SysRegistriesConf.tampered.$(Get-Date -Format 'yyyyMMddHHmmss')"
        Copy-Item $SysRegistriesConf $backupPath -Force -ErrorAction Stop
        Write-Log "Tampered file backed up to $backupPath"

        Copy-Item $RefRegistriesConf $SysRegistriesConf -Force -ErrorAction Stop
        Write-Log "registries.conf restored from reference copy" "SUCCESS"
        return "restored"
    }
    catch {
        Write-Log "Cannot restore registries.conf (insufficient permissions) — alerting via syslog" "ERROR"
        return "tampered_no_restore"
    }
}

function Test-WSLDistroCompliance {
    <#
    .SYNOPSIS
        Audit WSL distros against the allowlist.
        When running as a standard user, checks current user's distros via HKCU.
        When running as SYSTEM/admin, checks all users via HKU.
        Returns: hashtable with totals and violation details.
    #>
    $results = @{ Total = 0; Compliant = 0; Violations = @() }

    $wslPath = "$env:SystemRoot\System32\wsl.exe"
    if (-not (Test-Path $wslPath)) {
        Write-Log "WSL binary not found — skipping distro compliance check"
        return $results
    }

    # Enumerate all loaded user SIDs under HKU
    try {
        $hkuDrive = Get-PSDrive HKU -ErrorAction SilentlyContinue
        if (-not $hkuDrive) { New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS -ErrorAction Stop | Out-Null }
    }
    catch {
        Write-Log "Cannot mount HKU registry drive: $($_.Exception.Message)" "WARNING"
        return $results
    }

    $userSIDs = Get-ChildItem "HKU:\" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^HKEY_USERS\\S-1-5-21-' -and $_.Name -notmatch '_Classes$' } |
        ForEach-Object { $_.PSChildName }

    foreach ($sid in $userSIDs) {
        $lxssPath = "HKU:\$sid\Software\Microsoft\Windows\CurrentVersion\Lxss"
        if (-not (Test-Path $lxssPath)) { continue }

        # Resolve username for logging
        try {
            $objSID  = New-Object System.Security.Principal.SecurityIdentifier($sid)
            $objUser = $objSID.Translate([System.Security.Principal.NTAccount])
            $userName = $objUser.Value
        }
        catch { $userName = $sid }

        $distroKeys = Get-ChildItem $lxssPath -ErrorAction SilentlyContinue
        foreach ($key in $distroKeys) {
            $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
            $distroName = $props.DistributionName
            if ([string]::IsNullOrWhiteSpace($distroName)) { continue }

            $results.Total++

            # Layer 1: Name check
            $nameAllowed = $false
            foreach ($pattern in $AllowedDistroPatterns) {
                if ($distroName -like $pattern) { $nameAllowed = $true; break }
            }

            if (-not $nameAllowed) {
                $results.Violations += @{
                    User      = $userName
                    Distro    = $distroName
                    Violation = "NAME_VIOLATION"
                    Detail    = "Not in allowlist"
                    BasePath  = "$($props.BasePath)"
                }
                continue
            }

            # Layer 2: OS fingerprint (only if distro is running/startable)
            $osID  = ""
            $osVer = ""
            try {
                $raw = & $wslPath -d $distroName --exec cat /etc/os-release 2>&1
                if ($LASTEXITCODE -eq 0) {
                    foreach ($line in ($raw -split "`n")) {
                        $clean = $line.Trim("`r", "`n", "`0", " ")
                        if ($clean -match '^ID=["'']?([^"'']*?)["'']?$')         { $osID  = $Matches[1] }
                        if ($clean -match '^VERSION_ID=["'']?([^"'']*?)["'']?$') { $osVer = $Matches[1] }
                    }
                }
            }
            catch { }

            if ($osID) {
                foreach ($fp in $ApprovedOSFingerprints) {
                    if ($distroName -like $fp.NamePattern) {
                        if ($osID -ne $fp.RequiredID) {
                            $results.Violations += @{
                                User      = $userName
                                Distro    = $distroName
                                Violation = "OS_MISMATCH"
                                Detail    = "Expected ID='$($fp.RequiredID)', got '$osID'"
                                BasePath  = "$($props.BasePath)"
                            }
                            continue
                        }
                        if ($fp.RequiredVerID -and $osVer -ne $fp.RequiredVerID) {
                            $results.Violations += @{
                                User      = $userName
                                Distro    = $distroName
                                Violation = "VERSION_MISMATCH"
                                Detail    = "Expected VERSION_ID='$($fp.RequiredVerID)', got '$osVer'"
                                BasePath  = "$($props.BasePath)"
                            }
                            continue
                        }
                        break
                    }
                }
            }

            $results.Compliant++
        }
    }

    return $results
}

function Get-MachineState {
    <#
    .SYNOPSIS
        Returns the current state of the Podman machine.
        Possible returns: "running", "stopped", "not_found", "error"
    #>
    try {
        $listOutput = & podman machine list --format "{{.Name}}|{{.Running}}" 2>&1
        if ($LASTEXITCODE -ne 0) {
            return "error"
        }

        foreach ($line in ($listOutput -split "`n")) {
            $parts = $line.Trim() -split "\|"
            if ($parts.Count -ge 2 -and $parts[0].Trim() -match [regex]::Escape($MachineName)) {
                $running = $parts[1].Trim()
                if ($running -eq "true" -or $running -eq "True") { return "running" }
                else { return "stopped" }
            }
        }

        return "not_found"
    }
    catch {
        return "error"
    }
}

function Test-MachineHealthy {
    <#
    .SYNOPSIS
        Verifies the Podman machine is actually responsive, not just "running" on paper.
        Runs a simple command inside the machine with a timeout.
    #>
    try {
        $job = Start-Job -ScriptBlock {
            & podman info --format "{{.Host.OS}}" 2>&1
        }

        $completed = Wait-Job $job -Timeout $HealthCheckTimeoutSec
        if (-not $completed -or $job.State -ne "Completed") {
            Stop-Job $job -ErrorAction SilentlyContinue
            Remove-Job $job -Force -ErrorAction SilentlyContinue
            Write-Log "Health check timed out after ${HealthCheckTimeoutSec}s" "WARNING"
            return $false
        }

        $result = Receive-Job $job
        Remove-Job $job -Force -ErrorAction SilentlyContinue

        if ($LASTEXITCODE -eq 0 -and $result -match "linux") {
            return $true
        }
        else {
            Write-Log "Health check returned unexpected result: $result" "WARNING"
            return $false
        }
    }
    catch {
        Write-Log "Health check exception: $($_.Exception.Message)" "WARNING"
        return $false
    }
}

function Test-RegistryConfig {
    <#
    .SYNOPSIS
        Verifies the Podman machine has the Nexus registry config by reading
        /etc/containers/registries.conf directly inside the WSL machine.
        This is more reliable than podman info, which may cache stale data.
    #>
    try {
        $confContent = & wsl -d $MachineName -u root -- cat /etc/containers/registries.conf 2>&1
        if ($LASTEXITCODE -eq 0 -and $confContent -match "registry\.example\.com") {
            Write-Log "Registry config verified: internal registry configured inside machine"
            return $true
        }
        else {
            Write-Log "Registry config issue: internal registry not found in machine registries.conf" "WARNING"
            return $false
        }
    }
    catch {
        Write-Log "Could not verify registry config: $($_.Exception.Message)" "WARNING"
        return $false
    }
}

function Deploy-MachineRegistriesConf {
    <#
    .SYNOPSIS
        Copy the host registries.conf into the Podman machine at /etc/containers/registries.conf.
        The host copy is the source of truth (SHA256-verified); the machine needs its own copy
        because podman inside WSL reads from the Linux filesystem.
    #>
    Write-Log "--- Deploying registries.conf inside Podman machine ---"

    if (-not (Test-Path $SysRegistriesConf)) {
        Write-Log "Host registries.conf not found at $SysRegistriesConf — skipping machine deploy" "WARNING"
        return $false
    }

    try {
        # Convert Windows path to WSL-accessible path
        $wslPath = & wsl -d $MachineName -u root -- wslpath -u ($SysRegistriesConf -replace '\\', '/') 2>&1
        if ($LASTEXITCODE -ne 0) {
            # Fallback: manually build /mnt/c/... path
            $drive = $SysRegistriesConf.Substring(0, 1).ToLower()
            $rest  = $SysRegistriesConf.Substring(2) -replace '\\', '/'
            $wslPath = "/mnt/$drive$rest"
        }

        & wsl -d $MachineName -u root -- cp "$wslPath" /etc/containers/registries.conf 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Log "registries.conf deployed to machine at /etc/containers/registries.conf" "SUCCESS"
            return $true
        }
        else {
            Write-Log "Failed to copy registries.conf into machine" "WARNING"
            return $false
        }
    }
    catch {
        Write-Log "Deploy machine registries.conf error: $($_.Exception.Message)" "WARNING"
        return $false
    }
}

function Protect-MachineShell {
    <#
    .SYNOPSIS
        Lock down the Podman machine OS by setting user shells to /usr/sbin/nologin.
        Prevents interactive WSL/SSH access while keeping the Podman API socket functional.
    #>
    Write-Log "--- Shell Lockdown: Hardening Podman machine OS ---"

    # IMPORTANT: Do NOT lock 'root'. Podman communicates with the WSL machine via
    # wsl.exe -u root -d <machine> sh — setting root's shell to nologin breaks
    # all podman commands (machine list, info, start, etc.).
    $users = @("user")
    $allOk = $true

    foreach ($u in $users) {
        try {
            # Check current shell (run as root to ensure access)
            $currentShell = & wsl -d $MachineName -u root -- getent passwd $u 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "  User '$u' not found in machine — skipping" "WARNING"
                continue
            }

            $shellField = ($currentShell -split ':')[-1]
            if ($shellField -eq '/usr/sbin/nologin') {
                Write-Log "  User '$u' shell already locked (/usr/sbin/nologin)"
                continue
            }

            Write-Log "  User '$u' has shell '$shellField' — locking down..."
            & wsl -d $MachineName -u root -- chsh -s /usr/sbin/nologin $u 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Write-Log "  User '$u' shell set to /usr/sbin/nologin" "SUCCESS"
            }
            else {
                Write-Log "  Failed to change shell for '$u'" "WARNING"
                $allOk = $false
            }
        }
        catch {
            Write-Log "  Shell lockdown error for '$u': $($_.Exception.Message)" "WARNING"
            $allOk = $false
        }
    }

    if ($allOk) {
        Write-Log "Shell lockdown complete — interactive WSL/SSH access blocked" "SUCCESS"
    }
    else {
        Write-Log "Shell lockdown partially failed — review warnings above" "WARNING"
    }

    return $allOk
}

function Reset-PodmanMachine {
    <#
    .SYNOPSIS
        Full reset: stop any running machine, reset all machines, re-init from Nexus.
    #>
    Write-Log "=== Performing full Podman machine reset ==="

    # Step 1: Try graceful stop
    Write-Log "Stopping machine (graceful)..."
    & podman machine stop $MachineName 2>&1 | Out-Null
    Start-Sleep -Seconds 3

    # Step 2: Force WSL termination if still hanging
    Write-Log "Force terminating WSL distro..."
    & wsl --terminate $MachineName 2>&1 | Out-Null
    Start-Sleep -Seconds 2

    # Step 3: Full reset (removes all machines and cached images)
    Write-Log "Running podman machine reset..."
    & podman machine reset -f 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Log "podman machine reset failed, trying manual cleanup..." "WARNING"
        # Manual cleanup: unregister WSL distro directly
        & wsl --unregister $MachineName 2>&1 | Out-Null
        Start-Sleep -Seconds 2
    }
    Write-Log "Reset complete"

    # Step 4: Re-initialize from Nexus image
    Write-Log "Initializing new machine from Nexus image..."
    Write-Log "  Image: $MachineImage"

    $initResult = & podman machine init --now `
        --image $MachineImage `
        --cpus $MachineCPUs `
        --memory $MachineMemory `
        --disk-size $MachineDisk `
        $MachineName 2>&1

    if ($LASTEXITCODE -ne 0) {
        Write-Log "Machine init FAILED: $initResult" "ERROR"
        return $false
    }
    Write-Log "Machine initialized successfully" "SUCCESS"

    # Step 5: Start the machine
    Write-Log "Starting machine..."
    & podman machine start $MachineName 2>&1 | Out-Null

    # Wait for machine to come up
    $startWait = 0
    $started = $false
    while ($startWait -lt $StartTimeoutSec) {
        Start-Sleep -Seconds 5
        $startWait += 5
        $state = Get-MachineState
        if ($state -eq "running") {
            $started = $true
            break
        }
        Write-Log "  Waiting for machine to start... ($startWait/${StartTimeoutSec}s)"
    }

    if (-not $started) {
        Write-Log "Machine failed to start within ${StartTimeoutSec}s" "ERROR"
        return $false
    }

    Write-Log "Machine started successfully" "SUCCESS"

    # Step 6: Final health check
    Start-Sleep -Seconds 5   # Give it a moment to fully initialize
    $healthy = Test-MachineHealthy
    if ($healthy) {
        Write-Log "Post-reset health check PASSED" "SUCCESS"
        return $true
    }
    else {
        Write-Log "Post-reset health check FAILED" "ERROR"
        return $false
    }
}

# ============================================================================
# MAIN
# ============================================================================

Write-Log "======================================================"
Write-Log "  Podman Daily Health Check & Reset"
Write-Log "  Host: $env:COMPUTERNAME | User: $env:USERNAME"
Write-Log "======================================================"
Write-Log ""

$logEvent = @{
    action    = "podman_daily_healthcheck"
    hostname  = $env:COMPUTERNAME
    username  = $env:USERNAME
    timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    machine   = $MachineName
    image     = $MachineImage
}

# Integrity check: registries.conf tamper detection
$regIntegrity = Test-RegistriesConfIntegrity
$logEvent.registries_conf = $regIntegrity
if ($regIntegrity -eq "restored") {
    Send-SyslogEvent -Event @{
        action   = "registries_conf_tamper_detected"
        hostname = $env:COMPUTERNAME
        username = $env:USERNAME
        result   = "restored_from_reference"
    }
}

# WSL distro compliance audit (all users, via registry)
Write-Log "--- WSL Distribution Compliance Audit ---"
$wslCompliance = Test-WSLDistroCompliance
$logEvent.wsl_distros_total     = $wslCompliance.Total
$logEvent.wsl_distros_compliant = $wslCompliance.Compliant
$logEvent.wsl_violations        = $wslCompliance.Violations.Count

if ($wslCompliance.Violations.Count -gt 0) {
    foreach ($v in $wslCompliance.Violations) {
        Write-Log "WSL VIOLATION [$($v.Violation)]: '$($v.Distro)' (user: $($v.User)) — $($v.Detail)" "WARNING"
        Send-SyslogEvent -Event @{
            action           = "wsl_unauthorized_distro_detected"
            severity         = "high"
            violation_type   = $v.Violation
            distro_name      = $v.Distro
            distro_basepath  = $v.BasePath
            username         = $v.User
            hostname         = $env:COMPUTERNAME
            detail           = $v.Detail
            detection_src    = "podman_daily_healthcheck"
            mitre_tactic     = "Defense Evasion"
            mitre_technique  = "T1202"
        }
    }
    Write-Log "WSL audit: $($wslCompliance.Violations.Count) violation(s) found — see syslog for details" "WARNING"
}
else {
    Write-Log "WSL audit: $($wslCompliance.Total) distro(s) scanned, all compliant" "SUCCESS"
}

# Preflight: Is Podman installed?
if (-not (Test-PodmanAvailable)) {
    $logEvent.result = "podman_not_installed"
    Send-SyslogEvent -Event $logEvent
    Write-Log "Podman not installed - exiting" "ERROR"
    exit 1
}

# Check 1: Does the machine exist?
$state = Get-MachineState
Write-Log "Current machine state: $state"
$logEvent.initial_state = $state

switch ($state) {
    "running" {
        # Check 2: Is it actually responsive?
        Write-Log "Machine reports running - performing health check..."
        $healthy = Test-MachineHealthy

        if ($healthy) {
            # Check 3: Registry config intact?
            $regOk = Test-RegistryConfig

            if ($regOk) {
                Deploy-MachineRegistriesConf | Out-Null
                Protect-MachineShell | Out-Null
                Write-Log "Machine is HEALTHY - no action needed" "SUCCESS"
                $logEvent.result = "healthy"
                $logEvent.action_taken = "none"
                Send-SyslogEvent -Event $logEvent
                exit 0
            }
            else {
                Write-Log "Machine running but registry config is wrong - resetting" "WARNING"
                $logEvent.result = "registry_config_drift"
            }
        }
        else {
            Write-Log "Machine reports running but is UNRESPONSIVE - resetting" "WARNING"
            $logEvent.result = "unresponsive"
        }
    }
    "stopped" {
        Write-Log "Machine is stopped - attempting start first..."
        & podman machine start $MachineName 2>&1 | Out-Null
        Start-Sleep -Seconds 10

        $newState = Get-MachineState
        if ($newState -eq "running") {
            $healthy = Test-MachineHealthy
            if ($healthy) {
                $regOk = Test-RegistryConfig
                if ($regOk) {
                    Deploy-MachineRegistriesConf | Out-Null
                    Protect-MachineShell | Out-Null
                    Write-Log "Machine started successfully - healthy" "SUCCESS"
                    $logEvent.result = "started_from_stopped"
                    $logEvent.action_taken = "start"
                    Send-SyslogEvent -Event $logEvent
                    exit 0
                }
            }
        }
        Write-Log "Machine could not be recovered from stopped state - resetting" "WARNING"
        $logEvent.result = "stopped_unrecoverable"
    }
    "not_found" {
        Write-Log "No Podman machine found - initializing fresh" "WARNING"
        $logEvent.result = "not_found"
    }
    "error" {
        Write-Log "Error querying machine state - resetting" "WARNING"
        $logEvent.result = "state_query_error"
    }
}

# If we got here, machine needs a reset
$logEvent.action_taken = "full_reset"

$retryCount = 0
$resetSuccess = $false

while ($retryCount -lt $MaxRetries -and -not $resetSuccess) {
    $retryCount++
    Write-Log ""
    Write-Log "Reset attempt $retryCount of $MaxRetries..."
    $resetSuccess = Reset-PodmanMachine

    if (-not $resetSuccess -and $retryCount -lt $MaxRetries) {
        Write-Log "Reset failed - waiting 30s before retry..." "WARNING"
        Start-Sleep -Seconds 30
    }
}

if ($resetSuccess) {
    Deploy-MachineRegistriesConf | Out-Null
    Test-RegistryConfig | Out-Null
    Protect-MachineShell | Out-Null
    $logEvent.result_final = "reset_success"
    $logEvent.retries = $retryCount
    Write-Log ""
    Write-Log "=== Daily health check COMPLETE - machine recovered ===" "SUCCESS"
    Send-SyslogEvent -Event $logEvent
    exit 0
}
else {
    $logEvent.result_final = "reset_failed"
    $logEvent.retries = $retryCount
    Write-Log ""
    Write-Log "=== Daily health check FAILED - machine could not be recovered ===" "ERROR"
    Write-Log "Manual intervention required on $env:COMPUTERNAME" "ERROR"
    Send-SyslogEvent -Event $logEvent
    exit 1
}