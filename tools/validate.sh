#!/usr/bin/env bash
# validate.sh — Structural validator for the Tuneladora machine vault.
#
# Usage:
#   ./tools/validate.sh [--quiet] [--machine <name>]...
#
# Options:
#   --quiet            Only print FAIL lines (plus the final summary).
#   --machine <name>   Validate only this machine folder (repeatable).
#   --scan <dir>       Only look for credentials, in every text file of <dir> (the
#                      machines/ pre-commit hook). Exit 1 when it finds one.
#   -h, --help         Show this help.
#
# Checks performed per machine folder:
#   1. Required files present (STATE.md, CLAUDE.md, CONTEXT.md, vault/00..07).
#   2. No legacy files left behind (HIERARCHY.md, vault/06_CONTAINERS.md,
#      vault/07_TROUBLESHOOTING.md).
#   3. STATE.md frontmatter has every required key, in order, with valid enums;
#      optional keys (site, tags) are well formed when present.
#   4. Folder location, and referential integrity: depends_on / provides_to resolve to
#      machine folders that actually exist in the tree.
#   5. Secret scan over every *.md under machines/.
#   6. Task-log size (rotation reminder).
#   7. Read budgets: STATE.md + CLAUDE.md, and the L2 notes (SPEC.md §2.3, §3).
#   8. Dangling documentation references (skips the append-only task log and
#      vault/archive/*, per SPEC.md §4.3).
#
# Exit status: 0 when no FAIL was reported, 1 otherwise.
# No external dependencies are required; yq is used when available.

set -euo pipefail

# ── Resolve paths ──────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MACHINES_DIR="$REPO_ROOT/machines"
# shellcheck source=tools/lib.sh
source "$SCRIPT_DIR/lib.sh"

# ── Parse arguments ────────────────────────────────────────────────────────────

QUIET=0
SCAN_DIR=""
ONLY_MACHINES=()

usage() {
  sed -n '2,/^# No external/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --quiet)   QUIET=1; shift ;;
    --machine) [[ -n "${2:-}" ]] || { echo "Error: --machine needs a name" >&2; exit 2; }; ONLY_MACHINES+=("$2"); shift 2 ;;
    --scan)    [[ -d "${2:-}" ]] || { echo "Error: --scan needs a directory" >&2; exit 2; }; SCAN_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! -d "$MACHINES_DIR" ]]; then
  echo "Error: machines/ not found at $MACHINES_DIR" >&2
  exit 2
fi

# ── Reporting ──────────────────────────────────────────────────────────────────

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

if [[ -t 1 ]]; then
  C_PASS=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_PASS=""; C_WARN=""; C_FAIL=""; C_DIM=""; C_OFF=""
fi

# report <PASS|WARN|FAIL> <path> <message>
report() {
  local level="$1" path="$2" msg="$3" color=""
  case "$level" in
    PASS) PASS_COUNT=$((PASS_COUNT + 1)); color="$C_PASS"; [[ $QUIET -eq 1 ]] && return 0 ;;
    WARN) WARN_COUNT=$((WARN_COUNT + 1)); color="$C_WARN"; [[ $QUIET -eq 1 ]] && return 0 ;;
    FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)); color="$C_FAIL" ;;
  esac
  printf '%s%-4s%s %s%s%s %s\n' "$color" "$level" "$C_OFF" "$C_DIM" "$path" "$C_OFF" "$msg"
}

# Strip the repo root prefix so output stays readable.
rel() { printf '%s' "${1#"$REPO_ROOT"/}"; }

# ── Machine discovery ──────────────────────────────────────────────────────────
# discover_machines (tools/lib.sh) walks the tree; this indexes the result.

MACHINE_DIRS=()
declare -A NAME_TO_DIR=()
declare -A DIR_IS_MACHINE=()

