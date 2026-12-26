#!/usr/bin/env bash
#
# init_machines.sh — make machines/ a private git repository of its own.
#
# The workflow repo ignores machines/, so a fresh clone has it empty. This turns it into a
# separate repo, ready for commits, that cannot be pushed anywhere until its remote is
# approved. Safe to re-run: on an existing repo it only installs what is missing and never
# touches a record. tools/new_machine.sh runs it when machines/ is not a repo yet.
#
# Usage: tools/init_machines.sh

set -euo pipefail
[[ $# -eq 0 ]] || { sed -n '3,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/templates/machines-repo"; DST="$ROOT/machines"
mkdir -p "$DST"

if [[ -e "$DST/.git" ]]; then echo "machines/ is already its own git repository."
else git init -q -b main "$DST"; echo "Created a private git repository in machines/."; fi

[[ -e "$DST/.gitignore" ]] || cp -- "$SRC/gitignore" "$DST/.gitignore"
[[ -e "$DST/README.md" ]] || cp -- "$SRC/README.md" "$DST/README.md"

# Copied, not linked: a hook that lives in the workflow repo would vanish without a word when
# an older commit is checked out there. Re-run this to update them.
[[ "$(git -C "$DST" config --local core.hooksPath || true)" != ../templates/machines-repo/hooks ]] ||
  git -C "$DST" config --local --unset core.hooksPath
if [[ -n "$(git -C "$DST" config core.hooksPath || true)" ]]; then
  echo "WARN: core.hooksPath is set for machines/, so git would ignore the safety hooks: NOT installed." >&2; exit 1
fi
HOOKS="$(git -C "$DST" rev-parse --absolute-git-dir)/hooks"; mkdir -p "$HOOKS"
for h in pre-commit pre-push; do
  if [[ -e "$HOOKS/$h" ]] && ! grep -q 'tuneladora-hook' "$HOOKS/$h"; then
    echo "WARN: machines/ already has its own $h hook; the safety one was NOT installed." >&2; exit 1
  fi
  install -m 0755 -- "$SRC/hooks/$h" "$HOOKS/$h"
done
echo "Safety hooks on: no credentials in commits, no push to an unapproved remote."
