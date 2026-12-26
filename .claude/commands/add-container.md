---
description: Drive workflows/ADD_CONTAINER.md to onboard an LXC or Docker container as a child machine under an existing parent. Both are fully autonomous once the parent is managed.
argument-hint: <name> --parent <parent> --type lxc|docker
---

# Add container

Arguments: `$ARGUMENTS` — expected `<name> --parent <parent> --type lxc|docker`.

Parse `name`, `parent` and `type`. If any is missing, ask for it and stop; do not
guess a parent or infer a type from the name.

**Read `workflows/ADD_CONTAINER.md` now** — it is the authority; this command is the
driver around it.

## Is it a machine at all?

A Docker container is normally a **service of the LXC, VM or host that runs its engine**, not
a machine (`SPEC.md §1.2`): add a row to that machine's `08_CONTAINERS.md` and
`02_SERVICES.md`, and stop. Continue with `--type docker` only if the operator wants it to
have its own rules and history. Its `--parent` is then the machine running Docker (for
example an LXC), never the hypervisor under it.

## Preconditions (check before anything)

- The parent is a managed machine, at any depth in the tree, and is operational:
  `tools/fleet.sh brief <parent>`. Its `CLAUDE.md` says how it lists and enters guests.
- LXC: the container already exists, e.g. on Proxmox `ssh <parent> "sudo pct list"`.
- Docker: the container is already running — `ssh <parent> "docker ps"`.

If a precondition fails, report it and stop. This workflow onboards an existing
container into the repo; it does not create one.

---

## Phase A — AGENT: scaffolding

```bash
# lxc    → <parent folder>/CTs/LXC/<name>/
# docker → <parent folder>/CTs/Docker/<name>/
./tools/new_machine.sh <name> --type <type> --parent <parent>
```

Add `--hosts-children` **only if this container itself hosts machines** — an LXC
running a Docker engine, for example. `bare-metal` and `vm` always get
`vault/08_CONTAINERS.md`; an `lxc`/`docker` leaf gets it only with that flag, and
`validate.sh` FAILs a machine that has children in the tree but no `08_CONTAINERS.md`.

For an LXC the script prints an SSH config snippet. **Do not add it to `~/.ssh/config`
yet** — wait for Phase B to confirm the real IP.

---

## Phase B — AGENT: discover the container from the parent

All discovery runs **on the parent**. A child is never queried about its own
lifecycle.

**LXC** — record the VMID and IP:

```bash
ssh <parent> "sudo pct list"
ssh <parent> "sudo pct exec <vmid> -- ip -4 addr show eth0 | grep inet"
ssh <parent> "sudo pct exec <vmid> -- systemctl is-active ssh"
```

**Docker** — record the container name/ID and its network:

```bash
ssh <parent> "docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'"
ssh <parent> "docker inspect <name> --format '{{json .NetworkSettings.Networks}}'"
```

These values go into `STATE.md` (`container_id`, `ip`, `ip_assignment`, `status`,
`os`), not into prose.

---

## Phase C — access

### LXC — fully autonomous, no handoff

The parent already has `tuneladora` with passwordless sudo, so the agent does all of it:

```bash
bash tools/setup_tuneladora_control.sh --machine <name> --lxc --vmid <vmid>

scp tools/setup_tuneladora_target.sh <parent>:/tmp/
ssh <parent> "bash /tmp/setup_tuneladora_target.sh \
  --pubkey '$(cat ~/.ssh/tuneladora_<name>.pub)' \
  --lxc --vmid <vmid>"
```

Then add the Phase A snippet to `~/.ssh/config` (`ProxyJump <parent>`) and test.

### Docker — nothing to configure

There is no SSH daemon inside, so there is no alias and no `~/.ssh/config` entry
(`ssh_alias: null`). Once `container_id` is in `STATE.md`, check access through the parent:

```bash
tools/fleet.sh run --machine <name> -- 'whoami; which bash python3 curl'
```

> Docker containers do **not** use the `tuneladora` user model — commands run as the
> image's default user (often `root` *inside the container*, which is not an SSH root
> login and is fine). Record the actual user in `STATE.md`/`CLAUDE.md`. Never
> `ssh root@...` — that is blocked.

---

## Phase D — AGENT: finalise

1. **[sequential]** Complete `STATE.md` with the Phase B data. Read `SPEC.md §1.1`–`§1.4`
   first: keys, order, enums and the rules for `depends_on` / `provides_to` are there, and
   `tools/validate.sh` FAILs anything else. What differs by type:

   | Key | LXC | Docker |
   |-----|-----|--------|
   | `container_id` | guest ID, an integer | container name |
   | `connection` | `proxyjump` | `docker-exec` |
   | `ssh_alias` | `<name>` | `null` |
   | `ip` / `ip_assignment` | its address / `static` or `dhcp` | the same, or `null` / `none` on the host network |

2. **[parallel — launch as `machine-operator` subagents in one message]**
   - Populate `CONTEXT.md` and the vault from discovery (OS, resources, network).
   - **LXC only:** harden SSH — discover the subnet dynamically, restrict
     `authorized_keys` with `from="<subnet>"`, lock the password, then verify
     `ssh <name> "whoami"` → `tuneladora`.

3. **[sequential — after 2]** Update the **parent's** `vault/08_CONTAINERS.md` with a
   row for this child, following the columns the table already has.
   This is the parent's file; the child never maintains its own children list.

4. **[sequential — after 2]** Write the child's `CLAUDE.md`: the real connection
   command, the documented fallback via the parent
   (`ssh <parent> "sudo pct exec <vmid> -- <cmd>"` for LXC), critical services, ports,
   and any restart-required quirks found during setup.

5. **[sequential]** Log the setup in **both** `03_TASK_LOG.md` files — the child's and
   the parent's — with `tools/log_entry.sh`.

---

## Finish

```bash
./tools/validate.sh --machine <name> --machine <parent>   # must be 0 FAIL
./tools/reconcile.sh --machine <name> --write             # record vs. reality
./tools/fleet_index.sh
```

Report the result and print the `/connect <name>` briefing.

Rules that apply throughout: never connect as root (hook-enforced); container
lifecycle is driven from the parent, never from inside the child; never write a
secret value into a vault file — record its location as
`<redacted YYYY-MM-DD — live value: <location>>`.
