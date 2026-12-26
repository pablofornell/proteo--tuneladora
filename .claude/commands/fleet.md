---
description: The same operation on a group of machines — select, assess, canary, then waves, stopping on failure, with one aggregated report. Also answers read-only questions across the fleet.
argument-hint: <selector or group in words> <description of the operation>
allowed-tools: Read, Grep, Glob, Bash, Agent(machine-operator, vault-writer)
---

# Fleet operation

**Request:** `$ARGUMENTS`

For one machine use `/task`. For documentation drift use `/audit`.

## 1. Select

Turn the request into selectors and show the resulting list. `tools/fleet.sh --help` has
them all: `--tag`, `--site`, `--type`, `--parent`, `--under`, `--os`, `--status`, `--machine`.

```bash
tools/fleet.sh list <selectors>
```

If the request names a group the records cannot select ("the database servers"), propose the
machines you believe it means and the `tags` that would make it selectable. Do not guess
silently.

## 2. Read-only? Answer and stop

```bash
tools/fleet.sh run <selectors> -- '<command>'
```

One command, all machines in parallel, no subagents and no log entries. Keep the command's
output small (`df -h / | tail -1`, not `df -h`): it all lands in this context. Report
exceptions, not every healthy machine.

`fleet.sh run` is for inspection. Never use it for a change.

## 3. Plan a change

Read each target's own rules: `CLAUDE.md` and Open Issues, from `tools/fleet.sh brief`. For
more than about ten machines, leave that to each operator and read only the canary's here.
Run `tools/fleet.sh impact` for any target that is a parent, or that the change can interrupt.

Then state:

- **the operation**, identical for every target, idempotent, with its verification command,
  expected result and rollback;
- **excluded machines**, and why: a machine rule forbids it, already in the desired state,
  stopped, no access;
- **waves**:
  1. **Canary:** one machine, the least critical that is still representative. A mixed
     group (distributions, versions, hardware) needs one canary per kind.
  2. **Then** waves of up to 5, growing only while they stay clean. Never put a machine and
     something it depends on, or two machines that back each other up, in the same wave.
  3. **Last:** hypervisors, DNS, proxies, storage: whatever `impact` says the rest needs;
- **the stop rule:** any failed verification stops the rollout, unless the operator agrees
  otherwise beforehand.

**Get the operator's confirmation for the whole plan** when any step is destructive or
interrupts a service (`CLAUDE.md`, behaviour and safety). One confirmation covers the listed
machines and waves, nothing beyond them.

## 4. Execute

- **Canary:** run it yourself or through one `machine-operator`. Verify it, and let a service
  run long enough to show a delayed failure. If the plan needs changing, change it now and
  say so.
- **Each wave:** one `machine-operator` per machine, all in a single message, each with the
  exact plan, the verification command, and the instruction to return `status: failed`
  instead of improvising if the machine differs from the canary.
- **Between waves:** read every result. On a failure, stop: do not start the next wave and do
  not roll back machines that succeeded without asking. Report what is done, what failed and
  what was not touched.

## 5. Record

Each changed or failed machine gets its own entry, `tools/log_entry.sh --machine <name>`, all
with the same title so the rollout can be found by `grep`. Anything beyond the log goes to
one `vault-writer`, with the blocks of the whole wave. Then `tools/fleet_index.sh` if any
`STATE.md` changed.

## 6. Report

```
<operation> on <group>: success | partial | failed
Done:         <n>/<total>   <names, or "all" with the exceptions>
Failed:       <name: reason>
Not touched:  <excluded or not reached, and why>
Verified by:  <command → expected result>
Rollback:     <how>
Follow-up:    <or "none">
```
