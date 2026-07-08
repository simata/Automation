# Wazuh migration runbook — site closure, new IPs, zero agent-side hands-on

**Scenario.** Two-node Wazuh stack — node A: indexer; node B: manager +
dashboard — hosted at a site that is closing. Both nodes move to the core
datacenter and get new IPs. ~50 Windows-server agents across multiple sites
currently point at the manager **by IP**.

**Goals.**

1. No manual visits to 50+ servers — the re-point is pushed centrally (GPO).
2. No re-enrollment — agents keep their keys and IDs.
3. No monitoring gap beyond a few buffered minutes at cutover.
4. Never do an IP-based re-point again — agents end up on a DNS alias.

**Placeholders used below** — substitute your real values:

| Placeholder | Meaning |
|---|---|
| `wazuh-manager.corp.example` | New DNS alias for the manager (create in AD DNS) |
| `10.10.5.20` / `10.10.5.21` | OLD manager / OLD indexer IPs |
| `10.20.5.20` / `10.20.5.21` | NEW manager / NEW indexer IPs |

---

## Phase 0 — Preparation (T−2 weeks, no impact)

### 0.1 Inventory the current stack

On the **manager** (node B):

```bash
/var/ossec/bin/wazuh-control info          # manager version — write it down
/var/ossec/bin/agent_control -l            # full agent list + IDs
curl -sk -u <api-user> https://localhost:55000/security/user/authenticate   # API reachable?
```

Record: Wazuh version (manager and typical agent), custom rules/decoders,
agent groups in use, integrations (Slack/VirusTotal/etc.), active-response
customizations, API users, and how much indexed history you must retain
(compliance may decide Path A vs B in Phase 2).

