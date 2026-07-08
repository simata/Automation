<#
.SYNOPSIS
    Re-points the Wazuh Windows agent at a new manager address (IP or FQDN).

.DESCRIPTION
    Rewrites the <server> entries inside the <client> block of ossec.conf and
    restarts the Wazuh agent service. Designed for unattended mass rollout via
    GPO (Immediate Scheduled Task or Startup Script), SCCM/Intune, Ansible, or
    any RMM. See GPO-DEPLOYMENT.md alongside this script.

    Design points:
      - Idempotent: exits without touching anything if the config already
        matches, so it is safe for GPO to re-apply on every policy refresh.
      - Takes a timestamped backup of ossec.conf before writing.
      - Preserves every other setting (port, protocol, buffer, enrollment,
        crypto_method, ...) - only the <address> values change.
      - Also updates <manager_address> inside the <enrollment> block if one
        is present, so a future re-enrollment goes to the right place.
      - Never touches client.keys: agents keep their identity, no
        re-enrollment happens.

.PARAMETER NewManagerAddress
    The new manager address agents should report to. Strongly recommended:
    a DNS alias (e.g. wazuh-manager.corp.example) rather than a raw IP, so
    the NEXT move is a DNS change only and this script never runs again.

.PARAMETER KeepAsFailover
    Optional. Address to keep as a SECONDARY <server> entry - typically the
    OLD manager IP. During the migration window agents automatically fall
    back to it if the primary is unreachable. After decommissioning the old
    server, re-run with -NewManagerAddress only to collapse back to a single
    entry.

.PARAMETER OnlyIfCurrentAddress
    Optional safety guard. If set, changes are only made when the current
    primary address matches this value; otherwise the host is skipped
    (exit 0). Useful to avoid touching hand-configured outliers.

.PARAMETER ConfigPath
    Optional explicit path to ossec.conf. If omitted, the standard install
    locations under Program Files / Program Files (x86) are auto-detected.

.PARAMETER VerifyTimeoutSec
    Seconds to wait for the agent to report status='connected' after the
    restart (read from wazuh-agent.state). 0 disables the check. Default 90.

.PARAMETER DryRun
    Log what would change without writing anything or restarting the service.

.EXAMPLE
    .\Update-WazuhManagerAddress.ps1 -NewManagerAddress wazuh-manager.corp.example -KeepAsFailover 10.10.5.20

    Primary becomes the DNS alias, old IP kept as automatic failover.

.EXAMPLE
    .\Update-WazuhManagerAddress.ps1 -NewManagerAddress wazuh-manager.corp.example -DryRun

    Pilot mode: show the rewritten <client> block, change nothing.

.NOTES
    Run elevated. GPO Immediate Tasks / Startup Scripts run as
    NT AUTHORITY\SYSTEM, which has all required rights.

    Exit codes:
      0 = success, already configured, or agent not installed (no-op)
      1 = hard failure (see log; config may or may not have been written -
          the log states exactly how far it got, backup is always on disk
          before any write)
      2 = unsupported config layout (no <client>/<server> block, or legacy
          <server-ip>/<server-hostname> syntax) - fix this host manually
      3 = config updated and service restarted, but status='connected' was
          not confirmed within VerifyTimeoutSec - check DNS/routing/TCP 1514
          (expected if the manager is mid-cutover at that moment)

    Log file: %ProgramData%\WazuhMigration\Update-WazuhManagerAddress.log
    Also writes an Application event log entry (source: WazuhMigration,
    event id 7514) so the rollout can be tracked centrally - including by
    Wazuh itself.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$NewManagerAddress,

    [string]$KeepAsFailover,

    [string]$OnlyIfCurrentAddress,

    [string]$ConfigPath,

    [int]$VerifyTimeoutSec = 90,

    [switch]$DryRun,

    [string]$LogPath = "$env:ProgramData\WazuhMigration\Update-WazuhManagerAddress.log"
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Output $line
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    } catch { }
}

