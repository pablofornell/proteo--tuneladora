---
description: Orient on one machine — resolve its folder, do the L1 read only, and report a short briefing. Cheap entry point; runs no commands on the machine.
argument-hint: <machine>
arguments: [machine]
allowed-tools: Read, Grep, Glob, Bash(tools/fleet.sh brief *), Bash(tools/fleet.sh list *), Bash(sed -n *), Bash(grep *)
---

# Connect: orient on `$machine`

Get oriented on **$machine** and then **stop**. This is the cheap entry point — no
SSH, no changes, no vault writes. If the operator then wants work done, that is
`/task $machine <description>`.

## 1. L1 read — and nothing more

```bash
tools/fleet.sh brief $machine
```

It resolves the folder and prints `STATE.md`, the machine's `CLAUDE.md` and a digest of the
parent. An unknown name prints the known machines; show them and stop.

**Do not** open anything in `vault/`. If the services are not listed, say so rather than
escalating the read; the point of this command is to stay cheap.

## 2. Report — 12 lines, then stop

```
<machine>  —  <type>, parent <parent or none>
What it is:      <one line from CLAUDE.md's Identity section>
Address:         <ip> (<ip_assignment>), alias <ssh_alias>, <connection>
Status:          <status>  |  OS: <os>
Services:        <from STATE.md's Services table, comma-separated>
Depends on:      <depends_on>
Provides to:     <provides_to>
Backups:         <backups.configured; destination; last_verified>
Auto-updates:    <auto_updates.configured; tool; schedule>
Open issues:     <from STATE.md's Open Issues, or "none">
Rules that matter: <the 2–3 machine-specific rules most likely to bite — the ones
                    about critical services, capabilities, ports, restart-required
                    quirks — not the global rules>
Last reconciled: <last_reconciled>
```

Then stop. Do not connect, do not propose work, do not read further. If `STATE.md`
contradicts `CLAUDE.md`, say so in one extra line and suggest `/audit $machine`.
