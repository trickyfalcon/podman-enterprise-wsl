# Podman Enterprise WSL

> Secure, admin-free container runtime on WSL for managed developer workstations.

**Author:** Mohammed Ali ([github.com/trickyfalcon](https://github.com/trickyfalcon))  
**License:** [MIT](LICENSE)

Standardized deployment of **Podman CLI on Windows 11** with WSL 2, registry lockdown, WSL distro compliance, daily health automation, and syslog telemetry.

## Why This Exists

Enterprise developer machines are increasingly locked down — **no local admin rights**, no Docker Desktop licensing, and strict endpoint security policies. At the same time, developers need to run containers locally, especially as **MCP (Model Context Protocol) servers** become a core part of AI-assisted development workflows in VS Code, Cursor, and other editors.

The problem: when a developer clicks "Install" on an MCP server from an internal MCP registry, _something_ needs to pull and run that container image. Docker Desktop requires admin privileges and a commercial license. Giving developers admin rights defeats the entire endpoint security posture.

**This toolkit makes Podman that "something."**

### How it works with MCP

1. Your organization hosts an **internal MCP registry** (or curated catalog) of approved MCP server containers
2. Container images are hosted on an **internal container registry** (e.g., Nexus, Artifactory, Harbor)
3. This toolkit deploys Podman + WSL 2 on developer machines with **registry lockdown** — developers can _only_ pull from your approved registry
4. When a developer clicks "Install" on an MCP server in their editor, the editor invokes `podman run` under the hood — no admin rights needed, no Docker Desktop required
5. The daily health check ensures the environment stays healthy, registries stay locked, and unauthorized WSL distros are detected

### The trade-offs

This is **not a perfect solution** — it's a pragmatic workaround for real-world enterprise constraints:

- **WSL 2 on Windows** introduces a Linux VM surface area that needs monitoring (hence the MDE plugin, shell lockdown, and distro compliance checks)
- **Developers cannot bypass registry restrictions** — `registries.conf` is ACL-locked and continuously restored by a SYSTEM-level scheduled task
- **Developers cannot shell into the Podman VM** — login shells are set to `/usr/sbin/nologin` and re-applied on every health check
- **No admin rights are granted** — the entire lifecycle (install, health check, reset) runs as SYSTEM via scheduled tasks; developers only get a self-service reset wrapper

The goal: **keep developers productive with containers while maintaining endpoint security controls**. If your environment has similar constraints (locked-down machines + need for local containers), this toolkit gives you a deployable, auditable, maintainable solution.

## Repository Structure

```
wsl-podman-security/
├── scripts/
│   ├── Deploy-Podman.ps1              # ONE script to deploy everything (run as Admin)
│   ├── podman-DailyHealthCheck.ps1    # Runs via scheduled task — machine health + registries.conf + WSL distro audit
│   ├── Fix-WslVmcompute.ps1           # Runs via scheduled task — restart vmcompute + LxssManager at startup
│   └── Reset-PodmanEnvironment.ps1    # Developer self-service — trigger health check reset (no admin required)
├── intune/
│   ├── WSL-EnforceDistroAllowlist.ps1         # Intune detect + remediate (single script, -Mode parameter)
│   └── WSL-Distribution-Control-Runbook.md    # WSL compliance runbook
├── config/
│   └── registries.conf                # Private-registry-only lockdown (customize before deploying)
├── assets/
│   └── SHA256SUMS                     # SHA256 checksums for MSI files
├── docs/
│   ├── requirements.md                # Business & compliance requirements
│   ├── technical-implementation.md    # Technical implementation guide
│   ├── operations-guide.md            # Operations & troubleshooting playbook
│   ├── DEPLOYMENT-README.md           # Desktop packaging runbook
│   └── tech-support-guide.md          # L1/L2 support guide
├── Package-PodmanDeployment.ps1       # Build a self-contained deployment package
└── LICENSE
```

## Deployment — Single Command

Run **one** script as Administrator to perform the entire deployment:

```powershell
.\scripts\Deploy-Podman.ps1
```

If the Podman MSI hasn't been installed yet, pass the path:

```powershell
.\scripts\Deploy-Podman.ps1 -PodmanMsiPath "C:\path\to\podman-installer-windows-amd64.msi"
```

### What It Does (8 Phases)

| Phase | Deployment Doc Step | What Happens |
|-------|-------------------|--------------|
| 1 | Step 1 | Install MDE for WSL plug-in |
| 2 | Step 2 | Enable WSL 2, Virtual Machine Platform, Hyper-V |
| 3 | Step 3 | Install Podman CLI MSI (if `-PodmanMsiPath` given) |
| 4 | Step 4 | Create `docker.cmd` alias, add to system PATH |
| 5 | Step 5 | Deploy `registries.conf`, lock ACLs, remove per-user overrides |
| 6 | Step 8/9 | Create "Fix WSL vmcompute" task (ONSTART, SYSTEM) |
| 7 | Step 10 | Create "Podman Daily Health Check" task (8:00 AM + startup) |
| 8 | — | Verify everything and print summary |

> **Machine init (Doc Step 7)** is NOT in this script. The health check task
> automatically detects the missing machine at first logon / 8:00 AM after
> reboot and runs `podman machine init --image <registry URL>` with retries
> and syslog logging.

### Reboot Handling

If WSL features were newly enabled (Phase 2), the script continues through
all remaining phases and prompts for reboot **at the very end**. No re-run
is needed — after reboot the health check task initializes the Podman
machine automatically.

### Parameters

| Parameter | Description |
|-----------|-------------|
| `-PodmanMsiPath` | Path to the Podman MSI (skips if Podman already installed) |
| `-SkipDefenderPlugin` | Skip MDE plug-in install |
| `-ScheduleTime` | Daily health check time (default: `08:00`) |
| `-SkipReboot` | Suppress reboot prompt (for Intune/automation) |

## Scheduled Tasks

| Task | Trigger | Runs As | Purpose |
|------|---------|---------|---------|
| **Fix WSL vmcompute** | System startup | SYSTEM | Restart `vmcompute` + `LxssManager` to prevent WSL logon failures |
| **Podman Daily Health Check** | Daily at **8:00 AM** + startup (5 min delay) | SYSTEM | registries.conf integrity + machine deploy, WSL distro compliance audit, Podman machine health & auto-reset, shell lockdown; syslog (UDP 5535) |

## Podman Machine Shell Lockdown

The Podman machine WSL distro is hardened to prevent interactive access. After every machine init or reset, the health check sets `root` and `user` login shells to `/usr/sbin/nologin`. Commands run as `-u root` inside WSL to ensure permission.

| Operation | Works? | Why |
|-----------|--------|-----|
| `podman run/build/exec/ps/logs` | Yes | Uses Podman API socket, not login shell |
| VS Code MCP containers | Yes | Uses Podman API socket |
| `podman machine start/stop/rm` | Yes | WSL management commands |
| `wsl -d podman-machine-default` | **Blocked** | Login shell = `/usr/sbin/nologin` |
| `podman machine ssh` | **Blocked** | SSH uses login shell |

The lockdown is applied in three places:
- **Deploy-Podman.ps1** Phase 8 — if the machine is already running at deployment time
- **podman-DailyHealthCheck.ps1** — on every healthy check, started-from-stopped, and after every reset
- Re-applied automatically after every `machine init` (no manual intervention)

## Registry Lockdown (Dual-Layer)

The `registries.conf` is deployed to **two locations** because they serve different roles:

| Location | Who reads it | Purpose |
|----------|-------------|--------|
| `C:\ProgramData\containers\registries.conf` (Windows) | Podman CLI (client-side) | Short-name resolution, SHA256 tamper detection, auto-restore |
| `/etc/containers/registries.conf` (inside WSL machine) | Podman daemon (server-side) | **Actual pull enforcement** — blocks unauthorized registries |

The health check copies the Windows host copy into the machine on every run (healthy, started, or post-reset). Without the machine-side copy, registry blocks are not enforced.

## Developer Self-Service Reset

Developers can trigger a full Podman environment reset without admin privileges:

```powershell
Reset-PodmanEnvironment
```

This triggers the "Podman Daily Health Check" scheduled task (runs as SYSTEM). The developer wrapper:
- Requires **no admin rights** — only starts the task, can't modify it
- Shows real-time progress and completion status
- Points to the log file for details

The task ACL is configured during deployment to grant Authenticated Users execute-only permission.

## On-Demand Reset

If the machine is in a bad state outside the daily schedule, admins can run:

```powershell
Start-ScheduledTask -TaskName "Podman Daily Health Check"
```

Or developers (no admin) can run:

```powershell
Reset-PodmanEnvironment
```

## WSL Distribution Compliance

WSL distro compliance is enforced at **two levels**:

### Automated (built into the daily health check)

The `podman-DailyHealthCheck.ps1` script (runs as SYSTEM at 8 AM + startup) audits all users' WSL registrations via the registry using two-layer validation (name allowlist + `/etc/os-release` fingerprint). Violations are logged via syslog for SOC alerting. This provides **detection** across all users without requiring Intune.

### Intune Proactive Remediation (user-context enforcement)

The `intune/` folder contains a standalone **Intune Proactive Remediation** script for user-context enforcement (unregistering unauthorized distros requires running in the user's session).

| Script | Purpose |
|--------|--------|
| `WSL-EnforceDistroAllowlist.ps1` | **Detection + Remediation** — `-Mode Detect` (default) returns exit codes; `-Mode Remediate` unregisters + syslog + MITRE ATT&CK tagging |

See [WSL-Distribution-Control-Runbook.md](intune/WSL-Distribution-Control-Runbook.md) for the full Intune deployment runbook.

## Documentation

| Document | Description |
|----------|-------------|
| [docs/requirements.md](docs/requirements.md) | Business objectives, compliance requirements, prerequisites, and approval gates |
| [docs/technical-implementation.md](docs/technical-implementation.md) | Architecture, script internals, phase details, troubleshooting, and verification |
| [docs/operations-guide.md](docs/operations-guide.md) | Task status checks, log locations, diagnostics, and troubleshooting playbook |
| [docs/DEPLOYMENT-README.md](docs/DEPLOYMENT-README.md) | Desktop packaging / distribution runbook |
| [docs/tech-support-guide.md](docs/tech-support-guide.md) | L1/L2 support guide |
