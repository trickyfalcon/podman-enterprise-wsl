# WSL Distribution Control

## Intune Proactive Remediation Deployment Runbook

**Detection, Remediation & Syslog Integration**

| Field | Value |
|---|---|
| Version | 1.0 |
| Date | March 24, 2026 |
| Author | Mohammed Ali (github.com/trickyfalcon) |

## 1. Overview

This runbook covers the deployment of an Intune Proactive Remediation policy that enforces a WSL (Windows Subsystem for Linux) distribution allowlist across managed Windows endpoints. The solution detects and removes unauthorized Linux distributions while preserving approved workloads, and forwards all remediation events via syslog (UDP 5535) for security monitoring.

> **Note:** WSL distro compliance is also checked automatically by the
> `podman-DailyHealthCheck.ps1` script (runs as SYSTEM at 8 AM + startup).
> It audits all users’ WSL registrations via the registry and logs
> violations to syslog.  The Intune scripts below provide **user-context
> remediation** (unregister) that the SYSTEM-level check cannot do.

### 1.1 Problem Statement

WSL enables users to install arbitrary Linux distributions from the Microsoft Store or via `wsl --import`. Without controls, developers can introduce unmanaged operating environments that bypass endpoint security tooling, creating blind spots for threat detection and incident response.

### 1.2 Solution Design

The solution uses a detect-and-remediate model deployed through Intune Proactive Remediations. A detection script identifies non-compliant endpoints, and a remediation script removes unauthorized distros and logs the action to Splunk. This approach was chosen because WSL does not natively support a distribution allowlist policy.

### 1.3 Approved Distributions

| Pattern | Source | Purpose |
|---|---|---|
| `podman-machine-*` | Podman Desktop | Container runtime for MCP server infrastructure |
| `CentOS*` / `centos*` | `wsl --import` (IT-managed) | Organization-managed CentOS image |

> **Warning**  
> Any distribution not matching these patterns will be automatically unregistered. Users will **not** be warned before removal.

## 2. Prerequisites

- Intune-managed Windows 10/11 endpoints with WSL enabled
- Syslog server (UDP 5535) reachable from endpoints — no tokens required
- Windows Features enabled: `Microsoft-Windows-Subsystem-Linux` and `VirtualMachinePlatform`

## 3. Script Architecture

### 3.1 Combined Enforcement Script

**Filename:** `WSL-EnforceDistroAllowlist.ps1`

A single script handles both detection and remediation via the `-Mode` parameter:

| Mode | Behaviour | Intune Role |
|------|-----------|-------------|
| `Detect` (default) | Two-layer validation (name allowlist + `/etc/os-release` fingerprint). Returns exit code `1` if any unauthorized distro is found, `0` if compliant. | Detection script |
| `Remediate` | Runs detection first, then for each unauthorized distribution: collects forensic details from the WSL registry (base path, default UID, WSL version), executes `wsl --unregister`, sends a structured JSON event via syslog (UDP 5535) with MITRE ATT&CK mapping, and falls back to Windows Event Log (Application log, Event ID 9001) if syslog delivery fails. | Remediation script |

### 3.3 Syslog Event Schema

Events are sent as RFC 5424 syslog messages with a JSON payload via UDP 5535.

| Field | Type | Description |
|---|---|---|
| `action` | string | Always `wsl_unauthorized_distro_remediation` |
| `severity` | string | Event severity (`high`) |
| `distro_name` | string | Name of the unauthorized distribution |
| `distro_basepath` | string | Filesystem path of the distro VHDX |
| `distro_wsl_ver` | string | WSL version (`1` or `2`) |
| `distro_uid` | string | Default UID configured in the distro |
| `action_result` | string | `unregistered` or `unregister_failed` |
| `hostname` | string | Endpoint hostname |
| `username` | string | Logged-in user (`DOMAIN\user`) |
| `timestamp_utc` | string | ISO 8601 UTC timestamp |
| `detection_src` | string | `intune_proactive_remediation` |
| `policy` | string | Policy name for correlation |
| `mitre_tactic` | string | Defense Evasion |
| `mitre_technique` | string | T1202 - Indirect Command Execution |

