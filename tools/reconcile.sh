#!/usr/bin/env bash
#
# reconcile.sh — documentation-vs-reality drift detection for the machine vault.
#
# Turns the manual annual audit into something a weekly cron can run. It compares
# what STATE.md / vault/08_CONTAINERS.md claim against what the machines actually
# report over SSH, and prints one line per discrepancy.
#
# READ-ONLY BY DEFAULT. It NEVER writes to a remote machine: it only runs
# discovery commands over SSH. The only local write it can ever do is --write,
# which touches nothing but `last_reconciled:` and `status:` in STATE.md.
#
# What it checks:
#   * STATE.md ip / status / os / parent / type against the live host and the
#     directory tree, plus enum validity and depends_on/provides_to resolution.
#   * vault/08_CONTAINERS.md against the hypervisor's pct/qm list and against
#     the child machine folders on disk (undocumented guests, orphan folders).
#   * Usage of every local filesystem against a threshold, and the systemd units
#     named in STATE.md's `## Services` table against the state it documents.
#   * Containers in the parent's inventory against `docker ps`.
#   * TOOLS/ against the deployed copies. A repo TOOLS/ copy is NOT evidence of
#     what is deployed: these are snapshots that nothing keeps in sync, and they
#     drift silently in both directions. When they differ the tool says so and
#     stops there — which copy is authoritative is a human judgement, and it is
#     often the DEPLOYED one that is correct. TOOLS/DEPLOY.map says where a file is
#     deployed when the naming convention cannot (SPEC.md §8.2).
#
# Machines are probed in parallel, one SSH round trip each. A guest is also judged
# from its parent's guest list, so a guest with no ssh_alias still gets a live status.
#
# Usage:
#   tools/reconcile.sh [--machine <name>] [--offline] [--json] [--write] [--jobs <n>]
#
# Exit codes:
#   0  no drift
#   1  drift and/or threshold alerts found
#   2  tool error

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
MACHINES_DIR="$REPO_ROOT/machines"
# shellcheck source=tools/lib.sh
source "$SCRIPT_DIR/lib.sh"

SSH_OPTS=(-o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
DISK_ALERT_PCT=85
TODAY="$(date +%F)"

ONLY_MACHINE=""
OFFLINE=0
JSON=0
DO_WRITE=0
JOBS=8
PROBE_TIMEOUT=60

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'EOF'
Usage: tools/reconcile.sh [options]

  --machine <name>   Reconcile only this machine (folder name).
  --offline          Skip all SSH. Vault-internal consistency only (no live
                     checks, so no TOOLS/ deployment comparison):
                     directory tree vs STATE.md parent/type, enum validity,
                     depends_on/provides_to resolution, IP collisions,
                     parent 08_CONTAINERS.md vs child folders.
  --json             Machine-readable output (for a cron job or a hook).
  --write            Update ONLY `last_reconciled:` and `status:` in STATE.md,
                     and only for machines confirmed live in this run whose sole
                     drift, if any, is the status. Everything else stays a
                     human/agent decision.
  --jobs <n>         Concurrent probes (default 8; guests share their parent as
                     jump host, and sshd refuses bursts above ~10).
  -h, --help         This help.

Exit: 0 clean, 1 drift/alerts, 2 tool error.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --machine) [[ $# -ge 2 ]] || die "--machine needs a value"; ONLY_MACHINE="$2"; shift 2 ;;
    --offline) OFFLINE=1; shift ;;
    --json)    JSON=1; shift ;;
    --write)   DO_WRITE=1; shift ;;
    --jobs)    [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || die "--jobs needs a positive integer"; JOBS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

[[ -d "$MACHINES_DIR" ]] || die "machines/ directory not found at $MACHINES_DIR"
command -v awk >/dev/null 2>&1 || die "awk is required"
if (( ! OFFLINE )); then
  command -v ssh >/dev/null 2>&1 || die "ssh is required (or use --offline)"
fi

# ---------------------------------------------------------------------------
# Findings
# ---------------------------------------------------------------------------
F_SEV=(); F_MACHINE=(); F_FIELD=(); F_DOC=(); F_ACT=(); F_NOTE=()
DRIFT_COUNT=0
ALERT_COUNT=0

# add_finding <SEV> <machine> <field> <documented> <actual> <note>
add_finding() {
  F_SEV+=("$1"); F_MACHINE+=("$2"); F_FIELD+=("$3"); F_DOC+=("$4"); F_ACT+=("$5"); F_NOTE+=("${6:-}")
  case "$1" in
    DRIFT) DRIFT_COUNT=$((DRIFT_COUNT + 1)) ;;
    ALERT) ALERT_COUNT=$((ALERT_COUNT + 1)) ;;
  esac
}

# Findings that are not "pure status drift" block --write for that machine.
declare -A BLOCKING_FINDINGS=()
note_blocking() {
  local sev="$1" machine="$2" field="$3"
  case "$sev" in
    DRIFT|ALERT) ;;
    *) return 0 ;;
  esac
  [[ "$field" == "status" ]] && return 0
  BLOCKING_FINDINGS["$machine"]=1
}

# A parent probed only to judge a selected guest must not add findings of its own,
# so a finding counts when it is about a selected machine or came from probing one.
PROBING=""
report() {
  selected "$2" || { [[ -n "$PROBING" ]] && selected "$PROBING"; } || return 0
  add_finding "$@"
  note_blocking "$1" "$2" "$3"
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\r' | awk 'NR>1{printf "\\n"} {printf "%s", $0}'
}

# ---------------------------------------------------------------------------
# STATE.md parsing
# ---------------------------------------------------------------------------

