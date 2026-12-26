# Tuneladora — Structural Specification

Canonical definition of how a machine is represented on disk: files, names, schemas,
reading order, and rotation rules. `tools/new_machine.sh` scaffolds to this spec and
`tools/validate.sh` checks against it. Other documents cite sections as `SPEC.md §N`.

Scope: structure only. Operating rules live in the root `CLAUDE.md`; per-workflow
procedure lives in `workflows/`.

**Section map**

| § | Topic |
|---|-------|
| 1 | `STATE.md` — the machine descriptor |
| 2 | Vault file set and numbering |
| 3 | Tiered reading (L1 / L2 / L3) |
| 4 | Task log format, rotation and archive |
| 5 | Secret redaction |
| 6 | Language policy |
| 7 | Obsidian vault layout and linking |
| 8 | Machine folder layout |

---

## §1 — `STATE.md`

One per machine, at the machine folder root: `<machine>/STATE.md`.

It is the single source of truth for what the folder tree cannot say: address, access, OS,
status, dependencies. Topology is **not** in it (§1.2). It is the only mandatory read besides the root `CLAUDE.md` and the machine's own `CLAUDE.md`
(§3). It replaces the legacy per-machine `HIERARCHY` descriptor, which is **deleted**
repo-wide — no machine keeps one.

**Keep it small: it shares the 6 KB L1 budget with the machine's `CLAUDE.md` (§3).** What
does not fit belongs in a vault note, not here.

### 1.1 Schema

YAML frontmatter, then a short body. Every key below is required; use `null` where a
value does not apply. Optional keys are in §1.4.

```yaml
---
machine: hef-net
container_id: 106              # guest ID on the parent, Docker container name, else null
connection: proxyjump          # direct | proxyjump | docker-exec
ssh_alias: hef-net             # null if not reachable yet, and always for docker-exec
ip: 192.168.0.10
ip_assignment: static          # static | dhcp | none
status: running                # running | stopped | unknown
os: "Ubuntu 24.04"
depends_on:
  - machine: hef-proxmox
    role: hypervisor
    detail: "lifecycle managed via pct on the parent"
provides_to:
  - machine: hef-docker
    role: reverse-proxy
    detail: "publishes ups.home.lan -> 192.168.0.22:8088"
backups:
  policy: required             # required | none-by-design | undecided
  configured: true
  destination: "hef-nas-4800:/volume1/backups/..."
  last_verified: 2026-08-04
auto_updates:
  configured: true
  tool: unattended-upgrades
  schedule: "daily + weekly full-upgrade Sun 05:00 UTC"
last_reconciled: 2026-09-12
---
```

### 1.2 Field rules

- **Topology lives only in the folders.** Name, parent, type and children are read from the
  path by every tool, and `validate.sh` FAILs a `parent:`, `type:` or `children:` key: a
  copy is one more thing to keep true. The one exception is a root node that is a VM (a
  VPS), which the path cannot tell from a physical machine: it says `type: vm`. To see it,
  `tools/fleet.sh list`.
- **The type says where a node sits and who controls its lifecycle, not what it does.**
  What it does goes in `tags` (§1.4) and `CONTEXT.md`. The four values cover a data
  centre without a new one per product:

  | `type` | Use it for | Lifecycle driven from |
  |--------|------------|-----------------------|
  | `bare-metal` | Any physical root node: server, NAS, switch, firewall, appliance | the device itself |
  | `vm` | A virtual machine on any hypervisor. At the root, one whose hypervisor is not managed here (VPS, cloud) | the parent, or the provider |
  | `lxc` | A system container: own init, own SSH daemon | the parent |
  | `docker` | An application container managed as a machine in its own right (rare, see below) | the parent |

  How a parent lists, enters and restarts its guests (`pct`, `qm`, `virsh`, `docker`, …)
  is recorded in **that parent's** `CLAUDE.md`, so no workflow has to know every product.
- **A Docker container belongs to the machine that runs the Docker engine**, never to the
  hypervisor underneath. Proxmox hosts VMs and LXCs; Docker runs inside one of them, so the
  chain is `hypervisor → lxc → containers`. By default those containers are **services of
  that LXC** (or VM, or host): rows in its `08_CONTAINERS.md` and `02_SERVICES.md`, with no
  folder of their own. Give one a `docker` folder, under the engine's machine, only when it
  needs its own rules, log and history.