## 4. Intune Deployment Steps

### 4.1 Configure Syslog

- Verify syslog server (UDP 5535) is reachable from endpoints (check web proxy / firewall rules)
- Update `$SyslogServer` in `WSL-EnforceDistroAllowlist.ps1` if the syslog host differs
- Configure your SIEM to parse the `wsl-compliance` app-name and JSON payload

> **Note**  
> No tokens or secrets are needed — syslog uses source IP for authentication.

### 4.2 Create the Proactive Remediation

1. Navigate to **Intune > Devices > Remediations > Create script package**
2. Name: **WSL Distribution Allowlist Enforcement**
3. Upload detection script: `WSL-EnforceDistroAllowlist.ps1` (runs in default `Detect` mode)
4. Upload remediation script: `WSL-EnforceDistroAllowlist.ps1 -Mode Remediate`
5. Run script in 64-bit PowerShell: **Yes**
6. Run this script using the logged-on credentials: **Yes** (needed for HKCU registry access)

> **Note:** The same script file is uploaded for both detection and remediation.
> Intune invokes it without arguments for detection (exit-code only) and with
> `-Mode Remediate` for remediation (unregister + syslog).

### 4.3 Assignment & Schedule

| Setting | Recommended Value |
|---|---|
| Assignment Group | All developer endpoints (or a pilot group initially) |
| Schedule | Every 1 hour |
| Pilot Duration | 2 weeks on pilot group before org-wide rollout |
| Run as | Logged-on user context (required for WSL and HKCU access) |

## 5. Monitoring

### 5.1 Verification Query (Splunk)

If your syslog server forwards to Splunk, query with:

```spl
index=epintel sourcetype="wsl:compliance"
| table _time hostname username distro_name action_result
| sort - _time
```

### 5.2 Dashboard Panel: Unauthorized Distros Over Time

```spl
index=epintel sourcetype="wsl:compliance" action="wsl_unauthorized_distro_remediation"
| timechart span=1d count by distro_name
```

### 5.3 Dashboard Panel: Top Offending Users

```spl
index=epintel sourcetype="wsl:compliance" action="wsl_unauthorized_distro_remediation"
| stats count by username distro_name
| sort - count
```

### 5.4 Alert: Repeated Violations

Create a Splunk alert for repeat offenders who install unauthorized distros more than 3 times in 24 hours:

```spl
index=epintel sourcetype="wsl:compliance" action="wsl_unauthorized_distro_remediation"
| stats count by username
| where count > 3
```

## 6. Maintenance & Exceptions

### 6.1 Adding a New Approved Distribution

To approve a new WSL distribution, add its name pattern to the `$AllowedDistroPatterns` array in `WSL-EnforceDistroAllowlist.ps1`, then re-upload to Intune. Use a wildcard pattern that matches the exact registration name.

### 6.2 Exception Process

If a user or team requires a distribution not on the allowlist, they must submit a request through the standard exception process. The request should include a business justification, the specific distribution name and version, the intended use case, and the expected duration. Approved exceptions should be added to the allowlist patterns rather than granting per-user bypasses.

### 6.3 Troubleshooting

| Symptom | Resolution |
|---|---|
| Podman machine gets removed | Verify Podman machine name matches `podman-machine-*` pattern. Run `wsl --list --quiet` to check exact name. |
| CentOS distro gets removed | Verify import name starts with `CentOS` (case-sensitive check). The pattern covers `CentOS*` and `centos*`. |
| No events in SIEM                 | Verify syslog server reachable on UDP 5535. Check web proxy / firewall allows outbound UDP. Test: `Test-NetConnection $SyslogServer -Port 5535 -InformationLevel Quiet` |
| Detection always returns compliant | Ensure script runs in user context (not `SYSTEM`). WSL distros are per-user and registered under `HKCU`. |

## 7. Approvals

| Role | Name | Date | Signature |
|---|---|---|---|
| Security Lead |  |  |  |
| Endpoint Engineering |  |  |  |
| IT Management |  |  |  |
