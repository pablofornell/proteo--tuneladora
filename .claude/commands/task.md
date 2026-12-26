---
description: The standard day-to-day loop on one machine — L1 read, plan, confirm if destructive, execute (directly, or via machine-operator when long or noisy), verify, write the vault. Use this for ordinary work.
argument-hint: <machine> <description of the task>
allowed-tools: Read, Grep, Glob, Bash, Agent(machine-operator, vault-writer, drift-auditor)
---

# Task on `$1`

**Machine:** `$1`
**Task:** everything after the machine name in: `$ARGUMENTS`

This is the standard loop. Follow it in order; do not skip the verify step and do not
skip the vault write.

---

## Step 1 — L1 read (you, not a subagent)

```bash
tools/fleet.sh brief $1
```

If the task can interrupt the machine or anything it serves (reboot, network, DNS, storage,
hypervisor, a shared service), also run `tools/fleet.sh impact $1`.

Escalate to **L2** (the one `vault/services/<name>.md` concerned, or `vault/02_SERVICES.md`
when there is none, and `vault/04_NOTES.md`) **only if** the task
touches a service, a config file or a package. For anything historical, **L3 by `grep -n`
only**, never `cat` (`SPEC.md §3`).

If `$1` is a group rather than a machine, or the task is the same change on several
machines, this is the wrong command: use `/fleet`.

## Step 2 — Plan

State, in five lines or fewer:

- what you will change,
- the exact commands,
- the verification command and its expected result,
- the rollback,
- whether this is destructive, and what `impact` says is affected.

Check the plan against the machine's own `CLAUDE.md` — machine-specific rules
override global ones (capabilities that must be re-applied, services that need an
explicit restart, ports that must not be bound, firewall rules that come first).

## Step 3 — Confirm if destructive

**Stop and ask the operator** before: deleting data, stopping or removing a
production service, rewriting firewall rules, destroying or recreating a container,
touching DNS/proxy/VPN on a node marked critical, or anything with no rollback.

Read-only inspection needs no confirmation. When in doubt, ask — it costs one turn.

Container lifecycle (start/stop/destroy) is driven **from the parent**, never from
inside the child. If the task implies that, the target of the operation is the parent.

## Step 4 — Execute

**Directly, when it is a handful of commands:** `ssh <ssh_alias> "<command>"`, checking the
exit code each time. A subagent would cost more than it saves.

**Through one `machine-operator`, when the work is long or its output is noisy** (installs,
debugging, log digging). Give it the machine name, the bounded task, the plan from step 2
with its verification command, the L1 output you already have, and the reading tier. It
returns a structured block.

When the task needs different work on several machines (say, a DNS record here and a vhost
there), launch one `machine-operator` per machine in a single message if the parts are
independent; otherwise run them in dependency order.

## Step 5 — Verify

Run the verification command from the plan. If a subagent did the work, its block must
contain a real verification command and a real result; if it does not, send it back.
No verification, no `success`.

## Step 6 — Vault write

- **Log entry:** `tools/log_entry.sh --machine $1`, entry on stdin (`SPEC.md §4.1`). It
  checks, places and rotates.
- **One or two fields or rows:** edit them yourself (`STATE.md`, `02_SERVICES.md`, …).
- **A script or unit file:** change it in `TOOLS/` and use `tools/deploy.sh` (`SPEC.md §8.2`).
- **Changes across several notes or machines:** hand the `vault_updates` block to
  `vault-writer`.

`STATE.md` is the single source of truth for ip/status, and the folder for topology; do not restate it in prose.
No secret values, locations only: `<redacted YYYY-MM-DD — live value: <location>>`. If a
child was added, removed or moved, the **parent's** `08_CONTAINERS.md` changes too.

## Step 7 — Report

Six lines, maximum:

```
$1 — <task> : success | partial | failed
Changed:      <what>
Verified by:  <command → result>
Rollback:     <how>
Vault:        <files written>
Follow-up:    <anything left, or "none">
```

Never claim success you did not verify. Never print credentials, key material or raw
hostnames.
