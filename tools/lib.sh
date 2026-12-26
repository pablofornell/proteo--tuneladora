# shellcheck shell=bash
#
# lib.sh — shared helpers for the tools in this directory. Sourced, never run.
#
# One copy of machine discovery, STATE.md frontmatter parsing and name resolution,
# so every tool agrees on what a machine is and what its STATE.md says (SPEC.md §1, §8).
# No dependency beyond bash, awk, find and coreutils.
#
# The caller sets MACHINES_DIR before calling anything that walks the tree.

# ---------------------------------------------------------------------------
# Discovery and topology — both derived from the directory tree (SPEC.md §1.2)
# ---------------------------------------------------------------------------

# Every machine folder, sorted: a directory holding a STATE.md or a vault/.
# TOOLS/, vault/ and archive/ are never descended into: they hold payload.
discover_machines() {
  find "$MACHINES_DIR" -mindepth 1 \
    \( -type d \( -name .git -o -name .obsidian -o -name TOOLS -o -name archive \) -prune \) -o \
    \( -type d -name vault -prune -print \) -o \
    \( -type f -name STATE.md -print \) |
    sed 's#/[^/]*$##' | sort -u | grep -Fxv -- "$MACHINES_DIR" || true
}

# machine_dir <name> -> absolute folder. Returns 1 if unknown, 2 if ambiguous.
machine_dir() {
  local hits
  hits="$(discover_machines | awk -v n="$1" '{ b = $0; sub(/.*\//, "", b) } b == n')"
  [[ -n "$hits" ]] || return 1
  [[ "$hits" != *$'\n'* ]] || return 2
  printf '%s\n' "$hits"
}

# expected_parent_type <machine_dir> -> "<parent>\t<type>" as the tree dictates.
# A root node reports bare-metal; machine_type tells a VPS apart.
expected_parent_type() {
  local rel="${1#"$MACHINES_DIR"/}" holder parent type
  holder="$(dirname -- "$rel")"
  case "$holder" in
    .)            parent=null;                                      type=bare-metal ;;
    */VMs)        parent="$(basename -- "${holder%/VMs}")";         type=vm ;;
    */CTs/LXC)    parent="$(basename -- "${holder%/CTs/LXC}")";     type=lxc ;;
    */CTs/Docker) parent="$(basename -- "${holder%/CTs/Docker}")";  type=docker ;;
    *)            parent=UNKNOWN;                                   type=unknown ;;
  esac
  printf '%s\t%s\n' "$parent" "$type"
}

# machine_type <dir> / machine_parent <dir> -> topology, read from the tree. The one thing
# the tree cannot say is that a root node is a VM with no managed hypervisor (a VPS), which
# its STATE.md records as `type: vm` (SPEC.md §1.2).
machine_type() {
  local parent type
  IFS=$'\t' read -r parent type < <(expected_parent_type "$1")
  if [[ "$parent" == null && -f "$1/STATE.md" && "$(fm_get "$1/STATE.md" type)" == vm ]]; then type=vm; fi
  printf '%s\n' "$type"
}
machine_parent() { expected_parent_type "$1" | cut -f1; }

# ---------------------------------------------------------------------------
# STATE.md frontmatter
# ---------------------------------------------------------------------------

# fm_block <file> -> the frontmatter without its --- fences.
fm_block() {
  awk '
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    { print }
  ' "$1"
}