- **Names are unique across the whole fleet**, not just under one parent: the name is the
  folder, the SSH alias and the key every reference uses. Guest IDs are the opposite:
  unique only per hypervisor, so never look a guest up by ID without its parent.
- **`connection: docker-exec`** means there is no SSH endpoint. `ssh_alias` is `null` and
  commands go through the parent: `ssh <parent> "sudo -n docker exec <container_id> sh -c '<cmd>'"`.
- `depends_on` / `provides_to` describe **service-level** relationships only — what this
  machine needs from another to function, and what it serves to another. They are not a
  restatement of the parent/child tree.
- `container_id` is the guest's ID on its parent (a VMID, for a VM or an LXC), the Docker
  container name, or `null` for root nodes.
- `ip_assignment: none` is for machines with no IP of their own (e.g. a Docker container
  on the host network).
- `last_reconciled` is the date the **whole** frontmatter was last checked against the live
  machine: by `tools/reconcile.sh --write`, or by hand where the probe cannot run. An
  ordinary task does not move it. `null` means never.
- **`backups.policy`** separates a decision from a gap: `required`, `none-by-design` (the
  reason is in `06_BACKUPS.md`), or `undecided`. `validate.sh` warns about an undecided
  machine, a required backup that is not configured, and a verification older than 60 days.
  `tools/fleet.sh backups` shows the whole fleet.
- `backups.last_verified` means a restore or snapshot listing was actually observed —
  not that a job is configured. `configured: true` with a stale `last_verified` is a
  legitimate and useful state, and shows up as a warning.

### 1.3 Body

Three short sections, in this order:

- `## Services` — compact table, columns `Service | Port | Unit | Status`. One line per
  service. Detail goes to `02_SERVICES.md`. `reconcile.sh` reads it: a Unit cell that
  starts with a code span names systemd system units (`` `a`, `b` `` is two), `compose`
  means a container, and any other prose is ignored. The **first word** of Status is the
  documented state; `stopped`, `disabled`, `inactive` or `retired` expect the unit to be
  down, `unknown` skips it, anything else expects it active.
- `## Open Issues` — dated bullets (`- 2026-09-12: ...`), or the single word `none`.
  Remove a bullet when the issue is closed; the history stays in the task log.
- `## Read Next` — pointers telling the agent which vault notes matter for which kind of
  task, e.g. "DNS or proxy work → `02_SERVICES.md`, `04_NOTES.md`". This is what keeps
  L2/L3 reads targeted (§3).

### 1.4 Optional keys

For addressing a fleet by group instead of by name. Add them, right before
`last_reconciled`, when there is something to group:

```yaml
site: bcn-1                    # one physical or provider location
tags: [prod, database]         # role, environment, criticality, owner: anything you select by
```

Both hold lowercase slugs. `tools/fleet.sh list --site bcn-1 --tag prod` selects on them.
Reuse an existing tag before inventing one (`tools/fleet.sh list` shows them), and put
nothing in a tag that another key already says.

---

## §2 — Vault file set and numbering

Canonical set, under `<machine>/vault/`:

```
00_INDEX.md
01_SYSTEM_INFO.md
02_SERVICES.md
03_TASK_LOG.md            # rotated: 5 most recent entries only (§4)
04_NOTES.md
05_SECURITY.md
06_BACKUPS.md
07_UPDATES.md
08_CONTAINERS.md          # parents only (hosts with VMs or containers)
09_TROUBLESHOOTING.md     # optional
services/<name>.md        # optional, one per service (§2.3)
archive/YYYY-QN.md        # rotated-out task log entries (§4)
archive/services/<name>.md, archive/notes/<YYYY>.md   # dated history (§2.3)
```

No other numbered files. A machine that hosts nothing omits `08_`; `09_` is created only
when there is something to put in it. Every other file is mandatory.

### 2.1 Fixed numbers

Numbers are fixed by name, globally, whether or not the file exists on a given machine,
and never reused for a different note. (They were once assigned positionally, which gave
two machines different notes under the same number.) `validate.sh` fails the two retired
names, `06_CONTAINERS.md` and `07_TROUBLESHOOTING.md`.

