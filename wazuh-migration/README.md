# Wazuh server relocation kit

Toolkit and runbook for moving a two-node Wazuh deployment (indexer on one
server, manager + dashboard on the other) to a new site **when the server IPs
change** and ~50 Windows agents point at the manager by IP.

## The four questions this answers

1. **Can the Wazuh manager push its new IP to the agents?**
   **No — by design.** Wazuh's centralized configuration (`agent.conf` shared
   from the manager) deliberately excludes the `<client>` block that holds the
   manager address; the only client setting it can share is
   `force_reconnect_interval`. This prevents a bad config push from orphaning
   an entire fleet. So the re-point has to come from *outside* Wazuh.

2. **Can a GPO edit the agent config files?**
   **Yes — and it is the standard approach for a Windows/AD fleet.** A GPO
   *Immediate Scheduled Task* running as `SYSTEM` executes
   [`Update-WazuhManagerAddress.ps1`](Update-WazuhManagerAddress.ps1) on every
   server: it rewrites the `<server><address>` entries in `ossec.conf`,
   restarts the agent service, and verifies the agent reconnects. It is
   idempotent, backs up the config first, and never touches `client.keys`
   (agent identities survive — **no re-enrollment**). See
   [GPO-DEPLOYMENT.md](GPO-DEPLOYMENT.md).

3. **What is industry best practice?**
   **Make this the last IP-based re-point you ever do.** Point the agents at a
   DNS alias (e.g. `wazuh-manager.corp.example`) instead of the new IP. Do the
   re-point *before* the move, while everything still works — the alias
   resolves to the old IP, so nothing changes behaviorally and there is zero
   risk. On cutover day the migration becomes a DNS record change. Keep the
   old IP as a second `<server>` entry during the transition window so agents
   fail back automatically if the new site has a problem. Full sequencing in
   [RUNBOOK.md](RUNBOOK.md).

4. **Is there a truly zero-touch option?**
   Only at the network layer: re-advertise the old subnet from the core site,
   or 1:1 NAT the old manager IP to the new one. That moves the server without
   touching any agent — but it freezes a dead site's addressing into your
   routing table forever. Acceptable as a *temporary bridge*; do the DNS
   re-point anyway.

## Contents

| File | Purpose |
|------|---------|
| [`RUNBOOK.md`](RUNBOOK.md) | The end-to-end migration runbook: prep, agent re-point, server move (lift-and-shift and rebuild paths), certificates, cutover, rollback, decommission |
| [`GPO-DEPLOYMENT.md`](GPO-DEPLOYMENT.md) | Step-by-step GPO deployment of the re-point script (plus SCCM/Intune/RMM alternatives) |
| [`Update-WazuhManagerAddress.ps1`](Update-WazuhManagerAddress.ps1) | The agent re-point script — idempotent, self-verifying, GPO/RMM-safe |

## The plan at a glance

| When | What | Agent impact |
|------|------|--------------|
| T−2 weeks | Create DNS alias → **old** manager IP (TTL 300). Open firewall from all agent subnets to the new site (1514/tcp, 1515/tcp). Decide lift-and-shift vs rebuild. | None |
| T−1 week | GPO re-point: pilot OU first, then fleet. Agents now use the alias (+ old IP as failover) — still landing on the same manager. Verify 50/50 active. | One service restart (~seconds) |
| T−1 week → T−1 day | Stand up the stack at the core site: move VMs or rebuild; migrate `client.keys`, rules, decoders, groups; **regenerate TLS certs** (new IPs/names in SANs); snapshot/restore indexer data if history must survive. | None |
| **T-0 (cutover)** | Flip the DNS alias to the **new** manager IP, force agents to reconnect (API call on the old manager). Agents re-resolve and land on the new site; old manager stays up as the safety net. | Minutes of buffered (not lost) events |
| T+1 week | Soak, then decommission old servers, unlink the GPO, re-run the script fleet-wide without the failover entry, update MSI install defaults to the alias. | One service restart |

## Key facts worth knowing

- **Agent identity is the key, not the manager's IP.** `client.keys` on the
  manager is the only thing binding agents to it — carry that file over and
  all 50 agents are trusted by the new server instantly.
- **Agents buffer during the gap.** The agent's anti-flood buffer (default
  5,000 events) rides out a short cutover; FIM state re-syncs automatically.
- **Most-missed step: TLS certificates.** If the stack was deployed with
  `wazuh-install.sh` using IPs in `config.yml`, the indexer/filebeat/dashboard
  certs have the *old IPs* baked into their SANs. Regenerate with
  `wazuh-certs-tool.sh` (use DNS names this time). Agent↔manager traffic is
  unaffected (it uses the pre-shared agent keys, not these certs).
- **Version rule:** agents must be ≤ the manager version. Rebuilding on a
  newer Wazuh at the core site is fine; downgrading is not.

## References

- [Centralized configuration (agent.conf) — Wazuh docs](https://documentation.wazuh.com/current/user-manual/reference/centralized-configuration.html)
- [`<client>` reference (ossec.conf) — Wazuh docs](https://documentation.wazuh.com/current/user-manual/reference/ossec-conf/client.html)
- [Agent enrollment — Wazuh docs](https://documentation.wazuh.com/current/user-manual/agent/agent-enrollment/index.html)
