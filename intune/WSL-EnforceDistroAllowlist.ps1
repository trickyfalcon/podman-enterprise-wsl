<#
.SYNOPSIS
    WSL Distribution Allowlist Enforcement — Detection & Remediation.
    Two-layer validation: name allowlist + /etc/os-release OS fingerprint.

.DESCRIPTION
    Combines detection and remediation into a single script controlled by the
    -Mode parameter.

    Detect   — Identify unauthorized WSL distros. Returns exit 1 if violations
               found, exit 0 if compliant. Use as the Intune detection script.
    Remediate — Detect + unregister unauthorized distros + log via syslog (UDP).
               Use as the Intune remediation script or run standalone.

    Validation layers:
      Layer 1: Distro name must match an approved wildcard pattern.
      Layer 2: /etc/os-release ID (and optionally VERSION_ID) must match the
               approved fingerprint for that name pattern.  This prevents
               registering a Kali/Ubuntu distro under a name like "CentOS-legit".

.PARAMETER Mode
    Detect     — report only (default). Suitable for Intune detection script.
    Remediate  — detect + unregister + syslog + Event Log fallback.

.NOTES
    Author       : Mohammed Ali (github.com/trickyfalcon)
    License      : MIT
    Version      : 3.0
    Last Updated : 2026-03-27

.EXAMPLE
    # Intune detection (exit code only)
    .\WSL-EnforceDistroAllowlist.ps1

.EXAMPLE
    # Intune remediation or standalone enforcement
    .\WSL-EnforceDistroAllowlist.ps1 -Mode Remediate
#>

[CmdletBinding()]
param(
    [ValidateSet("Detect", "Remediate")]
    [string]$Mode = "Detect"
)

#Requires -Version 5.1

# ============================================================================
# CONFIGURATION
# ============================================================================

# Layer 1: Allowed distro NAME patterns (wildcard)
$AllowedDistroPatterns = @(
    "podman-machine-*",
    "CentOS*",
    "centos*"
)

# Layer 2: Approved OS fingerprints (checked against /etc/os-release)
$ApprovedOSFingerprints = @(
    @{
        NamePattern = "podman-machine-*"
        RequiredID  = "fedora"
        # No VERSION_ID lock — Podman manages its own Fedora version
    },
    @{
        NamePattern   = "CentOS*"
        RequiredID    = "centos"
        RequiredVerID = "9"   # Lock to CentOS Stream 9
    },
    @{
        NamePattern   = "centos*"
        RequiredID    = "centos"
        RequiredVerID = "9"
    }
)

# Syslog (UDP) — used only in Remediate mode
$SyslogServer   = "syslog.example.com"
$SyslogPort     = 5535
$SyslogFacility = 1   # user-level
$SyslogAppName  = "wsl-compliance"

# ============================================================================
# FUNCTIONS
# ============================================================================

function Send-SyslogEvent {
    param ([Parameter(Mandatory)][hashtable]$EventData)
    try {
        $json = $EventData | ConvertTo-Json -Depth 5 -Compress
        $pri  = $SyslogFacility * 8 + 6
        $ts   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        $msg  = "<$pri>1 $ts $env:COMPUTERNAME $SyslogAppName - - - $json"

        $udpClient = [System.Net.Sockets.UdpClient]::new()
        $bytes     = [System.Text.Encoding]::UTF8.GetBytes($msg)
        $udpClient.Send($bytes, $bytes.Length, $SyslogServer, $SyslogPort) | Out-Null
        $udpClient.Close()
        return $true
    }
    catch {
        Write-Warning "Syslog send failed: $($_.Exception.Message)"
        return $false
    }
}

function Get-WSLOsRelease {
    param ([Parameter(Mandatory)][string]$DistroName)
    $result = @{ ID = ""; VERSION_ID = ""; PRETTY_NAME = ""; Error = $null }

    try {
        $raw = & wsl.exe -d $DistroName --exec cat /etc/os-release 2>&1
        if ($LASTEXITCODE -ne 0) {
            $result.Error = "Failed to read os-release (exit $LASTEXITCODE)"
            return $result
        }

        foreach ($line in ($raw -split "`n")) {
            $clean = $line.Trim("`r", "`n", "`0", " ")
            if ($clean -match '^(\w+)=["'']?([^"'']*?)["'']?$') {
                switch ($Matches[1]) {
                    "ID"          { $result.ID = $Matches[2] }
                    "VERSION_ID"  { $result.VERSION_ID = $Matches[2] }
                    "PRETTY_NAME" { $result.PRETTY_NAME = $Matches[2] }
                }
            }
        }
    }
    catch { $result.Error = $_.Exception.Message }
    return $result
}