Check how agents were enrolled: `grep -v '^#' /var/ossec/etc/client.keys | awk '{print $3}' | sort -u`.
If it shows `any` (the default with authd), agent source IPs are not pinned —
nothing to worry about there. (Agents aren't moving anyway.)

### 0.2 Create the DNS alias — the strategic fix

In AD-integrated DNS (replicates to every site automatically):

- `wazuh-manager.corp.example` → **A record → 10.10.5.20 (the OLD IP)**, TTL **300**.
- Optional but recommended for the server-to-server config:
  `wazuh-indexer.corp.example` → 10.10.5.21, `wazuh-dashboard.corp.example` → 10.10.5.20.

The alias points at the *current* IP so the agent re-point in Phase 1 changes
nothing behaviorally. The low TTL makes cutover fast later.

Verify from **every** site: `Resolve-DnsName wazuh-manager.corp.example`.

### 0.3 Open the network path to the core site

From **all agent subnets/sites** to the NEW manager IP, before cutover day:

| Source | Destination | Port | Purpose |
|---|---|---|---|
| All agent subnets | 10.20.5.20 (new manager) | 1514/tcp | Agent events + keepalive |
| All agent subnets | 10.20.5.20 | 1515/tcp | Enrollment (new installs / key resets) |
| Admin subnets | 10.20.5.20 | 443/tcp | Dashboard |
| Admin subnets | 10.20.5.20 | 55000/tcp | Wazuh API |
| New manager | 10.20.5.21 (new indexer) | 9200/tcp | Filebeat → indexer |
| New manager (dashboard) | 10.20.5.21 | 9200/tcp | Dashboard → indexer |

(If you changed the agent protocol/port from the default `1514/tcp`, mirror
whatever `<server><port>/<protocol>` your agents actually use.)

### 0.4 Decide the server move strategy

- **Path A — lift-and-shift** (virtualized): replicate/move the two VMs,
  re-IP them at the core site, fix the handful of configs and certs
  (§2A). Keeps *everything* — keys, rules, agent state, indexed history.
  Least work, least risk. **Default choice if the nodes are VMs.**
- **Path B — fresh build**: install a clean stack at the core site (same or
  newer version) and migrate state (§2B). Choose this if the nodes are
  physical, the OS is due for retirement, or you want a version jump as part
  of the move.

---

## Phase 1 — Re-point all agents via GPO (T−1 week, zero-risk window)

> Full click-by-click detail: [GPO-DEPLOYMENT.md](GPO-DEPLOYMENT.md).
> Why GPO and not Wazuh itself: the manager **cannot** change its own address
> on agents — the `<client>` block is excluded from centralized
> configuration on purpose.

Run [`Update-WazuhManagerAddress.ps1`](Update-WazuhManagerAddress.ps1) on
every agent via a GPO Immediate Scheduled Task (as `SYSTEM`):

```
powershell.exe -NoProfile -ExecutionPolicy Bypass ^
  -File "\\corp.example\NETLOGON\wazuh\Update-WazuhManagerAddress.ps1" ^
  -NewManagerAddress "wazuh-manager.corp.example" ^
  -KeepAsFailover "10.10.5.20"
```

Resulting agent config — primary is the alias, old IP is the automatic
fallback:

```xml
<client>
  <server>
    <address>wazuh-manager.corp.example</address>
    <port>1514</port>
    <protocol>tcp</protocol>
  </server>
  <server>
    <address>10.10.5.20</address>
    <port>1514</port>
    <protocol>tcp</protocol>
  </server>
  ...
</client>
```

Because the alias still resolves to the old IP, agents reconnect to the same
manager within seconds. **You are proving the DNS path fleet-wide days before
the move, while rollback is trivial.**

Sequence:

1. **Pilot**: link the GPO to a pilot OU (3–5 servers), `gpupdate /force`,
   check `%ProgramData%\WazuhMigration\Update-WazuhManagerAddress.log` and the
   dashboard (agents must return to *Active*).
2. **Fleet**: link to all server OUs. Within one GP refresh cycle (~90–120
   min) every agent is re-pointed. The script no-ops on hosts without an
   agent and on every re-apply after the first.
3. **Verify count**: dashboard → Agents → *Active* must equal your baseline
   (all ~50), or via API on the manager:
   `GET /agents?status=active` (or `/var/ossec/bin/agent_control -l | grep -c Active`).
4. **Outliers**: any non-domain-joined / workgroup / DMZ boxes get the same
   script by RMM or one manual run. Find stragglers later with the
   verification sweep in GPO-DEPLOYMENT.md §6.

---

## Phase 2 — Stand up the stack at the core site (T−1 week → T−1 day)

### Path A — lift-and-shift VMs

1. Replicate/move both VMs (storage migration, backup/restore, or export/import).
2. Re-IP at the core site (netplan/nmcli/ifcfg as appropriate).
3. Update every place the **old IPs** appear:

   **Indexer node (10.20.5.21):**
   - `/etc/wazuh-indexer/opensearch.yml` — `network.host`, and any
     `cluster.initial_master_nodes` / `discovery.seed_hosts` host entries.
   - `systemctl restart wazuh-indexer`, then
     `curl -sk -u admin:<pw> https://10.20.5.21:9200/_cluster/health` →
     status `green` (single-node setups may legitimately show `yellow`).

   **Manager node (10.20.5.20):**
   - `/etc/filebeat/filebeat.yml` — `hosts: ["10.20.5.21:9200"]` (or the
     indexer alias). Test: `filebeat test output`.
   - `/var/ossec/etc/ossec.conf` — `<indexer><hosts>` section, same change.
   - `systemctl restart filebeat wazuh-manager`

   **Dashboard (same node B):**
   - `/etc/wazuh-dashboard/opensearch_dashboards.yml` — `opensearch.hosts`.
   - `/usr/share/wazuh-dashboard/data/wazuh/config/wazuh.yml` — API `url`.
   - `systemctl restart wazuh-dashboard`

4. **Certificates — do not skip.** If the stack was deployed with
   `wazuh-install.sh`, the node certs carry the **old IPs in their SANs**;
   filebeat→indexer and dashboard→indexer will fail TLS after the re-IP.
   Regenerate with `wazuh-certs-tool.sh` using a `config.yml` that lists the
   **new IPs and (better) the DNS names**, then redeploy to
   `/etc/wazuh-indexer/certs`, `/etc/filebeat/certs`,
   `/etc/wazuh-dashboard/certs` and restart the three services. Putting DNS
   names in the SANs now means the *next* re-IP won't touch certs either.
   Agent↔manager traffic does **not** use these certs (pre-shared keys), so
   agents are indifferent to this step.

### Path B — fresh build + state migration

1. Install indexer, manager, dashboard at the core site — **same version or
   newer** than the old manager (agents must never be newer than the
   manager). Use DNS names in the install `config.yml` so certs are
   IP-agnostic from day one.
2. Stop the new manager, copy state from the old manager
   (`systemctl stop wazuh-manager` on the new side while restoring):

   | Copy | Why |
   |---|---|
   | `/var/ossec/etc/client.keys` | **The crown jewels** — all 50 agent identities. With this file, agents connect to the new manager as if nothing happened. |
   | `/var/ossec/etc/ossec.conf` | Manager config (review before applying; fix indexer host + any old IPs). |
   | `/var/ossec/etc/local_internal_options.conf` | Local tuning. |
   | `/var/ossec/etc/rules/` and `/var/ossec/etc/decoders/` (local/custom files) | Your detection content. |
   | `/var/ossec/etc/lists/` | Custom CDB lists. |
   | `/var/ossec/etc/shared/` | Agent groups and their `agent.conf` files. |
   | `/var/ossec/queue/rids/` | Message counters — avoids anti-replay mismatches on reconnect. |
   | `/var/ossec/queue/db/` | Agent state DBs incl. `global.db` (agent metadata, group assignments). Same-version restore only. |
   | `/var/ossec/queue/agents-timestamp` | Enrollment timestamps. |
   | `/var/ossec/api/configuration/` | API users/RBAC. |
   | `/var/ossec/integrations/`, `/var/ossec/active-response/bin/` (custom files) | Custom integrations / AR scripts. |

   Fix ownership afterwards (`chown -R root:wazuh` / `wazuh:wazuh` matching
   the originals), start the manager, and confirm clean startup in
   `/var/ossec/logs/ossec.log`.
   This mirrors the official *“Backing up and restoring Wazuh”* procedure —
   follow that doc for your exact version if in doubt.
3. **Indexed history** (only if retention requires it): snapshot the
   `wazuh-alerts-*` indices on the old indexer to a shared filesystem/S3
   repository and restore on the new one. If history can be archived instead,
   keep the old indexer VM (powered off) or a final snapshot as the archive
   and start fresh — far simpler.
4. **Dashboard extras**: export/import any custom dashboards via *Stack
   Management → Saved Objects*; recreate dashboard users or migrate the
   indexer `internal_users.yml` via `securityadmin`.

### Either path: pre-cutover checks (T−1 day)

- Old manager still serving all agents (baseline count).
- New stack healthy: manager clean in `ossec.log`, `filebeat test output`
  OK, indexer green/yellow, dashboard logs in.
- **Both managers now hold identical `client.keys`** — either can serve the
  fleet. (Running both simultaneously is safe: each agent talks to exactly
  one manager at a time.)
- Firewall rules from §0.3 verified with `Test-NetConnection 10.20.5.20 -Port 1514`
  from a server at each site.

---

## Phase 3 — Cutover (T-0, a 15-minute change window)

1. **Flip DNS**: change the A record `wazuh-manager.corp.example`
   → `10.20.5.20`. (TTL is already 300 from Phase 0.)
2. **Force the fleet to reconnect** — connected agents hold their TCP session
   and only re-resolve DNS when they reconnect, so kick them from the OLD
   manager:

   ```bash
   # on the OLD manager
   TOKEN=$(curl -sku <api-user>:<pw> -X POST "https://localhost:55000/security/user/authenticate?raw=true")
   curl -sk -X PUT "https://localhost:55000/agents/reconnect?agents_list=all" \
        -H "Authorization: Bearer $TOKEN"
   ```

   (Equivalent blunt instrument: `systemctl restart wazuh-manager` on the old
   node — dropped agents re-resolve the alias and land on the new manager.)
3. **Watch the NEW dashboard**: Agents → *Active* climbs to the full count,
   typically within 1–5 minutes (keepalive is ~10 s; Windows honors the 300 s
   DNS TTL).
4. **Leave the old manager running.** It is your safety net: any agent that
   cannot reach the new site falls back to the old IP via its second
   `<server>` entry and keeps reporting — no monitoring gap while you
   investigate.

**What agents do during the gap:** events queue in the agent's local
anti-flood buffer (default 5,000 events) and drain on reconnect; FIM state
re-syncs automatically. A minutes-long cutover loses effectively nothing.

**Rollback** (if the new site misbehaves): flip the A record back to
`10.10.5.20` and force reconnect again — and even without DNS, agents are
already failing back to the old IP on their own. The old stack was never
touched, so rollback is total and instant.

---

## Phase 4 — Verify, soak, decommission (T-0 → T+2 weeks)

1. **End-to-end test**: fail an RDP logon on a member server at each site →
   alert visible in the new dashboard (rule 60122 or your equivalent).
   `agent_control -lc` on the new manager shows all agents connected.
2. **Soak** for ~1 week with the old manager idling as the net.
3. **Decommission** the old servers (site is closing anyway). Take a final
   VM snapshot/archive if you skipped indexer history migration.
4. **Cleanup pass** — re-run the GPO with the failover entry removed, so
   configs don't reference a dead IP:

   ```
   ... Update-WazuhManagerAddress.ps1 -NewManagerAddress "wazuh-manager.corp.example"
   ```

   Then unlink/delete the GPO after one refresh cycle (the script is a no-op
   forever after, but tidy is tidy).
5. **Fix the future**: update your agent-install automation / golden images
   so new agents enroll against the alias:

   ```
   msiexec /i wazuh-agent.msi /q WAZUH_MANAGER="wazuh-manager.corp.example" WAZUH_REGISTRATION_SERVER="wazuh-manager.corp.example"
   ```

   From now on, any future move is: migrate servers → flip DNS. No agent ever
   gets touched again.

---

## Gotchas and FAQ

- **“Can't the manager just tell the agents the new address?”** No. Shared
  `agent.conf` explicitly cannot carry the `<client>` block (the only client
  setting it can push is `force_reconnect_interval`) — a deliberate guard
  against a config push severing the whole fleet. External push (GPO/RMM) is
  the supported pattern.
- **Never re-enroll to solve this.** Keys are manager-IP-agnostic. Carrying
  `client.keys` over (or moving the VM) preserves all identities; agent IDs,
  names and historical continuity stay intact.
- **Agent registration IPs**: agents enrolled as `any` (authd default) have
  no source-IP pinning. Even pinned ones are fine here — the *agents* aren't
  changing IPs, the manager is, and the manager's own IP appears nowhere in
  the trust model.
- **Cert SANs are the classic post-move breakage** — symptoms: dashboard
  can't reach the indexer, filebeat logs TLS errors, alerts stop indexing
  while agents show connected. Fix = regenerate certs (§2A.4).
- **Version skew**: new manager ≥ agents. If you rebuilt on a newer Wazuh,
  upgrade agents later at leisure (that *can* be done centrally, via the API
  / dashboard agent-upgrade feature — unlike the address).
- **Two managers, one fleet**: during the transition both managers hold the
  same keys; whichever an agent connects to receives its events. Alerts land
  in two indexers during the overlap — expect the old dashboard's data to
  taper off as agents move, and treat the new indexer as authoritative from
  T-0.
- **Counter (rids) mismatches** after a Path-B restore usually mean
  `/var/ossec/queue/rids/` wasn't copied. Default settings tolerate it, but
  if an agent wedges: restart that agent's service — worst case remove its
  rids file on the manager and restart both sides.

## Quick verification crib sheet

| Check | Where | Command |
|---|---|---|
| Agent count | New manager | `/var/ossec/bin/agent_control -l \| grep -c 'Active'` |
| One agent's target + state | Any Windows server | `Select-String -Path 'C:\Program Files (x86)\ossec-agent\ossec.conf' -Pattern '<address>'` and `Select-String -Path 'C:\Program Files (x86)\ossec-agent\wazuh-agent.state' -Pattern 'status'` |
| Rollout log | Any Windows server | `Get-Content $env:ProgramData\WazuhMigration\Update-WazuhManagerAddress.log -Tail 20` |
| Rollout events, fleet-wide | Event Viewer / SIEM | Application log, source `WazuhMigration`, event ID 7514 |
| Manager health | New manager | `tail -f /var/ossec/logs/ossec.log` |
| Shipping to indexer | New manager | `filebeat test output` |
| Indexer health | New indexer | `curl -sk -u admin:<pw> https://10.20.5.21:9200/_cat/indices/wazuh-alerts-*?v` |
