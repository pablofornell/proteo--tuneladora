#!/usr/bin/env bash
#
# fleet.sh — query the fleet, and run one command across a selected part of it.
#
# The entry point for anything that is not already about one known machine: which
# machines match, where a machine's folder is, what to read before touching it, what
# breaks if it goes down, and one-shot inspection over many machines at once.
# Everything is computed from the STATE.md files and the directory tree on each call;
# there is no index to keep in sync.
#
# Exit codes: 0 ok, 1 no match / some machine failed, 2 tool error.

set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
MACHINES_DIR="$REPO_ROOT/machines"
# shellcheck source=tools/lib.sh
source "$SCRIPT_DIR/lib.sh"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'USAGE'
Usage:
  tools/fleet.sh list   [selectors] [--format table|names|paths|tsv]
  tools/fleet.sh path   <machine>
  tools/fleet.sh brief  <machine>
  tools/fleet.sh impact <machine>
  tools/fleet.sh backups
  tools/fleet.sh run    <selectors|--all> [--jobs N] [--timeout S] -- <command>

  list    Machines matching every selector (all of them when none is given).
  path    The machine's folder, relative to the repo root.
  brief   The whole L1 read (SPEC.md §3) in one call: STATE.md, the machine's
          CLAUDE.md, the list of its service notes, and a digest of its parent.
  impact  Blast radius: everything hosted beneath the machine, and every machine
          that depends on it or on one of those, transitively.
  backups Backup policy of every machine, the ones that need attention first.
  run     Run one command on every selected machine in parallel and group the output.
          For INSPECTION. Changes go through /fleet or /task, which add a canary,
          verification and the vault write.

Selectors (combined with AND):
  --machine a,b     by name, repeatable    --type T        bare-metal|vm|lxc|docker
  --parent P        direct children of P   --under P       everything beneath P
  --tag T           repeatable             --site S
  --status S        running|stopped|...    --os TEXT       case-insensitive substring
  --stale DAYS      last_reconciled older than DAYS, or never

run options:
  --jobs N      concurrent connections (default 8: more can trip a jump host's sshd
                MaxStartups limit, since guests share their parent as ProxyJump)
  --timeout S   seconds allowed per machine (default 60)
USAGE
}

