# Add a Container — Workflow

Onboarding an **LXC container** or a **Docker container** as a child machine. It
complements [`ADD_MACHINE.md`](ADD_MACHINE.md), which covers bare-metal hosts and VMs.

Structure (file names, vault numbering, `STATE.md` schema) is defined by
[`SPEC.md`](../SPEC.md). This document is procedure only.

**First, does it need onboarding?** A hypervisor such as Proxmox hosts VMs and LXCs, not
Docker containers: Docker runs *inside* one of them. Its containers are by default
**services of that LXC**, recorded as rows in the LXC's `08_CONTAINERS.md` and
`02_SERVICES.md`, and this workflow is not needed. Use the Docker path below only for a
container that must have its own rules, log and history. Its parent is then the machine
running the Docker engine.

**Running this with an agent:** the driver is the
`/add-container <name> --parent <parent> --type lxc|docker` slash command
([`.claude/commands/add-container.md`](../.claude/commands/add-container.md)). Execution
on a machine belongs to the `machine-operator` subagent and vault writes to
`vault-writer` ([`.claude/agents/`](../.claude/agents/)). Those definitions own the
orchestration protocol; it is not restated here.

**Prerequisites:**

- The parent is a managed machine, at any depth in the tree, and is fully operational (SSH
  works, `tuneladora` configured).
- LXC: the container already exists — on Proxmox, verify with `sudo pct list` on the parent.
- Docker: the container is already running — verify with `docker ps` on the parent.

This workflow *onboards an existing container into the repo*; it does not create one.

The LXC commands below are Proxmox's (`pct`). On another hypervisor, use the equivalents
recorded in the parent's `CLAUDE.md` (`SPEC.md §1.2`); the phases do not change.

Read **L1 only** to start: `tools/fleet.sh brief <parent>`. Escalate to the parent's `02_SERVICES.md` / `04_NOTES.md` only if
the task touches one of its services.

---

## Phase A — Agent: scaffolding

