# Podman Deployment — Requirements & Security Controls

**Author:** Mohammed Ali (github.com/trickyfalcon)  
**License:** MIT  
**Version:** 3.0  
**Date:** March 27, 2026

---

## 1. Objective

Deploy Podman CLI on Windows 11 enterprise endpoints with WSL 2, enforce registry lockdown to route all container pulls through an internal registry, control WSL distributions, and maintain ongoing operational health via automated tasks and syslog telemetry.

---

## 2. Prerequisites

| Requirement | Detail |
|-------------|--------|
| **OS** | Windows 11 (tested on 21H2 / OS build 22000) |
| **Hardware** | Hardware virtualization enabled. For VDI/VMs: VMware admin must enable nested virtualization ("Expose hardware assisted virtualization to the guest OS" in vSphere) |
| **Privileges** | Administrator rights for: enabling WSL features, writing to Program Files, setting system PATH, deploying security configurations |
| **Network** | Internal OCI registry accessible at `registry.example.com` |
| **Syslog** | UDP 5535 endpoint accessible from endpoints (`syslog.example.com`) |
| **Network filter** | Network path from endpoints to syslog verified through your web proxy |
| **Podman MSI** | `podman-installer-windows-amd64-5.8.1.msi` — [Download from GitHub](https://github.com/containers/podman/releases/download/v5.8.1/podman-installer-windows-amd64-5.8.1.msi) |

---

## 3. Security Controls Summary

| Control | Enforcement Layer | Purpose |
|---------|-------------------|---------|
| **Registry Lockdown** | `registries.conf` (Windows-native) | All container pulls routed to internal registry only |
| **Network Block** | Web proxy / content filter URL categories | Block docker.io, ghcr.io, quay.io, gcr.io, etc. |
| **WSL Distro Control** | Intune Proactive Remediation + Daily Health Check | Only Podman machine + CentOS distros allowed |
| **OS Fingerprinting** | Intune Proactive Remediation + Daily Health Check | Validates `/etc/os-release` inside WSL distros |
| **SHA256 MSI Verification** | Deploy-Podman.ps1 | Verifies MSI integrity before installation using `SHA256SUMS` |
| **Machine Image Source** | Internal raw repository | `podman machine init` pulls from internal registry only |
| **Daily Health Check** | Scheduled Task (8:00 AM + startup) | Auto-reset stuck machines, tamper detection, WSL audit |
| **Syslog Telemetry** | UDP 5535 from health check | Compliance monitoring + violation alerting via SIEM |
| **MDE for WSL** | Defender plug-in MSI | Endpoint protection inside WSL distros |

---

## 4. Registry Lockdown Requirements

### 4.1 Allowed Registries

| Registry | Access | Purpose |
|----------|--------|---------|
| `registry.example.com` | Allowed (search + pull) | Primary internal hosted registry |
| Docker Hub via registry proxy | Proxied through internal `docker-hub-proxy` cache | Compatibility for Docker Hub references |

### 4.2 Blocked Registries

All public registries are explicitly blocked in `registries.conf`:

- `docker.io` / `registry-1.docker.io`
- `ghcr.io`
- `quay.io`
- `gcr.io` / `us-docker.pkg.dev`
- `mcr.microsoft.com`
- `public.ecr.aws`
- `registry.redhat.io`
- `registry.fedoraproject.org`
- `docker.elastic.co`
- `nvcr.io`

### 4.3 Configuration Enforcement

| Requirement | Implementation |
|-------------|----------------|
| System-wide config at `%ProgramData%\containers\registries.conf` | Deployed by `Deploy-Podman.ps1` Phase 5 |
| ACLs: SYSTEM + Admins = FullControl, Users = ReadOnly | Locked during deployment |
| Per-user overrides (`%APPDATA%\containers\registries.conf`) removed | Scanned and removed during deployment |
| `short-name-mode = "enforcing"` | Errors on unknown short names to prevent typosquatting |
| SHA256 tamper detection | Reference hash stored in `%ProgramFiles%\PodmanOps\registries.conf.sha256`; daily health check auto-restores if tampered |

---

## 5. WSL Distribution Compliance Requirements

### 5.1 Approved Distributions

| Name Pattern | Required OS ID | Required Version | Purpose |
|-------------|----------------|------------------|---------|
| `podman-machine-*` | `fedora` | Any (Podman-managed) | Podman container runtime |
| `CentOS*` / `centos*` | `centos` | `9` | Org-managed CentOS Stream 9 |

### 5.2 Validation Layers

| Layer | Check | Action on Failure |
|-------|-------|-------------------|
| **Layer 1 — Name** | Distro name must match an approved pattern | Log violation via syslog |
| **Layer 2 — OS Fingerprint** | `/etc/os-release` must match expected `ID` and `VERSION_ID` | Log violation via syslog |

> Any distribution not matching both layers is flagged. Prevents an attacker from importing a Kali image renamed to "CentOS" to bypass name-only checks.

### 5.3 Enforcement Levels

| Level | Mechanism | Scope | Action |
|-------|-----------|-------|--------|
| **Detection** | Daily Health Check (scheduled task, SYSTEM) | All users via HKU registry | Log violations to syslog |
| **Remediation** | Intune Proactive Remediation (user context) | Current user | Unregister unauthorized distros + syslog + MITRE ATT&CK T1202 tagging |

---

## 6. Scheduled Task Requirements

### 6.1 Fix WSL vmcompute (Startup)

| Setting | Value |
|---------|-------|
| **Task Name** | Fix WSL vmcompute |
| **Trigger** | At startup (60-second delay) |
| **Run As** | NT AUTHORITY\SYSTEM |
| **Retries** | 3 attempts, 1-minute interval |
| **Purpose** | Restart `vmcompute` + `LxssManager` services to prevent WSL logon failures |
| **Script** | `%ProgramFiles%\PodmanOps\Fix-WslVmcompute.ps1` |

### 6.2 Podman Daily Health Check

| Setting | Value |
|---------|-------|
| **Task Name** | `Podman Daily Health Check` |
| **Trigger 1** | Daily at 8:00 AM |
| **Trigger 2** | At system startup (180s delay) |
| **Run As** | NT AUTHORITY\SYSTEM |
| **Execution Timeout** | 15 minutes |
| **Retries** | 2 attempts, 5-minute interval |
| **Network** | Required |
| **Purpose** | registries.conf integrity, WSL distro audit, Podman machine health & auto-reset |
| **Script** | `%ProgramFiles%\PodmanOps\podman-DailyHealthCheck.ps1` |

### 6.3 Health Check Flow

| # | Check | Action |
|---|-------|--------|
| 1 | `registries.conf` tampered? | Auto-restore from reference copy, log to syslog |
| 2 | WSL distros compliant? | Audit all users via registry, log violations to syslog |
| 3 | Machine exists? | If not found, perform fresh init from internal registry |
| 4 | Machine state? | If stopped, try simple start before full reset |
| 5 | Machine responsive? | Runs `podman info` with 30s timeout to detect hung machines |
| 6 | Registry config intact? | Verifies internal registry is still the search registry |
| 7 | All checks pass? | Log success, exit — no reset needed |
| 8 | Any check fails? | Full reset: stop → `wsl --terminate` → `podman machine reset -f` → init from internal registry → start → verify (up to 2 retries) |

---

## 7. Podman Machine Requirements

| Setting | Value |
|---------|-------|
| **Provider** | WSL |
| **Machine Image** | `https://registry.example.com/repository/raw-releases/bin/podman/machine-os-wsl/latest/podman-machine.x86_64.wsl.tar.zst` |
| **CPUs** | 2 |
| **Memory** | 2048 MB |
| **Disk** | 15 GB |
| **Machine Name** | `podman-machine-default` |

> The `--image` flag points to the internally hosted Fedora machine image. Your network filter may block the default public download URL.

---

## 8. Syslog / Splunk Requirements

### 8.1 Transport

| Setting | Value |
|---------|-------|
| **Protocol** | UDP |
| **Port** | 5535 |
| **Server** | `syslog.example.com` |
| **Format** | RFC 5424 with JSON payload |
| **App Name** | `podman-healthcheck` |

### 8.2 Splunk Queries

**Health check events:**
```
index=your_index sourcetype="podman:daily:healthcheck"
| table _time hostname username initial_state action_taken result_final retries
| sort - _time
```

**Machines requiring daily resets (persistent issues):**
```
index=your_index sourcetype="podman:daily:healthcheck" action_taken="full_reset"
| stats count by hostname
| where count > 5
| sort - count
```

**Machines that failed recovery:**
```
index=your_index sourcetype="podman:daily:healthcheck" result_final="reset_failed"
| table _time hostname username
```

**WSL compliance violations:**
```
index=your_index sourcetype="wsl:compliance"
| table _time hostname username distro_name violation_type action_result actual_os_pretty
| sort - _time
```

---

## 9. Intune Proactive Remediation Requirements

### 9.1 WSL Distribution Allowlist Enforcement

| Setting | Value |
|---------|-------|
| **Name** | WSL Distribution Allowlist Enforcement |
| **Detection Script** | `WSL-EnforceDistroAllowlist.ps1 -Mode Detect` |
| **Remediation Script** | `WSL-EnforceDistroAllowlist.ps1 -Mode Remediate` |
| **Run in 64-bit PowerShell** | Yes |
| **Run as logged-on user** | Yes (required for HKCU/WSL access) |
| **Schedule** | Every 1 hour |
| **Assignment** | Developer endpoint group (pilot 2 weeks, then org-wide) |

### 9.2 Podman Registry Lockdown Compliance

| Setting | Value |
|---------|-------|
| **Name** | Podman Registry Lockdown Compliance |
| **Detection Script** | Detect-PodmanRegistryLockdown.ps1 |
| **Remediation Script** | Deploy-PodmanRegistryLockdown-Windows.ps1 |
| **Run in 64-bit PowerShell** | Yes |
| **Run as** | System context (needs ProgramData write access) |
| **Schedule** | Every 1 hour |

---

## 10. Deployment Artifacts

| File | Owner | Deployment Method | Purpose |
|------|-------|-------------------|---------|
| `Deploy-Podman.ps1` | Security / Packaging | Manual / Intune | One-shot deployment (all phases) |
| `podman-DailyHealthCheck.ps1` | Security | Scheduled Task | Daily health check & auto-reset |
| `Fix-WslVmcompute.ps1` | Security | Scheduled Task | Restart vmcompute at startup |
| `registries.conf` | Security | Deployed by Deploy-Podman.ps1 | Internal registry lockdown |
| `SHA256SUMS` | Security | Verified by Deploy-Podman.ps1 | MSI integrity checksums |
| `WSL-EnforceDistroAllowlist.ps1` | Security | Intune Remediation | WSL distro detect + remediate |
| `defenderplugin-x64-*.msi` | Microsoft | Deployed by Deploy-Podman.ps1 | MDE for WSL plug-in |
| `podman-installer-*.msi` | Red Hat | Deployed by Deploy-Podman.ps1 | Podman CLI installer |

---

## 11. Approvals

| Role | Name | Date | Signature |
|------|------|------|-----------|
| **Security** | Mohammed Ali | | |