# ---------------------------------------------------------------------------
# Inventory: one row per machine, read in a single awk pass so that listing a
# large fleet costs one process, not one per field.
# Columns: name type parent container_id connection ssh_alias ip status os site tags
#          last_reconciled path. Joined with US (0x1f): a tab would be collapsed by
#          `read` when a field is empty.
# ---------------------------------------------------------------------------
US=$'\x1f'
inventory() {
  local -a files=()
  local d
  while IFS= read -r d; do
    if [[ -f "$d/STATE.md" ]]; then files+=("$d/STATE.md")
    else printf 'WARN: %s has no STATE.md and is not included\n' "${d#"$REPO_ROOT"/}" >&2; fi
  done < <(discover_machines)
  (( ${#files[@]} > 0 )) || die "no STATE.md found under machines/"
  printf '%s\0' "${files[@]}" | xargs -0 awk -v root="$REPO_ROOT/" "$FM_AWK_LIB"'
    function out(   i, line, p, t) {
      if (path == "") return
      # Topology comes from the folder (SPEC.md §1.2).
      p = path; sub(/\/[^\/]*$/, "", p); t = ""
      if (sub(/\/VMs$/, "", p)) t = "vm"
      else if (sub(/\/CTs\/LXC$/, "", p)) t = "lxc"
      else if (sub(/\/CTs\/Docker$/, "", p)) t = "docker"
      if (t == "") { val["type"] = (val["type"] == "vm" ? "vm" : "bare-metal"); val["parent"] = "null" }
      else { sub(/.*\//, "", p); val["type"] = t; val["parent"] = p }
      line = name
      for (i = 2; i <= nk; i++) line = line "\037" val[keys[i]]
      print line "\037" path
    }
    BEGIN { nk = split("machine type parent container_id connection ssh_alias ip status os site tags last_reconciled", keys, " ") }
    FNR == 1 {
      out(); split("", val); fm = ($0 == "---"); cur = ""
      path = FILENAME; sub(/\/STATE\.md$/, "", path); name = path; sub(/.*\//, "", name)
      if (index(path, root) == 1) path = substr(path, length(root) + 1)
      next
    }
    !fm { next }
    $0 == "---" { fm = 0; next }
    /^[A-Za-z_]/ {
      cur = $0; sub(/:.*/, "", cur); v = fm_clean(substr($0, length(cur) + 2))
      if (cur == "tags") { gsub(/[\[\]"\047 \t]/, "", v); if (v == "null") v = "" }
      if (cur == "site" && v == "null") v = ""
      val[cur] = v; next
    }
    cur == "tags" && /^[ \t]*-/ { v = $0; sub(/^[ \t]*-[ \t]*/, "", v); v = fm_clean(v); val["tags"] = val["tags"] (val["tags"] == "" ? "" : ",") v }
    END { out() }
  '
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
[[ $# -gt 0 ]] || { usage >&2; exit 2; }
CMD="$1"; shift
case "$CMD" in
  -h|--help|help) usage; exit 0 ;;
  list|path|brief|impact|backups|run) ;;
  *) die "unknown command: $CMD (see --help)" ;;
esac

S_MACHINE=""; S_TYPE=""; S_PARENT=""; S_UNDER=""; S_SITE=""; S_STATUS=""; S_OS=""; S_STALE=""
S_TAGS=(); ALL=0; HAVE_SELECTOR=0
FORMAT=table; JOBS=8; TIMEOUT=60; TARGET=""; REMOTE_CMD=""

need() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --machine) need "$@"; S_MACHINE="${S_MACHINE:+$S_MACHINE,}${2//[[:space:]]/}"; HAVE_SELECTOR=1; shift 2 ;;
    --type)    need "$@"; S_TYPE="$2";    HAVE_SELECTOR=1; shift 2 ;;
    --parent)  need "$@"; S_PARENT="$2";  HAVE_SELECTOR=1; shift 2 ;;
    --under)   need "$@"; S_UNDER="$2";   HAVE_SELECTOR=1; shift 2 ;;
    --tag)     need "$@"; S_TAGS+=("$2"); HAVE_SELECTOR=1; shift 2 ;;
    --site)    need "$@"; S_SITE="$2";    HAVE_SELECTOR=1; shift 2 ;;
    --status)  need "$@"; S_STATUS="$2";  HAVE_SELECTOR=1; shift 2 ;;
    --os)      need "$@"; S_OS="$2";      HAVE_SELECTOR=1; shift 2 ;;
    --stale)   need "$@"; S_STALE="$2";   HAVE_SELECTOR=1; shift 2 ;;
    --all)     ALL=1; shift ;;
    --format)  need "$@"; FORMAT="$2"; shift 2 ;;
    --jobs)    need "$@"; JOBS="$2"; shift 2 ;;
    --timeout) need "$@"; TIMEOUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --)        shift; REMOTE_CMD="$*"; break ;;
    -*)        die "unknown argument: $1 (see --help)" ;;
    *)         [[ -z "$TARGET" ]] || die "unexpected argument: $1"; TARGET="$1"; shift ;;
  esac
done
[[ "$FORMAT" =~ ^(table|names|paths|tsv)$ ]] || die "--format must be table, names, paths or tsv"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "--timeout must be a positive integer"
[[ -z "$S_STALE" || "$S_STALE" =~ ^[0-9]+$ ]] || die "--stale must be a number of days"

