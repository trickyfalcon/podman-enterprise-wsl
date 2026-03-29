# Podman Operations & Support Guide

**Author:** Mohammed Ali (github.com/trickyfalcon)  
**Last Updated:** 2026-03-27  
**Audience:** IT Operations, Support Teams

---

## 1. Scheduled Tasks — Quick Reference

| Task Name | Trigger | Runs As | Script Location |
|-----------|---------|---------|-----------------|
| **Fix WSL vmcompute** | System startup (60s delay) | SYSTEM | `C:\Program Files\PodmanOps\Fix-WslVmcompute.ps1` |
| **Podman Daily Health Check** | Daily at 8:00 AM + system startup | SYSTEM | `C:\Program Files\PodmanOps\podman-DailyHealthCheck.ps1` |

---

## 2. Check Task Status

### View both tasks

```powershell
Get-ScheduledTask -TaskName "Fix WSL vmcompute", "Podman Daily Health Check" |
    Format-Table TaskName, State, TaskPath -AutoSize
```

### View last run result

```powershell
Get-ScheduledTaskInfo -TaskName "Fix WSL vmcompute" | Format-List TaskName, LastRunTime, LastTaskResult
Get-ScheduledTaskInfo -TaskName "Podman Daily Health Check" | Format-List TaskName, LastRunTime, LastTaskResult
```

Common `LastTaskResult` codes:

| Code (Hex) | Code (Decimal) | Meaning |
|------------|----------------|---------|
| `0x0` | 0 | Success |
| `0x1` | 1 | Script returned error / exit 1 |
| `0x41301` | 267009 | Task is currently running |
| `0x41303` | 267011 | Task has never run |
| `0x41306` | 267014 | Task was terminated |
| `0x41325` | 267045 | Task stopped by user |
| `0x800710E0` | 2147942528 | Operator or admin refused the request |
| `0x80071AA0` | 2147946720 | Task needs user interaction but can't get it |
| `0x8007041F` | 2147750687 | Service dependency failed to start |

### Readable last-run check

```powershell
"Fix WSL vmcompute", "Podman Daily Health Check" | ForEach-Object {
    $info = Get-ScheduledTaskInfo -TaskName $_ -ErrorAction SilentlyContinue
    if ($info) { "{0} | Last: {1} | Result: 0x{2:X} ({2})" -f $_, $info.LastRunTime, $info.LastTaskResult }
}
```

### Manually trigger a task

```powershell
# Run health check now (must be elevated)
Start-ScheduledTask -TaskName "Podman Daily Health Check"

# Run vmcompute fix now
Start-ScheduledTask -TaskName "Fix WSL vmcompute"
```

---

## 3. Check Logs

### Health check log files

Logs are written to the current SYSTEM temp directory:

```powershell
# Find today's log
Get-ChildItem "$env:TEMP\PodmanLogs\podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log" -ErrorAction SilentlyContinue

# View latest log
Get-ChildItem "$env:TEMP\PodmanLogs\*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1 |
    ForEach-Object { Get-Content $_.FullName }
```

> **Note:** When the health check runs as SYSTEM, `$env:TEMP` resolves to
> `C:\Windows\Temp`. When run interactively, it's your user TEMP folder.
> Check both locations if you can't find logs.

```powershell
# Check SYSTEM temp (most common for scheduled tasks)
Get-ChildItem "C:\Windows\Temp\PodmanLogs\*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 3

# Check user temp
Get-ChildItem "$env:LOCALAPPDATA\..\Local\Temp\PodmanLogs\*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 3
```

### vmcompute task logs

`Fix-WslVmcompute.ps1` does **not** write its own log. Check Task Scheduler history:

```powershell
# Enable task history (one-time, requires elevation)
wevtutil set-log Microsoft-Windows-TaskScheduler/Operational /enabled:true

# Query recent vmcompute task events
Get-WinEvent -FilterHashtable @{
    LogName = 'Microsoft-Windows-TaskScheduler/Operational'
    Data    = 'Fix WSL vmcompute'
} -MaxEvents 10 | Format-Table TimeCreated, Id, Message -Wrap
```

### Syslog events (Splunk)

All health check and WSL compliance events are sent via syslog (UDP 5535):

```spl
# Health check events
index=your_index sourcetype="podman:healthcheck"
| table _time hostname machine result action_taken
| sort - _time

# WSL distro violations
index=your_index sourcetype="wsl:compliance"
| table _time hostname username distro_name violation_type action_result
| sort - _time
```

---

## 4. Troubleshooting

### 4.1 Podman machine won't start

**Symptoms:** `podman machine list` shows "Stopped", `podman machine start` hangs or errors.

