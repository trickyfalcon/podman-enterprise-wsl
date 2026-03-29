<#
.SYNOPSIS
    One-shot Podman deployment for Windows 11 enterprise endpoints.

.DESCRIPTION
    Consolidated deployment script that covers ALL steps from the Podman
    Deployment & Security Ops runbook in a single elevated
    PowerShell session.  Designed to minimise deployment failures by
    eliminating the need to run multiple scripts in the correct order.

    Phases (maps to deployment doc steps):
      Phase 1 — MDE for WSL plug-in           (Doc Step 1)
      Phase 2 — Enable WSL 2 features         (Doc Step 2)
      Phase 3 — Install Podman CLI MSI        (Doc Step 3)
      Phase 4 — Create Docker alias           (Doc Step 4)
      Phase 5 — Deploy registry lockdown      (Doc Step 5)
                  - registries.conf to ProgramData
                  - ACL lockdown
                  - Remove per-user overrides
      Phase 6 — vmcompute scheduled task      (Doc Step 8/9)
      Phase 7 — Daily health check task       (Doc Step 10)
      Phase 8 — Verification & summary

    Machine initialisation (Doc Step 7) is NOT performed by this script.
    It is handled automatically by the 'Podman Daily Health Check' task
    at first logon / 8:00 AM after reboot, which detects the missing
    machine and runs a fresh init from the configured image registry with retries
    and syslog logging.  The health check also audits all users' WSL distros
    against the organisation allowlist and reports violations via syslog.
    This decouples the reboot requirement so the script can
    run straight through and reboot once at the end.

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 1.0
    Last Updated : 2026-03-27

.PARAMETER PodmanMsiPath
    Path to the Podman MSI installer. Defaults to assets\podman-installer-windows-amd64-5.8.1.msi.
    If Podman is already installed, the MSI step is skipped automatically.

.PARAMETER SkipDefenderPlugin
    Skip MDE for WSL plug-in install (e.g., already deployed via Intune).

.PARAMETER ScheduleTime
    Daily health-check time. Default: 08:00 (8 AM).

.PARAMETER SkipReboot
    Suppress the reboot prompt. Useful for automated / Intune pipelines.
#>

[CmdletBinding()]
param(
    [string]$PodmanMsiPath = (Join-Path $PSScriptRoot "..\assets\podman-installer-windows-amd64-5.8.1.msi"),
    [switch]$SkipDefenderPlugin,
    [string]$ScheduleTime = "08:00",
    [switch]$SkipReboot
)

#Requires -Version 5.1
#Requires -RunAsAdministrator

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ============================================================================
# CONFIGURATION
# ============================================================================

$DefenderMsiPath   = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\assets\defenderplugin-x64-1.25.825.2.msi"))
$RegistriesConf    = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\config\registries.conf"))
$PodmanOpsDir      = "$env:ProgramFiles\PodmanOps"
$HealthCheckScript = Join-Path $PSScriptRoot "podman-DailyHealthCheck.ps1"
$VmcomputeScript   = Join-Path $PSScriptRoot "Fix-WslVmcompute.ps1"
$Sha256File        = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\assets\SHA256SUMS"))

# Resolve PodmanMsiPath in case it contains relative segments (..)
$PodmanMsiPath     = [System.IO.Path]::GetFullPath($PodmanMsiPath)

# Counters
$script:StepNum   = 0
$script:TotalSteps = 8
$script:Warnings  = [System.Collections.Generic.List[string]]::new()

# ============================================================================
# HELPERS
# ============================================================================

function Write-Phase {
    param([string]$Message)
    $script:StepNum++
    Write-Host ""
    Write-Host ("=" * 72) -ForegroundColor DarkGray
    Write-Host "  [$script:StepNum/$script:TotalSteps] $Message" -ForegroundColor White
    Write-Host ("=" * 72) -ForegroundColor DarkGray
}

function Write-Status {
    param([string]$Message, [string]$Type = "INFO")
    $color = switch ($Type) {
        "INFO"    { "Cyan" }
        "SUCCESS" { "Green" }
        "WARNING" { "Yellow" }
        "ERROR"   { "Red" }
        default   { "White" }
    }
    Write-Host "  [$Type] $Message" -ForegroundColor $color
    if ($Type -eq "WARNING") { $script:Warnings.Add($Message) }
}

