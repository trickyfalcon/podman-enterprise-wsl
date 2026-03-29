# Podman Deployment — Technical Implementation Guide

**Author:** Mohammed Ali (github.com/trickyfalcon)  
**License:** MIT  
**Version:** 3.0  
**Date:** March 27, 2026

---

## 1. Architecture Overview

```
Deploy-Podman.ps1 (one-shot, run as Admin)
  ├── Phase 1: Install MDE for WSL plug-in (MSI, SHA256-verified)
  ├── Phase 2: Enable WSL 2 + Hyper-V features
  ├── Phase 3: Install Podman CLI MSI (SHA256-verified)
  ├── Phase 4: Create docker.cmd alias → PodmanOps, add to PATH
  ├── Phase 5: Deploy registries.conf, lock ACLs, remove per-user overrides
  ├── Phase 6: Register "Fix WSL vmcompute" task (startup, 60s delay)
  ├── Phase 7: Register "Podman Daily Health Check" task (8 AM + startup)
  └── Phase 8: Verification & summary
                    │
                    ▼  (after reboot)
  Scheduled Tasks:
    ├── Fix WSL vmcompute        →  Fix-WslVmcompute.ps1
    └── Podman Daily Health Check → podman-DailyHealthCheck.ps1
                                      ├── registries.conf tamper detection
                                      ├── WSL distro compliance audit
                                      └── Podman machine health & auto-reset
```

### Deployed File Layout

```
%ProgramFiles%\PodmanOps\
  ├── docker.cmd                     # Docker → Podman alias
  ├── Fix-WslVmcompute.ps1           # Startup task script
  ├── podman-DailyHealthCheck.ps1    # Daily health check script
  ├── registries.conf                # Reference copy (tamper detection baseline)
  └── registries.conf.sha256         # SHA256 of reference copy

%ProgramData%\containers\
  └── registries.conf                # Live system-wide registry config (ACL-locked)
```

---

## 2. Deployment Script — Deploy-Podman.ps1

### 2.1 Parameters

```powershell
.\scripts\Deploy-Podman.ps1
    [-PodmanMsiPath <path>]        # Default: assets\podman-installer-windows-amd64-5.8.1.msi
    [-SkipDefenderPlugin]          # Skip MDE plug-in install
    [-ScheduleTime <HH:mm>]       # Default: "08:00"
    [-SkipReboot]                  # Suppress reboot prompt (for Intune/automation)
```

### 2.2 Phase Details

#### Phase 1 — MDE for WSL Plug-in

- Verifies SHA256 of `defenderplugin-x64-*.msi` against `assets/SHA256SUMS`
- Installs via `msiexec /qb` (basic UI, visible progress)
- Verbose MSI log written to `%TEMP%\defenderplugin-msi.log`
- Last 30 lines of log displayed in console
- Skippable via `-SkipDefenderPlugin` or if MSI is missing

#### Phase 2 — Enable WSL 2 Features

Enables three Windows Optional Features (with `-NoRestart`):

| Feature | Display Name |
|---------|-------------|
| `Microsoft-Windows-Subsystem-Linux` | WSL |
| `VirtualMachinePlatform` | Virtual Machine Platform |
| `Microsoft-Hyper-V-All` | Hyper-V |

Then runs:
```powershell
wsl --install --no-distribution    # Output captured, checked for reboot keywords
wsl --set-default-version 2
```

Reboot is deferred until the end of the script.

#### Phase 3 — Install Podman CLI

- Verifies SHA256 of Podman MSI against `assets/SHA256SUMS`
- Installs via `msiexec /package ... /qb` (basic UI)
- Verbose MSI log written to `%TEMP%\podman-msi.log`
- PATH refreshed in current session after install
- Skipped if `podman` is already on PATH

#### Phase 4 — Docker Command Alias