index_machines() {
  local d name
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    MACHINE_DIRS+=("$d")
    DIR_IS_MACHINE["$d"]=1
    name="${d##*/}"
    if [[ -n "${NAME_TO_DIR[$name]:-}" ]]; then
      report FAIL "$(rel "$d")" "duplicate machine name '$name' (also at $(rel "${NAME_TO_DIR[$name]}"))"
    else
      NAME_TO_DIR["$name"]="$d"
    fi
  done < <(discover_machines)
}

# Children of a machine, derived from the directory tree (never hand-maintained).
children_of() {
  local m="$1" sub c
  for sub in "VMs" "CTs/LXC" "CTs/Docker"; do
    [[ -d "$m/$sub" ]] || continue
    for c in "$m/$sub"/*; do
      [[ -d "$c" ]] || continue
      [[ -n "${DIR_IS_MACHINE[$c]:-}" ]] && printf '%s\n' "$c"
    done
  done
}

# ── YAML frontmatter helpers ───────────────────────────────────────────────────

YQ_OK=0
detect_yq() {
  command -v yq >/dev/null 2>&1 || return 0
  # Only mikefarah-style yq (v4) is used; anything else falls back to awk.
  if printf 'a: 1\n' | yq -r 'keys | .[]' >/dev/null 2>&1; then
    YQ_OK=1
  fi
}

# Print the top-level keys of the frontmatter, in document order.
fm_keys() {
  local file="$1"
  if [[ $YQ_OK -eq 1 ]]; then
    local out
    if out="$(fm_block "$file" | yq -r 'keys | .[]' 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  fm_block "$file" | awk '/^[A-Za-z_][A-Za-z0-9_]*:/ { sub(/:.*$/, ""); print }'
}

# Print the scalar value of a top-level frontmatter key ("" when absent).
fm_scalar() { fm_get "$1" "$2"; }

# Print every machine named under a top-level list key.
fm_list_machines() { fm_list "$1" "$2" | grep -vx null || true; }

# Print the sub-keys nested under a top-level mapping key.
fm_subkeys() {
  local file="$1" key="$2"
  fm_block "$file" | awk -v key="$key" '
    /^[A-Za-z_][A-Za-z0-9_]*:/ {
      k = $0; sub(/:.*$/, "", k)
      inblk = (k == key) ? 1 : 0
      next
    }
    inblk && match($0, /^[ \t]+[A-Za-z_][A-Za-z0-9_]*:/) {
      k = $0
      sub(/^[ \t]+/, "", k); sub(/:.*$/, "", k)
      print k
    }
  '
}

is_placeholder() {
  case "$1" in
    ""|null|Null|NULL|unknown|TBD|"*(TBD)*"|"~") return 0 ;;
    *) return 1 ;;
  esac
}

in_list() {
  local needle="$1"; shift
  local item
  for item in "$@"; do [[ "$item" == "$needle" ]] && return 0; done
  return 1
}

# ── Canonical definitions ──────────────────────────────────────────────────────

REQUIRED_STATE_KEYS=(
  machine container_id connection ssh_alias ip ip_assignment
  status os depends_on provides_to backups auto_updates last_reconciled
)

REQUIRED_VAULT_FILES=(
  00_INDEX.md 01_SYSTEM_INFO.md 02_SERVICES.md 03_TASK_LOG.md
  04_NOTES.md 05_SECURITY.md 06_BACKUPS.md 07_UPDATES.md
)

LEGACY_RENAMES=(
  "HIERARCHY.md|replace with STATE.md (new frontmatter schema)"
  "vault/06_CONTAINERS.md|rename to vault/08_CONTAINERS.md"
  "vault/07_TROUBLESHOOTING.md|rename to vault/09_TROUBLESHOOTING.md"
)

VALID_CONNECTION=(direct proxyjump docker-exec)
VALID_IP_ASSIGNMENT=(static dhcp none)
VALID_STATUS=(running stopped unknown)

TASK_LOG_MAX_ENTRIES=5
L1_BUDGET_BYTES=6144
SERVICES_BUDGET_BYTES=8192   # vault/02_SERVICES.md, the index
NOTE_BUDGET_BYTES=12288      # vault/04_NOTES.md and each vault/services/<name>.md

# ── Check 1 + 2: file layout ───────────────────────────────────────────────────

check_files() {
  local m="$1" name="$2" f missing=0
  local child_count; child_count="$(children_of "$m" | wc -l)"

  for f in STATE.md CLAUDE.md CONTEXT.md; do
    if [[ -f "$m/$f" ]]; then
      report PASS "$(rel "$m/$f")" "present"
    else
      report FAIL "$(rel "$m/$f")" "missing required file"
      missing=1
    fi
  done

  for f in "${REQUIRED_VAULT_FILES[@]}"; do
    if [[ -f "$m/vault/$f" ]]; then
      report PASS "$(rel "$m/vault/$f")" "present"
    else
      report FAIL "$(rel "$m/vault/$f")" "missing required vault note"
      missing=1
    fi
  done

  if [[ -f "$m/vault/08_CONTAINERS.md" ]]; then
    report PASS "$(rel "$m/vault/08_CONTAINERS.md")" "present"
  elif [[ "$child_count" -gt 0 ]]; then
    report FAIL "$(rel "$m/vault/08_CONTAINERS.md")" "missing; machine hosts $child_count child machine(s) in the tree"
  fi

  # 09_TROUBLESHOOTING.md is optional — no report either way.

  local entry legacy hint
  for entry in "${LEGACY_RENAMES[@]}"; do
    legacy="${entry%%|*}"
    hint="${entry#*|}"
    if [[ -e "$m/$legacy" ]]; then
      report FAIL "$(rel "$m/$legacy")" "legacy file — $hint"
    fi
  done

  return $missing
}

# ── Check 3: STATE.md frontmatter ──────────────────────────────────────────────

check_state_frontmatter() {
  local m="$1" name="$2"
  local state="$m/STATE.md"
  [[ -f "$state" ]] || return 0

  local first_line
  first_line="$(head -n 1 "$state")"
  if [[ "$first_line" != "---" ]]; then
    report FAIL "$(rel "$state")" "no YAML frontmatter (file must start with '---')"
    return 0
  fi
  if ! grep -qx -- '---' <(tail -n +2 "$state"); then
    report FAIL "$(rel "$state")" "unterminated YAML frontmatter (missing closing '---')"
    return 0
  fi

  if [[ $YQ_OK -eq 1 ]]; then
    if ! fm_block "$state" | yq -e 'type == "!!map"' >/dev/null 2>&1; then
      report FAIL "$(rel "$state")" "frontmatter does not parse as a YAML mapping"
      return 0
    fi
  fi

  local keys=() k
  while IFS= read -r k; do [[ -n "$k" ]] && keys+=("$k"); done < <(fm_keys "$state")

  local missing_keys=()
  for k in "${REQUIRED_STATE_KEYS[@]}"; do
    in_list "$k" ${keys[@]+"${keys[@]}"} || missing_keys+=("$k")
  done
  if [[ ${#missing_keys[@]} -gt 0 ]]; then
    report FAIL "$(rel "$state")" "frontmatter missing key(s): ${missing_keys[*]}"
  else
    report PASS "$(rel "$state")" "frontmatter has all ${#REQUIRED_STATE_KEYS[@]} required keys"
  fi

  # Key order (canonical order is part of the contract, but drift is only a WARN).
  local ordered=() expected_order
  for k in ${keys[@]+"${keys[@]}"}; do
    in_list "$k" "${REQUIRED_STATE_KEYS[@]}" && ordered+=("$k")
  done
  expected_order="$(printf '%s\n' "${REQUIRED_STATE_KEYS[@]}" | grep -Fx -f <(printf '%s\n' ${ordered[@]+"${ordered[@]}"}) || true)"
  if [[ ${#ordered[@]} -gt 0 && "$(printf '%s\n' "${ordered[@]}")" != "$expected_order" ]]; then
    report WARN "$(rel "$state")" "frontmatter keys are not in canonical order"
  fi

  # machine: must match the folder name.
  local machine_val; machine_val="$(fm_scalar "$state" machine)"
  if [[ -n "$machine_val" && "$machine_val" != "$name" ]]; then
    report FAIL "$(rel "$state")" "machine: '$machine_val' does not match folder name '$name'"
  fi

  # Enum validation.
  check_enum "$state" connection "${VALID_CONNECTION[@]}"
  check_enum "$state" ip_assignment "${VALID_IP_ASSIGNMENT[@]}"
  check_enum "$state" status     "${VALID_STATUS[@]}"

  # Nested mappings.
  check_subkeys "$state" backups policy configured destination last_verified
  check_subkeys "$state" auto_updates configured tool schedule

  # There is deliberately no `children` key — the tree is the source of truth.
  if in_list children ${keys[@]+"${keys[@]}"}; then
    report FAIL "$(rel "$state")" "'children:' key is forbidden — the child list is derived from the directory tree"
  fi
  if in_list parent ${keys[@]+"${keys[@]}"}; then
    report FAIL "$(rel "$state")" "'parent:' key is forbidden — the folder already says it (SPEC.md §1.2)"
  fi
  if in_list type ${keys[@]+"${keys[@]}"} &&
     ! [[ "$(machine_parent "$m")" == null && "$(fm_scalar "$state" type)" == vm ]]; then
    report FAIL "$(rel "$state")" "'type:' key is only legal as 'type: vm' on a root node — the folder already says it (SPEC.md §1.2)"
  fi

  local policy why; policy="$(fm_sub "$state" backups policy)"
  if [[ -n "$policy" ]] && ! in_list "$policy" required none-by-design undecided; then
    report FAIL "$(rel "$state")" "invalid backups.policy '$policy' — expected one of: required none-by-design undecided"
  elif [[ "$policy" == none-by-design && "$(fm_sub "$state" backups configured)" == true ]]; then
    report FAIL "$(rel "$state")" "backups.policy is none-by-design but configured is true"
  else
    IFS=$'\t' read -r _ why < <(backup_attention "$state")
    [[ -z "$why" ]] || report WARN "$(rel "$state")" "backups: $why"
  fi

  local al; al="$(fm_scalar "$state" ssh_alias)"
  is_placeholder "$al" || alias_ok "$al" ||
    report FAIL "$(rel "$state")" "ssh_alias '$al' is not a plain Host alias from ~/.ssh/config"

  # Optional keys (SPEC.md §1.4): selectors only match clean slugs.
  local opt t
  opt="$(fm_scalar "$state" site)"
  if [[ -n "$opt" && "$opt" != null && ! "$opt" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    report FAIL "$(rel "$state")" "site '$opt' is not a lowercase slug"
  fi
  while IFS= read -r t; do
    [[ -z "$t" || "$t" =~ ^[a-z0-9][a-z0-9-]*$ ]] || \
      report FAIL "$(rel "$state")" "tag '$t' is not a lowercase slug"
  done < <(fm_list "$state" tags)

  # last_reconciled sanity.
  local lr; lr="$(fm_scalar "$state" last_reconciled)"
  if is_placeholder "$lr"; then
    report WARN "$(rel "$state")" "last_reconciled is a placeholder — run tools/reconcile.sh"
  elif [[ ! "$lr" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    report FAIL "$(rel "$state")" "last_reconciled '$lr' is not a YYYY-MM-DD date"
  fi
}

check_enum() {
  local file="$1" key="$2"; shift 2
  local value; value="$(fm_scalar "$file" "$key")"
  if is_placeholder "$value"; then
    # `unknown` is a legal status value, not a placeholder.
    if [[ "$key" == "status" && "$value" == "unknown" ]]; then
      report PASS "$(rel "$file")" "$key: unknown"
    else
      report WARN "$(rel "$file")" "$key is a placeholder ('${value:-<empty>}') — expected one of: $*"
    fi
    return 0
  fi
  if in_list "$value" "$@"; then
    report PASS "$(rel "$file")" "$key: $value"
  else
    report FAIL "$(rel "$file")" "invalid $key '$value' — expected one of: $*"
  fi
}

check_subkeys() {
  local file="$1" key="$2"; shift 2
  local found=() sk missing=()
  while IFS= read -r sk; do [[ -n "$sk" ]] && found+=("$sk"); done < <(fm_subkeys "$file" "$key")
  for sk in "$@"; do
    in_list "$sk" ${found[@]+"${found[@]}"} || missing+=("$sk")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    report WARN "$(rel "$file")" "$key: missing sub-key(s): ${missing[*]}"
  fi
}

# ── Check 4: referential integrity ─────────────────────────────────────────────

check_references() {
  local m="$1" name="$2"
  local state="$m/STATE.md"
  [[ -f "$state" ]] || return 0

  if [[ "$(expected_parent_type "$m" | cut -f2)" == unknown ]]; then
    report FAIL "$(rel "$m")" "folder is not in a canonical location (SPEC.md §8)"
  fi

  local key ref unresolved
  for key in depends_on provides_to; do
    unresolved=0
    while IFS= read -r ref; do
      [[ -n "$ref" ]] || continue
      if [[ -z "${NAME_TO_DIR[$ref]:-}" ]]; then
        report FAIL "$(rel "$state")" "$key references unknown machine '$ref'"
        unresolved=1
      fi
    done < <(fm_list_machines "$state" "$key")
    [[ $unresolved -eq 0 ]] && report PASS "$(rel "$state")" "$key references resolve"
  done
}

# ── Check 6: task-log size ─────────────────────────────────────────────────────

check_task_log() {
  local m="$1"
  local log="$m/vault/03_TASK_LOG.md"
  [[ -f "$log" ]] || return 0
  local entries
  entries="$(grep -c '^## ' "$log" || true)"
  entries="${entries:-0}"
  if [[ "$entries" -gt "$TASK_LOG_MAX_ENTRIES" ]]; then
    report WARN "$(rel "$log")" "$entries entries (max $TASK_LOG_MAX_ENTRIES) — run tools/rotate_tasklog.sh"
  else
    report PASS "$(rel "$log")" "$entries entries"
  fi
}

# ── Check 7: L1 context budget ─────────────────────────────────────────────────

file_size() {
  [[ -f "$1" ]] || { printf '0'; return 0; }
  wc -c < "$1" | tr -d ' '
}

check_l1_budget() {
  local m="$1"
  local total=$(( $(file_size "$m/STATE.md") + $(file_size "$m/CLAUDE.md") ))
  if [[ "$total" -gt "$L1_BUDGET_BYTES" ]]; then
    report WARN "$(rel "$m")" "L1 context (STATE.md + CLAUDE.md) is ${total} B, over the ${L1_BUDGET_BYTES} B budget"
  else
    report PASS "$(rel "$m")" "L1 context ${total} B / ${L1_BUDGET_BYTES} B"
  fi
}

# L2 notes are read whole, so they have budgets too.
check_l2_budget() {
  local m="$1" f size max
  for f in "$m/vault/02_SERVICES.md" "$m/vault/04_NOTES.md" "$m"/vault/services/*.md; do
    [[ -f "$f" ]] || continue
    size="$(file_size "$f")"; max="$NOTE_BUDGET_BYTES"
    [[ "$f" != */02_SERVICES.md ]] || max="$SERVICES_BUDGET_BYTES"
    (( size <= max )) || report WARN "$(rel "$f")" "${size} B, over the ${max} B budget — split or archive it (SPEC.md §2.3)"
    [[ "$f" == */services/* ]] || continue
    [[ "${f##*/}" =~ ^[a-z0-9][a-z0-9-]*\.md$ ]] || report FAIL "$(rel "$f")" "service note name is not a lowercase slug"
    grep -qE "services/$(basename "$f" .md)([^a-z0-9-]|\$)" "$m/vault/02_SERVICES.md" 2>/dev/null ||
      report WARN "$(rel "$f")" "not listed in vault/02_SERVICES.md"
  done
}