case "$CMD" in
  path|brief|impact)
    [[ -n "$TARGET" ]] || die "$CMD needs a machine name"
    (( HAVE_SELECTOR || ALL )) && die "$CMD takes one machine name, not selectors" ;;
  backups)
    [[ -z "$TARGET" ]] && (( ! HAVE_SELECTOR && ! ALL )) || die "backups takes no arguments" ;;
  list|run)
    [[ -z "$TARGET" ]] || die "unexpected argument '$TARGET' (use --machine $TARGET)" ;;
esac

resolve() {
  local rc=0
  RESOLVED="$(machine_dir "$1")" || rc=$?
  case $rc in
    0) ;;
    2) die "machine name '$1' is ambiguous; names must be unique across the fleet" ;;
    *) printf "No machine named '%s'. Known machines:\n" "$1" >&2
       discover_machines | sed 's#.*/#  #' >&2; exit 1 ;;
  esac
}

# An unknown name in a selector is a typo, not an empty result.
for n in ${S_MACHINE//,/ } $S_PARENT $S_UNDER; do resolve "$n"; done
UNDER_PATH=""
[[ -z "$S_UNDER" ]] || UNDER_PATH="${RESOLVED#"$REPO_ROOT"/}/"

select_rows() {
  local cutoff=""
  [[ -z "$S_STALE" ]] || cutoff="$(date -d "-$S_STALE days" +%F)"
  local tags; tags="$(IFS=,; printf '%s' "${S_TAGS[*]:-}")"
  inventory | awk -F"$US" -v m="$S_MACHINE" -v ty="$S_TYPE" -v pa="$S_PARENT" -v un="$UNDER_PATH" \
      -v si="$S_SITE" -v st="$S_STATUS" -v os="$S_OS" -v tg="$tags" -v cut="$cutoff" '
    m  != "" && index("," m ",", "," $1 ",") == 0 { next }
    ty != "" && $2 != ty { next }
    pa != "" && $3 != pa { next }
    un != "" && index($13, un) != 1 { next }
    si != "" && $10 != si { next }
    st != "" && $8 != st { next }
    os != "" && index(tolower($9), tolower(os)) == 0 { next }
    cut != "" && $12 ~ /^[0-9][0-9][0-9][0-9]-/ && $12 >= cut { next }
    {
      n = split(tg, want, ",")
      for (i = 1; i <= n; i++) if (want[i] != "" && index("," $11 ",", "," want[i] ",") == 0) next
      print
    }
  '
}

# ---------------------------------------------------------------------------
case "$CMD" in

path)
  resolve "$TARGET"
  printf '%s\n' "${RESOLVED#"$REPO_ROOT"/}"
  ;;

brief)
  resolve "$TARGET"; dir="$RESOLVED"
  printf 'folder: %s\n' "${dir#"$REPO_ROOT"/}"
  for f in STATE.md CLAUDE.md; do
    printf '\n===== %s\n' "$f"
    if [[ -f "$dir/$f" ]]; then cat -- "$dir/$f"; else printf '(missing)\n'; fi
  done
  if compgen -G "$dir/vault/services/*.md" >/dev/null; then
    printf '\n===== vault/services/ (L2: read only the one the task touches)\n'
    (cd "$dir/vault/services" && printf '%s ' *.md && echo)
  fi
  IFS=$'\t' read -r parent _ < <(expected_parent_type "$dir")
  if [[ "$parent" != null && "$parent" != UNKNOWN ]] && pdir="$(machine_dir "$parent")" && [[ -f "$pdir/STATE.md" ]]; then
    ps="$pdir/STATE.md"
    printf '\n===== parent: %s\n' "$parent"
    for k in ssh_alias status ip os last_reconciled; do printf '%s: %s\n' "$k" "$(fm_get "$ps" "$k")"; done
    printf 'open issues:\n'
    awk '/^## /{ p = ($0 ~ /^## Open Issues/); next } p && NF' "$ps"
    printf '(full file: %s — read it when the task touches lifecycle, storage or networking)\n' "${ps#"$REPO_ROOT"/}"
  fi
  ;;