### 2.2 Contents

| File | Contents |
|------|----------|
| `00_INDEX.md` | Table of the vault's own files. Navigation only, no state. |
| `01_SYSTEM_INFO.md` | OS, kernel, hardware, disks, IPs, admin users. |
| `02_SERVICES.md` | Services: what runs and where its detail is (§2.3). |
| `services/<name>.md` | One service: config paths, management commands, current warnings. |
| `03_TASK_LOG.md` | The 5 most recent task entries (§4). |
| `04_NOTES.md` | Free-form observations, quirks, warnings, unresolved uncertainty. |
| `05_SECURITY.md` | SSH access policy, keys, user accounts, firewall posture. |
| `06_BACKUPS.md` | Backup jobs, destinations, schedules, last verified restore. |
| `07_UPDATES.md` | Auto-update mechanism, coverage, schedule, reboot policy. |
| `08_CONTAINERS.md` | Inventory of hosted VMs/containers and their machine folders; on a Docker host, every container, with or without a folder. |
| `09_TROUBLESHOOTING.md` | Known failure modes, diagnosis steps, fixes. |
| `archive/YYYY-QN.md` | Task log entries rotated out of `03_TASK_LOG.md`. |

---

### 2.3 Service notes and budgets

A machine with few services describes them in `02_SERVICES.md`. Once that file or
`04_NOTES.md` passes its budget, give each service its own note, `services/<name>.md` (a
lowercase slug), and leave `02_SERVICES.md` as the index that links them. A task then reads
the index and **one** service.

| File | Budget | Over it |
|------|--------|---------|
| `02_SERVICES.md` | 8 KB | move services out to `services/` |
| `04_NOTES.md`, each `services/<name>.md` | 12 KB | move dated entries that no longer describe the present to `archive/services/<name>.md` or `archive/notes/<YYYY>.md`, verbatim |

`validate.sh` warns over budget and about a service note missing from the index. What
belongs to one service goes in its note, not in `04_NOTES.md`, which is for the machine.

---

## §3 — Tiered reading

The core efficiency rule: context cost scales with the task, not with a machine's history
or the size of the fleet. Reading one machine's whole folder costs ~19k tokens, over a
third of it task-log history with no bearing on the task.

### L0 — which machine? Query, do not read

When the task names a group, a role or a symptom instead of a machine, ask
`tools/fleet.sh list` with selectors. Never open `STATE.md` files one by one to find out,
and never read `machines/00_FLEET.md` whole: it is a generated report for people and
Obsidian, and it grows with the fleet.

### L1 — always, before any action on a machine

One call prints all of it:

```bash
tools/fleet.sh brief <machine>
```

- root `CLAUDE.md` (already loaded in a session; not printed)
- `<machine>/STATE.md` and `<machine>/CLAUDE.md`
- for a guest, a digest of the parent: alias, status, open issues. Read the parent's full
  `STATE.md` only when the task touches lifecycle, storage or networking.

**Budget: `STATE.md` + `CLAUDE.md` stay under 6 KB per machine**, enforced as a WARN by
`validate.sh`. Over it, the machine is carrying content that belongs in a vault note. Fix
the file; do not raise the budget.

### L2 — when the task touches a service, a config file, or a package

- `<machine>/vault/services/<name>.md`, only for the service at hand (`brief` lists them);
  without one, `<machine>/vault/02_SERVICES.md`
- `<machine>/vault/04_NOTES.md`. Over its 12 KB budget, `grep -n '^#'` it and read the
  sections that matter instead of the whole
- `<machine>/CONTEXT.md` — purpose, network role, quirks. Read it when the task needs
  the machine's *why*, not just its *what*. It is not L1: it is prose and routinely
  exceeds the L1 budget on its own.

### L3 — investigation only, and by `grep`, never a full read

`03_TASK_LOG.md`, `archive/*`, `00_INDEX.md`, `01_SYSTEM_INFO.md`, `05_SECURITY.md`,
`06_BACKUPS.md`, `07_UPDATES.md`, `08_CONTAINERS.md`, `09_TROUBLESHOOTING.md`.