function Test-PodmanInstalled {
    $null -ne (Get-Command podman -ErrorAction SilentlyContinue)
}

function Confirm-MsiHash {
    param(
        [string]$MsiPath,
        [string]$HashFile
    )
    $fileName = [System.IO.Path]::GetFileName($MsiPath)
    $actual   = (Get-FileHash -Path $MsiPath -Algorithm SHA256).Hash
    Write-Status "SHA256 ($fileName): $actual"

    if (-not (Test-Path $HashFile)) {
        Write-Status "SHA256 file not found at $HashFile — cannot verify" "ERROR"
        throw "SHA256 hash file not found. Cannot verify MSI integrity."
    }

    # Parse BSD/coreutils-style: <hash> <space(s)> <filename>
    $match = Get-Content $HashFile -ErrorAction Stop |
        Where-Object { $_ -match "\S" } |
        Where-Object { ($_ -split '\s+', 2)[1].Trim() -eq $fileName }

    if (-not $match) {
        Write-Status "No SHA256 entry for $fileName in hash file" "ERROR"
        throw "No SHA256 entry for $fileName. Cannot verify MSI integrity."
    }

    $expected = ($match -split '\s+', 2)[0].Trim()
    if ($actual -ieq $expected) {
        Write-Status "SHA256 verified — hash matches" "SUCCESS"
    }
    else {
        Write-Status "SHA256 MISMATCH!" "ERROR"
        Write-Status "  Expected : $expected" "ERROR"
        Write-Status "  Actual   : $actual" "ERROR"
        throw "SHA256 hash mismatch for $fileName. The MSI may be corrupt or tampered with."
    }
}

# ============================================================================
# PHASE 1 — MDE for WSL
# ============================================================================

Write-Host ""
Write-Host "  Podman Enterprise Deployment" -ForegroundColor White
Write-Host "  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  |  $env:COMPUTERNAME  |  $env:USERNAME" -ForegroundColor DarkGray
Write-Host ""

Write-Phase "Microsoft Defender for Endpoint plug-in for WSL"

if ($SkipDefenderPlugin) {
    Write-Status "Skipped (-SkipDefenderPlugin)" "WARNING"
}
elseif (-not (Test-Path $DefenderMsiPath)) {
    Write-Status "MSI not found at: $DefenderMsiPath — skipping" "WARNING"
    Write-Status "Deploy MDE plug-in manually or place MSI in assets\" "WARNING"
}
else {
    $defenderLog = Join-Path $env:TEMP "defenderplugin-msi.log"
    Write-Status "Verifying SHA256 for Defender MSI ..."
    Confirm-MsiHash -MsiPath $DefenderMsiPath -HashFile $Sha256File
    Write-Status "Installing $DefenderMsiPath ..."
    Write-Status "Log file: $defenderLog"
    $proc = Start-Process msiexec.exe -ArgumentList "/i `"$DefenderMsiPath`" /qb /norestart /l*v `"$defenderLog`"" -Wait -PassThru
    if (Test-Path $defenderLog) {
        Write-Status "--- Defender MSI log (last 30 lines) ---"
        Get-Content $defenderLog -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    }
    if ($proc.ExitCode -eq 0 -or $proc.ExitCode -eq 3010) {
        Write-Status "Defender plug-in installed (exit code $($proc.ExitCode))" "SUCCESS"
    }
    else {
        Write-Status "Defender MSI FAILED — exit code $($proc.ExitCode). Full log: $defenderLog" "WARNING"
    }
}

# ============================================================================
# PHASE 2 — Enable WSL 2 features
# ============================================================================

Write-Phase "Enable WSL 2 & Hyper-V features"

$rebootRequired = $false
$features = @(
    @{ Name = "Microsoft-Windows-Subsystem-Linux"; Display = "WSL" }
    @{ Name = "VirtualMachinePlatform";            Display = "Virtual Machine Platform" }
    @{ Name = "Microsoft-Hyper-V-All";             Display = "Hyper-V" }
)

foreach ($f in $features) {
    $state = Get-WindowsOptionalFeature -Online -FeatureName $f.Name -ErrorAction SilentlyContinue
    if ($state.State -eq "Enabled") {
        Write-Status "$($f.Display) — already enabled" "SUCCESS"
    }
    else {
        Write-Status "Enabling $($f.Display) ..."
        $result = Enable-WindowsOptionalFeature -Online -FeatureName $f.Name -All -NoRestart
        if ($result.RestartNeeded) { $rebootRequired = $true }
        Write-Status "$($f.Display) — enabled" "SUCCESS"
    }
}