list)
  rows="$(select_rows)"
  [[ -n "$rows" ]] || { echo "no machine matches" >&2; exit 1; }
  case "$FORMAT" in
    names) cut -d"$US" -f1 <<< "$rows" ;;
    paths) cut -d"$US" -f13 <<< "$rows" ;;
    tsv)   printf 'machine\ttype\tparent\tcontainer_id\tconnection\tssh_alias\tip\tstatus\tos\tsite\ttags\tlast_reconciled\tpath\n'
           tr "$US" '\t' <<< "$rows" ;;
    table) awk -F"$US" '
             function d(v) { return (v == "" || v == "null") ? "-" : v }
             BEGIN { f = "%-22s %-10s %-18s %-16s %-8s %-10s %-12s %-11s %s\n"
                     printf f, "MACHINE", "TYPE", "PARENT", "IP", "STATUS", "SITE", "RECONCILED", "TAGS", "OS" }
             { printf f, $1, $2, d($3), d($7), d($8), d($10), d($12), d($11), d($9); n++ }
             END { printf "%d machine(s)\n", n }' <<< "$rows" ;;
  esac
  ;;

backups)
  while IFS= read -r d; do
    [[ -f "$d/STATE.md" ]] || continue
    IFS=$'\t' read -r rank why < <(backup_attention "$d/STATE.md")
    printf '%s\t%s\t%s\t%s\t%s\n' "$rank" "${d##*/}" "$(fm_sub "$d/STATE.md" backups policy)" \
      "$(fm_sub "$d/STATE.md" backups last_verified)" "$why"
  done < <(discover_machines) | sort -s -k1,1n | awk -F'\t' '
    BEGIN { f = "%-22s %-15s %-13s %s\n"; printf f, "MACHINE", "POLICY", "VERIFIED", "ATTENTION" }
    { printf f, $2, ($3 == "" ? "-" : $3), ($4 == "null" || $4 == "" ? "-" : $4), ($5 == "" ? "-" : $5); if ($1 == 0) n++ }
    END { printf "%d of %d need attention\n", n, NR }'
  ;;

impact)
  resolve "$TARGET"
  # Edges point from what fails to what is affected by it:
  #   containment: parent -> child     depends_on: B -> A     provides_to: A -> B
  edges() {
    inventory | awk -F"$US" '$3 != "" && $3 != "null" { print $3 "\t" $1 "\thosted on " $3 }'
    local d n
    while IFS= read -r d; do
      [[ -f "$d/STATE.md" ]] || continue
      n="$(basename -- "$d")"
      fm_items "$d/STATE.md" depends_on  | awk -F'\t' -v n="$n" '{ print $1 "\t" n "\tneeds " $1 " (" ($2 == "" ? "?" : $2) ")" }'
      fm_items "$d/STATE.md" provides_to | awk -F'\t' -v n="$n" '{ print n "\t" $1 "\tserved by " n " (" ($2 == "" ? "?" : $2) ")" }'
    done < <(discover_machines)
  }
  edges | sort -u | awk -F'\t' -v root="$TARGET" '
    $1 != $2 { k = $1 SUBSEP $2; if (!(k in why)) { adj[$1] = adj[$1] "\n" $2; why[k] = $3 }
               else if ($3 !~ /^served by/ || why[k] ~ /^served by/) { if (index(why[k], $3) == 0) why[k] = why[k] "; " $3 } }
    END {
      print "If " root " goes down:"
      seen[root] = 1; level = root; depth = 0; total = 0
      while (level != "") {
        depth++; nxt = ""; n = split(level, cur, "\n"); hdr = 0
        for (i = 1; i <= n; i++) {
          m = split(adj[cur[i]], to, "\n")
          for (j = 1; j <= m; j++) {
            t = to[j]; if (t == "" || (t in seen)) continue
            seen[t] = 1; total++
            if (!hdr) { print (depth == 1 ? "\ndirectly affected" : "\nindirectly affected, hop " depth); hdr = 1 }
            printf "  %-22s %s\n", t, why[cur[i] SUBSEP t]
            nxt = nxt (nxt == "" ? "" : "\n") t
          }
        }
        level = nxt
      }
      if (total == 0) print "\n  nothing else is recorded as affected"
      else printf "\n%d machine(s). Roles that say \"convenience\" in STATE.md are listed too; judge severity there.\n", total
    }'
  ;;