Reach for L3 when you need history or a specific recorded fact — "when did this last
change", "what was the old IP", "has this failed before". Grep for the term, read the
matching entry, stop. Opening one of these files whole is a defect, not thoroughness.

### Escalation

Start at L1. Escalate only when the task demonstrably needs it. `STATE.md`'s
`## Read Next` (§1.3) tells you which L2/L3 notes are relevant for the task at hand —
use it instead of guessing.

---

## §4 — Task log: format, rotation, archive

### 4.1 Entry format

```markdown
## YYYY-MM-DD — <short title>
**Requested by:** <user | automated task | workflow name>
**Status:** success | partial | failed
**Summary:** <what changed, in one or two sentences>
**Commands run:**
- `<command>`
**Verification:** <what was checked, and what it returned>
**Rollback:** <the command or procedure that undoes this, or "n/a">
**Notes:** <caveats, follow-ups, links to 04_NOTES.md>
```

All seven fields are present in every entry. Newest entry at the top of the file.
`**Verification:**` is not optional — an entry without evidence is a claim, not a log.

Add entries with `tools/log_entry.sh --machine <name>` (entry on stdin). It rejects a
malformed entry or one holding a secret, inserts it at the top, rotates (§4.2) and
serialises concurrent writers. Do not edit the log by hand.

### 4.2 Rotation

`03_TASK_LOG.md` holds the **5 most recent entries**. When a sixth is added, the oldest
**moves** to `vault/archive/<YYYY>-Q<N>.md`, chosen by the entry's own date (e.g. an
entry dated 2026-08-04 goes to `archive/2026-Q3.md`). Create the archive file on first
use.

Within an archive file, entries keep the **order they had in the log** — they are not
re-sorted by date. These logs were not always appended chronologically, so sorting would
change the sequence of historical records, and §4.3 forbids that as much as it forbids
rewording them. Every entry carries its own date in its heading, and the archive index at
the end of `03_TASK_LOG.md` gives each file's date range, so nothing is lost by leaving
the sequence alone. `tools/rotate_tasklog.sh` implements this.

### 4.3 Append-only, restated

Append-only now means: **entries are never deleted and never reworded.** It no longer
means "one file forever". Moving an entry verbatim into `archive/` is not a violation;
editing its text is. The single permitted edit to an already-written entry is secret
redaction under §5.

---

## §5 — Secret redaction

Writing a secret value into any vault file, `STATE.md`, `CONTEXT.md` or `CLAUDE.md` is
forbidden — passwords, API keys, tokens, private keys, recovery codes. Record **where
the real value lives**, never the value.

When a secret is found already written into append-only content, redacting it is the one
permitted edit. Replace the value in place with:

```
<redacted YYYY-MM-DD — live value: <where the real value lives>>
```

Example:

```
**Notes:** API key <redacted 2026-09-12 — live value: /etc/adguard/secrets.env on hef-net>
```

Nothing else in the entry changes. This exception exists because the audit found a live
API key and a server password sitting in an append-only log whose own header forbade
fixing them. Rotate the exposed secret as well as redacting it, and log the rotation as
its own task entry.

---

## §6 — Language policy

**English**, for everything the agent reads in order to act:

- root `CLAUDE.md`, `CONTEXT.md`, `README.md`, `REFERENCES.md`, `SPEC.md`, `QWEN.md`
- `workflows/`, `tools/`, `.claude/`
- every machine's `STATE.md`, `CLAUDE.md`, `CONTEXT.md`, `REFERENCES.md`
- vault notes `01`, `02`, `04`, `05`, `06`, `07`, `08`, `09` (and `00_INDEX.md`)

**Verbatim**, for the historical record:

- `03_TASK_LOG.md` and `archive/*` keep existing entries in whatever language they were
  written. Do not translate them — translation is a rewrite, and §4.3 forbids it.
- **New** task log entries are written in English.

Quoted command output, config excerpts and error messages are reproduced exactly,
whatever language they are in. Conversation with the operator follows the operator.

---

## §7 — Obsidian

**One vault, rooted at `machines/`.** Not one per machine. Exactly one `.obsidian/`
directory exists, at `machines/.obsidian/`.

**Cross-machine links are encouraged**: a dependency described in prose should also be a
link.