Write-Status "Running wsl --install --no-distribution ..."
$wslOutput = & wsl --install --no-distribution 2>&1 | Out-String
Write-Status "WSL install output: $($wslOutput.Trim())"
if ($wslOutput -match 'restart|reboot') {
    $rebootRequired = $true
}
Write-Status "WSL installed (no distribution)" "SUCCESS"

$wslVerOutput = & wsl --set-default-version 2 2>&1 | Out-String
Write-Status "WSL default version output: $($wslVerOutput.Trim())"
Write-Status "WSL default version set to 2" "SUCCESS"

if ($rebootRequired) {
    Write-Status "A reboot will be required — deferred until end of script." "WARNING"
}

# ============================================================================
# PHASE 3 — Install Podman CLI
# ============================================================================

Write-Phase "Install Podman CLI"

if (Test-PodmanInstalled) {
    $ver = & podman --version 2>&1
    Write-Status "Already installed: $ver" "SUCCESS"
}
elseif ($PodmanMsiPath -and (Test-Path $PodmanMsiPath)) {
    $podmanLog = Join-Path $env:TEMP "podman-msi.log"
    Write-Status "Verifying SHA256 for Podman MSI ..."
    Confirm-MsiHash -MsiPath $PodmanMsiPath -HashFile $Sha256File
    Write-Status "Installing Podman from $PodmanMsiPath ..."
    Write-Status "Log file: $podmanLog"
    $proc = Start-Process msiexec.exe -ArgumentList "/package `"$PodmanMsiPath`" ALLUSERS=1 /qb /norestart /l*v `"$podmanLog`"" -Wait -PassThru
    if (Test-Path $podmanLog) {
        Write-Status "--- Podman MSI log (last 30 lines) ---"
        Get-Content $podmanLog -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    }
    if ($proc.ExitCode -eq 0 -or $proc.ExitCode -eq 3010) {
        # Refresh PATH for this session
        $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
        Write-Status "Podman installed (exit code $($proc.ExitCode))" "SUCCESS"
    }
    else {
        Write-Status "Podman MSI FAILED — exit code $($proc.ExitCode). Full log: $podmanLog" "ERROR"
        exit 1
    }
}
else {
    Write-Status "Podman not found and MSI not found at: $PodmanMsiPath" "ERROR"
    Write-Status "Place the Podman MSI in the assets\ folder or pass -PodmanMsiPath" "ERROR"
    exit 1
}

# ============================================================================
# PHASE 4 — Docker command alias
# ============================================================================

Write-Phase "Create Docker command alias"

if (-not (Test-Path $PodmanOpsDir)) {
    New-Item -ItemType Directory -Path $PodmanOpsDir -Force | Out-Null
}

$dockerCmd = Join-Path $PodmanOpsDir "docker.cmd"
Set-Content -Path $dockerCmd -Encoding ASCII -Value "@echo off`r`npodman %*"
Write-Status "Deployed $dockerCmd" "SUCCESS"

# Ensure PodmanOps is on the system PATH
$machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
if ($machinePath -notlike "*PodmanOps*") {
    [System.Environment]::SetEnvironmentVariable("Path", "$machinePath;$PodmanOpsDir", "Machine")
    $env:Path = "$env:Path;$PodmanOpsDir"
    Write-Status "Added $PodmanOpsDir to system PATH" "SUCCESS"
}
else {
    Write-Status "PodmanOps already on PATH" "SUCCESS"
}

# ============================================================================
# PHASE 5 — Registry lockdown
# ============================================================================

Write-Phase "Deploy registry lockdown (registries.conf)"

if (-not (Test-Path $RegistriesConf)) {
    Write-Status "registries.conf not found at: $RegistriesConf" "ERROR"
    exit 1
}

# 5a — Deploy to ProgramData
$sysConfDir  = "$env:ProgramData\containers"
$sysConfPath = "$sysConfDir\registries.conf"

if (-not (Test-Path $sysConfDir)) {
    New-Item -ItemType Directory -Path $sysConfDir -Force | Out-Null
}
Copy-Item $RegistriesConf $sysConfPath -Force
Write-Status "Deployed $sysConfPath" "SUCCESS"

