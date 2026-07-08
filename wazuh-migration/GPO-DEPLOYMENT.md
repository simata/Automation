# Deploying the Wazuh agent re-point via GPO

Pushes [`Update-WazuhManagerAddress.ps1`](Update-WazuhManagerAddress.ps1) to
every domain-joined Windows server with a Wazuh agent — no reboot, no manual
visits, done fleet-wide within one Group Policy refresh cycle (~90–120 min).

**Mechanism: GPO Preferences → Scheduled Tasks → *Immediate Task*.**
Why not the alternatives:

- *Startup script* — works, runs as SYSTEM, but only fires at boot; servers
  reboot rarely, so the rollout would take a patch cycle to complete.
- *GPP Files/Ini* — can copy whole files but can't surgically edit XML, and a
  wholesale `ossec.conf` replacement would clobber per-host differences
  (groups, profiles). The script edits only the `<address>` values.
- *Immediate Task* — runs as SYSTEM at the next policy refresh on every
  machine, re-applies harmlessly (the script is idempotent), no reboot. ✔

## 1. Stage the script

Copy `Update-WazuhManagerAddress.ps1` to a share every computer account can
read — NETLOGON is ideal because it replicates to every DC/site:

```
\\corp.example\NETLOGON\wazuh\Update-WazuhManagerAddress.ps1
```

If your environment enforces PowerShell script signing
(`AllSigned`), sign the script with your code-signing cert first;
otherwise the `-ExecutionPolicy Bypass` in the task action is sufficient.

## 2. Create the GPO

1. **Group Policy Management** → right-click your *pilot* OU →
   *Create a GPO in this domain, and Link it here…* →
   name: `Wazuh - Re-point agent to manager alias`.
2. Edit the GPO: **Computer Configuration → Preferences →
   Control Panel Settings → Scheduled Tasks**.
3. Right-click → **New → Immediate Task (At least Windows 7)**.
4. **General tab**
   - Name: `Wazuh manager re-point`
   - Action: `Create`
   - Security options: **`NT AUTHORITY\SYSTEM`** — *Run whether user is
     logged on or not* — **Run with highest privileges** — *Hidden*.
5. **Actions tab** → New → *Start a program*:
   - Program: `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`
   - Arguments (one line):

     ```
     -NoProfile -ExecutionPolicy Bypass -File "\\corp.example\NETLOGON\wazuh\Update-WazuhManagerAddress.ps1" -NewManagerAddress "wazuh-manager.corp.example" -KeepAsFailover "10.10.5.20"
     ```

     Substitute your alias and your OLD manager IP. (For the post-migration
     cleanup pass, deploy the same task again *without* `-KeepAsFailover`.)
6. **Common tab**: leave *Apply once and do not reapply* **unchecked**.
   Re-application is deliberate — it catches servers that were off during the
   first pass, and the script exits in under a second when the config already
   matches.

## 3. Pilot (do not skip)

1. Keep the GPO linked to the pilot OU only (3–5 servers).
2. On a pilot server: `gpupdate /force`, wait a minute, then check:

   ```powershell
   Get-Content $env:ProgramData\WazuhMigration\Update-WazuhManagerAddress.log
   Select-String -Path 'C:\Program Files (x86)\ossec-agent\ossec.conf' -Pattern '<address>'
   Select-String -Path 'C:\Program Files (x86)\ossec-agent\wazuh-agent.state' -Pattern 'status'
   ```

   Expected: log ends with `Finished (exit 0)`, two `<address>` lines
   (alias first, old IP second), `status='connected'`.
3. Confirm the pilot agents show **Active** in the Wazuh dashboard.

Optional first step on a single box: run the script by hand with `-DryRun` to
see the exact rewritten `<client>` block without changing anything.

## 4. Fleet rollout

Link the same GPO to all OUs containing Windows servers. Scope options:

- Simplest: link broadly — the script no-ops (exit 0) on machines without a
  Wazuh agent.
- Tighter: security-filter the GPO to a `Wazuh-Agents` computer group, or use
  Item-Level Targeting on the task (e.g. *File exists:
  `C:\Program Files (x86)\ossec-agent\ossec.conf`*).

Rollout completes as machines refresh policy (~90–120 min; immediate with
`gpupdate /force` via your management tooling if you're impatient).

## 5. Monitor the rollout

- **Wazuh dashboard**: Agents → *Active* count must stay at baseline the
  whole time (agents restart in seconds and reconnect to the same manager —
  Phase 1 changes the *name* they use, not where they land).
- **Per-host**: Application event log, source `WazuhMigration`, event ID
  7514 (Information = success, Warning = connected-check timed out,
  Error = needs attention). Since Wazuh collects the Application channel by
  default, you can watch your own rollout *in Wazuh*.
- **Log file** on each host: `%ProgramData%\WazuhMigration\Update-WazuhManagerAddress.log`.

## 6. Verification sweep (find stragglers)

From an admin workstation with WinRM available:

```powershell
$servers = Get-ADComputer -Filter 'OperatingSystem -like "*Server*"' | Select-Object -ExpandProperty Name
Invoke-Command -ComputerName $servers -ErrorAction SilentlyContinue -ScriptBlock {
    $conf = "${env:ProgramFiles(x86)}\ossec-agent\ossec.conf"
    if (Test-Path $conf) {
        [pscustomobject]@{
            Host      = $env:COMPUTERNAME
            Addresses = ((Select-String -Path $conf -Pattern '<address>\s*([^<]+?)\s*</address>' -AllMatches).Matches |
                          ForEach-Object { $_.Groups[1].Value }) -join ', '
        }
    }
} | Sort-Object Host | Format-Table -AutoSize
```

Anything still showing only the old IP: check the host's GPO scope
(`gpresult /r`), or run the script on it directly.

## 7. Cleanup (post-migration)

1. After decommissioning the old manager: change the task's arguments to drop
   `-KeepAsFailover` (or deploy a second one-off task) so agent configs stop
   referencing the dead IP.
2. One refresh cycle later, delete/unlink the GPO.
3. Keep the script staged — with the fleet on a DNS alias you should never
   need it for a move again, but it remains handy for drift correction
   (`-OnlyIfCurrentAddress` guards against touching intentional outliers).

## Alternatives to GPO (same script, different delivery)

| Tool | Delivery |
|---|---|
| **SCCM/MECM** | Package/Program or Run Script, run as SYSTEM |
| **Intune** | Platform script or Proactive Remediation (device context) |
| **Ansible** | `ansible.windows.win_powershell` / `script` module |
| **Any RMM** (NinjaOne, Datto, N-able…) | Run-as-SYSTEM script job |
| **One host, by hand** | Elevated PowerShell: `.\Update-WazuhManagerAddress.ps1 -NewManagerAddress wazuh-manager.corp.example -KeepAsFailover 10.10.5.20` |

Non-domain-joined boxes (DMZ, workgroup) won't get the GPO — hit those with
the RMM or manual option; the script behaves identically.