run)
  [[ -n "$REMOTE_CMD" ]] || die "run needs a command after --"
  (( HAVE_SELECTOR || ALL )) || die "run needs a selector, or --all to mean the whole fleet"
  rows="$(select_rows)"
  [[ -n "$rows" ]] || { echo "no machine matches" >&2; exit 1; }
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet.XXXXXX")"
  trap 'rm -rf -- "$tmp"' EXIT
  declare -A ALIAS_OF=()
  while IFS="$US" read -r n _ _ _ _ a _; do
    if alias_ok "$a"; then ALIAS_OF["$n"]="$a"; fi
  done < <(inventory 2>/dev/null)

  run_one() { # <name> <alias> <connection> <parent> <container_id>
    local name="$1" alias="$2" conn="$3" parent="$4" cid="$5" cmd="$REMOTE_CMD" rc=0
    if [[ "$conn" == docker-exec ]]; then # no sshd inside: go through the parent (SPEC.md §1.2)
      alias="${ALIAS_OF[$parent]:-}"
      cmd="sudo -n docker exec $(printf '%q' "$cid") sh -c $(printf '%q' "$REMOTE_CMD")"
    fi
    timeout "$TIMEOUT" ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=ERROR \
      "$alias" "$cmd" > "$tmp/$name.out" 2>&1 || rc=$?
    printf '%s' "$rc" > "$tmp/$name.rc"
  }

  while IFS="$US" read -r name _ parent cid conn alias _ status _; do
    if [[ "$status" == stopped ]]; then echo "stopped" > "$tmp/$name.skip"; continue; fi
    if [[ "$conn" == docker-exec ]]; then
      if is_null "$cid" || is_null "${ALIAS_OF[$parent]:-}"; then echo "no container_id, or parent has no usable ssh_alias" > "$tmp/$name.skip"; continue; fi
    elif is_null "$alias"; then echo "no ssh_alias" > "$tmp/$name.skip"; continue; fi
    [[ "$conn" == docker-exec ]] || alias_ok "$alias" || { echo "ssh_alias is not a plain Host alias" > "$tmp/$name.skip"; continue; }
    while (( $(jobs -rp | wc -l) >= JOBS )); do wait -n || true; done
    run_one "$name" "$alias" "$conn" "$parent" "$cid" &
  done <<< "$rows"
  wait

  ok=0; bad=(); skipped=0
  while IFS="$US" read -r name _; do
    if [[ -f "$tmp/$name.skip" ]]; then
      printf '=== %s  SKIPPED (%s)\n' "$name" "$(< "$tmp/$name.skip")"; skipped=$((skipped + 1)); continue
    fi
    rc="$(cat "$tmp/$name.rc" 2>/dev/null || echo '?')"
    case "$rc" in
      0)   printf '=== %s\n' "$name"; ok=$((ok + 1)) ;;
      124) printf '=== %s  TIMEOUT after %ss\n' "$name" "$TIMEOUT"; bad+=("$name") ;;
      255) printf '=== %s  UNREACHABLE\n' "$name"; bad+=("$name") ;;
      *)   printf '=== %s  exit %s\n' "$name" "$rc"; bad+=("$name") ;;
    esac
    cat -- "$tmp/$name.out" 2>/dev/null || true
  done <<< "$rows"
  printf -- '--- %d ok, %d failed%s, %d skipped\n' "$ok" "${#bad[@]}" "${bad[*]:+ (${bad[*]})}" "$skipped"
  (( ${#bad[@]} == 0 )) || exit 1
  ;;
esac