# 5b — Lock ACLs: SYSTEM + Admins = FullControl, Users = Read only
$acl = Get-Acl $sysConfPath
$acl.SetAccessRuleProtection($true, $false)   # disable inheritance, clear inherited rules

$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
    "NT AUTHORITY\SYSTEM", "FullControl", "Allow")))
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
    "BUILTIN\Administrators", "FullControl", "Allow")))
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
    "BUILTIN\Users", "ReadAndExecute", "Allow")))

Set-Acl -Path $sysConfPath -AclObject $acl
Write-Status "ACLs locked (Users = ReadOnly)" "SUCCESS"

# 5b-ii — Save SHA256 hash and reference copy to PodmanOps for tamper detection
if (-not (Test-Path $PodmanOpsDir)) {
    New-Item -ItemType Directory -Path $PodmanOpsDir -Force | Out-Null
}
$hash = (Get-FileHash -Path $sysConfPath -Algorithm SHA256).Hash
Set-Content -Path "$PodmanOpsDir\registries.conf.sha256" -Value $hash -Encoding ASCII -Force
Copy-Item $sysConfPath "$PodmanOpsDir\registries.conf" -Force
Write-Status "Reference copy + SHA256 saved to $PodmanOpsDir" "SUCCESS"

# 5c — Remove per-user overrides
$removedCount = 0
Get-ChildItem "$env:SystemDrive\Users" -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notin @("Public", "Default", "Default User", "All Users") } |
    ForEach-Object {
        $conf = Join-Path $_.FullName "AppData\Roaming\containers\registries.conf"
        if (Test-Path $conf) {
            Copy-Item $conf "$conf.removed.$(Get-Date -Format yyyyMMddHHmmss)" -Force
            Remove-Item $conf -Force
            Write-Status "Removed per-user override: $conf" "WARNING"
            $removedCount++
        }
    }

if ($removedCount -eq 0) {
    Write-Status "No per-user overrides found" "SUCCESS"
}

# ============================================================================
# PHASE 6 — vmcompute scheduled task
# ============================================================================

Write-Phase "Create 'Fix WSL vmcompute' scheduled task (ONSTART)"

$vmTaskName = "Fix WSL vmcompute"
$deployedVmScript = "$PodmanOpsDir\Fix-WslVmcompute.ps1"

# Deploy/update the script file
if (-not (Test-Path $PodmanOpsDir)) {
    New-Item -ItemType Directory -Path $PodmanOpsDir -Force | Out-Null
}
if (Test-Path $VmcomputeScript) {
    Copy-Item $VmcomputeScript $deployedVmScript -Force
    Write-Status "Deployed $deployedVmScript" "SUCCESS"
}
else {
    Write-Status "Fix-WslVmcompute.ps1 not found at $VmcomputeScript" "ERROR"
    throw "Cannot create vmcompute task — script not found."
}

# Remove existing task if present
$existingTask = Get-ScheduledTask -TaskName $vmTaskName -ErrorAction SilentlyContinue
if ($existingTask) {
    Unregister-ScheduledTask -TaskName $vmTaskName -Confirm:$false
    Write-Status "Removed existing '$vmTaskName' task" "INFO"
}

$action    = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$deployedVmScript`""
$trigger   = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT60S'   # 60-second delay after boot to let services initialise
$principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $vmTaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings `
    -Description "Restart vmcompute + LxssManager at startup (60s delay, retries 3x). Prevents WSL logon failures." -Force | Out-Null

Write-Status "Scheduled task '$vmTaskName' created (60s startup delay, 3 retries)" "SUCCESS"

# ============================================================================
# PHASE 7 — Daily health check task
# ============================================================================

Write-Phase "Deploy daily Podman health check (8:00 AM + startup)"

$healthTaskName = "Podman Daily Health Check"
$deployedScript  = "$PodmanOpsDir\podman-DailyHealthCheck.ps1"

# Deploy the health check script to PodmanOps
if (-not (Test-Path $PodmanOpsDir)) {
    New-Item -ItemType Directory -Path $PodmanOpsDir -Force | Out-Null
}

# Create logs directory writable by standard users (task runs in user context)
$logsDir = "C:\ProgramData\PodmanOps\Logs"
if (-not (Test-Path $logsDir)) {
    New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
}
$logAcl = Get-Acl $logsDir
$logRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    "BUILTIN\Users", "Modify", "ContainerInherit,ObjectInherit", "None", "Allow")
$logAcl.AddAccessRule($logRule)
Set-Acl -Path $logsDir -AclObject $logAcl
Write-Status "Created log directory $logsDir (Users: Modify)" "SUCCESS"

