# Podman for Windows — Tech Support Guide

**Author:** Mohammed Ali (github.com/trickyfalcon)  
**License:** MIT  
**Last Updated:** 2026-03-28  
**Audience:** IT Operations, Support Teams

---

## Table of Contents

1. [Overview](#1-overview)
2. [Prerequisites](#2-prerequisites)
3. [Installation (First-Time Setup)](#3-installation-first-time-setup)
4. [What Gets Deployed](#4-what-gets-deployed)
5. [Post-Install Verification](#5-post-install-verification)
6. [Scheduled Tasks](#6-scheduled-tasks)
7. [Log Locations](#7-log-locations)
8. [Developer Self-Service Reset](#8-developer-self-service-reset)
9. [Common Support Scenarios](#9-common-support-scenarios)
10. [Manual Reset (Admin)](#10-manual-reset-admin)
11. [Updating Deployed Scripts](#11-updating-deployed-scripts)
12. [Security Model](#12-security-model)
13. [Uninstall / Rollback](#13-uninstall--rollback)

---

## 1. Overview

Podman is a container runtime deployed to developer workstations as an alternative to Docker Desktop. It runs on **Windows 11 with WSL 2** and pulls container images exclusively from the internal **registry** (no Docker Hub, no public registries).

The deployment is fully automated via a single PowerShell script. After installation, a daily health check task keeps the environment healthy — if the Podman machine breaks, it auto-resets from the configured image registry. Developers can also trigger a self-service reset without calling support.

**Key components:**

| Component | Purpose |
|-----------|---------|
| Podman CLI | Container runtime (installed via MSI) |
| WSL 2 | Linux subsystem that hosts the Podman machine |
| Podman machine | Fedora-based WSL distro that runs containers |
| registries.conf | Forces all image pulls through internal registry |
| Daily health check | Scheduled task that verifies and auto-repairs the environment |
| Reset-PodmanEnvironment | Developer self-service reset command |

---

## 2. Prerequisites

Before running the deployment script, ensure the target machine has:

- **Windows 11** (22H2 or later)
- **PowerShell 7 (pwsh)** — all scripts must run in PowerShell 7, NOT Windows PowerShell 5.1 (see [Known Issues](#known-issues--powershell-51-is-not-supported))
- **Administrator access** (for the install only — daily use requires no admin)
- **Network access** to `registry.example.com` (for container images)
- **Network access** to `syslog.example.com` UDP 5535 (for syslog)
- **Podman MSI** — pre-staged or available at install time

> **Note:** WSL 2 and Hyper-V are enabled automatically by the deployment script. A reboot is required if they were not previously enabled.

---

## 3. Installation (First-Time Setup)

### Step 1: Clone the repository

```powershell
git clone https://github.com/trickyfalcon/wsl-podman-security.git
cd wsl-podman-security
```

### Step 2: Run the deployment script (as Administrator)

```powershell
# If Podman MSI is already installed:
.\scripts\Deploy-Podman.ps1

# If Podman MSI needs to be installed (provide path):
.\scripts\Deploy-Podman.ps1 -PodmanMsiPath "C:\path\to\podman-installer-windows-amd64.msi"
```

**Available parameters:**

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-PodmanMsiPath` | `assets\podman-installer-windows-amd64-5.8.1.msi` | Path to the Podman MSI installer |
| `-SkipDefenderPlugin` | `$false` | Skip Microsoft Defender for Endpoint WSL plug-in |
| `-ScheduleTime` | `08:00` | When the daily health check runs |
| `-SkipReboot` | `$false` | Suppress reboot prompt (for Intune/SCCM automation) |

### Step 3: Reboot (if prompted)

If WSL features were newly enabled, the script will prompt for a reboot at the end. **No re-run is needed** — after reboot, the health check task automatically initializes the Podman machine.

### What the script does (8 Phases)

| Phase | What Happens |
|-------|-------------|
| 1 | Install MDE for WSL plug-in |
| 2 | Enable WSL 2, Virtual Machine Platform, Hyper-V |
| 3 | Install Podman CLI from MSI |
| 4 | Create `docker.cmd` alias, add PodmanOps to system PATH |
| 5 | Deploy `registries.conf` with SHA256 hash + ACL lockdown |
| 6 | Create "Fix WSL vmcompute" startup task (SYSTEM) |
| 7 | Create "Podman Daily Health Check" task + log directory + ACLs |
| 8 | Verify everything, apply shell lockdown if machine exists |

> **Machine init is NOT in the deployment script.** The health check task detects the missing machine at first logon and runs `podman machine init` from the configured image registry automatically.

---

## 4. What Gets Deployed

### Files

| Path | Purpose |
|------|---------|
| `C:\Program Files\PodmanOps\podman-DailyHealthCheck.ps1` | Daily health check + auto-reset script |
| `C:\Program Files\PodmanOps\Fix-WslVmcompute.ps1` | WSL service restart at boot |
| `C:\Program Files\PodmanOps\Reset-PodmanEnvironment.ps1` | Developer self-service reset wrapper |
| `C:\Program Files\PodmanOps\docker.cmd` | Docker alias → Podman |
| `C:\Program Files\PodmanOps\registries.conf` | Reference copy (for tamper restore) |
| `C:\Program Files\PodmanOps\registries.conf.sha256` | Known-good hash |
| `C:\ProgramData\containers\registries.conf` | Live registry config (SHA256-verified) |
| `C:\ProgramData\PodmanOps\Logs\` | Health check + vmcompute log files |

### ACLs

| Path | Permissions |
|------|-------------|
| `C:\Program Files\PodmanOps\` | Admins: Full, Users: Read + Execute |
| `C:\ProgramData\PodmanOps\Logs\` | Users: Modify (write logs) |
| `C:\ProgramData\containers\registries.conf` | Users: Modify (tamper restore) |

### Scheduled Tasks

| Task | Trigger | Runs As | Purpose |
|------|---------|---------|---------|
| **Fix WSL vmcompute** | System startup (60s delay) | SYSTEM | Restart `vmcompute` + `LxssManager` services |
| **Podman Daily Health Check** | Daily at 8:00 AM + at logon (5 min delay) | Logged-in user (interactive) | Full health check, auto-reset, shell lockdown |

---

## 5. Post-Install Verification

Run these after installation (or after reboot) to confirm everything is working:

```powershell
# 1. Podman installed and in PATH
podman --version

# 2. Docker alias works
docker --version

# 3. Machine exists and is running
podman machine list

# 4. Registry config is correct (should show internal registry)
podman info --format "{{range .Registries.Search}}{{.}} {{end}}"

# 5. Scheduled tasks exist
Get-ScheduledTask -TaskName "Fix WSL vmcompute", "Podman Daily Health Check" |
    Format-Table TaskName, State -AutoSize

# 6. registries.conf integrity
$expected = Get-Content "$env:ProgramFiles\PodmanOps\registries.conf.sha256"
$actual   = (Get-FileHash "$env:ProgramData\containers\registries.conf" -Algorithm SHA256).Hash
if ($expected.Trim() -eq $actual) { "registries.conf: OK" } else { "registries.conf: TAMPERED" }

# 7. Scripts deployed
Get-ChildItem "$env:ProgramFiles\PodmanOps" | Format-Table Name, LastWriteTime
```

---

## 6. Scheduled Tasks

### Checking task status

```powershell
# Quick status
"Fix WSL vmcompute", "Podman Daily Health Check" | ForEach-Object {
    $info = Get-ScheduledTaskInfo -TaskName $_ -ErrorAction SilentlyContinue
    if ($info) { "{0} | Last: {1} | Result: 0x{2:X}" -f $_, $info.LastRunTime, $info.LastTaskResult }
}
```

### Common result codes

| Code | Meaning |
|------|---------|
| `0x0` | Success |
| `0x1` | Script exited with error |
| `0x41301` | Task is currently running |
| `0x41303` | Task has never run |

### Manually trigger health check (admin)

```powershell
Start-ScheduledTask -TaskName "Podman Daily Health Check"
```

---

## 7. Log Locations

All logs are written to `C:\ProgramData\PodmanOps\Logs\`:

```powershell
# View today's health check log
Get-Content "C:\ProgramData\PodmanOps\Logs\podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log"

# View today's vmcompute log
Get-Content "C:\ProgramData\PodmanOps\Logs\Fix-WslVmcompute-$(Get-Date -Format 'yyyyMMdd').log"

# List all log files
Get-ChildItem "C:\ProgramData\PodmanOps\Logs\*.log" |
    Sort-Object LastWriteTime -Descending |
    Format-Table Name, LastWriteTime, @{N='Size';E={"{0:N0} KB" -f ($_.Length/1KB)}}
```

### Syslog (Splunk)

Health check and WSL compliance events are forwarded via UDP syslog:

- **Server:** `syslog.example.com`
- **Port:** 5535 (UDP)
- **App names:** `podman-healthcheck`, `wsl-compliance`

```spl
index=your_index sourcetype="podman:healthcheck"
| table _time hostname machine result action_taken
```

---

## 8. Developer Self-Service Reset

**This is the #1 thing to tell developers who call with Podman issues.**

If a developer's Podman environment is broken (machine won't start, containers failing, etc.), they can fix it themselves — **no admin needed, no support ticket required**:

```powershell
Reset-PodmanEnvironment
```

This command:

1. Checks if Podman is installed
2. Verifies `registries.conf` integrity (restores if tampered)
3. Audits WSL distro compliance
4. If the machine is healthy → does nothing
5. If broken → full reset: stop, destroy, re-create from internal registry, start, verify
6. Deploys `registries.conf` inside the machine
7. Re-applies shell lockdown
8. Logs everything

**Typical output:**

```
  Podman Environment Reset
  ========================

  Running health check & reset...

  [2026-03-28 08:01:05] [INFO] === Performing full Podman machine reset ===
  [2026-03-28 08:01:05] [INFO] Initializing new machine from configured image...
  [2026-03-28 08:01:33] [SUCCESS] Machine initialized successfully
  [2026-03-28 08:01:39] [SUCCESS] Post-reset health check PASSED
  [2026-03-28 08:01:40] [SUCCESS] Shell lockdown complete

  RESET COMPLETE
  Your Podman environment has been reset and is ready to use.

  Verify with: podman machine list
```

**If `Reset-PodmanEnvironment` is not recognized** — PodmanOps may not be in PATH:

```powershell
# Run it with the full path instead
& "$env:ProgramFiles\PodmanOps\Reset-PodmanEnvironment.ps1"
```

---

## Known Issues

### PowerShell 5.1 is NOT supported

**All Podman scripts must run in PowerShell 7 (`pwsh`), not Windows PowerShell 5.1 (`powershell.exe`).**

If a developer or tech runs any of the scripts in the blue "Windows PowerShell" window (5.1), they will see parser errors like:

```
The string is missing the terminator: '.
Missing closing '}' in statement block or type definition.
```

**Why this happens:** The scripts contain Unicode em dash characters (`—`) in log messages. PowerShell 7 reads files as UTF-8 by default, but Windows PowerShell 5.1 uses the legacy Windows-1252 encoding. The 3-byte UTF-8 em dash (`E2 80 94`) gets misread as `â€"`, and the `'` in the garbled output acts as a string terminator — which breaks the parser and cascades errors through every function.

**How to identify:** The blue terminal window = Windows PowerShell 5.1 (bad). The black/dark terminal window = PowerShell 7 (good). Or check:

```powershell
$PSVersionTable.PSVersion
# Must be 7.x — if it says 5.1, you're in the wrong shell
```

**Fix:** Always use PowerShell 7 (`pwsh`). The scheduled task is already configured to use `powershell.exe` — **verify it points to the correct executable on the target machine.** If PowerShell 7 is installed, update the task action if needed:

```powershell
# Check which PowerShell the task uses
(Get-ScheduledTask "Podman Daily Health Check").Actions | Format-List Execute, Arguments

# If it says powershell.exe (5.1), update to pwsh.exe (7):
# This is handled automatically by Deploy-Podman.ps1
```

> **Important for deployment:** The `Deploy-Podman.ps1` script registers the scheduled task with `powershell.exe`. If the target machine has both PowerShell 5.1 and 7 installed, ensure the task action uses `pwsh.exe` instead.

---

## 9. Common Support Scenarios

### 9.1 "podman command not found"

**Cause:** Podman not installed, or PATH not updated.

```powershell
# Check if installed
Get-ItemProperty "HKLM:\SOFTWARE\Red Hat\Podman" -ErrorAction SilentlyContinue

# Check PATH
$env:Path -split ';' | Where-Object { $_ -match 'podman|PodmanOps' }

# Fix: re-run deployment (safe to re-run)
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

### 9.2 "podman machine list" shows nothing / machine missing

**Cause:** Machine was never initialized, or was destroyed.

**Fix:** Tell the developer to run:

```powershell
Reset-PodmanEnvironment
```

### 9.3 Machine exists but won't start

**Cause:** WSL services hung, machine corrupted.

**Fix:** Tell the developer to run:

```powershell
Reset-PodmanEnvironment
```

If that fails, try as admin:

```powershell
# Restart WSL services first
wsl --shutdown
Restart-Service vmcompute -Force
Restart-Service LxssManager -Force

# Then reset
Reset-PodmanEnvironment
```

### 9.4 "wsl: The operation timed out" errors

**Cause:** `vmcompute` or `LxssManager` service failed to start.

```powershell
# Check service status
Get-Service vmcompute, LxssManager | Format-Table Name, Status, StartType

# Restart
wsl --shutdown
Restart-Service vmcompute -Force
Restart-Service LxssManager -Force

# Verify
wsl --list --verbose
```

### 9.5 Podman pulls from Docker Hub instead of internal registry

**Cause:** `registries.conf` tampered or missing.

```powershell
# Check current config
podman info --format "{{range .Registries.Search}}{{.}} {{end}}"

# If it doesn't say "registry.example.com", run:
Reset-PodmanEnvironment
```

The health check auto-restores `registries.conf` from the reference copy.

### 9.6 Health check task not running / never ran

```powershell
# Check task status
Get-ScheduledTaskInfo -TaskName "Podman Daily Health Check" | Format-List

# If the task doesn't exist, re-deploy:
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

### 9.7 Logs directory empty / no logs

```powershell
# Check if the directory exists with correct permissions
Get-Acl "C:\ProgramData\PodmanOps\Logs" | Format-List

# If missing, create it (admin):
New-Item -ItemType Directory -Path "C:\ProgramData\PodmanOps\Logs" -Force
$acl = Get-Acl "C:\ProgramData\PodmanOps\Logs"
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Users","Modify","ContainerInherit,ObjectInherit","None","Allow")))
Set-Acl "C:\ProgramData\PodmanOps\Logs" $acl
```

### 9.8 Developer can't run Reset-PodmanEnvironment

**Cause:** PodmanOps not in PATH, or script not deployed.

```powershell
# Check if the script exists
Test-Path "$env:ProgramFiles\PodmanOps\Reset-PodmanEnvironment.ps1"

# Check PATH
$env:Path -split ';' | Where-Object { $_ -match 'PodmanOps' }

# If script missing, re-deploy (admin):
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

---

## 10. Manual Reset (Admin)

If the self-service reset isn't resolving the issue, admins can perform a full manual reset:

```powershell
# 1. Stop everything
podman machine stop podman-machine-default 2>$null
wsl --terminate podman-machine-default 2>$null

# 2. Destroy and reset
podman machine reset -f

# 3. Re-initialize from internal registry
podman machine init --now `
    --image "https://registry.example.com/repository/raw-releases/bin/podman/machine-os-wsl/latest/podman-machine.x86_64.wsl.tar.zst" `
    --cpus 2 --memory 2048 --disk-size 15

# 4. Verify
podman machine list
podman run --rm hello-world
```

### Nuclear option — complete teardown

If the WSL distro is completely broken and podman can't manage it:

```powershell
# Unregister the WSL distro directly
wsl --unregister podman-machine-default

# Then reset through podman
podman machine reset -f

# Re-run health check to rebuild
Reset-PodmanEnvironment
```

---

## 11. Updating Deployed Scripts

When new script versions are pushed to the repo, update the deployed copies on each machine:

```powershell
# 1. Pull latest
cd C:\path\to\podman-machine
git pull

# 2. Copy updated scripts to PodmanOps (admin required)
Copy-Item .\scripts\podman-DailyHealthCheck.ps1 "$env:ProgramFiles\PodmanOps\" -Force
Copy-Item .\scripts\Reset-PodmanEnvironment.ps1 "$env:ProgramFiles\PodmanOps\" -Force
Copy-Item .\scripts\Fix-WslVmcompute.ps1 "$env:ProgramFiles\PodmanOps\" -Force

# 3. If the scheduled task definition changed, re-run the full deployment:
.\scripts\Deploy-Podman.ps1 -SkipDefenderPlugin
```

> **Note:** `C:\Program Files\PodmanOps\` is read-only for standard users. Only admins can update the deployed scripts. This is by design — developers can run the scripts but cannot modify them.

---

## 12. Security Model

| Layer | What It Protects | How |
|-------|-----------------|-----|
| **Script ACL** | Health check logic | `C:\Program Files\PodmanOps\` — Admins write, Users read+execute |
| **registries.conf integrity** | Registry config | SHA256 hash verified every health check run; auto-restored if tampered |
| **Registry lockdown** | Image source | Internal registry only; 13 public registries blocked; deployed inside the WSL machine |
| **Shell lockdown** | Machine access | `user` account shell set to `/usr/sbin/nologin`; re-applied every run |
| **WSL compliance** | Unauthorized distros | Name + OS fingerprint audit; violations sent to Splunk via syslog |
| **Syslog telemetry** | Visibility | All actions logged to `syslog.example.com:5535` for SOC monitoring |

**What developers CAN do:**
- Run `Reset-PodmanEnvironment` (trigger health check)
- Use `podman run/build/exec/ps/logs` (normal container operations)
- See their machine status (`podman machine list`)

**What developers CANNOT do:**
- Modify the health check script (read-only in Program Files)
- Change the scheduled task (requires admin)
- Bypass registry lockdown (enforced at both host and machine level)
- Get interactive WSL shell access (shell locked to nologin)
- Install unauthorized WSL distros without triggering a syslog alert

---

## 13. Uninstall / Rollback

To completely remove the Podman deployment:

```powershell
# 1. Remove scheduled tasks
Unregister-ScheduledTask -TaskName "Podman Daily Health Check" -Confirm:$false
Unregister-ScheduledTask -TaskName "Fix WSL vmcompute" -Confirm:$false

# 2. Destroy the Podman machine
podman machine reset -f

# 3. Remove deployed files
Remove-Item "$env:ProgramFiles\PodmanOps" -Recurse -Force
Remove-Item "$env:ProgramData\PodmanOps" -Recurse -Force
Remove-Item "$env:ProgramData\containers\registries.conf" -Force -ErrorAction SilentlyContinue

# 4. Remove PodmanOps from system PATH
$path = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
$path = ($path -split ';' | Where-Object { $_ -notmatch 'PodmanOps' }) -join ';'
[System.Environment]::SetEnvironmentVariable("Path", $path, "Machine")

# 5. Uninstall Podman MSI (optional)
Get-CimInstance Win32_Product | Where-Object { $_.Name -match "Podman" } |
    ForEach-Object { $_.Uninstall() }
```

---

## Quick Reference Card

| Scenario | Command |
|----------|---------|
| **Developer: Podman broken** | `Reset-PodmanEnvironment` |
| **Admin: Check task status** | `Get-ScheduledTaskInfo -TaskName "Podman Daily Health Check"` |
| **Admin: View today's log** | `Get-Content "C:\ProgramData\PodmanOps\Logs\podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log"` |
| **Admin: Full re-deploy** | `.\scripts\Deploy-Podman.ps1` |
| **Admin: Update scripts only** | `Copy-Item .\scripts\*.ps1 "$env:ProgramFiles\PodmanOps\" -Force` |
| **Admin: Manual machine reset** | `podman machine reset -f` then `Reset-PodmanEnvironment` |
| **Verify machine health** | `podman machine list` |
| **Verify registry config** | `podman info --format "{{range .Registries.Search}}{{.}} {{end}}"` |