# Systemd units named in the `## Services` table of STATE.md, with the state the
# table documents: "<unit> <TAB> active|inactive|unknown", one line per unit.
#
# A Unit cell counts when it STARTS with a code span (every span in it is a unit:
# `a`, `b`) or is one bare word. Prose cells ("user unit `x`", "flatpak `y`") and
# `compose` are not systemd system units; containers are checked against
# 08_CONTAINERS.md instead.
state_units() {
  awk '
    function trim(v) { gsub(/^[ \t*]+|[ \t*]+$/, "", v); return v }
    /^##[ \t]/ { on = ($0 ~ /^##[ \t]+Services[ \t]*$/); cu = 0; next }
    !on || substr($0, 1, 1) != "|" { next }
    {
      n = split($0, c, "|")
      if (!cu) {
        for (i = 2; i < n; i++) {
          h = tolower(trim(c[i]))
          if (h == "unit" || h == "systemd unit" || h == "systemd") cu = i
          if (h == "status" || h == "state") cs = i
        }
        if (!cu) cu = -1
        next
      }
      if (cu < 0 || $0 ~ /^\|[ \t]*:?-+/) next
      cell = trim(c[cu])
      want = tolower(trim(cs ? c[cs] : "")); sub(/[^a-z].*$/, "", want)
      if (want ~ /^(stopped|disabled|inactive|retired|removed|finished|masked|failed)$/) want = "inactive"
      else if (want ~ /^(unknown|none|not)$/) want = "unknown"
      else want = "active"
      if (cell ~ /^`/) { k = split(cell, part, "`"); first = 2; step = 2 }
      else             { k = 1; part[1] = cell; first = 1; step = 1 }
      for (i = first; i <= k; i += step) {
        u = part[i]
        if (u !~ /^[A-Za-z0-9@._:+-]+$/ || u !~ /[A-Za-z]/) continue
        if (tolower(u) ~ /^(compose|container|tbd|n\/a|none)$/) continue
        if (!(u in seen)) { seen[u] = 1; print u "\t" want }
      }
    }
  ' "$1"
}

# Do two OS strings describe the same release? True when either one's words all
# appear in the other, so "Proxmox VE 9.2 (Debian GNU/Linux 13 trixie)" matches a
# host reporting "Debian GNU/Linux 13 (trixie)", while 12 against 13 does not.
same_os() {
  awk -v a="$1" -v b="$2" '
    function norm(s) { s = tolower(s); gsub(/gnu\/linux/, "", s); gsub(/[^a-z0-9.]+/, " ", s); gsub(/^ +| +$/, "", s); return s }
    function within(x, y,   n, i, w) { n = split(x, w, " "); for (i = 1; i <= n; i++) if (index(" " y " ", " " w[i] " ") == 0) return 0; return n > 0 }
    BEGIN {
      a = norm(a); b = norm(b)
      exit !(index(a, b) || index(b, a) || within(a, b) || within(b, a))
    }'
}

# ---------------------------------------------------------------------------
# 08_CONTAINERS.md parsing (falls back to the pre-renumber 06_CONTAINERS.md)
# ---------------------------------------------------------------------------
containers_file() {
  local vault="$1"
  if [[ -f "$vault/08_CONTAINERS.md" ]]; then printf '%s' "$vault/08_CONTAINERS.md"
  elif [[ -f "$vault/06_CONTAINERS.md" ]]; then printf '%s' "$vault/06_CONTAINERS.md"
  fi
}

# Emits: name, type, vmid, ip, status, machine_folder joined with US (0x1f), because
# `read` would collapse the empty fields of a tab-separated row.
containers_rows() {
  awk '
    BEGIN { col = 0 }
    # Only the first table with a name column is the inventory; later tables in the
    # note (resources, per-container detail) are not.
    substr($0, 1, 1) != "|" { if (col) done = 1; next }
    {
      n = split($0, c, "|")
      for (i = 1; i <= n; i++) gsub(/^[ \t]+|[ \t]+$/, "", c[i])
      if (col == 0) {
        for (i = 2; i < n; i++) {
          lc = tolower(c[i])
          if (lc == "name" || lc == "child" || lc == "guest" || lc == "container") cn = i
          else if (lc == "type") ct = i
          else if (lc == "vmid" || lc == "id" || lc == "container_id") cv = i
          else if (lc == "ip") ci = i
          else if (lc == "status") cs = i
          else if (lc ~ /machine folder/ || lc == "folder") cf = i
        }
        if (cn > 0) col = 1
        next
      }
      if (done) next
      if ($0 ~ /^\|[ \t]*-+/) next
      name = (cn ? c[cn] : "")
      gsub(/[*`]+/, "", name)
      if (name == "" || name == "(none yet)" || tolower(name) == "name") next
      printf "%s\037%s\037%s\037%s\037%s\037%s\n", name, (ct ? c[ct] : ""), (cv ? c[cv] : ""), \
        (ci ? c[ci] : ""), (cs ? c[cs] : ""), (cf ? c[cf] : "")
    }
  ' "$1"
}

# ---------------------------------------------------------------------------
# TOOLS/ deployment mapping.
#
# A file in a machine's TOOLS/ folder is a snapshot of something deployed on the
# live host. Nothing keeps the two in sync. Map repo basename -> the candidate
# deployed paths; the remote side picks the first one that actually exists.
# An unrecognised basename yields NO candidates and is reported UNMAPPED rather
# than guessed at — a wrong guess would produce a false DRIFT.
#
# TOOLS/DEPLOY.map overrides the convention, one "<file> <deployed path>" per line;
# a path of "-" means the file is not deployed anywhere (a workstation-side helper).
# ---------------------------------------------------------------------------
tool_candidates() {
  local base="$1" map="$2/DEPLOY.map" stem mapped
  if [[ -f "$map" ]]; then
    mapped="$(awk -v b="$base" '$1 == b { sub(/^[^ \t]+[ \t]+/, ""); sub(/[ \t\r]+$/, ""); print; exit }' "$map")"
    [[ -z "$mapped" ]] || { printf '%s\n' "$mapped"; return 0; }
  fi
  case "$base" in
    *.sh)
      printf '/usr/local/bin/%s\n' "$base"
      ;;
    *.service|*.timer|*.socket|*.path|*.mount|*.target)
      printf '/etc/systemd/system/%s\n' "$base"
      ;;
    *.cron)
      # run-parts and cron.d ignore filenames containing a dot, so the deployed
      # name is the stem; the dotted name is tried second just in case.
      stem="${base%.cron}"
      printf '/etc/cron.d/%s\n/etc/cron.daily/%s\n/etc/cron.d/%s\n/etc/cron.daily/%s\n' \
        "$stem" "$stem" "$base" "$base"
      ;;
    *.*)
      # Unknown extension: no convention to resolve it against.
      ;;
    *)
      # Extensionless: apt.conf.d fragments (50unattended-upgrades, 02periodic),
      # cron fragments, or a plain script in /usr/local/bin.
      printf '/etc/apt/apt.conf.d/%s\n/etc/cron.d/%s\n/etc/cron.daily/%s\n/usr/local/bin/%s\n' \
        "$base" "$base" "$base" "$base"
      ;;
  esac
}

# Files in <machine>/TOOLS worth comparing (skip placeholders and docs).
tool_files() {
  local dir="$1"
  [[ -d "$dir" ]] || return 0
  find "$dir" -maxdepth 1 -type f -print |
    while IFS= read -r f; do
      case "$(basename -- "$f")" in
        .gitkeep|DEPLOY.map|README*.md|README*.MD) continue ;;
      esac
      printf '%s\n' "$f"
    done | sort
}

# ---------------------------------------------------------------------------
# Remote probe. One SSH round trip per machine, read-only commands only.
# ---------------------------------------------------------------------------
# remote_probe <alias> <n_units> <unit>... <toolspec>...
# A toolspec is "<name>|<candidate path>|<candidate path>...": the remote side
# reports the FIRST candidate that exists plus its sha256. Nothing is written.
remote_probe() {
  local alias="$1"; shift
  local args=""
  local u
  for u in "$@"; do args="$args $(printf '%q' "$u")"; done
  # shellcheck disable=SC2029  # $args is printf %q-quoted above: expanding it
  # client-side is exactly what we want.
  timeout "$PROBE_TIMEOUT" ssh "${SSH_OPTS[@]}" "$alias" "sh -s --$args" <<'REMOTE' 2>/dev/null
set -u
# A non-login shell often lacks the sbin directories, where hypervisor tools live;
# without them `command -v pct` fails and every guest check would silently vanish.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
p() { printf '%s\t%s\n' "$1" "$2"; }

# Positional args: <n_units> <unit>... then the tool specs.
n_units=${1:-0}
shift || true
units=""
i=0
while [ "$i" -lt "$n_units" ]; do
  units="$units $1"
  shift
  i=$((i + 1))
done

p HOSTNAME "$(hostname 2>/dev/null || echo unknown)"

pretty=unknown
if [ -r /etc/os-release ]; then
  pretty=$(awk -F= '/^PRETTY_NAME=/ { v=$2; gsub(/^"|"$/,"",v); print v; exit }' /etc/os-release)
fi
p OS "${pretty:-unknown}"
p KERNEL "$(uname -r 2>/dev/null || echo unknown)"
ip -4 addr show scope global 2>/dev/null | awk '/inet /{print "IP\t" $2}'

# Local filesystems only (-l): a hung network mount must not hang the probe.
{ df -Plh 2>/dev/null || df -Ph / 2>/dev/null; } |
  awk 'NR > 1 && $1 !~ /^(tmpfs|devtmpfs|overlay|udev|none|shm|efivarfs|\/dev\/loop.*)$/ && !seen[$1]++ {
         pc = $5; sub(/%/, "", pc); m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print "DISK\t" pc "\t" $4 "\t" m }'

# Hypervisor guests. To support another hypervisor, add a block that prints the same
# two records: GUEST <kind> <id> <status> <name>, then GUESTS_OK <kind> once the
# listing succeeded. Without GUESTS_OK no guest is ever judged missing.
if command -v pct >/dev/null 2>&1; then
  if l=$(sudo -n pct list 2>/dev/null); then
    printf '%s\n' "$l" | awk 'NR > 1 { print "GUEST\tlxc\t" $1 "\t" $2 "\t" $NF }'
    p GUESTS_OK lxc
  else p LIST_FAILED "pct list"; fi
  if l=$(sudo -n qm list 2>/dev/null); then
    printf '%s\n' "$l" | awk 'NR > 1 { print "GUEST\tvm\t" $1 "\t" $3 "\t" $2 }'
    p GUESTS_OK vm
  else p LIST_FAILED "qm list"; fi
fi

if command -v docker >/dev/null 2>&1; then
  if l=$(docker ps --format '{{.Names}}' 2>/dev/null) || l=$(sudo -n docker ps --format '{{.Names}}' 2>/dev/null); then
    p DOCKER_OK yes
    printf '%s\n' "$l" | awk 'NF { print "DOCKER\t" $1 }'
  else p LIST_FAILED "docker ps"; fi
fi

for unit in $units; do
  st=$(systemctl is-active "$unit" 2>/dev/null || true)
  if [ "$st" != active ] && [ "$(systemctl show -p LoadState --value "$unit" 2>/dev/null)" = not-found ]; then
    st=not-found
  fi
  printf 'SVC\t%s\t%s\n' "$unit" "${st:-unknown}"
done

# TOOLS/ deployment check. Read-only: resolve the first candidate path that
# exists and checksum it. Nothing is copied, moved or written either way.
for spec in "$@"; do
  tname=${spec%%|*}
  rest=${spec#*|}
  found=""
  while [ -n "$rest" ]; do
    case "$rest" in
      *"|"*) cand=${rest%%|*}; rest=${rest#*|} ;;
      *)     cand=$rest; rest="" ;;
    esac
    [ -z "$cand" ] && continue
    if [ -f "$cand" ]; then found=$cand; break; fi
  done
  if [ -z "$found" ]; then
    printf 'TOOL\t%s\t\t\n' "$tname"
    continue
  fi
  sum=$(sha256sum "$found" 2>/dev/null | awk '{print $1}')
  if [ -z "$sum" ]; then
    sum=$(sudo -n sha256sum "$found" 2>/dev/null | awk '{print $1}')
  fi
  printf 'TOOL\t%s\t%s\t%s\n' "$tname" "$found" "${sum:-unreadable}"
done

echo "PROBE_END"
REMOTE
}

# ---------------------------------------------------------------------------
# Collect machines
# ---------------------------------------------------------------------------
mapfile -t MACHINE_DIRS < <(discover_machines)
(( ${#MACHINE_DIRS[@]} > 0 )) || die "no machine folders found under $MACHINES_DIR"

declare -A M_DIR=() M_STATE=() M_TYPE=() M_PARENT=() M_IP=() M_STATUS=() M_OS=() M_ALIAS=() M_CID=()
declare -A KNOWN=()
MACHINES=()

for d in "${MACHINE_DIRS[@]}"; do
  name="$(basename -- "$d")"
  MACHINES+=("$name")
  M_DIR["$name"]="$d"
  KNOWN["$name"]=1
  s="$d/STATE.md"
  if [[ -f "$s" ]]; then
    M_STATE["$name"]="$s"
    M_TYPE["$name"]="$(fm_get "$s" type)"
    M_PARENT["$name"]="$(fm_get "$s" parent)"
    M_IP["$name"]="$(fm_get "$s" ip)"
    M_STATUS["$name"]="$(fm_get "$s" status)"
    M_OS["$name"]="$(fm_get "$s" os)"
    M_ALIAS["$name"]="$(fm_get "$s" ssh_alias)"
    M_CID["$name"]="$(fm_get "$s" container_id)"
  else
    M_STATE["$name"]=""
  fi
done

selected() {
  [[ -z "$ONLY_MACHINE" || "$1" == "$ONLY_MACHINE" ]]
}

if [[ -n "$ONLY_MACHINE" && -z "${KNOWN[$ONLY_MACHINE]:-}" ]]; then
  die "no machine folder named '$ONLY_MACHINE' under machines/"
fi

# ---------------------------------------------------------------------------
# PASS 1 — vault-internal consistency (always runs, also in --offline)
# ---------------------------------------------------------------------------
declare -A IP_OWNER=()

for name in "${MACHINES[@]}"; do
  selected "$name" || continue
  d="${M_DIR[$name]}"
  s="${M_STATE[$name]}"

  if [[ -z "$s" ]]; then
    report DRIFT "$name" "STATE.md" "present" "missing" "machine folder ${d#"$REPO_ROOT"/} has no STATE.md"
    continue
  fi

  # `|| true`: read returns non-zero at EOF, which set -e would treat as fatal.
  IFS=$'\t' read -r exp_parent exp_type < <(expected_parent_type "$d") || true

  # machine: must match the folder name
  doc_machine="$(fm_get "$s" machine)"
  [[ "$doc_machine" == "$name" ]] || \
    report DRIFT "$name" "machine" "$doc_machine" "$name" "STATE.md machine: does not match the folder name"

  # parent: derived from the directory tree, never from a children list
  doc_parent="${M_PARENT[$name]}"
  norm_parent="$doc_parent"; is_null "$norm_parent" && norm_parent="null"
  [[ "$norm_parent" == "$exp_parent" ]] || \
    report DRIFT "$name" "parent" "$norm_parent" "$exp_parent" "derived from the directory tree"

  # type: must be consistent with where the folder lives
  doc_type="${M_TYPE[$name]}"
  case "$doc_type" in
    bare-metal|vm|lxc|docker) ;;
    *) report DRIFT "$name" "type" "$doc_type" "bare-metal|vm|lxc|docker" "invalid type value" ;;
  esac
  if [[ "$exp_type" != "unknown" && -n "$doc_type" && "$doc_type" != "$exp_type" ]] &&
     ! { [[ "$exp_parent" == null ]] && root_type_ok "$doc_type"; }; then
    report DRIFT "$name" "type" "$doc_type" "$exp_type" "directory tree says $exp_type"
  fi
  [[ "$exp_type" == "unknown" ]] && \
    report WARN "$name" "path" "machines/<host>[/VMs|/CTs/LXC|/CTs/Docker]/<name>" "${d#"$MACHINES_DIR"/}" "folder is not in a canonical location"

  # connection / status enums
  doc_conn="$(fm_get "$s" connection)"
  case "$doc_conn" in
    direct|proxyjump|docker-exec) ;;
    *) report DRIFT "$name" "connection" "$doc_conn" "direct|proxyjump|docker-exec" "invalid connection value" ;;
  esac
  case "${M_STATUS[$name]}" in
    running|stopped|unknown) ;;
    *) report DRIFT "$name" "status" "${M_STATUS[$name]}" "running|stopped|unknown" "invalid status value" ;;
  esac

  # container_id must exist for guests and be absent for bare metal
  if [[ "$exp_type" == "vm" || "$exp_type" == "lxc" || "$exp_type" == "docker" ]]; then
    is_null "${M_CID[$name]}" && \
      report WARN "$name" "container_id" "<id>" "null" "a $exp_type guest needs its ID to be managed from the parent"
  fi

  # topology is derived; a children key would be a second source of truth
  if fm_has_key "$s" children; then
    report DRIFT "$name" "children" "absent" "present" "topology is derived from the directory tree; remove the children key"
  fi

  # required keys present
  for k in machine type parent container_id connection ssh_alias ip ip_assignment status os \
           depends_on provides_to backups auto_updates last_reconciled; do
    fm_has_key "$s" "$k" || \
      report DRIFT "$name" "$k" "present" "missing" "STATE.md is missing a contract key"
  done

  # depends_on / provides_to must resolve to real machines
  for k in depends_on provides_to; do
    while IFS= read -r ref; do
      [[ -z "$ref" ]] && continue
      is_null "$ref" && continue
      [[ -n "${KNOWN[$ref]:-}" ]] || \
        report DRIFT "$name" "$k" "$ref" "no such machine folder" "unresolved reference"
    done < <(fm_list "$s" "$k")
  done

  # IP collisions across the fleet
  ip="${M_IP[$name]}"
  if ! is_null "$ip"; then
    ipbare="${ip%%/*}"
    ipbare="${ipbare%% *}"
    if [[ "$ipbare" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if [[ -n "${IP_OWNER[$ipbare]:-}" ]]; then
        report DRIFT "$name" "ip" "$ipbare" "also claimed by ${IP_OWNER[$ipbare]}" "IP collision between documented machines"
      else
        IP_OWNER["$ipbare"]="$name"
      fi
    fi
  fi

  # Parents: the container inventory must match the child folders on disk
  child_dirs=()
  for sub in "$d"/VMs/* "$d"/CTs/LXC/* "$d"/CTs/Docker/*; do
    [[ -d "$sub" ]] || continue
    child_dirs+=("$(basename -- "$sub")")
  done

  if (( ${#child_dirs[@]} > 0 )); then
    cfile="$(containers_file "$d/vault")"
    if [[ -z "$cfile" ]]; then
      report DRIFT "$name" "08_CONTAINERS.md" "present" "missing" "a parent machine must document its guests"
    else
      if [[ "$(basename -- "$cfile")" == "06_CONTAINERS.md" ]]; then
        report DRIFT "$name" "08_CONTAINERS.md" "vault/08_CONTAINERS.md" "vault/06_CONTAINERS.md" "not yet renumbered to the canonical name"
      fi
      documented_folders=()
      while IFS=$'\x1f' read -r _ _ _ _ c_status c_folder; do
        [[ -z "$c_folder" || "$c_folder" == "—" || "$c_folder" == "-" ]] && continue
        fb="$(basename -- "$c_folder")"
        documented_folders+=("$fb")
        if [[ ! -d "$REPO_ROOT/$c_folder" && ! -d "$d/../$c_folder" ]]; then
          if [[ -z "${KNOWN[$fb]:-}" ]]; then
            report DRIFT "$name" "08_CONTAINERS.md" "$c_folder" "no such folder" "inventory points at a machine folder that does not exist"
          fi
        fi
        # inventory status vs the guest's own STATE.md
        if [[ -n "${M_STATE[$fb]:-}" && -n "$c_status" ]]; then
          # First word only: "stopped (observed 2026-12-07)" documents "stopped".
          cs="${c_status,,}"; cs="${cs#"${cs%%[a-z]*}"}"; cs="${cs%%[^a-z]*}"
          gs="${M_STATUS[$fb]}"
          if [[ -n "$gs" && "$cs" != "$gs" ]]; then
            report DRIFT "$name" "08_CONTAINERS.md:$fb.status" "$cs" "$gs" "inventory disagrees with $fb/STATE.md"
          fi
        fi
      done < <(containers_rows "$cfile")

      for cd_name in "${child_dirs[@]}"; do
        found=0
        for df in "${documented_folders[@]:-}"; do
          [[ "$df" == "$cd_name" ]] && { found=1; break; }
        done
        (( found )) || \
          report DRIFT "$name" "08_CONTAINERS.md" "$cd_name listed" "absent" "child folder is not in the inventory table"
      done
    fi
  fi
done

# ---------------------------------------------------------------------------
# PASS 2 — live discovery over SSH (skipped with --offline)
# ---------------------------------------------------------------------------
PROBE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/reconcile.XXXXXX")"
trap 'rm -rf -- "$PROBE_TMP"' EXIT

# Which machines to contact: the selected ones, plus the parent of each selected
# guest, because only the parent can say whether a guest exists and is running.
# CONFIRMED: "full" when the machine itself answered the probe, "status" when only its
# parent's listing vouches for it.
declare -A PROBE_WANTED=() CONFIRMED=()
for name in "${MACHINES[@]}"; do
  selected "$name" || continue
  PROBE_WANTED["$name"]=1
  p="${M_PARENT[$name]:-}"
  is_null "$p" || [[ -z "${KNOWN[$p]:-}" ]] || PROBE_WANTED["$p"]=1
done

# TOOLS/ specs: "<basename>|<candidate>|<candidate>..."; no candidates means the file
# cannot be mapped, which is reported locally without bothering the remote host.
tool_specs_for() {
  local dir="$1/TOOLS" tf tb spec c
  local -a cands
  while IFS= read -r tf; do
    [[ -n "$tf" ]] || continue
    tb="$(basename -- "$tf")"
    mapfile -t cands < <(tool_candidates "$tb" "$dir")
    [[ "${cands[*]:-}" != "-" ]] || continue
    spec="$tb"
    for c in ${cands[@]+"${cands[@]}"}; do spec="$spec|$c"; done
    printf '%s\n' "$spec"
  done < <(tool_files "$dir")
}

# Runs in the background: writes $PROBE_TMP/<name>.probe and .rc, reports nothing.
probe_one() {
  local name="$1" rc=0 u up
  local -a units=() specs=() args=()
  while IFS=$'\t' read -r u _; do units+=("$u"); done < <(state_units "${M_STATE[$name]}")
  mapfile -t specs < <(tool_specs_for "${M_DIR[$name]}" | grep -F '|' || true)
  # Built by hand: "${arr[@]:-}" on an empty array yields one empty argument, which
  # would shift the unit count out of alignment.
  args=("${#units[@]}")
  (( ${#units[@]} == 0 )) || args+=("${units[@]}")
  (( ${#specs[@]} == 0 )) || args+=("${specs[@]}")
  remote_probe "${M_ALIAS[$name]}" "${args[@]}" > "$PROBE_TMP/$name.probe" || rc=$?
  if ! grep -q '^PROBE_END$' "$PROBE_TMP/$name.probe"; then
    # Down; up without a POSIX shell (Windows, network gear), where `echo` still answers;
    # or up with a shell and a probe that broke. Output is captured, not piped to grep -q,
    # which could kill ssh early and read as a failure.
    up="$(timeout 20 ssh -n "${SSH_OPTS[@]}" "${M_ALIAS[$name]}" "echo TUNELADORA_UP" 2>/dev/null || true)"
    if [[ "$up" != *TUNELADORA_UP* ]]; then rc=down
    else
      up="$(timeout 20 ssh -n "${SSH_OPTS[@]}" "${M_ALIAS[$name]}" "sh -c 'echo TUNELADORA_SH'" 2>/dev/null || true)"
      if [[ "$up" == *TUNELADORA_SH* ]]; then rc=broken; else rc=noshell; fi
    fi
  fi
  printf '%s' "$rc" > "$PROBE_TMP/$name.rc"
}

if (( ! OFFLINE )); then
  for name in "${MACHINES[@]}"; do
    [[ -n "${PROBE_WANTED[$name]:-}" && -n "${M_STATE[$name]:-}" ]] || continue
    is_null "${M_ALIAS[$name]}" && continue
    alias_ok "${M_ALIAS[$name]}" || continue
    while (( $(jobs -rp | wc -l) >= JOBS )); do wait -n || true; done
    probe_one "$name" &
  done
  wait

  for name in "${MACHINES[@]}"; do
    [[ -n "${PROBE_WANTED[$name]:-}" ]] || continue
    PROBING="$name"
    s="${M_STATE[$name]:-}"
    [[ -n "$s" ]] || continue
    if is_null "${M_ALIAS[$name]}"; then
      # Not a finding for a container reached with `docker exec` on its parent.
      [[ "$(fm_get "$s" connection)" == docker-exec ]] || \
        report WARN "$name" "ssh_alias" "<alias>" "null" "no ssh_alias in STATE.md; judged from the parent only"
      continue
    fi

    if ! alias_ok "${M_ALIAS[$name]}"; then
      report DRIFT "$name" "ssh_alias" "${M_ALIAS[$name]}" "not a plain Host alias" "not contacted; use an alias from ~/.ssh/config"
      continue
    fi

    declare -A LOCAL_SUM=() WANT_UNIT=()
    while IFS= read -r spec; do
      [[ -n "$spec" ]] || continue
      tb="${spec%%|*}"
      if [[ "$spec" != *"|"* ]]; then
        report UNMAPPED "$name" "TOOLS/$tb" "" "no known deployed location for this basename" \
          "not compared; add '$tb <path>' (or '$tb -' if it is not deployed) to TOOLS/DEPLOY.map"
        continue
      fi
      LOCAL_SUM["$tb"]="$(sha256sum "${M_DIR[$name]}/TOOLS/$tb" | awk '{print $1}')"
    done < <(tool_specs_for "${M_DIR[$name]}")
    while IFS=$'\t' read -r unit want; do
      [[ -z "$unit" ]] || WANT_UNIT["$unit"]="$want"
    done < <(state_units "$s")

    out="$PROBE_TMP/$name.probe"
    case "$(cat "$PROBE_TMP/$name.rc" 2>/dev/null || echo down)" in
      0) ;;
      noshell)
        report WARN "$name" "probe" "sh" "reachable, no POSIX shell" "only reachability was checked; verify os, ip and services by hand"
        [[ "${M_STATUS[$name]}" == "running" ]] || \
          report DRIFT "$name" "status" "${M_STATUS[$name]}" "running" "machine answered over SSH"
        continue ;;
      broken)
        report WARN "$name" "probe" "complete" "reachable, but the probe did not finish" "nothing was compared; re-run, then investigate"
        continue ;;
      *)
        if [[ "${M_STATUS[$name]}" == "running" ]]; then
          report DRIFT "$name" "reachability" "running" "unreachable" "ssh to the documented alias failed"
        else
          report INFO "$name" "reachability" "${M_STATUS[$name]}" "unreachable" "consistent with the documented status"
        fi
        continue ;;
    esac
    CONFIRMED["$name"]=full

    get() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$out"; }

    # status
    [[ "${M_STATUS[$name]}" == "running" ]] || \
      report DRIFT "$name" "status" "${M_STATUS[$name]}" "running" "machine answered over SSH"

    # ip — any address the host holds may be the documented one (multi-homed hosts)
    actual_ips="$(awk -F'\t' '$1 == "IP" { sub(/\/.*/, "", $2); print $2 }' "$out")"
    doc_ip="${M_IP[$name]}"; doc_ip="${doc_ip%%/*}"; doc_ip="${doc_ip%% *}"
    if [[ -n "$actual_ips" ]] && ! grep -Fxq -- "$doc_ip" <<< "$actual_ips"; then
      is_null "$doc_ip" && doc_ip=null
      report DRIFT "$name" "ip" "$doc_ip" "$(head -4 <<< "$actual_ips" | paste -sd' ')" ""
    fi

    # os
    actual_os="$(get OS)"
    doc_os="${M_OS[$name]}"
    if [[ -n "$actual_os" && "$actual_os" != "unknown" ]]; then
      if is_null "$doc_os"; then
        report DRIFT "$name" "os" "unknown" "$actual_os" ""
      else
        same_os "$doc_os" "$actual_os" || report DRIFT "$name" "os" "$doc_os" "$actual_os" ""
      fi
    fi

    # hostname (informational: a rename is worth surfacing)
    actual_host="$(get HOSTNAME)"
    if [[ -n "$actual_host" && "$actual_host" != "unknown" && "${actual_host%%.*}" != "$name" ]]; then
      report INFO "$name" "hostname" "$name" "$actual_host" "folder name and live hostname differ"
    fi

    # disk threshold, per local filesystem
    while IFS=$'\t' read -r _ pct avail mnt; do
      [[ "$pct" =~ ^[0-9]+$ ]] || continue
      (( pct < DISK_ALERT_PCT )) || report ALERT "$name" "disk" "< ${DISK_ALERT_PCT}%" "${pct}% used" "$mnt, ${avail} available"
    done < <(grep '^DISK	' "$out" || true)

    # services, against the state the table documents
    while IFS=$'\t' read -r _ unit st; do
      [[ -n "${unit:-}" ]] || continue
      want="${WANT_UNIT[$unit]:-active}"
      if [[ "$st" == not-found ]]; then
        [[ "$want" != active ]] || \
          report DRIFT "$name" "service:$unit" "active" "no such system unit" "removed from the host, or misnamed in STATE.md ## Services"
      elif [[ "$want" == active && "$st" != active ]] || [[ "$want" == inactive && "$st" == active ]]; then
        report DRIFT "$name" "service:$unit" "$want" "$st" "unit named in STATE.md ## Services"
      fi
    done < <(grep '^SVC	' "$out" || true)

    # ---- TOOLS/ vs deployed copies -------------------------------------------
    # Read-only comparison. The tool never copies in either direction and never
    # names a winner: on hef-proxmox the DEPLOYED copy is the correct one and the
    # repo snapshot is the dangerous one, which is the opposite of the intuition.
    while IFS=$'\x1f' read -r _ tname tpath tsum; do
      [[ -z "${tname:-}" ]] && continue
      lsum="${LOCAL_SUM[$tname]:-}"
      if [[ -z "$tpath" ]]; then
        report DRIFT "$name" "TOOLS/$tname" "sha256:${lsum:0:12} (repo)" \
          "deployed counterpart missing" \
          "none of the candidate paths exist on the host"
        continue
      fi
      if [[ "$tsum" == "unreadable" || -z "$tsum" ]]; then
        report WARN "$name" "TOOLS/$tname" "sha256:${lsum:0:12} (repo)" \
          "could not checksum $tpath" "not readable by the tuneladora user"
        continue
      fi
      if [[ "$tsum" != "$lsum" ]]; then
        report DRIFT "$name" "TOOLS/$tname" "sha256:${lsum:0:12} (repo)" \
          "repo copy differs from $tpath" \
          "deployed sha256:${tsum:0:12}; which copy is authoritative is a human decision"
      fi
    done < <(grep '^TOOL	' "$out" | tr '\t' '\037' || true)

    while IFS=$'\t' read -r _ what; do
      report WARN "$name" "guest list" "$what" "failed" "guests of this kind were not checked"
    done < <(grep '^LIST_FAILED	' "$out" || true)

    # ---- hypervisor guests ---------------------------------------------------
    # IDs are only unique per hypervisor, so a guest is matched among THIS host's
    # children. A name match under another parent means the guest was migrated.
    declare -A LIVE_ID=()
    while IFS=$'\t' read -r _ kind gid st gname; do
      [[ -n "${gid:-}" ]] || continue
      LIVE_ID["$kind:$gid"]=1
      [[ "$st" == running || "$st" == stopped ]] || st=unknown
      matched=""; moved=""
      for cand in "${MACHINES[@]}"; do
        if [[ "${M_PARENT[$cand]:-}" == "$name" ]]; then
          [[ "${M_CID[$cand]:-}" == "$gid" ]] && { matched="$cand"; break; }
        elif [[ "$cand" == "$gname" && "${M_TYPE[$cand]:-}" == "$kind" ]]; then moved="$cand"; fi
      done
      if [[ -z "$matched" && "${M_PARENT[$gname]:-}" == "$name" ]] && is_null "${M_CID[$gname]:-}"; then matched="$gname"; fi
      if [[ -n "$matched" ]]; then
        : "${CONFIRMED["$matched"]:=status}"
        [[ "${M_STATUS[$matched]:-}" == "$st" ]] || \
          report DRIFT "$matched" "status" "${M_STATUS[$matched]:-}" "$st" "from the $kind list on $name"
      elif [[ -n "$moved" ]]; then
        report DRIFT "$moved" "parent" "${M_PARENT[$moved]}" "$name" "guest $kind $gid now runs here; move its folder under $name"
      else
        report DRIFT "$name" "undocumented guest" "documented" "$kind $gid ($gname) has no machine folder" "onboard it (workflows/), or stop it if nobody owns it"
      fi
    done < <(grep '^GUEST	' "$out" || true)

    # A machine folder whose guest is gone from this host. Judged only for the kinds
    # whose listing succeeded.
    for cand in "${MACHINES[@]}"; do
      [[ "${M_PARENT[$cand]:-}" == "$name" ]] || continue
      cid="${M_CID[$cand]:-}"; kind="${M_TYPE[$cand]:-}"
      is_null "$cid" && continue
      grep -qx "GUESTS_OK	$kind" "$out" || continue
      [[ -n "${LIVE_ID["$kind:$cid"]:-}" ]] || \
        report DRIFT "$cand" "orphan folder" "$kind $cid on $name" "absent from the guest list" "removed, or migrated to another host"
    done

    # ---- docker containers ---------------------------------------------------
    # Machines are matched by container_id. Containers that are not machines are held
    # against the inventory in 08_CONTAINERS.md, when the host keeps one.
    if [[ "$(get DOCKER_OK)" == "yes" ]]; then
      declare -A LIVE_CT=() LISTED_CT=()
      while IFS=$'\t' read -r _ cname; do LIVE_CT["$cname"]=1; done < <(grep '^DOCKER	' "$out" || true)

      for cand in "${MACHINES[@]}"; do
        [[ "${M_PARENT[$cand]:-}" == "$name" && "${M_TYPE[$cand]:-}" == "docker" ]] || continue
        cid="${M_CID[$cand]:-}"; is_null "$cid" && cid="$cand"
        LISTED_CT["$cid"]=1; LISTED_CT["$cand"]=1
        if [[ -n "${LIVE_CT[$cid]:-}" ]]; then st=running; else st=stopped; fi
        : "${CONFIRMED["$cand"]:=status}"
        [[ "${M_STATUS[$cand]}" == "$st" ]] || \
          report DRIFT "$cand" "status" "${M_STATUS[$cand]}" "$st" "container $cid in docker ps on $name"
      done

      cfile="$(containers_file "${M_DIR[$name]}/vault")"
      if [[ -n "$cfile" ]]; then
        while IFS=$'\x1f' read -r cname ctype _ _ cstatus _; do
          [[ -n "$cname" && ! "${ctype,,}" =~ ^(vm|lxc)$ && -z "${LISTED_CT[$cname]:-}" ]] || continue
          LISTED_CT["$cname"]=1
          if [[ "${cstatus,,}" == running* && -z "${LIVE_CT[$cname]:-}" ]]; then
            report DRIFT "$name" "container:$cname" "running" "not in docker ps" "inventory in 08_CONTAINERS.md"
          fi
        done < <(containers_rows "$cfile")
        unlisted=""
        while IFS= read -r cname; do
          [[ -z "$cname" || -n "${LISTED_CT[$cname]:-}" ]] || unlisted="${unlisted:+$unlisted }$cname"
        done < <(printf '%s\n' "${!LIVE_CT[@]}" | sort)
        [[ -z "$unlisted" ]] || \
          report WARN "$name" "undocumented containers" "listed in 08_CONTAINERS.md" "$unlisted" "running but absent from the inventory"
      fi
      unset LIVE_CT LISTED_CT
    fi
    unset LIVE_ID LOCAL_SUM WANT_UNIT
  done
  PROBING=""

  # Silence must mean "checked": a machine that depends on its parent's word and did not
  # get it is reported, or an unreachable parent would read as a clean guest.
  for name in "${MACHINES[@]}"; do
    selected "$name" || continue
    [[ -n "${M_STATE[$name]:-}" && -z "${CONFIRMED[$name]:-}" ]] || continue
    is_null "${M_ALIAS[$name]}" || continue
    report WARN "$name" "live state" "checked" "not checked" "its parent did not answer or could not list it"
  done
fi

# ---------------------------------------------------------------------------
# --write: last_reconciled + status only, and only when nothing else drifted.
# ---------------------------------------------------------------------------
if (( DO_WRITE )); then
  declare -A NEW_STATUS=()
  for i in "${!F_SEV[@]}"; do
    [[ "${F_SEV[$i]}" == "DRIFT" && "${F_FIELD[$i]}" == "status" ]] || continue
    case "${F_ACT[$i]}" in
      running|stopped|unknown) NEW_STATUS["${F_MACHINE[$i]}"]="${F_ACT[$i]}" ;;
    esac
  done

  for name in "${MACHINES[@]}"; do
    selected "$name" || continue
    s="${M_STATE[$name]:-}"
    [[ -n "$s" ]] || continue
    if [[ -n "${BLOCKING_FINDINGS[$name]:-}" ]]; then
      printf 'SKIP-WRITE %s: other drift present, STATE.md left untouched\n' "$name"
      continue
    fi
    if (( OFFLINE )); then
      printf 'SKIP-WRITE %s: --offline cannot confirm reality\n' "$name"
      continue
    fi
    # last_reconciled claims the record was checked against the machine (SPEC.md §1.2),
    # so it moves only after a full probe; a parent's listing proves the status alone.
    if [[ -z "${CONFIRMED[$name]:-}" ]]; then
      printf 'SKIP-WRITE %s: not confirmed live in this run\n' "$name"
      continue
    fi
    new_status="${NEW_STATUS[$name]:-${M_STATUS[$name]}}"
    tmp="$PROBE_TMP/$name.state"
    new_date="$TODAY"
    [[ "${CONFIRMED[$name]}" == full ]] || new_date="$(fm_get "$s" last_reconciled)"
    awk -v today="$new_date" -v st="$new_status" '
      BEGIN { fm = 0 }
      NR == 1 && $0 == "---" { fm = 1; print; next }
      fm == 1 && $0 == "---" { fm = 2; print; next }
      fm == 1 && /^status:/ { print "status: " st; next }
      fm == 1 && /^last_reconciled:/ { print "last_reconciled: " today; next }
      { print }
    ' "$s" > "$tmp"
    if cmp -s "$tmp" "$s"; then
      printf 'WRITE %s: already current (%s, %s)\n' "$name" "$new_status" "$new_date"
    else
      cp -- "$tmp" "$s"
      printf 'WRITE %s: status=%s last_reconciled=%s\n' "$name" "$new_status" "$new_date"
    fi
  done
fi

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
TOTAL=${#F_SEV[@]}

if (( JSON )); then
  printf '{\n'
  printf '  "generated": "%s",\n' "$TODAY"
  printf '  "mode": "%s",\n' "$( ((OFFLINE)) && printf 'offline' || printf 'live' )"
  printf '  "drift": %d,\n' "$DRIFT_COUNT"
  printf '  "alerts": %d,\n' "$ALERT_COUNT"
  printf '  "findings": [\n'
  for i in "${!F_SEV[@]}"; do
    printf '    {"severity": "%s", "machine": "%s", "field": "%s", "documented": "%s", "actual": "%s", "note": "%s"}' \
      "$(json_escape "${F_SEV[$i]}")" "$(json_escape "${F_MACHINE[$i]}")" "$(json_escape "${F_FIELD[$i]}")" \
      "$(json_escape "${F_DOC[$i]}")" "$(json_escape "${F_ACT[$i]}")" "$(json_escape "${F_NOTE[$i]}")"
    if (( i < TOTAL - 1 )); then printf ',\n'; else printf '\n'; fi
  done
  printf '  ]\n}\n'
else
  mode="live"; (( OFFLINE )) && mode="offline (vault-internal only)"
  printf 'reconcile.sh — %s — %s\n' "$TODAY" "$mode"
  printf 'machines: %d   findings: %d   drift: %d   alerts: %d\n\n' \
    "$( (( ${#MACHINES[@]} )) && { c=0; for m in "${MACHINES[@]}"; do selected "$m" && c=$((c+1)); done; printf '%s' "$c"; } )" \
    "$TOTAL" "$DRIFT_COUNT" "$ALERT_COUNT"
  if (( TOTAL == 0 )); then
    printf 'OK — no drift detected.\n'
  else
    for i in "${!F_SEV[@]}"; do
      case "${F_SEV[$i]}" in
        DRIFT)
          if [[ "${F_FIELD[$i]}" == TOOLS/* ]]; then
            # These read as a sentence: the interesting part is which deployed
            # path differs, not a documented-vs-actual pair.
            printf 'DRIFT %s %s: %s' "${F_MACHINE[$i]}" "${F_FIELD[$i]}" "${F_ACT[$i]}"
          else
            printf "DRIFT %s %s: documented='%s' actual='%s'" \
              "${F_MACHINE[$i]}" "${F_FIELD[$i]}" "${F_DOC[$i]}" "${F_ACT[$i]}"
          fi
          [[ -n "${F_NOTE[$i]}" ]] && printf '  (%s)' "${F_NOTE[$i]}"
          printf '\n'
          ;;
        *)
          printf '%-8s %s %s: %s' "${F_SEV[$i]}" "${F_MACHINE[$i]}" "${F_FIELD[$i]}" "${F_ACT[$i]}"
          [[ -n "${F_NOTE[$i]}" ]] && printf '  (%s)' "${F_NOTE[$i]}"
          printf '\n'
          ;;
      esac
    done
  fi
fi

if (( DRIFT_COUNT > 0 || ALERT_COUNT > 0 )); then
  exit 1
fi
exit 0