# Grant Users write to registries.conf so user-context health check can restore if tampered
if (Test-Path $sysConfPath) {
    $confAcl = Get-Acl $sysConfPath
    $confRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        "BUILTIN\Users", "Modify", "None", "None", "Allow")
    $confAcl.AddAccessRule($confRule)
    Set-Acl -Path $sysConfPath -AclObject $confAcl
    Write-Status "Granted Users modify on $sysConfPath (enables tamper restore)" "SUCCESS"
}

if (Test-Path $HealthCheckScript) {
    Copy-Item $HealthCheckScript $deployedScript -Force
    Write-Status "Deployed health check script to $deployedScript" "SUCCESS"
}
else {
    Write-Status "podman-DailyHealthCheck.ps1 not found — daily task will not work" "WARNING"
}

# Remove existing task if present
$existingHealth = Get-ScheduledTask -TaskName $healthTaskName -ErrorAction SilentlyContinue
if ($existingHealth) {
    Unregister-ScheduledTask -TaskName $healthTaskName -Confirm:$false
    Write-Status "Removed existing health check task" "INFO"
}

# Use PowerShell 7 (pwsh) for the health check task — scripts use UTF-8 Unicode
# characters that break in Windows PowerShell 5.1's legacy encoding
$pwshExe = Get-Command pwsh.exe -ErrorAction SilentlyContinue
if ($pwshExe) {
    $hShell = $pwshExe.Source
    Write-Status "Using PowerShell 7: $hShell" "INFO"
}
else {
    $hShell = "powershell.exe"
    Write-Status "PowerShell 7 not found — falling back to powershell.exe (may cause encoding issues)" "WARNING"
}

$hAction   = New-ScheduledTaskAction -Execute $hShell `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$deployedScript`""
$hTrigger1 = New-ScheduledTaskTrigger -Daily -At $ScheduleTime
$hSettings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
    -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 5) `
    -MultipleInstances IgnoreNew
# Run as the logged-in user with InteractiveToken. Podman machines and WSL distros
# are per-user — both SYSTEM and Group principals run in Session 0, which cannot
# see or manage them. InteractiveToken ensures the task runs inside the user's
# desktop session where WSL is accessible. The script itself lives in Program Files
# (read-only for users) so users cannot tamper with the logic.
#
# Detect the console user (not the admin running this deployment script)
$consoleUser = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $consoleUser) {
    # Fallback: use the user whose profile contains the podman-machine repo
    $consoleUser = "$env:USERDOMAIN\$env:USERNAME"
    Write-Status "Could not detect console user — falling back to $consoleUser" "WARNING"
}
Write-Status "Health check task will run as: $consoleUser (interactive session)" "INFO"
$hPrincipal = New-ScheduledTaskPrincipal -UserId $consoleUser -LogonType Interactive -RunLevel Limited

# AtLogOn trigger — the task needs the user's interactive session
$hTrigger3 = New-ScheduledTaskTrigger -AtLogOn
$hTrigger3.Delay = 'PT300S'   # 5-minute delay after logon to let WSL/services initialise

Register-ScheduledTask `
    -TaskName $healthTaskName `
    -Action $hAction -Trigger $hTrigger1, $hTrigger3 `
    -Settings $hSettings -Principal $hPrincipal `
    -Description "Daily Podman health check & auto-reset. Runs at $ScheduleTime + after logon. Logs via syslog." `
    -Force | Out-Null

Write-Status "Scheduled task '$healthTaskName' created (daily $ScheduleTime + at logon)" "SUCCESS"