function Get-WSLDistroDetails {
    param ([Parameter(Mandatory)][string]$DistroName)
    $details = @{ BasePath = "unknown"; DefaultUid = "unknown"; WSLVersion = "unknown" }

    try {
        $lxssPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss"
        if (Test-Path $lxssPath) {
            foreach ($key in (Get-ChildItem $lxssPath -ErrorAction SilentlyContinue)) {
                $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
                if ($props.DistributionName -eq $DistroName) {
                    $details.BasePath   = if ($props.BasePath) { $props.BasePath } else { "unknown" }
                    $details.DefaultUid = if ($null -ne $props.DefaultUid) { "$($props.DefaultUid)" } else { "unknown" }
                    $details.WSLVersion = if ($null -ne $props.Version) { "$($props.Version)" } else { "unknown" }
                    break
                }
            }
        }
    }
    catch { }
    return $details
}

function Get-WSLDistros {
    <#
    .SYNOPSIS
        Returns a cleaned list of registered WSL distro names, or $null if WSL is unavailable.
    #>
    $wslPath = "$env:SystemRoot\System32\wsl.exe"
    if (-not (Test-Path $wslPath)) { return $null }

    $rawOutput = & $wslPath --list --quiet 2>&1
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($rawOutput)) { return @() }

    $rawOutput -split "`n" |
        ForEach-Object { $_ -replace "`0", "" -replace "`r", "" | ForEach-Object { $_.Trim() } } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}

function Test-DistroCompliance {
    <#
    .SYNOPSIS
        Validates a single distro against both layers.
        Returns $null if compliant, or a hashtable describing the violation.
    #>
    param ([Parameter(Mandatory)][string]$DistroName)

    # Layer 1: Name check
    $nameAllowed = $false
    foreach ($pattern in $AllowedDistroPatterns) {
        if ($DistroName -like $pattern) { $nameAllowed = $true; break }
    }
    if (-not $nameAllowed) {
        return @{ Violation = "NAME_VIOLATION"; Detail = "Not in allowlist"; ExpectedOS = ""; ActualOS = ""; ExpectedVer = ""; ActualVer = "" }
    }

    # Layer 2: OS fingerprint
    $osInfo = Get-WSLOsRelease -DistroName $DistroName

    if ($osInfo.Error) {
        return @{ Violation = "OS_READ_FAILURE"; Detail = $osInfo.Error; ExpectedOS = ""; ActualOS = ""; ExpectedVer = ""; ActualVer = ""; OsInfo = $osInfo }
    }

    foreach ($fp in $ApprovedOSFingerprints) {
        if ($DistroName -like $fp.NamePattern) {
            if ($osInfo.ID -ne $fp.RequiredID) {
                return @{ Violation = "OS_MISMATCH"; Detail = "Expected ID='$($fp.RequiredID)', got '$($osInfo.ID)' ($($osInfo.PRETTY_NAME))"; ExpectedOS = $fp.RequiredID; ActualOS = $osInfo.ID; ExpectedVer = ""; ActualVer = ""; OsInfo = $osInfo }
            }
            $reqVer = if ($fp.RequiredVerID) { $fp.RequiredVerID } else { $null }
            if ($reqVer -and $osInfo.VERSION_ID -ne $reqVer) {
                return @{ Violation = "VERSION_MISMATCH"; Detail = "Expected VERSION_ID='$reqVer', got '$($osInfo.VERSION_ID)' ($($osInfo.PRETTY_NAME))"; ExpectedOS = $fp.RequiredID; ActualOS = $osInfo.ID; ExpectedVer = $reqVer; ActualVer = $osInfo.VERSION_ID; OsInfo = $osInfo }
            }
            return $null   # compliant
        }
    }

    return @{ Violation = "NO_FINGERPRINT"; Detail = "No matching OS fingerprint rule"; ExpectedOS = ""; ActualOS = $osInfo.ID; ExpectedVer = ""; ActualVer = $osInfo.VERSION_ID; OsInfo = $osInfo }
}