```powershell
# Check state
podman machine list

# Try restarting WSL services
Restart-Service vmcompute -Force
Restart-Service LxssManager -Force

# Try starting again
podman machine start

# Nuclear option — full reset and re-init from Nexus
podman machine stop podman-machine-default 2>$null
podman machine reset -f
podman machine init --provider=wsl `
    --image "https://registry.example.com/repository/raw-releases/bin/podman/machine-os-wsl/latest/podman-machine.x86_64.wsl.tar.zst" `
    --cpus 2 --memory 2048 --disk-size 15 podman-machine-default
podman machine start podman-machine-default
```

### 4.2 WSL not working after boot

**Symptoms:** `wsl --list` hangs, `podman machine start` fails with connection errors.

```powershell
# Check service status
Get-Service vmcompute, LxssManager | Format-Table Name, Status, StartType

# Restart services (the scheduled task does this automatically)
wsl --shutdown
Restart-Service vmcompute -Force
Restart-Service LxssManager -Force

# Verify WSL works
wsl --list --verbose
```

If services are missing entirely, Windows features may not be enabled:

```powershell
Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux, VirtualMachinePlatform, Microsoft-Hyper-V-All |
    Format-Table FeatureName, State
```

### 4.3 Scheduled task not found

**Symptoms:** Task doesn't appear in Task Scheduler or `Get-ScheduledTask` returns nothing.

```powershell
# Re-run deployment to recreate tasks
# (both tasks are always recreated — safe to re-run)
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

### 4.4 Script file missing from PodmanOps

**Symptoms:** Task exists but `LastTaskResult` = 1, and the script file is missing.

```powershell
# Check what's actually deployed
Get-ChildItem "$env:ProgramFiles\PodmanOps" | Format-Table Name, LastWriteTime

# Re-run deployment (always re-deploys scripts and recreates tasks)
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

### 4.5 registries.conf tampered or missing

**Symptoms:** `podman pull` uses Docker Hub instead of Nexus, or pulls fail with TLS errors.

```powershell
# Check current config
podman info --format "{{range .Registries.Search}}{{.}} {{end}}"

# Verify the file exists and isn't modified
$deployed = "$env:ProgramData\containers\registries.conf"
$ref      = "$env:ProgramFiles\PodmanOps\registries.conf"
$hashFile = "$env:ProgramFiles\PodmanOps\registries.conf.sha256"

"Deployed exists : $(Test-Path $deployed)"
"Reference exists: $(Test-Path $ref)"
"Expected hash   : $(Get-Content $hashFile -ErrorAction SilentlyContinue)"
"Actual hash     : $((Get-FileHash $deployed -ErrorAction SilentlyContinue).Hash)"

# Manual restore from reference
Copy-Item $ref $deployed -Force
```

The health check detects tampered `registries.conf` automatically and restores it.

### 4.6 Per-user registries.conf overriding system config

**Symptoms:** One user's `podman pull` behaves differently from others.

```powershell
# Find per-user overrides (should not exist)
Get-ChildItem "C:\Users\*\AppData\Roaming\containers\registries.conf" -ErrorAction SilentlyContinue

# Remove them
Get-ChildItem "C:\Users\*\AppData\Roaming\containers\registries.conf" -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-Item $_.FullName -Force; "Removed: $($_.FullName)" }
```

### 4.7 Podman not in PATH

**Symptoms:** `podman` command not found, but it's installed.

```powershell
# Check if Podman is installed
Get-ItemProperty "HKLM:\SOFTWARE\Red Hat\Podman" -ErrorAction SilentlyContinue | Select-Object InstallDir

# Check PATH
$env:Path -split ';' | Where-Object { $_ -match 'podman|PodmanOps' }

# PodmanOps should be on PATH (for docker.cmd alias)
# If missing, re-run deployment or add manually:
$p = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
if ($p -notlike "*PodmanOps*") {
    [System.Environment]::SetEnvironmentVariable("Path", "$p;$env:ProgramFiles\PodmanOps", "Machine")
}
```

### 4.8 MDE for WSL plug-in not working

**Symptoms:** Defender not scanning inside WSL distros.

```powershell
# Check if the plug-in MSI is installed
Get-CimInstance Win32_Product | Where-Object { $_.Name -match "Defender.*WSL|MDE.*WSL" } |
    Select-Object Name, Version, InstallDate

# Re-install from assets
msiexec /i "assets\defenderplugin-x64-1.25.825.2.msi" /qb /norestart
```

### 4.9 Syslog events not reaching SIEM

**Symptoms:** No events in your SIEM index.

```powershell
# Test network connectivity to syslog server
Test-NetConnection syslog.example.com -Port 5535 -InformationLevel Quiet

# Send a test syslog message
$udp = [System.Net.Sockets.UdpClient]::new()
$msg = "<14>1 $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssZ') $env:COMPUTERNAME podman-ops-test - - - {""test"":true}"
$bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
$udp.Send($bytes, $bytes.Length, "syslog.example.com", 5535)
$udp.Close()
"Test message sent — check your SIEM for sourcetype=podman:ops-test"
```

