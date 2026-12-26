#!/usr/bin/env bash
#
# log_entry.sh — add one entry to a machine's vault/03_TASK_LOG.md, the right way.
#
# Reads the entry on stdin, checks it against SPEC.md §4.1 (heading, all seven
# fields), scans it with the same hook that guards Write/Edit, inserts it at the TOP
# of the entry list, and rotates the log (§4.2). Existing entries are never touched.
# Writers of the same log are serialised with a lock.
#
# Usage:
#   tools/log_entry.sh --machine <name> [--dry-run] <<'ENTRY'
#   ## YYYY-MM-DD — <short title>
#   **Requested by:** ...
#   ...
#   ENTRY
#
# Exit codes: 0 written, 1 entry rejected (nothing written), 2 tool error.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
MACHINES_DIR="$REPO_ROOT/machines"
SECRET_HOOK="$REPO_ROOT/.claude/hooks/block-secret-write.sh"
# shellcheck source=tools/lib.sh
source "$SCRIPT_DIR/lib.sh"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '3,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

MACHINE=""; DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --machine) [[ -n "${2:-}" ]] || die "--machine needs a value"; MACHINE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ -n "$MACHINE" ]] || die "--machine is required"
DIR="$(machine_dir "$MACHINE")" || die "no single machine named '$MACHINE' (tools/fleet.sh list)"
LOG="$DIR/vault/03_TASK_LOG.md"
[[ -f "$LOG" ]] || die "missing ${LOG#"$REPO_ROOT"/}"
[[ ! -t 0 ]] || die "pipe the entry in on stdin (see --help)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/log_entry.XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
# Trim blank lines at both ends so spacing in the log stays uniform.
awk 'NF { p = 1 } p { l[++n] = $0; if (NF) last = n } END { for (i = 1; i <= last; i++) print l[i] }' > "$TMP/entry.md"

# --- Shape -------------------------------------------------------------------
problems=()
head -n 1 "$TMP/entry.md" | grep -qE '^## [0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]) (—|–|-) .+' ||
  problems+=("the first line must be '## YYYY-MM-DD — <short title>'")
[[ "$(awk '/^```/ { f = !f } !f && /^## /' "$TMP/entry.md" | wc -l)" -le 1 ]] ||
  problems+=("one entry per call: found more than one '## ' heading")
[[ $(( $(grep -c '^```' "$TMP/entry.md" || true) % 2 )) -eq 0 ]] || problems+=("unclosed code fence")
# The tool-managed blocks in the log are found by these markers.
if grep -q '<!-- TASKLOG-' "$TMP/entry.md"; then problems+=("the entry contains a TASKLOG marker"); fi
for f in "Requested by" Status Summary "Commands run" Verification Rollback Notes; do
  # A field holds text on its own line, or on the lines before the next field.
  awk -v f="**$f:**" '
    index($0, f) == 1 { on = 1; v = substr($0, length(f) + 1); if (v ~ /[^ \t]/) ok = 1; next }
    /^\*\*[A-Z][A-Za-z ]*:\*\*/ { on = 0 }
    on && NF { ok = 1 }
    END { exit !ok }' "$TMP/entry.md" || problems+=("missing or empty field: **$f:**")
done
grep -qE '^\*\*Status:\*\* (success|partial|failed)\b' "$TMP/entry.md" ||
  problems+=("**Status:** must be success, partial or failed")
if [[ ${#problems[@]} -gt 0 ]]; then
  printf 'REJECTED: the entry does not match SPEC.md §4.1; nothing was written.\n' >&2
  printf '  - %s\n' "${problems[@]}" >&2
  exit 1
fi

# --- Secrets -----------------------------------------------------------------
# A shell write does not pass through the PreToolUse hook, so call it here. No scan,
# no write.
[[ -f "$SECRET_HOOK" ]] || die "secret scanner not found at ${SECRET_HOOK#"$REPO_ROOT"/}"
if command -v jq >/dev/null 2>&1; then
  jq -Rs --arg p "$LOG" '{tool_name:"Write",tool_input:{file_path:$p,content:.}}' < "$TMP/entry.md" > "$TMP/hook.json"
else
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":sys.stdin.read()}}))' \
    "$LOG" < "$TMP/entry.md" > "$TMP/hook.json" || die "jq or python3 is required for the secret scan"
fi
bash "$SECRET_HOOK" < "$TMP/hook.json" > /dev/null || { echo "REJECTED: nothing was written." >&2; exit 1; }

if (( DRY_RUN )); then
  echo "OK: entry is valid; would be added to ${LOG#"$REPO_ROOT"/}"
  exit 0
fi

# --- Insert ------------------------------------------------------------------
# Lock the vault directory itself, so no lock file is left behind.
exec 9< "$DIR/vault"
flock -w 30 9 || die "another writer holds this vault"

HEADING="$(head -n 1 "$TMP/entry.md")"
if grep -Fxq -- "$HEADING" "$LOG" "$DIR"/vault/archive/*.md 2>/dev/null; then
  echo "REJECTED: an entry with this exact heading already exists; use a distinct title." >&2
  exit 1
fi
# Above the first existing entry; with none, above the archive index or at the end.
awk -v entry="$TMP/entry.md" '
  function put(   l) { while ((getline l < entry) > 0) print l; print ""; done = 1 }
  /^```/ { fence = !fence }
  !done && ((!fence && /^## /) || index($0, "<!-- TASKLOG-ARCHIVE-INDEX:BEGIN -->")) { put() }
  { print; blank = ($0 == "") }
  END { if (!done) { if (!blank) print ""; put() } }
' "$LOG" > "$TMP/log.md"
cat -- "$TMP/log.md" > "$LOG"
printf 'ADDED %s: %s\n' "$MACHINE" "${HEADING#\#\# }"

rc=0
TUNELADORA_VAULT_LOCKED=1 "$SCRIPT_DIR/rotate_tasklog.sh" --machine "$MACHINE" | tail -n +2 || rc=$?
(( rc <= 1 )) || die "entry written, but rotation failed (exit $rc)"
