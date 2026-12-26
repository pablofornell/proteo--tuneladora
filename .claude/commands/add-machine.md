---
description: Drive workflows/ADD_MACHINE.md to onboard a new bare-metal machine or VM, stopping at each human handoff point. Phases 2 and 3 need the operator.
argument-hint: <name>
arguments: [name]
allowed-tools: Read, Grep, Glob, Bash, Agent(machine-operator, vault-writer)
---

# Add machine: `$name`

Drive `workflows/ADD_MACHINE.md`. **Read that file now** — it is the authority; this
command is the driver around it and marks where you must stop for the human.

Wrong workflow? Route first and stop:

| Target | Use instead |
|--------|-------------|
| LXC or Docker container | `/add-container $name --parent <p> --type lxc\|docker` |
| NAS, router, appliance with a proprietary OS | `workflows/ADD_NAS.md` |
| Bare-metal or VM | this command |

---

## Phase 1 — AGENT: scaffold

```bash
./tools/new_machine.sh $name --type bare-metal
```

(For a VM: `--type vm --parent <host>`; without `--parent` for a VPS or cloud VM whose
hypervisor is not managed here.)

It creates the folder, `STATE.md`, `CLAUDE.md`, `CONTEXT.md` and the canonical vault
set (`00_INDEX 01_SYSTEM_INFO 02_SERVICES 03_TASK_LOG 04_NOTES 05_SECURITY
06_BACKUPS 07_UPDATES`, plus `vault/archive/`). `08_CONTAINERS.md` is emitted
automatically for `bare-metal` and `vm`; `09_TROUBLESHOOTING.md` is optional and
created only when there is something to put in it.

The scaffolded `STATE.md` already matches `SPEC.md §1`. **Leave its placeholders
alone at this point** — `ip`, `os`, `status` and the rest are genuinely unknown until
Phase 4, and `unknown`/`null` are the honest values. Do not invent them, and do not
hand-write a replacement block here; Phase 4 step 9 fills it in.

The scaffold writes its own first `03_TASK_LOG.md` entry.

### ⏸ HANDOFF 1 — AGENT → HUMAN

Print the Phase 2 commands from `ADD_MACHINE.md`, filled in with `$name`, and
**stop**. Do not proceed on your own.

---

## Phase 2 — HUMAN: initial SSH with their personal user

The operator generates a personal key, `ssh-copy-id`s it, adds a temporary
`~/.ssh/config` entry, and verifies `ssh $name "echo ok"`.

**Wait for:** *"SSH ready for `$name`"*.

While waiting: do nothing. Do not poll, do not guess the IP, do not try to connect.

---

## Phase 3 — AGENT prepares, HUMAN executes one command

**Agent, locally:**

```bash
bash tools/setup_tuneladora_control.sh --machine $name
scp tools/setup_tuneladora_target.sh $name:/tmp/
```

The control script prints the public key and the exact command to hand over.

### ⏸ HANDOFF 2 — AGENT → HUMAN

Give the operator exactly one line to run on the target, with the real public key
substituted:

```bash
sudo bash /tmp/setup_tuneladora_target.sh --pubkey 'ssh-ed25519 AAAA...'
```

It creates the `tuneladora` user, configures **passwordless full sudo** (a deliberate,
confirmed operator decision — do not question it or propose narrowing it), sets up
`~/.ssh/`, installs the public key and locks the password.

**Wait for:** *"tuneladora user ready"*. Then, and only then, continue.

---

## Phase 4 — AGENT: harden, discover, finalise

Sequential first — each step depends on the previous:

1. Discover the LAN subnet dynamically (never hardcode it) and restrict
   `authorized_keys` with `from="<subnet>",no-agent-forwarding,no-X11-forwarding`,
   per `ADD_MACHINE.md`. Note in `04_NOTES.md` that a network change means re-applying it.
2. Update `~/.ssh/config` to `User tuneladora` + the dedicated `IdentityFile`.
   (You are authorised to edit `~/.ssh/config` during machine setup.)
3. Test: `ssh $name "whoami"` → must return `tuneladora`. **Never `root`.**
   If this fails, stop and report — do not work around it.

Then, in parallel — launch these as `machine-operator` subagents in a single message:

4. Discover system info → `01_SYSTEM_INFO.md`
5. Populate `CONTEXT.md` with real data (OS, purpose, network, quirks) — never leave
   a template
6. Record SSH key **fingerprints** and access policy → `05_SECURITY.md` (fingerprints
   and locations only; never key material, never a password value)

Then sequential again:

7. Configure automatic security updates with the OS-appropriate tool → `07_UPDATES.md`
8. Verify or configure a backup job → `06_BACKUPS.md`. "no backup — intentional" is a
   valid and required entry when that is the truth.
9. Complete `STATE.md`. Read `SPEC.md §1.1`–`§1.4` first: keys, order, enums and the rules
   for `depends_on` / `provides_to` are there, and `tools/validate.sh` FAILs anything else.
   Set `site` and `tags` if the fleet uses them (`tools/fleet.sh list` shows which exist).
   `backups.last_verified` means a restore or snapshot listing was actually observed. Leave
   `last_reconciled` for the reconcile run at the end.
10. Write `CLAUDE.md` with the real machine-specific rules discovered during setup:
    critical services, ports not to bind, restart-required quirks, important paths. If it
    hosts guests, the commands to list, enter, start and stop them.
11. Log the full setup with `tools/log_entry.sh --machine $name`.

If this machine has a parent, add it to the **parent's** `08_CONTAINERS.md`.

---

## Finish

```bash
./tools/validate.sh --machine $name            # must be 0 FAIL
./tools/reconcile.sh --machine $name --write   # record vs. reality; stamps last_reconciled
./tools/fleet_index.sh
```

Report the result, then print the `/connect $name` briefing so the operator sees
exactly what was recorded.

Secrets rule throughout: nothing secret is ever written into a vault file — record the
location, `<redacted YYYY-MM-DD — live value: <location>>`.
