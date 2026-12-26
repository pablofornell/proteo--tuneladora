#!/usr/bin/env bash
#
# deploy.sh — keep a machine's TOOLS/ and the copies deployed on it in step.
#
# The repo copy is the authority (SPEC.md §8.2). Its version is the number of commits in the
# machines/ repo that changed it, so a deployed copy is always one of: current, behind, or
# edited on the host. The deployed path, mode and reload command come from TOOLS/DEPLOY.map.
#
# Usage:
#   tools/deploy.sh status <machine>            every deployed file and its version
#   tools/deploy.sh diff   <machine> <file>     deployed copy -> repo copy
#   tools/deploy.sh push   <machine> <file> [--yes] [--discard-host-edits]
#   tools/deploy.sh pull   <machine> <file>     adopt the deployed copy into the repo
#
# push only shows what it would do until --yes. It refuses a file that is not committed (it
# would have no version) and, without --discard-host-edits, one that was edited on the host.
# It saves the previous copy on the machine, replaces the file atomically and verifies it.
# pull refuses to overwrite uncommitted changes.
#
# Exit codes: 0 ok, 1 refused / not everything current, 2 tool error.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
MACHINES_DIR="$REPO_ROOT/machines"
# shellcheck source=tools/lib.sh
source "$SCRIPT_DIR/lib.sh"
BACKUP_DIR="${DEPLOY_BACKUP_DIR:-/var/backups/tuneladora/deploy}"

die()    { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
refuse() { printf 'REFUSED: %s\n' "$*" >&2; exit 1; }
usage()  { sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

YES=0; DISCARD=0; ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;; --discard-host-edits) DISCARD=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown argument: $1 (see --help)" ;;
    *) ARGS+=("$1") ;;
  esac; shift
