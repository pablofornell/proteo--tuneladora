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
# A root node reports bare-metal; a vm is legal there too (see root_type_ok).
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

# A root node is physical, or a VM whose hypervisor is not managed here (SPEC.md §1.2).
root_type_ok() { [[ "$1" == bare-metal || "$1" == vm ]]; }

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