Links are **path-qualified**, relative to the vault root at `machines/`:

```
[[hef-proxmox/CTs/LXC/hef-net/vault/02_SERVICES]]
[[hef-proxmox/CTs/LXC/hef-net/STATE]]
```

Bare `[[02_SERVICES]]` is ambiguous across machines and is not used, including
inside a machine's own vault.

---

## §8 — Machine folder layout

```
machines/                           # its own git repo; the workflow repo ignores it
├── .obsidian/                      # the single vault config (§7)
├── 00_FLEET.md                     # generated by tools/fleet_index.sh
└── <host>/                         # root node (bare-metal, or a vm with no parent)
    ├── STATE.md                    # §1 — mandatory
    ├── CLAUDE.md                   # machine-specific agent rules
    ├── CONTEXT.md                  # purpose, network role, quirks
    ├── REFERENCES.md               # docs, runbooks, vendor links (optional)
    ├── .env_<host>                 # non-SSH env variables (optional, gitignored)
    ├── vault/                      # §2
    │   ├── 00_INDEX.md … 09_TROUBLESHOOTING.md
    │   └── archive/YYYY-QN.md
    ├── TOOLS/                      # machine-specific scripts and unit files (§8.2)
    ├── VMs/<name>/                 # same layout, recursively
    └── CTs/
        ├── LXC/<name>/             # same layout, recursively
        └── Docker/<name>/          # only under the machine running the engine (§1.2)
```

The path is the topology (§1.2). Scaffold with
`tools/new_machine.sh <name> --type <type> --parent <parent>` — never by hand.

### 8.1 Drift reconciliation

Structure drifts. Reconcile when you touch a machine:

1. `STATE.md` frontmatter against the live machine (`tools/reconcile.sh --machine <name>`).
2. The parent's `08_CONTAINERS.md` after adding, removing or moving any child. Its first
   table is the inventory, and `reconcile.sh` finds the columns by header: `Name`, `Type`,
   `ID` (or `VMID`), `IP`, `Status`, `Machine Folder`. The first word of Status is the state.
3. `depends_on` / `provides_to` on **both** ends of a relationship you change.

**A guest that moves to another hypervisor** keeps its name and history: move its folder
under the new parent, update `container_id`, fix path-qualified links to it
(`grep -rn '<old path>' machines --include='*.md'`, leaving the task log and archives as
they are), and update both parents' `08_CONTAINERS.md`.

### 8.2 `TOOLS/`, versions and `DEPLOY.map`

**The repo copy is the authority.** Change the file in `TOOLS/`, commit it in `machines/`,
then `tools/deploy.sh push <machine> <file>`. Never edit the deployed copy: if someone did,
`pull` adopts it or `push --discard-host-edits` replaces it, and until then `push` refuses.

A file's **version is the number of commits that changed it** in the `machines/` repo, so
nobody maintains a number and an uncommitted file cannot be deployed. Moving a machine's
folder starts the count again. `deploy.sh status` and
`reconcile.sh` compare checksums and report each deployed copy as `current vN`,
`behind vK of vN`, or `edited on the host`.

The deployed path follows a convention (`*.sh` in `/usr/local/bin`, units in
`/etc/systemd/system`, `*.cron` in `/etc/cron.d`, …). For anything else, and for files in
subfolders of `TOOLS/`, add `TOOLS/DEPLOY.map`, one line per file:

```
# <file>            <deployed path>                       [<mode>]  [<command after a deploy>]
site.Caddyfile      /etc/caddy/sites/site.Caddyfile       0644      sudo -n systemctl reload caddy
maintenance/job.sh  /usr/local/sbin/job.sh
helper.py           -
```

`-` means the file is not deployed anywhere, for example a helper run from the workstation.

### 8.3 `machines/` is a private repository

The workflow repo may be public; the records never are. `machines/` is a separate git repo
that the workflow repo ignores, so a commit there stays on this computer until a remote is
added. `tools/init_machines.sh` creates it on a fresh clone from `templates/machines-repo/`
and installs two hooks (re-run it to update them): `pre-commit` refuses staged credentials, and `pre-push` refuses any remote
not approved with `git -C machines config --add tuneladora.privateRemote <url>`.