done
CMD="${ARGS[0]:-}"; MACHINE="${ARGS[1]:-}"; FILE="${ARGS[2]:-}"
case "$CMD" in
  status) [[ ${#ARGS[@]} -eq 2 ]] || die "status takes one machine" ;;
  diff|push|pull) [[ ${#ARGS[@]} -eq 3 ]] || die "$CMD takes a machine and one file" ;;
  *) usage >&2; exit 2 ;;
esac

DIR="$(machine_dir "$MACHINE")" || die "no single machine named '$MACHINE' (tools/fleet.sh list)"
TOOLS="$DIR/TOOLS"
ALIAS="$(fm_get "$DIR/STATE.md" ssh_alias)"
if is_null "$ALIAS" || ! alias_ok "$ALIAS"; then die "$MACHINE has no usable ssh_alias"; fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/deploy.XXXXXX")"; trap 'rm -rf -- "$TMP"' EXIT

remote() { ssh -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=ERROR "$ALIAS" "$@"; }

# locate <file> -> the deployed path, symlinks resolved so that a push replaces the real
# file: the first candidate that exists, else the only one.
# Empty when the file is not deployed anywhere ("-") or cannot be mapped.
locate() {
  local -a c; mapfile -t c < <(tool_candidates "$1" "$TOOLS")
  [[ ${#c[@]} -gt 0 && "${c[0]}" != - ]] || return 0
  local found; found="$(remote "sudo -n true || exit 45; for f in $(printf '%q ' "${c[@]}"); do sudo -n test -f \"\$f\" && { sudo -n readlink -f \"\$f\"; break; }; done; true" < /dev/null)" ||
    die "cannot reach $MACHINE, or its sudo asks for a password"
  # Not deployed yet: a mapped path, or a convention that leaves only one.
  [[ -n "$found" || ${#c[@]} -gt 1 ]] || found="${c[0]}"
  printf '%s\n' "$found"
}
# fetch <path> <local file> -> 1 when it does not exist on the machine.
fetch() {
  local rc=0
  remote "sudo -n true || exit 45; sudo -n test -f $(printf '%q' "$1") || exit 44; sudo -n cat $(printf '%q' "$1")" > "$2" < /dev/null || rc=$?
  [[ $rc -ne 44 ]] || return 1
  [[ $rc -eq 0 ]] || die "cannot read $1 on $MACHINE (exit $rc)"
}
sum() { sha256sum "$1" | cut -d' ' -f1; }

if [[ "$CMD" == status ]]; then
  rc=0
  printf '%-44s %-26s %s\n' FILE STATE DEPLOYED
  while IFS= read -r f; do
    path="$(locate "$f")"
    if [[ "$(map_field "$TOOLS" "$f" 2)" == - ]]; then state="not deployed, by design"
    elif [[ -z "$path" ]]; then state="NOT FOUND or unmapped"; rc=1
    elif fetch "$path" "$TMP/live"; then
      state="$(tool_verdict "$TOOLS/$f" "$(sum "$TMP/live")")"; [[ "$state" == current* ]] || rc=1
    else state="missing on the host"; rc=1; fi
    printf '%-44s %-26s %s\n' "$f" "$state" "${path:--}"
  done < <(tool_files "$TOOLS")
  exit $rc
fi

LOCAL="$TOOLS/$FILE"
[[ "$FILE" != /* && "/$FILE/" != */../* ]] || die "the file is a path inside TOOLS/"
[[ "$CMD" == pull || -f "$LOCAL" ]] || die "no such file: ${LOCAL#"$REPO_ROOT"/}"
DEST="$(locate "$FILE")"
[[ -n "$DEST" ]] || die "$FILE has no deployed path; add it to TOOLS/DEPLOY.map"
[[ "$DEST" == /* ]] || die "deployed path is not absolute: $DEST"
EXISTS=1; fetch "$DEST" "$TMP/live" || { EXISTS=0; : > "$TMP/live"; }

show_diff() { diff -u --label "$MACHINE:$DEST" --label "repo:$FILE" "$TMP/live" "$LOCAL" || true; }

case "$CMD" in
diff)
  if (( EXISTS )); then tool_verdict "$LOCAL" "$(sum "$TMP/live")"; else echo "missing on the host"; fi
  show_diff ;;

pull)
  (( EXISTS )) || die "$DEST does not exist on $MACHINE"
  if [[ -f "$LOCAL" ]] && cmp -s "$TMP/live" "$LOCAL"; then echo "Already identical."; exit 0; fi
  if [[ -f "$LOCAL" && -n "$(git -C "$MACHINES_DIR" status --porcelain -- "$LOCAL")" ]]; then
    refuse "the repo copy has uncommitted changes; commit it first"
  fi
  ! grep -qaE -- '-----BEGIN ([A-Z]+ )*PRIVATE KEY-----' "$TMP/live" || refuse "the deployed file holds a private key"
  mkdir -p "$(dirname -- "$LOCAL")"
  cat -- "$TMP/live" > "$LOCAL"
  echo "Adopted $DEST into ${LOCAL#"$REPO_ROOT"/}. Review it for secrets, then commit it in machines/ to give it a version." ;;

push)
  want="$(sum "$LOCAL")"; state="$(tool_verdict "$LOCAL" "$(sum "$TMP/live")")"
  [[ "$state" != "repo copy not committed" ]] || refuse "commit $FILE in machines/ first: an uncommitted file has no version"
  (( EXISTS )) || state="missing on the host"
  if [[ "$state" == "edited on the host" ]] && (( ! DISCARD )); then
    show_diff
    refuse "$DEST matches no version in the repo: someone edited it there. Adopt it with 'pull', or repeat with --discard-host-edits"
  fi
  if [[ "$FILE" == *.sh ]]; then bash -n "$LOCAL" || refuse "$FILE has a syntax error"; fi
  mode="$(map_field "$TOOLS" "$FILE" 3)"; after="$(map_field "$TOOLS" "$FILE" 4)"
  [[ -z "$mode" || "$mode" =~ ^0?[0-7]{3}$ ]] || die "bad mode '$mode' in DEPLOY.map"
  default=0644; [[ "$FILE" != *.sh ]] || default=0755
  if [[ "$state" == current* ]]; then
    live="$(remote "sudo -n stat -c %a $(printf '%q' "$DEST")" < /dev/null)" || die "cannot read the mode of $DEST"
    if [[ -z "$mode" ]] || (( 8#$live == 8#$mode )); then
      echo "Already current ($state)."
      [[ -z "$after" ]] || echo "If its reload did not run last time: ssh $ALIAS $(printf '%q' "$after")"
      exit 0
    fi
    state="$state, mode $live"
  fi
  version="$(tool_versions "$LOCAL" | tail -n 1 | cut -f1)"
  show_diff
  printf '\n%s: %s -> v%s\nmode: %s   then: %s\n' "$DEST" "$state" "$version" "${mode:-unchanged, or $default if new}" "${after:-nothing}"
  if (( ! YES )); then echo "Nothing was changed. Repeat with --yes to deploy."; exit 0; fi

  saved="$BACKUP_DIR/$(date -u +%Y%m%dT%H%M%SZ)$DEST"
  # shellcheck disable=SC2016  # expanded on the machine.
  script='set -eu
dest=$1 want=$2 mode=$3 default=$4 saved=$5
tmp=$(sudo -n mktemp "$(dirname "$dest")/.tuneladora.XXXXXX")
trap "sudo -n rm -f \"$tmp\"" EXIT
sudo -n tee "$tmp" >/dev/null
[ "$(sudo -n sha256sum "$tmp" | cut -d" " -f1)" = "$want" ] || { echo "transfer damaged" >&2; exit 1; }
owner=root:root
if sudo -n test -f "$dest"; then
  sudo -n mkdir -p "$(dirname "$saved")"; sudo -n cp -p "$dest" "$saved"
  owner=$(sudo -n stat -c %u:%g "$dest"); [ -n "$mode" ] || mode=$(sudo -n stat -c %a "$dest")
fi
sudo -n chown "$owner" "$tmp"; sudo -n chmod "${mode:-$default}" "$tmp"
sudo -n mv -f "$tmp" "$dest"
sudo -n sha256sum "$dest" | cut -d" " -f1'
  got="$(remote "sh -c $(printf '%q' "$script") deploy $(printf '%q ' "$DEST" "$want" "$mode" "$default" "$saved")" < "$LOCAL")" ||
    die "the deploy did not finish; see what is there now with: tools/deploy.sh diff $MACHINE $FILE"
  [[ "$got" == "$want" ]] || die "verification failed: $DEST does not match the repo copy"
  echo "Deployed v$version to $MACHINE:$DEST (checksum verified)."
  (( ! EXISTS )) || echo "Rollback: ssh $ALIAS \"sudo cp -p $saved $DEST\""
  if [[ -n "$after" ]]; then
    remote "$after" < /dev/null || die "the file is in place, but its reload failed. Run it by hand: ssh $ALIAS $(printf '%q' "$after")"
    echo "Ran: $after"
  fi ;;
esac
