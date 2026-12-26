# Add a CI Runner — Workflow

Giving a repository **self-hosted GitHub Actions runners for build, test and release** (no deploy). The runners
live on `hef-gha` (`machines/hef-proxmox/CTs/LXC/hef-gha/`), set up by the `hef-gha/` part of the CI kit
(`machines/hef-proxmox/CTs/LXC/hef-ci/TOOLS/ci-kit/`, read its `README.md` section "hef-gha").
Push-to-deploy is a different system on hef-ci: [`ADD_DEPLOY_APP.md`](ADD_DEPLOY_APP.md).

| Need | Host | Command |
|---|---|---|
| build / test / release of a repo (private or public) | hef-gha | `hef-gha/bin/gha-register-runner` |
| deploy to hef-docker on push (private repo) | hef-ci | `hef-ci/bin/ci-register-runner` + `ADD_DEPLOY_APP.md` |
| deploy of a public repo | hef-ci | `ci-poll` (no runner), `ADD_DEPLOY_APP.md` |

## Rules (operator decisions, 2026-12-07)

- **Owner rule.** Only repositories owned by the operator's own GitHub **User** account — the account `gh` is
  logged in as (`gh api user`). Repos of other owners and of any organisation are refused by the command, and the
  job-started hook refuses every job whose repo owner, event sender, `GITHUB_ACTOR` or `GITHUB_TRIGGERING_ACTOR`
  is not that account. So bot-triggered runs (Dependabot, ...) and collaborators' pushes do not run here.
- **Events.** Private repos: `push`, `workflow_dispatch`, `release`, and `pull_request` from a branch of the same
  repo. Public repos: `push`, `workflow_dispatch`, `release` only. Never `pull_request_target`, `workflow_run`,
  `issue_comment`, `schedule`, or fork pull requests.
- **Isolation.** Private repo: one persistent runner, own Unix user, systemd sandbox. Public repo: an ephemeral
  just-in-time runner per job (fresh copy, fresh HOME, wiped after), own Unix user, same sandbox.
- **Repo settings** forced by the command: public → fork PR workflows need approval for all external
  contributors; private → workflows from fork pull requests off.
- Runner users have **no sudo**: a workflow cannot `apt-get install`. Add system packages to `hef-gha/install.sh`.

## Prerequisites

- Workstation: `gh` logged in as the owner, with admin on the repo; `jq`, `python3` + PyYAML; ssh alias `hef-gha`.
- hef-gha installed (`hef-gha/install.sh` done once; re-running it is safe and touches no runner).
- Check room: `ssh hef-gha df -h /` — keep ≥ 15 GiB free per Rust/Tauri repo.
- **Public repo only:** a fine-grained personal access token. GitHub → Settings → Developer settings →
  Fine-grained tokens → Generate: resource owner = you, repository access = *only this repo*, repository
  permission **Administration: Read and write** (nothing else). Save it to a file readable only by you.

Read **L1** of hef-gha first (`SPEC.md §3`).

## Step 1 — Register (one command)

```bash
KIT=machines/hef-proxmox/CTs/LXC/hef-ci/TOOLS/ci-kit
bash $KIT/hef-gha/bin/gha-register-runner <owner>/<repo> [--labels tauri,...] [--no-rust] [--pat-file <file>]
```

It checks the owner rule and visibility, sets the repo's fork-PR setting, prints which workflow triggers the hook
will refuse (advisory), fetches the latest runner release (SHA-256 checked), creates the user `gha-<slug>` and
the policy `/etc/gha/repos/<slug>.conf`, then:

- private → registers `hef-gha-<slug>` and starts `gha-runner@<slug>` (installs rustup stable unless `--no-rust`);
- public → stores the PAT root-only (`/etc/gha/tokens/<slug>.token`), checks it, starts `gha-ephemeral@<slug>`.

It ends by waiting for the runner to be `online` on GitHub and prints its labels. Re-running it is safe: it mints
no token for a configured runner and restarts the runner only when something changed.

The host part is `/opt/gha/sbin/gha-runner-setup`. It leaves a persistent runner root-owned and read-only except
`_work`, `_diag` and HOME, with self-update off; `gha-runner-refresh.timer` updates idle runners daily. Never
`chown -R` a runner dir to its user or run `config.sh` by hand: re-run the command instead.
`<slug>` = repo name in lower case, other characters as `-`, at most 28 characters.

## Step 2 — Point the workflows at the runner

```yaml
runs-on: [self-hosted, Linux, X64]            # add your custom label, e.g. tauri
```

- Remove `sudo apt-get ...` steps, or guard them: `if: runner.environment == 'github-hosted'`.
- `actions/setup-node` and `dtolnay/rust-toolchain` work (tool cache in `_work/_tool`, rustup in the runner HOME).
  On public (ephemeral) runners rustup's home is shared read-only: use the installed stable, do not install toolchains.
- `actions/cache`, `Swatinem/rust-cache` and `setup-node` `cache:` use GitHub's cache service; they work. On a
  persistent runner give `Swatinem/rust-cache` `cache-bin: "false"`: by default its post step deletes everything
  that was in `~/.cargo/bin` before the job (rustup, cargo-xwin, ...).
- Windows installers from Linux (Tauri): `tauri build --runner cargo-xwin --target x86_64-pc-windows-msvc
  --bundles nsis` with `XWIN_ACCEPT_LICENSE=1`; host packages are in the kit, the target and cargo-xwin live in the
  runner user's HOME (see hef-gha `vault/02_SERVICES.md`).
- One runner per repo: jobs of that repo run one after the other.

## Step 3 — Verify

```bash
gh api repos/<owner>/<repo>/actions/runners --jq '.runners[] | [.name,.status,([.labels[].name]|join(","))] | @tsv'
gh workflow run <workflow> --repo <owner>/<repo>      # a workflow_dispatch run by you: must pass "Set up runner"
```

The job log's "Set up runner" step shows `hef-gha runner hook: ok (...)` or `REFUSED -- <reason>`.
Hook unit tests: `bash $KIT/tests/section-gha.sh $KIT` (no network, no root).

## Step 4 — Vault

hef-gha `vault/02_SERVICES.md` runner table, `STATE.md` services, a `03_TASK_LOG.md` entry (`SPEC.md §4.1`).

## Visibility change

A repo registered private that becomes public (or the reverse) is refused by the command and, for private →
public, by the hook on every job (`repository is not private`). To switch: with the operator's OK, remove the old
runner (`ssh hef-gha sudo systemctl disable --now gha-runner@<slug>`, then
`gh api -X DELETE repos/<owner>/<repo>/actions/runners/<id>`), delete `/etc/gha/repos/<slug>.conf`, and register again.

## Removing a repo (operator OK required)

`systemctl disable --now gha-runner@<slug>` or `gha-ephemeral@<slug>`; delete the runner on GitHub; remove
`/etc/gha/repos/<slug>.conf`, `/etc/gha/tokens/<slug>.token`, `/opt/gha/runners/<slug>`, `/var/lib/gha/home/<slug>`,
`/srv/gha/<slug>`; `userdel gha-<slug>`; revoke the PAT on GitHub.