# ── Check 5: secret scan ───────────────────────────────────────────────────────

# Lines matching any of these are never treated as live secrets:
# the redaction placeholder, SSH public keys, bcrypt/crypt hashes, and the
# obvious "fill this in" placeholders used throughout the templates.
SECRET_EXEMPT_RE='<redacted|ssh-ed25519 AAAA|ssh-rsa AAAA|ssh-dss AAAA|ecdsa-sha2-nistp[0-9]+ AAAA|\$2[aby]\$|\$6\$|\(TBD\)|<[A-Za-z_][A-Za-z0-9_ -]*>|\$\{[A-Za-z_]|[Rr][Ee][Dd][Aa][Cc][Tt][Ee][Dd]'

# Each entry is: <regex> TAB <label> TAB <per-pattern mask regex>
# The mask (ERE, no '#') replaces known-harmless text in a hit with a space
# before the pattern is tested again, so the rest of the line is still scanned.
# For hex strings: URLs, and digests whose standalone label (sha1/sha256/…, md5,
# commit, revision) is followed by exactly that algorithm's length — task-log
# verification records these routinely. Anything longer, unlabelled, or with
# the label glued to a longer name (WEBHOOK_SHA256=…) is still flagged.
# A "SHA-256 pins:" list of <name> <64-hex> pairs is also masked.
# For passwords: an empty key in a code span (`Password=`) names where the value
# lives and holds no value; `Password=<anything>` is still flagged.
SECRET_PATTERNS=(
  $'\\b[0-9a-fA-F]{32,}\\b\t32+ char hex string (possible key/hash)\thttps?://[^[:space:])>"\'`,;|]*|(^|[^0-9A-Za-z_])(([Ss][Hh][Aa]-?1|[Cc]ommit|[Rr]evision)[[:space:]:=`]+[0-9a-fA-F]{40}|[Ss][Hh][Aa]-?224[[:space:]:=`]+[0-9a-fA-F]{56}|[Ss][Hh][Aa]-?256[[:space:]:=`]+[0-9a-fA-F]{64}|[Ss][Hh][Aa]-?384[[:space:]:=`]+[0-9a-fA-F]{96}|[Ss][Hh][Aa]-?512[[:space:]:=`]+[0-9a-fA-F]{128}|[Mm][Dd]5[[:space:]:=`]+[0-9a-fA-F]{32})([^0-9A-Za-z_]|$)|[Ss][Hh][Aa]-?256 pins:[*]*([[:space:]]*[A-Za-z0-9_.-]+[[:space:]]+[0-9a-fA-F]{64}([^0-9A-Za-z_]|$))+'
  $'[Pp]assword[[:space:]]*=[[:space:]]*[^[:space:]]+\tpassword assignment\t[Pp]assword[[:space:]]*=`([^0-9A-Za-z_]|$)'
  $'api[_-]?key["\':= ]+[^[:space:]]{16,}\tapi key assignment\t'
  $'-----BEGIN .* PRIVATE KEY-----\tprivate key block\t'
  $'token["\':= ]+[^[:space:]]{20,}\ttoken assignment\t'
)