**Choose the name first:** `<role>[-<qualifier>][-<nn>]`, as in `ADD_MACHINE.md`
Phase 1; rules in [`REFERENCES.md`](../REFERENCES.md#machine-names). `<name>` is the name in
this repo. If the container's own hostname or Docker name differs, leave it as it is and
record the Docker name in `container_id`.

```bash
# LXC    → <parent folder>/CTs/LXC/<name>/
bash tools/new_machine.sh <name> --type lxc --parent <parent>

# Docker → <engine's machine folder>/CTs/Docker/<name>/
bash tools/new_machine.sh <name> --type docker --parent <machine running Docker>
```

The script creates `STATE.md`, `CLAUDE.md`, `CONTEXT.md`, `REFERENCES.md`, the canonical
vault (`00_INDEX.md` … `07_UPDATES.md`), `vault/archive/` and `TOOLS/`. For an LXC it
prints an `~/.ssh/config` snippet; for Docker, the command that reaches it.

**`08_CONTAINERS.md` and `--hosts-children`.** LXC and Docker nodes are treated as leaves
by default, so they get no `vault/08_CONTAINERS.md`. A container that itself hosts child
machines needs one — the real case in this repo is `hef-docker`, an LXC running a Docker
engine, with its containers inventoried there. For that, scaffold with:

```bash
bash tools/new_machine.sh <name> --type lxc --parent <parent> --hosts-children
```

If you discover later that a node hosts children, retrofit the note with
`bash tools/new_machine.sh <name> --containers-note`.
`tools/validate.sh` reports a **FAIL** for any machine that has children in the tree but
no `08_CONTAINERS.md`.

**Do not add the SSH config snippet yet** — wait until Phase B confirms the real IP.

---

## Phase B — Agent: discover the container from the parent

All discovery runs **on the parent**. A child is never asked about its own lifecycle.

### LXC

```bash
ssh <parent> "sudo pct list"
ssh <parent> "sudo pct exec <vmid> -- ip -4 addr show eth0 | grep inet"
ssh <parent> "sudo pct exec <vmid> -- systemctl is-active ssh"
```

Record the **VMID** and the **container IP**. They go into `STATE.md` as `container_id`
and `ip` (`SPEC.md §1.1`) — not into prose, and not into a hand-written child list
anywhere.

### Docker

```bash
ssh <parent> "docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'"
ssh <parent> "docker inspect <name> --format '{{json .NetworkSettings.Networks}}'"
```

Record the **container name** (that is the `container_id` for a Docker node) and its
network. A container on the host network has no IP of its own: use `ip_assignment: none`.

---

## Phase C — Access

### LXC — fully autonomous, no handoff

The parent already has `tuneladora` with passwordless sudo, so the agent does all of it.

**C1 — generate the key (agent, locally):**

```bash
bash tools/setup_tuneladora_control.sh --machine <name> --lxc --vmid <vmid>
```

This creates `~/.ssh/tuneladora_<name>` and prints the exact command for the parent.

**C2 — bootstrap the container (agent, via the parent):**

```bash
scp tools/setup_tuneladora_target.sh <parent>:/tmp/

ssh <parent> "bash /tmp/setup_tuneladora_target.sh \
  --pubkey '$(cat ~/.ssh/tuneladora_<name>.pub)' \
  --lxc --vmid <vmid>"
```

One command: creates `tuneladora` inside the container, configures passwordless sudo,
sets up `~/.ssh/`, installs the public key, installs `openssh-server` if missing, enables
the SSH daemon, and locks the password. Idempotent.

**C3 — add the SSH config snippet (agent):** the Phase A snippet, reaching the container
as `<name>` via `ProxyJump <parent>`. `STATE.md` records `connection: proxyjump`.

### Docker — nothing to configure

An application container runs no SSH daemon, so it gets no alias and no `~/.ssh/config`
entry: `STATE.md` records `connection: docker-exec` and `ssh_alias: null`, and commands go
through the parent. Once `container_id` is set, check access and the toolchain:

```bash
tools/fleet.sh run --machine <name> -- 'whoami; which bash python3 curl'
# the same thing by hand:
ssh <parent> "sudo -n docker exec <container_id> sh -c 'whoami'"
```

> Docker containers do **not** use the `tuneladora` user model: commands run as the
> image's default user, often `root` *inside the container*. That is not an SSH root
> login and is fine — but `ssh root@...` is never used and is blocked by a `PreToolUse`
> hook. Record the actual user in `STATE.md` and `CLAUDE.md`.

---

## Phase D — Agent: finalise

1. **Complete `STATE.md`** with the Phase B data (`SPEC.md §1`): `container_id`, `ip`,
   `ip_assignment`, `status`, `os`, `connection`, `ssh_alias`,
   `backups.policy`, `last_reconciled`, plus `depends_on` / `provides_to` for real service relationships.
   The folder already carries containment, so do not restate the tree in `depends_on`, and
   there is **no `parent:`, `type:` or `children:` key** — `tools/validate.sh` fails the machine if
   one appears.
   Write `## Services`, `## Open Issues` and `## Read Next`; keep the file small (`SPEC.md §3`).

2. **Populate `CONTEXT.md` and the vault** from discovery:

   ```bash
   # LXC (standard SSH)
   ssh <name> "uname -a && cat /etc/os-release && df -h && free -h && ip -4 addr show scope global"

   # Docker (docker exec through the parent)
   tools/fleet.sh run --machine <name> -- 'uname -a; cat /etc/os-release; df -h'
   ```

3. **LXC only — harden SSH.** Discover the subnet from the operator's current network;
   never hardcode it:

   ```bash
   SUBNET=$(ip -4 addr show scope global | awk '/inet / {split($2,a,"."); print a[1]"."a[2]"."a[3]".*"}' | head -1)
   PUBKEY=$(cat ~/.ssh/tuneladora_<name>.pub)
   ssh <name> "echo 'from=\"$SUBNET\",no-agent-forwarding,no-X11-forwarding $PUBKEY' > ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
   ssh <name> "sudo passwd -l tuneladora"
   ```

   Test: `ssh -o ConnectTimeout=5 <name> "whoami"` → `tuneladora`. Re-run the `from=`
   step after any change of the operator's network.

4. **Update the parent's `vault/08_CONTAINERS.md`** with a row for this child, following the
   table's own columns:

   ```markdown
   | Name | Type | ID | IP | Connection | Status | Machine Folder |
   | <name> | lxc | 101 | 192.168.0.x | proxyjump | running | machines/<host>/CTs/LXC/<name> |
   ```

   That file belongs to the parent. The child never keeps a list of its siblings or of
   itself.

5. **Write the child's `CLAUDE.md`**: the real connection command, the documented
   fallback through the parent (`ssh <parent> "sudo pct exec <vmid> -- <cmd>"` for LXC),
   critical services, ports, restart-required quirks.

6. **Log the setup** for **both** machines, the child and the parent, with
   `tools/log_entry.sh --machine <name>` (`SPEC.md §4.1`, seven fields).

Secrets: never write a live value into any file under `machines/` — record where it
lives, `<redacted YYYY-MM-DD — live value: <location>>` (`SPEC.md §5`). A `PreToolUse`
hook enforces this.

---

## Phase E — Validate and reconcile (mandatory)

```bash
tools/validate.sh --machine <name>      # must be 0 FAIL
tools/reconcile.sh --machine <name> --write   # record vs. the live container
tools/fleet_index.sh                    # refresh the generated fleet report
```

`validate.sh` checks required files, `STATE.md` schema and enums, legacy leftovers
(the legacy per-machine hierarchy descriptor and the old `06_`/`07_` names are FAILs),
referential integrity of `depends_on` / `provides_to`, a secret scan, task-log
length and the L1 budget.

`reconcile.sh` compares `STATE.md` and the parent's `08_CONTAINERS.md` against what the
hypervisor and the container actually report over SSH — including guests present in
`pct` / `docker ps` but undocumented, and machine folders with no live counterpart. It
never writes to a remote machine. `--offline` skips SSH entirely; `--json` is for cron or
a hook; `--write` touches only `last_reconciled:` and `status:`, and stamps the date only
when the machine itself answered. For a Docker child, set `last_reconciled` by hand once
you have checked its record.

---

## Quick reference: connection models

| Type | `connection` | SSH config pattern | Notes |
|------|--------------|--------------------|-------|
| `lxc` | `proxyjump` | `ProxyJump <parent>` | Standard SSH through the parent as jump host |
| `docker` | `docker-exec` | none; `docker exec` on the parent | No SSH daemon inside the container |

## Quick reference: which workflow

| Machine kind | Workflow |
|--------------|----------|
| Physical server / bare-metal | [`ADD_MACHINE.md`](ADD_MACHINE.md) |
| VM (KVM/QEMU) | [`ADD_MACHINE.md`](ADD_MACHINE.md) |
| LXC container | this file |
| Docker container | usually none: a row in its host's inventory. Otherwise this file |
| NAS, router, appliance with a proprietary OS | [`ADD_NAS.md`](ADD_NAS.md) |