function Write-AppEvent {
    param([string]$Message, [string]$Type = 'Information')
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists('WazuhMigration')) {
            New-EventLog -LogName Application -Source 'WazuhMigration'
        }
        Write-EventLog -LogName Application -Source 'WazuhMigration' `
            -EventId 7514 -EntryType $Type -Message $Message
    } catch { }
}

try {
    $targetDesc = $NewManagerAddress
    if ($KeepAsFailover) { $targetDesc += " (failover: $KeepAsFailover)" }
    Write-Log "=== Wazuh manager re-point starting on $env:COMPUTERNAME -> $targetDesc ==="

    # --- Locate the agent config ---------------------------------------------
    if ($ConfigPath) {
        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            Write-Log "Explicit -ConfigPath '$ConfigPath' not found." 'ERROR'
            exit 1
        }
        $confPath = $ConfigPath
    } else {
        $candidates = @()
        if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'ossec-agent\ossec.conf') }
        if ($env:ProgramFiles)        { $candidates += (Join-Path $env:ProgramFiles 'ossec-agent\ossec.conf') }
        $confPath = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $confPath) {
            Write-Log 'Wazuh agent not found on this host (no ossec.conf under Program Files). Nothing to do.' 'WARN'
            exit 0
        }
    }
    $agentDir = Split-Path -Parent $confPath
    Write-Log "Agent config: $confPath"

    $config = Get-Content -LiteralPath $confPath -Raw

    # --- Parse the <client> block --------------------------------------------
    if (([regex]::Matches($config, '<client>')).Count -gt 1) {
        Write-Log 'Multiple <client> blocks found; only the FIRST will be updated. Review this host manually afterwards.' 'WARN'
    }

    $clientMatch = [regex]::Match($config, '(?s)<client>.*?</client>')
    if (-not $clientMatch.Success) {
        Write-Log 'No <client> block found in ossec.conf - unsupported layout, fix this host manually.' 'ERROR'
        exit 2
    }
    $clientBlock = $clientMatch.Value

    if ($clientBlock -match '<server-ip>|<server-hostname>') {
        Write-Log 'Legacy <server-ip>/<server-hostname> syntax found (pre-3.x agent?). Not touching it - upgrade or fix this host manually.' 'ERROR'
        exit 2
    }

    # Greedy: spans from the FIRST <server> to the LAST </server>, i.e. all
    # server entries as one chunk, leaving the rest of <client> untouched.
    $serverSpan = [regex]::Match($clientBlock, '(?s)<server>.*</server>')
    if (-not $serverSpan.Success) {
        Write-Log 'No <server> entry inside <client> - unsupported layout, fix this host manually.' 'ERROR'
        exit 2
    }

    $addressRegex = [regex]'<address>\s*([^<]*?)\s*</address>'
    $currentAddresses = @($addressRegex.Matches($serverSpan.Value) | ForEach-Object { $_.Groups[1].Value })
    Write-Log ('Current server address(es): ' + ($currentAddresses -join ', '))

    # --- Desired state / idempotency ------------------------------------------
    $desired = @($NewManagerAddress)
    if ($KeepAsFailover) { $desired += $KeepAsFailover }

    if (($currentAddresses -join '|') -eq ($desired -join '|')) {
        Write-Log 'Configuration already matches the desired address list. Nothing to do.'
        exit 0
    }

    if ($OnlyIfCurrentAddress -and $currentAddresses.Count -gt 0 -and
        $currentAddresses[0] -ne $OnlyIfCurrentAddress) {
        Write-Log "Primary address '$($currentAddresses[0])' does not match -OnlyIfCurrentAddress '$OnlyIfCurrentAddress'. Skipping this host." 'WARN'
        exit 0
    }

    # --- Build replacement <server> entries -----------------------------------
    # Use the FIRST existing block as the template so port/protocol/other
    # child settings are preserved exactly as deployed.
    $template = [regex]::Match($clientBlock, '(?s)<server>.*?</server>').Value

    $indent = '    '
    $indentMatch = [regex]::Match($clientBlock, '(?m)^([ \t]*)<server>')
    if ($indentMatch.Success) { $indent = $indentMatch.Groups[1].Value }

    $newBlocks = foreach ($addr in $desired) {
        $addressRegex.Replace($template, "<address>$addr</address>", 1)
    }
    $newServerSpan = ($newBlocks -join ("`r`n" + $indent))

    $newClientBlock = $clientBlock.Replace($serverSpan.Value, $newServerSpan)

    # Keep the enrollment fallback aligned, if the block exists.
    $newClientBlock = [regex]::Replace($newClientBlock,
        '<manager_address>\s*[^<]*?\s*</manager_address>',
        "<manager_address>$NewManagerAddress</manager_address>")

    $newConfig = $config.Replace($clientBlock, $newClientBlock)

    # --- Validate the rewrite before committing it -----------------------------
    $checkClient = [regex]::Match($newConfig, '(?s)<client>.*?</client>').Value
    $resultAddresses = @($addressRegex.Matches($checkClient) | ForEach-Object { $_.Groups[1].Value })
    if (($resultAddresses -join '|') -ne ($desired -join '|')) {
        Write-Log ("Internal validation failed (rewrite produced: " + ($resultAddresses -join ', ') + "). Aborting WITHOUT changes.") 'ERROR'
        exit 1
    }

    if ($DryRun) {
        Write-Log "[DRYRUN] Would rewrite the <client> block to:`r`n$newClientBlock"
        Write-Log '[DRYRUN] No changes made, service not restarted.'
        exit 0
    }

    # --- Backup and write -------------------------------------------------------
    $backupPath = '{0}.bak-{1}' -f $confPath, (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $confPath -Destination $backupPath -Force
    Write-Log "Backup written: $backupPath"

    [System.IO.File]::WriteAllText($confPath, $newConfig)
    Write-Log ('ossec.conf updated. New server address(es): ' + ($desired -join ', '))

    # --- Restart the agent service ----------------------------------------------
    $service = Get-Service -Name 'WazuhSvc', 'wazuh-agent', 'OssecSvc' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $service) {
        Write-Log 'Config updated but no Wazuh agent service found (tried WazuhSvc, wazuh-agent, OssecSvc). Restart the agent manually.' 'ERROR'
        Write-AppEvent "Wazuh re-point on $env:COMPUTERNAME: config updated to $targetDesc but agent service not found." 'Error'
        exit 1
    }
    Write-Log "Restarting service '$($service.Name)'..."
    Restart-Service -Name $service.Name -Force
    Write-Log "Service '$($service.Name)' restarted."

    # --- Verify reconnection (best effort) ---------------------------------------
    $exitCode = 0
    if ($VerifyTimeoutSec -gt 0) {
        $statePath = Join-Path $agentDir 'wazuh-agent.state'
        $deadline = (Get-Date).AddSeconds($VerifyTimeoutSec)
        $connected = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            if (Test-Path -LiteralPath $statePath) {
                $state = Get-Content -LiteralPath $statePath -Raw -ErrorAction SilentlyContinue
                if ($state -match "status='connected'") { $connected = $true; break }
            }
        }
        if ($connected) {
            Write-Log "Agent reports status='connected'. Done."
        } else {
            Write-Log "Agent did not report 'connected' within $VerifyTimeoutSec s. Config IS applied; check DNS resolution, routing and TCP/1514 to $NewManagerAddress. (Expected if the manager is mid-cutover right now.)" 'WARN'
            $exitCode = 3
        }
    }

    $msg = "Wazuh agent re-pointed to $targetDesc on $env:COMPUTERNAME (exit $exitCode)."
    if ($exitCode -eq 0) { Write-AppEvent $msg 'Information' } else { Write-AppEvent $msg 'Warning' }
    Write-Log "=== Finished (exit $exitCode) ==="
    exit $exitCode
}
catch {
    Write-Log "FAILED: $($_.Exception.Message)" 'ERROR'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace 'ERROR' }
    Write-AppEvent "Wazuh re-point FAILED on $env:COMPUTERNAME: $($_.Exception.Message)" 'Error'
    exit 1
}