Check your network filter isn't blocking outbound UDP 5535.

### 4.10 SHA256 verification fails during deployment

**Symptoms:** `Deploy-Podman.ps1` throws "SHA256 hash mismatch".

```powershell
# Check the hash file
Get-Content "assets\SHA256SUMS"

# Compute actual hash of your MSI
(Get-FileHash "assets\podman-installer-windows-amd64-5.8.1.msi").Hash
(Get-FileHash "assets\defenderplugin-x64-1.25.825.2.msi").Hash

# Update SHA256SUMS if you've downloaded a new MSI version
# Format: <hash>  <filename>
```

---

## 5. Full Diagnostic — Copy-Paste Block

Run this as Administrator to capture the full state:

```powershell
Write-Host "=== Podman Ops Diagnostic ===" -ForegroundColor Cyan

Write-Host "`n--- Podman ---"
podman --version 2>&1
podman machine list 2>&1
podman info --format "Registries: {{range .Registries.Search}}{{.}} {{end}}" 2>&1

Write-Host "`n--- WSL ---"
wsl --list --verbose 2>&1
Get-Service vmcompute, LxssManager | Format-Table Name, Status, StartType

Write-Host "`n--- Scheduled Tasks ---"
Get-ScheduledTask -TaskName "Fix WSL vmcompute", "Podman Daily Health Check" -ErrorAction SilentlyContinue |
    Format-Table TaskName, State -AutoSize
"Fix WSL vmcompute" , "Podman Daily Health Check" | ForEach-Object {
    $info = Get-ScheduledTaskInfo -TaskName $_ -ErrorAction SilentlyContinue
    if ($info) { "  $_ | Last: $($info.LastRunTime) | Result: 0x{0:X}" -f $info.LastTaskResult }
}

Write-Host "`n--- PodmanOps Directory ---"
Get-ChildItem "$env:ProgramFiles\PodmanOps" -ErrorAction SilentlyContinue |
    Format-Table Name, Length, LastWriteTime

Write-Host "`n--- registries.conf ---"
$ref = "$env:ProgramFiles\PodmanOps\registries.conf.sha256"
$sys = "$env:ProgramData\containers\registries.conf"
"Reference hash: $(Get-Content $ref -ErrorAction SilentlyContinue)"
"Current hash  : $((Get-FileHash $sys -ErrorAction SilentlyContinue).Hash)"

Write-Host "`n--- Windows Features ---"
Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux, VirtualMachinePlatform, Microsoft-Hyper-V-All 2>$null |
    Format-Table FeatureName, State

Write-Host "`n--- PATH (Podman-related) ---"
$env:Path -split ';' | Where-Object { $_ -match 'podman|PodmanOps' }

Write-Host "`n--- Health Check Log (latest) ---"
$log = Get-ChildItem "C:\Windows\Temp\PodmanLogs\*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($log) { "Log: $($log.FullName)"; Get-Content $log.FullName -Tail 20 } else { "No logs found" }
```

---

## 6. Redeployment (Safe Re-Run)

`Deploy-Podman.ps1` is idempotent — it always redeploys scripts and recreates tasks. Safe to re-run:

```powershell
# Full redeploy (skips MSI install if Podman already installed)
.\scripts\Deploy-Podman.ps1

# Skip Defender plug-in (already deployed via Intune)
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin

# Suppress reboot prompt (for automation)
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin -SkipReboot
```

### What re-running does

| Component | Behaviour on Re-Run |
|-----------|-------------------|
| MDE plug-in MSI | Re-installs (idempotent) |
| Windows features | Skips if already enabled |
| Podman MSI | Skips if `podman` is in PATH |
| docker.cmd alias | Skips if file exists |
| PodmanOps PATH | Skips if already on PATH |
| registries.conf | Always redeployed + ACLs reset |
| Fix WSL vmcompute task | Removed and recreated |
| Health check task | Removed and recreated |
| Scripts in PodmanOps | Always overwritten with latest |

---

## 7. Version & Downloads

| Component | Version | Download |
|-----------|---------|----------|
| **Podman MSI** | 5.8.1 | [podman-installer-windows-amd64-5.8.1.msi](https://github.com/containers/podman/releases/download/v5.8.1/podman-installer-windows-amd64-5.8.1.msi) |
| **Machine Image** | latest | Configure `$MachineImage` in the health check script to point to your internal image host |
| **MDE for WSL** | 1.25.825.2 | `assets\defenderplugin-x64-1.25.825.2.msi` |