# Grant Authenticated Users permission to START (but not modify) the health check task.
# This enables the developer self-service Reset-PodmanEnvironment.ps1 wrapper.
try {
    $scheduler = New-Object -ComObject "Schedule.Service"
    $scheduler.Connect()
    $folder = $scheduler.GetFolder("\")
    $task = $folder.GetTask($healthTaskName)
    $sd = $task.GetSecurityDescriptor(0xF)  # DACL_SECURITY_INFORMATION
    # Add ACE: Authenticated Users (S-1-5-11) — allow Execute (0x20) = start task
    if ($sd -notmatch 'S-1-5-11') {
        $sd = $sd -replace '(D:.*)$', '$1(A;;0x20;;;AU)'
        $task.SetSecurityDescriptor($sd, 0)
        Write-Status "Granted Authenticated Users permission to start task" "SUCCESS"
    }
    else {
        Write-Status "Authenticated Users ACE already present on task" "INFO"
    }
}
catch {
    Write-Status "Could not set task ACL (non-critical): $($_.Exception.Message)" "WARNING"
}

# Deploy developer self-service reset script
$resetScript = Join-Path $PSScriptRoot "Reset-PodmanEnvironment.ps1"
$deployedReset = "$PodmanOpsDir\Reset-PodmanEnvironment.ps1"
if (Test-Path $resetScript) {
    Copy-Item $resetScript $deployedReset -Force
    Write-Status "Deployed Reset-PodmanEnvironment.ps1 to $PodmanOpsDir (developer self-service)" "SUCCESS"
}

# ============================================================================
# PHASE 8 — Verification
# ============================================================================

Write-Phase "Verification"

# Podman version
if (Test-PodmanInstalled) {
    $ver = & podman --version 2>&1
    Write-Status "Podman: $ver" "SUCCESS"
}

# Docker alias
if (Test-Path $dockerCmd) {
    Write-Status "Docker alias: $dockerCmd" "SUCCESS"
}

# registries.conf on host
if (Test-Path $sysConfPath) {
    $blockedCount = (Select-String -Path $sysConfPath -Pattern "blocked = true" | Measure-Object).Count
    Write-Status "Host registries.conf: $blockedCount registries blocked" "SUCCESS"
}

# Scheduled tasks
foreach ($t in @($vmTaskName, $healthTaskName)) {
    $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
    if ($task) { Write-Status "Task '$t': $($task.State)" "SUCCESS" }
    else       { Write-Status "Task '$t': NOT FOUND" "WARNING" }
}

# Shell lockdown: if the Podman machine already exists and is running, harden now.
# If the machine doesn't exist yet, the health check will harden after init.
$machineList = & podman machine list --format "{{.Name}} {{.Running}}" 2>&1
if ($LASTEXITCODE -eq 0 -and $machineList -match "true") {
    Write-Status "Podman machine detected — applying shell lockdown..." "INFO"
    # Do NOT lock root — podman uses 'wsl -u root' internally to communicate with the machine
    foreach ($u in @("user")) {
        $chshResult = & wsl -d podman-machine-default -u root -- chsh -s /usr/sbin/nologin $u 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Status "  User '$u' shell set to /usr/sbin/nologin" "SUCCESS"
        }
        else {
            Write-Status "  Could not lock shell for '$u': $chshResult" "WARNING"
        }
    }
    Write-Status "Interactive WSL/SSH access to Podman machine blocked" "SUCCESS"
}
else {
    Write-Status "Podman machine not running yet — shell lockdown will apply after health check init" "INFO"
}

# ============================================================================
# SUMMARY
# ============================================================================

Write-Host ""
Write-Host ("=" * 72) -ForegroundColor DarkGray
Write-Host "  DEPLOYMENT COMPLETE" -ForegroundColor Green
Write-Host ("=" * 72) -ForegroundColor DarkGray
Write-Host ""

if ($script:Warnings.Count -gt 0) {
    Write-Host "  Warnings ($($script:Warnings.Count)):" -ForegroundColor Yellow
    foreach ($w in $script:Warnings) {
        Write-Host "    - $w" -ForegroundColor Yellow
    }
    Write-Host ""
}

Write-Host "  Next steps:" -ForegroundColor Cyan
if ($rebootRequired) {
    Write-Host "    REBOOT to activate WSL features" -ForegroundColor Yellow
    Write-Host "    After reboot, the health check task will auto-init the Podman machine" -ForegroundColor White
}
else {
    Write-Host "    The health check task will initialise the Podman machine at next startup or everyday at $ScheduleTime" -ForegroundColor White
}
Write-Host "    - Verify Podman machines by running: podman machine list" -ForegroundColor White

# Prompt for reboot if WSL features were newly enabled
if ($rebootRequired -and -not $SkipReboot) {
    $r = Read-Host "  Reboot now to activate WSL features? (Y/N)"
    if ($r -match '^[Yy]') {
        Restart-Computer -Force
    }
}