Creates `docker.cmd` in `%ProgramFiles%\PodmanOps\`:
```batch
@echo off
podman %*
```

Adds `%ProgramFiles%\PodmanOps` to the system PATH if not already present.

#### Phase 5 — Registry Lockdown

**5a — Deploy config:**
- Copies `config\registries.conf` to `%ProgramData%\containers\registries.conf`

**5b — Lock ACLs:**
- Disables inheritance, clears inherited rules
- `NT AUTHORITY\SYSTEM` → FullControl
- `BUILTIN\Administrators` → FullControl
- `BUILTIN\Users` → ReadAndExecute

**5b-ii — Tamper detection baseline:**
- Computes SHA256 of deployed `registries.conf`
- Saves hash to `%ProgramFiles%\PodmanOps\registries.conf.sha256`
- Copies reference file to `%ProgramFiles%\PodmanOps\registries.conf`

**5c — Remove per-user overrides:**
- Scans `C:\Users\*\AppData\Roaming\containers\registries.conf`
- Backs up each override with timestamp suffix before deletion
- Skips Public, Default, and system profiles

#### Phase 6 — vmcompute Scheduled Task

- Deploys `Fix-WslVmcompute.ps1` to `%ProgramFiles%\PodmanOps\`
- Registers task "Fix WSL vmcompute" with:
  - Trigger: AtStartup + `PT60S` delay
  - Principal: SYSTEM, Highest run level
  - Retries: 3 attempts, 1-minute interval
  - Settings: AllowStartIfOnBatteries, StartWhenAvailable

#### Phase 7 — Daily Health Check Task

- Deploys `podman-DailyHealthCheck.ps1` to `%ProgramFiles%\PodmanOps\`
- Creates `\Podman\` task folder if needed
- Registers task "Podman Daily Health Check" with:
  - Trigger 1: Daily at `$ScheduleTime` (default 08:00)
  - Trigger 2: AtStartup (180s delay)
  - Principal: SYSTEM, Highest run level
  - ExecutionTimeLimit: 15 minutes
  - Retries: 2 attempts, 5-minute interval
  - RequiresNetwork: Yes
  - MultipleInstances: IgnoreNew

#### Phase 8 — Verification

Checks and reports:
- Podman version
- Docker alias exists
- `registries.conf` blocked registry count
- Both scheduled tasks exist and their state
- Warning summary
- Reboot prompt (if needed, unless `-SkipReboot`)

### 2.3 SHA256 Verification

MSI integrity is verified before installation using `assets/SHA256SUMS`:

```
635abe212f916184ca0b6934472fd8e913a33c1969111b8dce355fa7e2f8c69e  defenderplugin-x64-1.25.825.2.msi
1ddee378080ce727023d58ff594b692b7174c85fc2e097a0a2250b6347483cbd  podman-installer-windows-amd64-5.8.1.msi
```

Standard coreutils format (`<hash>  <filename>`). Verify on Linux with:
```bash
sha256sum -c SHA256SUMS
```

The `Confirm-MsiHash` function:
- Computes actual SHA256 via `Get-FileHash`
- Parses the hash file for the matching filename
- Uses case-insensitive comparison (`-ieq`)
- Throws a terminating error on mismatch (script halts due to `$ErrorActionPreference = "Stop"`)
- Throws if hash file or entry is missing (no silent bypass)

---

## 3. Fix-WslVmcompute.ps1

Standalone script deployed to `%ProgramFiles%\PodmanOps\` and called by the "Fix WSL vmcompute" scheduled task at startup.

**Flow:**
1. `wsl --shutdown` — clean WSL shutdown
2. Wait up to 60s for `vmcompute` and `LxssManager` services to exist (polls every 5s)
3. Restart each service (`Restart-Service -Force`)
4. If restart fails, wait 10s and retry once

Requires: `#Requires -RunAsAdministrator`

---

## 4. podman-DailyHealthCheck.ps1