# awk source shared by the parsers: trim, drop a trailing comment, unquote.
# shellcheck disable=SC2016  # awk program text, not shell expansion.
FM_AWK_LIB='
  function fm_clean(v) {
    gsub(/^[ \t]+|[ \t\r]+$/, "", v)
    if (v ~ /^"/)    { if (match(v, /^"([^"\\]|\\.)*"/)) { v = substr(v, 2, RLENGTH - 2); gsub(/\\"/, "\"", v) } ; return v }
    if (v ~ /^\047/) { if (match(v, /^\047[^\047]*\047/)) v = substr(v, 2, RLENGTH - 2); return v }
    if (v ~ /^#/) return ""
    sub(/[ \t]+#.*$/, "", v)
    return v
  }
'

# fm_get <file> <key> -> scalar value of a top-level key.
fm_get() {
  fm_block "$1" | awk -v k="$2" "$FM_AWK_LIB"'
    index($0, k ":") == 1 { print fm_clean(substr($0, length(k) + 2)); exit }
  '
}

# fm_has_key <file> <key> -> 0 if the top-level key exists.
fm_has_key() { fm_block "$1" | grep -qE "^$2:"; }

# fm_sub <file> <key> <subkey> -> scalar nested one level under a mapping key.
fm_sub() {
  fm_block "$1" | awk -v k="$2" -v sk="$3" "$FM_AWK_LIB"'
    /^[^ \t]/ { inblk = (index($0, k ":") == 1); next }
    !inblk { next }
    {
      line = $0; sub(/^[ \t]+/, "", line)
      if (index(line, sk ":") == 1) { print fm_clean(substr(line, length(sk) + 2)); exit }
    }
  '
}

# fm_items <file> <key> -> "machine <TAB> role <TAB> detail", one line per list item.
# Accepts `[]`, `[a, b]`, plain `- a` items, and the mapping items SPEC.md §1.1 uses.
fm_items() {
  fm_block "$1" | awk -v k="$2" "$FM_AWK_LIB"'
    function flush() { if (m != "") printf "%s\t%s\t%s\n", m, r, d; m = r = d = "" }
    function attr(s,   i, key, val) {
      i = index(s, ":"); if (i == 0) return
      key = substr(s, 1, i - 1); gsub(/[ \t]/, "", key)
      val = fm_clean(substr(s, i + 1))
      if (key == "machine" || key == "name") m = val
      else if (key == "role") r = val
      else if (key == "detail") d = val
    }
    /^[^ \t-]/ {
      if (inlist) exit
      if (index($0, k ":") != 1) next
      v = fm_clean(substr($0, length(k) + 2))
      if (v ~ /^\[.*\]$/) {
        gsub(/^\[|\]$/, "", v); n = split(v, parts, ",")
        for (j = 1; j <= n; j++) { p = fm_clean(parts[j]); if (p != "" && p != "null") printf "%s\t\t\n", p }
        exit
      }
      if (v == "") { inlist = 1; next }
      if (v != "null") printf "%s\t\t\n", v
      exit
    }
    !inlist { next }
    /^[ \t]*-/ {
      flush(); v = $0; sub(/^[ \t]*-[ \t]*/, "", v)
      if (v ~ /^[A-Za-z_][A-Za-z0-9_-]*[ \t]*:/) attr(v); else m = fm_clean(v)
      next
    }
    { v = $0; sub(/^[ \t]+/, "", v); attr(v) }
    END { flush() }
  '
}

# fm_list <file> <key> -> the machine (or plain value) of each list item.
fm_list() { fm_items "$1" "$2" | cut -f1; }

# alias_ok <ssh_alias> -> 0 for a plain Host alias. Anything else (user@host, an option)
# would bypass the management user configured in ~/.ssh/config.
alias_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# is_null <value> -> 0 for empty / null / none / unknown / a bare dash.
is_null() {
  case "${1,,}" in ""|null|none|"~"|unknown|-|—) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------------------
# TOOLS/ — the repo copy is the authority, deployed with tools/deploy.sh (SPEC.md §8.2)
# ---------------------------------------------------------------------------

# map_field <TOOLS dir> <file> <n> -> column n of the file's DEPLOY.map line.
#   <file> <deployed path or -> [<mode>] [<command to run after a deploy>...]
map_field() {
  [[ -f "$1/DEPLOY.map" ]] || return 0
  awk -v b="$2" -v n="$3" '
    $1 == b {
      if (n < 4) { v = $n } else { v = $0; for (i = 1; i < 4; i++) sub(/^[ \t]*[^ \t]+[ \t]*/, "", v) }
      sub(/[ \t\r]+$/, "", v); print v; exit
    }' "$1/DEPLOY.map"
}

# tool_candidates <file, relative to TOOLS/> <TOOLS dir> -> the deployed path, or the
# candidate paths by naming convention when DEPLOY.map does not name it. None for an
# unrecognised name: a wrong guess would report a false drift.
tool_candidates() {
  local base="$1" stem mapped
  mapped="$(map_field "$2" "$base" 2)"
  [[ -z "$mapped" ]] || { printf '%s\n' "$mapped"; return 0; }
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

# tool_files <TOOLS dir> -> tracked payload, relative to it: every top-level file, plus
# whatever DEPLOY.map names in a subfolder.
tool_files() {
  [[ -d "$1" ]] || return 0
  {
    find "$1" -maxdepth 1 -type f -printf '%f\n' | grep -vE '^(\.gitkeep|DEPLOY\.map|README.*\.(md|MD))$' || true
    [[ ! -f "$1/DEPLOY.map" ]] || awk '$1 ~ /\// && $1 !~ /^#/ { print $1 }' "$1/DEPLOY.map"
  } | sort -u
}

# tool_versions <absolute file> -> "<n> TAB <sha256> TAB <commit>", oldest first. A
# version is a commit in the machines/ repo that changed the file at this path: nothing to
# maintain. No --follow: it also follows copies, so a script copied from another machine
# would inherit that machine's versions.
tool_versions() {
  local rel="${1#"$MACHINES_DIR"/}" commit blob n=0
  while read -r commit blob; do
    n=$((n + 1))
    printf '%s\t%s\t%s\n' "$n" "$(git -C "$MACHINES_DIR" cat-file blob "$blob" | sha256sum | cut -d' ' -f1)" "$commit"
  done < <(git -C "$MACHINES_DIR" log --format='C %h' --raw --no-abbrev -- "$rel" 2>/dev/null |
             awk '$1 == "C" { c = $2 } /^:/ && $4 !~ /^0+$/ { print c, $4 }' | tac)
}

# tool_verdict <absolute file> <deployed sha256> -> how the deployed copy relates to the repo:
#   "current vN" | "behind vK of vN" | "edited on the host" | "repo copy not committed"
tool_verdict() {
  local versions last lsha k
  versions="$(tool_versions "$1")"
  lsha="$(sha256sum "$1" | cut -d' ' -f1)"
  last="$(tail -n 1 <<< "$versions")"
  if [[ -z "$versions" || "$(cut -f2 <<< "$last")" != "$lsha" ]]; then echo "repo copy not committed"; return; fi
  last="${last%%$'\t'*}"
  k="$(awk -F'\t' -v s="$2" '$2 == s { v = $1 } END { print v }' <<< "$versions")"
  if [[ "$2" == "$lsha" ]]; then echo "current v$last"
  elif [[ -n "$k" ]]; then echo "behind v$k of v$last"
  else echo "edited on the host"; fi
}

# ---------------------------------------------------------------------------
# Backups (SPEC.md §1.2)
# ---------------------------------------------------------------------------
BACKUP_MAX_AGE_DAYS=60

# backup_attention <STATE.md> -> "0 TAB <reason>" when someone should look, else "1 TAB".
backup_attention() {
  local policy conf ver why=""
  policy="$(fm_sub "$1" backups policy)"; conf="$(fm_sub "$1" backups configured)"; ver="$(fm_sub "$1" backups last_verified)"
  if [[ "$conf" == true ]]; then
    if [[ ! "$ver" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then why="configured, never verified"
    elif [[ "$ver" < "$(date -d "-$BACKUP_MAX_AGE_DAYS days" +%F)" ]]; then why="last verified $ver, over $BACKUP_MAX_AGE_DAYS days ago"; fi
  fi
  case "$policy" in
    required) [[ "$conf" == true ]] || why="required but not configured" ;;
    none-by-design) ;;
    *) why="nobody has decided whether it needs a backup${why:+; $why}" ;;
  esac
  printf '%s\t%s\n' "$([[ -n "$why" ]] && echo 0 || echo 1)" "$why"
}
