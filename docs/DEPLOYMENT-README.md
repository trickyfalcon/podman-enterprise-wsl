# Podman Enterprise Deployment — Desktop Packaging Runbook

| Field         | Value                                                        |
|---------------|--------------------------------------------------------------|
| Owner         | Mohammed Ali (github.com/trickyfalcon)                       |
| Version       | 1.0 — 2026-03-28                                            |
| Target OS     | Windows 11 with WSL 2 capable hardware                      |
| Podman CLI    | 5.8.1                                                        |

---

## Package Contents

```
PodmanDeployment/
├── Install.ps1              ← RUN THIS (single entry point)
├── Uninstall.ps1            ← Clean removal
├── MANIFEST.sha256          ← File integrity manifest
├── scripts/
│   ├── Deploy-Podman.ps1
│   ├── podman-DailyHealthCheck.ps1
│   ├── Fix-WslVmcompute.ps1
│   └── Reset-PodmanEnvironment.ps1
├── config/
│   └── registries.conf
├── assets/
│   ├── podman-installer-windows-amd64-5.8.1.msi
│   └── SHA256SUMS
└── docs/
    └── tech-support-guide.md
```

---

## Prerequisites

| Requirement        | Detail                                                     |
|--------------------|------------------------------------------------------------|
| PowerShell 7       | `pwsh.exe` must be installed (PS 5.1 will NOT work)        |
| Administrator      | Install.ps1 must run elevated                              |
| Network            | Outbound to your internal registry (port 443) for machine image |
| WSL 2              | The script enables WSL features if not already enabled      |

> **PowerShell 7**: If not pre-installed, deploy it first via `winget install Microsoft.PowerShell` or your standard PS7 MSI package. The install will fail immediately with exit code 2 if PS7 is missing.

---

## Installation — One Command

### Interactive (admin PowerShell 7 prompt)

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -SkipReboot
```

### SCCM / Intune / MDT (silent, no reboot)

```
pwsh.exe -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -SkipReboot -SkipDefenderPlugin
```

### Parameters

| Parameter              | Default | Description                                 |
|------------------------|---------|---------------------------------------------|
| `-SkipReboot`          | off     | Suppress reboot prompt (recommended for SCCM) |
| `-SkipDefenderPlugin`  | off     | Skip MDE WSL plugin (if deployed via Intune)  |
| `-ScheduleTime`        | 08:00   | Daily health check time (HH:mm)             |

---

## Exit Codes

| Code | Meaning                            | Action                        |
|------|------------------------------------|-------------------------------|
| 0    | Success                            | None                          |
| 1    | Deployment failed                  | Check log in `C:\ProgramData\PodmanOps\Logs` |
| 2    | Wrong PowerShell version           | Install PowerShell 7 first    |
| 3    | Not running as Administrator       | Run elevated                  |

---

## What the Install Does (Automated — No Decisions Required)

1. Installs MDE for WSL plugin (unless skipped)
2. Enables WSL 2 Windows features
3. Installs Podman CLI 5.8.1 from the bundled MSI
4. Creates `docker → podman` alias in `C:\Program Files\PodmanOps`
5. Deploys `registries.conf` to `C:\ProgramData\containers\` with ACL lockdown
6. Registers `Fix WSL vmcompute` scheduled task (runs at startup as SYSTEM)
7. Registers `Podman Daily Health Check` task (runs daily 8 AM + at user logon)
8. Verifies installation and prints summary

**After reboot**, the health check task automatically:
- Initializes the Podman machine from the configured image registry
- Deploys `registries.conf` inside the WSL machine
- Locks down the machine shell
- Reports status via syslog

---

## Uninstall

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Uninstall.ps1
```

Removes: scheduled tasks, Podman machine, PodmanOps folder, registry config, PATH entry.
Does **not** remove the Podman CLI MSI — use Add/Remove Programs for that.

---

## Verification (Post-Reboot)

Run these on a test machine after reboot and first logon:

```powershell
# 1. Podman machine should be running
podman machine ls

# 3. Should show internal registry
podman info --format '{{.Registries}}'

# 3. Health check log should exist
Get-ChildItem "C:\ProgramData\PodmanOps\Logs"

# 4. Scheduled tasks should exist
Get-ScheduledTask | Where-Object { $_.TaskName -match 'Podman|vmcompute' }
```

---

## Troubleshooting

| Symptom                               | Fix                                              |
|---------------------------------------|--------------------------------------------------|
| `exit code 2` on install              | Install PowerShell 7 first                       |
| Machine not created after reboot      | Wait 5 min after logon; check log                |
| `podman: command not found`           | Reboot required (PATH updated at install time)   |
| Health check task not running         | Must be logged in interactively (by design)       |
| Need to re-deploy from scratch        | Run `Reset-PodmanEnvironment.ps1` from `C:\Program Files\PodmanOps` |

For detailed troubleshooting, see [tech-support-guide.md](tech-support-guide.md).

---

## Contact

For issues during packaging or deployment, contact:
- **Mohammed Ali** — github.com/trickyfalcon