Comprehensive health check deployed to `%ProgramFiles%\PodmanOps\` and called by the "Podman Daily Health Check" scheduled task.

### 4.1 Configuration Constants

| Variable | Value |
|----------|-------|
| `$MachineName` | `podman-machine-default` |
| `$MachineImage` | Nexus raw repository URL (`latest` — auto-upgrades) |
| `$MachineProvider` | `wsl` |
| `$MachineCPUs` | 2 |
| `$MachineMemory` | 2048 |
| `$MachineDisk` | 15 |
| `$HealthCheckTimeoutSec` | 30 |
| `$StartTimeoutSec` | 120 |
| `$MaxRetries` | 2 |

### 4.2 Registries.conf Tamper Detection

`Test-RegistriesConfIntegrity` function:
1. Reads expected SHA256 from `PodmanOps\registries.conf.sha256`
2. Computes current SHA256 of `%ProgramData%\containers\registries.conf`
3. If match → return `"ok"`
4. If mismatch → back up tampered file (`.tampered.<timestamp>`), restore from reference copy, send syslog event, return `"restored"`
5. If `registries.conf` missing entirely → restore from reference, return `"restored"`

### 4.3 WSL Distro Compliance Audit

`Test-WSLDistroCompliance` function:
- Runs as SYSTEM — enumerates all user SIDs from `HKU:\`
- Reads `HKEY_USERS\<SID>\Software\Microsoft\Windows\CurrentVersion\Lxss` for each user
- **Layer 1**: Checks distro name against `$AllowedDistroPatterns`
- **Layer 2**: Runs `wsl -d <name> --exec cat /etc/os-release` to fingerprint the OS
- Violations are syslogged individually with MITRE ATT&CK mapping (`T1202`)

### 4.4 Machine Health Check Flow

1. `Get-MachineState` — parses `podman machine list --format` output
2. If **running**: `Test-MachineHealthy` (runs `podman info` in a background job with 30s timeout)
3. If healthy: `Test-RegistryConfig` (checks `podman info` search registries for Nexus)
4. If all pass → log success, exit 0
5. If **stopped**: try `podman machine start`, then health check
6. If any check fails → `Reset-PodmanMachine`

### 4.5 Machine Reset Sequence

`Reset-PodmanMachine` function:
1. `podman machine stop` (graceful)
2. `wsl --terminate <machine>` (force)
3. `podman machine reset -f` (wipe all machines)
4. Fallback: `wsl --unregister <machine>` if reset fails
5. `podman machine init` with `--provider`, `--image`, `--cpus`, `--memory`, `--disk-size`
6. `podman machine start`
7. Wait up to 120s for machine to report "running"
8. Post-reset health check

Retries up to `$MaxRetries` (2) with 30-second gaps.

### 4.6 Syslog Output

All events sent via UDP 5535 (RFC 5424) to your syslog server (configure `$SyslogServer` in the scripts):
- JSON payload with `action`, `hostname`, `username`, `timestamp`, machine state, result
- Separate events for: health check results, registries.conf tampering, WSL violations
- No secrets required — syslog server identifies by source IP

### 4.7 Local Logging

Log files written to `%TEMP%\PodmanLogs\podman-daily-reset-<yyyyMMdd>.log`.

> **Note:** When running as SYSTEM, `%TEMP%` resolves to `C:\Windows\Temp`.

---

## 5. WSL Distribution Compliance — Intune

### 5.1 Script: WSL-EnforceDistroAllowlist.ps1

Single script with `-Mode` parameter:

| Mode | Behavior | Intune Role |
|------|----------|-------------|
| `-Mode Detect` (default) | Scan + exit codes (0 = compliant, 1 = violations found) | Detection script |
| `-Mode Remediate` | Unregister unauthorized distros + syslog | Remediation script |

Must run as **logged-on user** (not SYSTEM) because WSL distros are per-user under HKCU.

See [WSL-Distribution-Control-Runbook.md](../WSL/WSL-Distribution-Control-Runbook.md) for Intune deployment steps.

---

## 6. Troubleshooting

| Issue | Resolution |
|-------|-----------|
| Podman machine fails to start | Run `podman machine start` manually. If it fails, the health check will auto-reset at next trigger. |
| WSL errors during install | Confirm nested virtualization is enabled for VDI/VMs. Run `wsl --update` and reboot. |
| `docker` command not found | Ensure `%ProgramFiles%\PodmanOps\docker.cmd` exists and `PodmanOps` is on PATH. |
| Image pull blocked by web proxy | Verify your web proxy / content filter allows HTTPS to your registry host. Check `registries.conf` points to the correct FQDN. |
| Machine image pull fails | Verify Nexus raw repository URL is accessible and the image file exists. |
| `registries.conf` not taking effect | Check for per-user override at `%APPDATA%\containers\registries.conf`. Run `podman info` to verify search registries. |
| Podman machine distro removed by Intune | Verify WSL distro name matches `podman-machine-*` pattern. Run `wsl --list --quiet` to check. |
| CentOS distro gets removed | Verify import name starts with `CentOS` or `centos`. The allowlist covers both cases. |
| Machine stuck/unresponsive daily | Check health check logs in `%TEMP%\PodmanLogs\`. Investigate root cause: disk space, WSL updates, proxy interference. |
| Daily task not running | Verify task: `Get-ScheduledTask -TaskName "Podman Daily Health Check" -TaskPath "\Podman\"` |
| No events in Splunk | Verify syslog server is reachable on UDP 5535. Test connectivity from endpoint. |
| MSI install error "package could not be opened" | Paths with `..` segments — resolved in current script via `[System.IO.Path]::GetFullPath()`. |
| SHA256 mismatch on MSI | MSI may be corrupt or tampered. Re-download and update `SHA256SUMS`. Verify with `sha256sum -c SHA256SUMS`. |

---

## 7. Verification Commands

```powershell
# Podman version
podman --version

# Machine status
podman machine list

# Registry config
podman info | Select-String "registries"

# Smoke test (routes through private registry)
podman run --rm registry.example.com/podman/hello

# Docker alias
docker --version

# Scheduled tasks
Get-ScheduledTask -TaskName "Fix WSL vmcompute"
Get-ScheduledTask -TaskName "Podman Daily Health Check" -TaskPath "\Podman\"

# Health check logs (as SYSTEM, %TEMP% = C:\Windows\Temp)
Get-Content "$env:TEMP\PodmanLogs\podman-daily-reset-$(Get-Date -Format 'yyyyMMdd').log"
```