# ============================================================================
# MAIN
# ============================================================================

try {
    $distros = Get-WSLDistros
    if ($null -eq $distros) {
        Write-Output "WSL binary not found - compliant"
        exit 0
    }
    if ($distros.Count -eq 0) {
        Write-Output "No WSL distributions registered - compliant"
        exit 0
    }

    $violationList    = @()
    $remediatedCount  = 0
    $failedCount      = 0

    foreach ($distro in $distros) {
        $result = Test-DistroCompliance -DistroName $distro
        if (-not $result) { continue }   # compliant

        $violationList += @{ Distro = $distro; Info = $result }
        Write-Output "VIOLATION [$($result.Violation)]: '$distro' — $($result.Detail)"

        # ---- Remediate mode: unregister + log ----
        if ($Mode -eq "Remediate") {
            $regDetails  = Get-WSLDistroDetails -DistroName $distro
            $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
            $timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")

            # Read OS info for name violations (not read during detection)
            $osInfo = if ($result.OsInfo) { $result.OsInfo } else { Get-WSLOsRelease -DistroName $distro }

            $unregResult = & "$env:SystemRoot\System32\wsl.exe" --unregister $distro 2>&1
            if ($LASTEXITCODE -eq 0) {
                $remediatedCount++
                $actionResult = "unregistered"
                Write-Output "  -> Unregistered: $distro"
            }
            else {
                $failedCount++
                $actionResult = "unregister_failed"
                Write-Output "  -> FAILED: $distro — $unregResult"
            }

            $syslogEvent = @{
                action              = "wsl_unauthorized_distro_remediation"
                severity            = "high"
                violation_type      = $result.Violation
                distro_name         = $distro
                distro_basepath     = $regDetails.BasePath
                distro_wsl_ver      = $regDetails.WSLVersion
                distro_uid          = $regDetails.DefaultUid
                actual_os_id        = if ($osInfo.ID) { $osInfo.ID } else { "unknown" }
                actual_os_version   = if ($osInfo.VERSION_ID) { $osInfo.VERSION_ID } else { "unknown" }
                actual_os_pretty    = if ($osInfo.PRETTY_NAME) { $osInfo.PRETTY_NAME } else { "unknown" }
                expected_os_id      = $result.ExpectedOS
                expected_os_version = $result.ExpectedVer
                action_result       = $actionResult
                action_detail       = "$unregResult"
                hostname            = $env:COMPUTERNAME
                username            = $currentUser
                timestamp_utc       = $timestamp
                detection_src       = "intune_proactive_remediation"
                policy              = "WSL Distribution Allowlist Enforcement v3"
                allowed_patterns    = ($AllowedDistroPatterns -join "; ")
                mitre_tactic        = "Defense Evasion"
                mitre_technique     = "T1202"
                mitre_sub           = "T1202.001"
            }

            $ok = Send-SyslogEvent -EventData $syslogEvent
            if (-not $ok) {
                try {
                    $msg = "WSL Violation [$($result.Violation)] | Distro: $distro | " +
                           "Actual OS: $($osInfo.PRETTY_NAME) | User: $currentUser | " +
                           "Action: $actionResult | Syslog delivery FAILED"
                    Write-EventLog -LogName Application -Source "WSL-Compliance" `
                        -EventId 9001 -EntryType Warning -Message $msg -ErrorAction SilentlyContinue
                }
                catch { }
            }
        }
    }

    # ---- Exit codes ----
    if ($Mode -eq "Detect") {
        if ($violationList.Count -gt 0) {
            $summary = ($violationList | ForEach-Object { "$($_.Info.Violation): '$($_.Distro)'" }) -join "; "
            Write-Output "NON-COMPLIANT: $summary"
            exit 1
        }
        $allowedList = $distros -join ", "
        Write-Output "COMPLIANT: All WSL distros passed name + OS validation: $allowedList"
        exit 0
    }
    else {
        Write-Output "Remediation complete: $remediatedCount removed, $failedCount failed"
        if ($failedCount -gt 0) { exit 1 }
        exit 0
    }
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
