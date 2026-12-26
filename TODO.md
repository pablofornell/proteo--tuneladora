# TODO

Repository-level follow-ups only. **Per-machine issues do not live here.**

## Where the real work is tracked

- **Open issues per machine:** the `## Open Issues` section of each
  `machines/**/STATE.md`, as dated bullets (`SPEC.md §1.3`). That is the tracker — it
  sits next to the machine it concerns and is read as part of L1. Do not duplicate those
  items into this file; a copy here would drift within a week, which is the exact failure
  the audit was about.
- **Drift between the documentation and reality:** `tools/reconcile.sh` finds it on
  demand. Run `tools/reconcile.sh` for the whole repo or `--machine <name>` for one, and
  `/audit` to have the read-only `drift-auditor` interpret the output and propose fixes.
  A finding is not a TODO item until someone has decided which side is wrong.

## Open, repo-level

- **Weekly drift check: template ready, not installed.** `templates/weekly-audit/` has a
  systemd user service and timer that run `tools/reconcile.sh --json` on Sundays at 10:00
  and keep the result in `~/.local/state/tuneladora/last.json`. Before enabling it:
  1. Write the notifier: compare with the previous run and send only **new** findings
     through IRIS. Its client token lives outside the repo.
  2. Decide which machines are expected to be off (Steam Deck, `avian`) so they stay quiet.
  3. Copy both files to `~/.config/systemd/user/`, check the path in the service, then
     `systemctl --user enable --now tuneladora-audit.timer`.
- **Next iteration: warnings that arrive without asking.** Overdue backups are worked out
  correctly on every run (`backup_attention`, 60 days), but nothing runs by itself and the
  `Stop` hook reports only FAILs. In this order:
  1. **Real backup checks.** A read-only script that looks at the backup itself (recent
     enough, intact) and updates `backups.last_verified` only when it passes. Never renew the
     date just because a script ran. An occasional test restore stays manual.
  2. **Due dates.** An optional `due: YYYY-MM-DD` on an open issue in `STATE.md`, with a
     `validate.sh` warning once it passes.
  3. **Expected state instead of `status`.** Replace `running`/`stopped` with what is
     expected, `always-on` or `on-demand`, so that only an always-on machine that is down
     counts as drift. This also settles step 2 of the weekly drift check above.
  4. **One weekly message.** The weekly template runs only `reconcile.sh`, so it misses
     backups and due dates. Add both before installing it, and send only what is new or
     overdue.
- **Split the remaining oversized notes** as `hef-docker` and `hef-net` were on 2026-12-26
  (`SPEC.md §2.3`). `tools/validate.sh` lists them; do each when next working there.

- **Tuneladora needs a real secret-management system.** *(Operator decision, 2026-09-12 —
  build this.)* Today the arrangement is deliberate but minimal: the live value stays in
  the machine's own config file, the vault records only **where** it lives, and a
  `PreToolUse` hook blocks writing a value into `machines/**` (`SPEC.md §5`). That stops
  the leak the audit found, but it is not management. Nothing can answer "what is the
  RCON password", "when was it last changed", or "which machines share a credential", and
  a rotation is a hand-run script with the new values printed once to a terminal.

  What it should become: a secret store as the single source of truth — `pass`, Bitwarden
  or the system keyring via `secret-tool` — with `STATE.md` and the vault referencing a
  stable **secret ID** rather than a filesystem path, so moving a config file does not
  strand the pointer. Tuneladora would read a secret only when a task needs it, write it
  only into the target machine, and log the rotation date, never the value. Worth pairing
  with the existing `05_SECURITY.md` note per machine so age and reuse become visible.

  Precondition, still outstanding: five credentials were redacted from
  `machines/hef-proxmox/CTs/LXC/hef-pzserver/` on 2026-09-12 and **have not been
  rotated** — redaction is not rotation, and all five are still valid. See that machine's
  `STATE.md § Open Issues`. The operator chose to defer this until WAHA and the PZ server
  are next started, since both are down and nothing can be verified while they are.

- **A UI.** Some way to see the fleet — machines, status, open issues, last reconcile —
  without reading markdown by hand. `tools/fleet.sh list --format tsv` and
  `tools/reconcile.sh --json` already emit machine-readable output, so a read-only dashboard over that is the cheapest first
  version.
- **Historical task logs are not in English.** `03_TASK_LOG.md` and `vault/archive/*`
  keep existing entries verbatim in whatever language they were written; `SPEC.md §4.3`
  and `§6` forbid rewriting them, and translation is a rewrite. New entries are written
  in English. If translated history is ever wanted, it has to be an *added* parallel
  rendering, never an edit to the originals — decide deliberately, not by drifting into
  it.
- **Machine `TOOLS/` directories are outside the language policy.** `SPEC.md §6` covers
  the markdown an agent reads to act; it says nothing about the scripts and unit files in
  `machines/**/TOOLS/`, whose comments and output are in mixed languages. Either extend
  the policy to them or state explicitly that they are exempt.