check_secrets() {
  local root="$1"
  local files=() f entry pat label extra hits masked found=0
  while IFS= read -r f; do files+=("$f"); done \
    < <(find "$root" -name '.git' -prune -o -type f -name '*.md' -print | sort)
  [[ ${#files[@]} -gt 0 ]] || return 0

  for entry in "${SECRET_PATTERNS[@]}"; do
    IFS=$'\t' read -r pat label extra <<< "$entry"
    hits="$(grep -HInE -- "$pat" "${files[@]}" 2>/dev/null \
      | grep -vE -- "$SECRET_EXEMPT_RE" || true)"
    if [[ -n "$extra" && -n "$hits" ]]; then
      # Fail closed: a broken mask must not silently empty the hit list.
      if masked="$(sed -E "s#${extra}# #g" <<< "$hits" 2>/dev/null)"; then
        hits="$(grep -E -- "$pat" <<< "$masked" || true)"
      else
        report FAIL "tools/validate.sh" "secret-scan mask for '$label' is not a valid sed ERE"
        found=1
      fi
    fi
    [[ -n "$hits" ]] || continue
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      local path rest lineno
      path="${f%%:*}"
      rest="${f#*:}"
      lineno="${rest%%:*}"
      report FAIL "$(rel "$path"):$lineno" "possible live secret — $label"
      found=1
    done <<< "$hits"
  done
  [[ $found -eq 0 ]] && report PASS "$(rel "$root")" "secret scan clean (${#files[@]} markdown files)"
  return 0
}

# ── Check 8: dangling documentation references ─────────────────────────────────

check_dangling_refs() {
  local root="$1"
  local files=() f
  while IFS= read -r f; do files+=("$f"); done < <(
    {
      find "$root" -name '.git' -prune -o -type f -name '*.md' -print
      if [[ "$root" == "$REPO_ROOT" ]]; then
        find "$REPO_ROOT/tools" -maxdepth 1 -type f -name '*.sh' -print
      fi
    } | sort -u
  )
  [[ ${#files[@]} -gt 0 ]] || return 0

  # Files excluded from this check only (the secret scan still covers them):
  #   * the validator itself, which names retired files on purpose;
  #   * vault/03_TASK_LOG.md and vault/archive/*: append-only history (SPEC.md §4.3,
  #     §6). A mention of a file that existed when the entry was written is correct
  #     history, and nobody is allowed to act on a warning about it.
  local kept=()
  for f in "${files[@]}"; do
    case "$f" in
      "$SCRIPT_DIR/validate.sh"|*/vault/03_TASK_LOG.md|*/vault/archive/*) ;;
      *) kept+=("$f") ;;
    esac
  done
  [[ ${#kept[@]} -gt 0 ]] || return 0

  # Bare mentions of files that no longer exist.
  if [[ ! -f "$REPO_ROOT/REGISTRY.md" ]]; then
    while IFS= read -r f; do
      report WARN "$(rel "$f")" "references REGISTRY.md, which no longer exists in the repo"
    done < <(grep -lF 'REGISTRY.md' "${kept[@]}" || true)
  fi
  while IFS= read -r f; do
    report WARN "$(rel "$f")" "references HIERARCHY.md, superseded by STATE.md"
  done < <(grep -lF 'HIERARCHY.md' "${kept[@]}" || true)

  # Relative markdown links: [text](some/path.md). -H/-n give file:line:](target).
  local hit lineno target resolved
  while IFS= read -r hit; do
    f="${hit%%.md:*}.md"; [[ "$hit" == *.sh:* && "$f" != "${hit%%:*}" ]] && f="${hit%%:*}"
    hit="${hit#"$f":}"; lineno="${hit%%:*}"
    target="${hit#*:](}"; target="${target%)}"; target="${target%%#*}"
    case "$target" in ""|http://*|https://*|mailto:*) continue ;; esac
    if [[ "$target" == /* ]]; then resolved="$REPO_ROOT$target"; else resolved="${f%/*}/$target"; fi
    [[ -e "$resolved" ]] || report WARN "$(rel "$f"):$lineno" "dangling link to '$target'"
  done < <(grep -HnoE '\]\([^)]+\.md[^)]*\)' "${kept[@]}" 2>/dev/null || true)
  return 0
}

# Scripts and configuration legitimately mention passwords, so outside Markdown only a
# literal value assigned to a credential-like name counts, or a private key.
CODE_SECRET_RE='(password|passwd|secret|token|api_?key)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9+/_.!@#%^&*~-]{8,}["'"'"']?[,;]?[[:space:]]*$'
CODE_EXEMPT_RE='tuneladora: not-a-secret|[:=][[:space:]]*0x[0-9A-Fa-f]{1,8};?[[:space:]]*$|[Rr][Ee][Dd][Aa][Cc][Tt][Ee][Dd]|[:=][[:space:]]*["'"'"']?/|(_FILE|_PATH|_file|_path)["'"'"']?[[:space:]]*[:=]|[:=][[:space:]]*(self|os|args|config|settings|env|process)\.'

scan_dir() {
  local hits f
  check_secrets "$1"
  hits="$(grep -rInE --exclude='*.md' -- '^[[:space:]]*-----BEGIN ([A-Z]+ )*PRIVATE KEY-----' "$1" || true)
$(grep -rIniE --exclude='*.md' -- "$CODE_SECRET_RE" "$1" | grep -vE -- "$CODE_EXEMPT_RE" || true)"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    f="${f#"$1"/}"; report FAIL "$(cut -d: -f1,2 <<< "$f")" "possible live secret"
  done <<< "$hits"
  [[ $FAIL_COUNT -eq 0 ]]
}

# ── Main ───────────────────────────────────────────────────────────────────────

if [[ -n "$SCAN_DIR" ]]; then QUIET=1; if scan_dir "$SCAN_DIR"; then exit 0; else exit 1; fi; fi

detect_yq
index_machines

if [[ ${#MACHINE_DIRS[@]} -eq 0 ]]; then
  echo "Error: no machine folders found under $(rel "$MACHINES_DIR")" >&2
  exit 2
fi

TARGETS=()
for MNAME in ${ONLY_MACHINES[@]+"${ONLY_MACHINES[@]}"}; do
  if [[ -z "${NAME_TO_DIR[$MNAME]:-}" ]]; then
    echo "Error: machine '$MNAME' not found under $(rel "$MACHINES_DIR")" >&2
    exit 2
  fi
  TARGETS+=("${NAME_TO_DIR[$MNAME]}")
done
[[ ${#TARGETS[@]} -gt 0 ]] || TARGETS=("${MACHINE_DIRS[@]}")

if [[ $QUIET -eq 0 ]]; then
  echo "Tuneladora validator — ${#TARGETS[@]} machine(s), yq: $([[ $YQ_OK -eq 1 ]] && echo yes || echo 'no (awk fallback)')"
  echo
fi

for MDIR in "${TARGETS[@]}"; do
  MNAME="$(basename "$MDIR")"
  [[ $QUIET -eq 0 ]] && echo "── $MNAME ($(rel "$MDIR"))"
  check_files "$MDIR" "$MNAME" || true
  check_state_frontmatter "$MDIR" "$MNAME"
  check_references "$MDIR" "$MNAME"
  check_task_log "$MDIR"
  check_l1_budget "$MDIR"
  check_l2_budget "$MDIR"
  [[ $QUIET -eq 0 ]] && echo
done

# Repo-wide checks (scoped to the machine folders when --machine is used).
SCAN_ROOTS=("$MACHINES_DIR")
REF_ROOTS=("$REPO_ROOT")
if [[ ${#ONLY_MACHINES[@]} -gt 0 ]]; then
  SCAN_ROOTS=("${TARGETS[@]}")
  REF_ROOTS=("${TARGETS[@]}")
fi

# This repo may be public; machine records must never be tracked by it.
if TRACKED="$(git -C "$REPO_ROOT" ls-files -- machines 2>/dev/null | grep -vx 'machines/.gitkeep')"; then
  report FAIL "machines" "tracked by the workflow repo: $(head -n 3 <<< "$TRACKED" | paste -sd' ') — git rm --cached"
fi

[[ $QUIET -eq 0 ]] && echo "── secrets"
for R in "${SCAN_ROOTS[@]}"; do check_secrets "$R"; done
[[ $QUIET -eq 0 ]] && echo
[[ $QUIET -eq 0 ]] && echo "── documentation references"
for R in "${REF_ROOTS[@]}"; do check_dangling_refs "$R"; done
[[ $QUIET -eq 0 ]] && echo

printf 'Summary: %d PASS, %d WARN, %d FAIL (%d machine(s) checked)\n' \
  "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "${#TARGETS[@]}"

[[ $FAIL_COUNT -eq 0 ]] || exit 1
exit 0
