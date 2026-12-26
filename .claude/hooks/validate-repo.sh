#!/usr/bin/env bash
# Stop hook (no matcher — Stop fires on every turn end).
#
# Runs tools/validate.sh --quiet and surfaces any FAIL to the operator.
#
# Deliberately NON-BLOCKING: it exits 0 and reports through the `systemMessage`
# JSON field. Exit 2 on a Stop hook prevents Claude from stopping and continues the
# conversation, and a validation FAIL is frequently something only the operator can
# resolve (a machine that is genuinely down, a decision about which side of a drift
# is correct). Blocking on that would loop the session instead of fixing anything.
# Surfacing is the requirement; blocking is not.
#
# Scoped, so that the cost of ending a turn does not grow with the fleet: only machines
# whose records changed since the last clean run are validated, and nothing at all when
# none did. A change to the tools or to the shape of the tree validates everything.
#
# Contract:
#   stdin  : JSON (Stop event; not needed here, but must be drained)
#   stdout : JSON {"systemMessage": "..."} shown to the operator
#   exit 0 : Claude stops normally
set -uo pipefail

cat >/dev/null 2>&1 || true   # drain stdin

ROOT="${CLAUDE_PROJECT_DIR:-$PWD}"
VALIDATE="${ROOT}/tools/validate.sh"

# Nothing to do if the tool is not present (fresh clone, or running outside the repo).
[ -f "$VALIDATE" ] || exit 0

cd "$ROOT" || exit 0
STAMP=""; NEW=""; ARGS=(--quiet)
# The set of machines. If it changed, references anywhere may dangle: validate everything.
SET="$(find machines \( -name .git -o -name TOOLS -o -name archive \) -prune -o \
  \( -name STATE.md -o -name vault \) -print 2>/dev/null | sort | cksum)"
if GIT_DIR="$(git rev-parse --absolute-git-dir 2>/dev/null)"; then
  STAMP="$GIT_DIR/tuneladora-validated"
  # Stamped before looking, so an edit made during the run counts as new next time. Per
  # process, so that parallel sessions cannot promote each other's stamp.
  NEW="$STAMP.$$"
  trap 'rm -f "$NEW"' EXIT
  printf '%s\n' "$SET" > "$NEW"
fi

if [ -n "$STAMP" ] && [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$SET" ]; then
  CHANGED="$(find machines tools -newer "$STAMP" -not -path '*/.git*' -not -path '*/.obsidian*' \
    \( -name '*.md' -o -path 'tools/*' \) -type f -print 2>/dev/null)"
  # A deleted note leaves only its directory's new timestamp behind.
  CHANGED="$CHANGED
$(find machines -newer "$STAMP" -not -path '*/.git*' -type d \( -name vault -o -exec test -f '{}/STATE.md' \; \) -print 2>/dev/null)"
  CHANGED="$(printf '%s\n' "$CHANGED" | grep . || true)"
  [ -n "$CHANGED" ] || { mv -f "$NEW" "$STAMP"; exit 0; }
  # Nearest machine folder of each changed path; "?" when it belongs to none.
  NAMES="$(printf '%s\n' "$CHANGED" | while IFS= read -r c; do
      while :; do
        case "$c" in machines|tools|.|/) echo '?'; break ;; esac
        if [ -d "$c" ] && { [ -f "$c/STATE.md" ] || [ -d "$c/vault" ]; }; then basename "$c"; break; fi
        c="$(dirname "$c")"
      done
    done | sort -u)"
  if ! printf '%s\n' "$NAMES" | grep -qxF '?'; then
    while IFS= read -r name; do ARGS+=(--machine "$name"); done <<< "$NAMES"
  fi
fi

RC=0
OUTPUT="$(bash "$VALIDATE" "${ARGS[@]}" 2>&1)" || RC=$?
[ "$RC" -ne 0 ] || [ -z "$STAMP" ] || mv -f "$NEW" "$STAMP"

# Anchored: the summary line also says "0 FAIL".
FAILS="$(printf '%s\n' "$OUTPUT" | grep -E '^(FAIL|Error)' || true)"
# A validator that died without a verdict is not a clean result.
[ -n "$FAILS" ] || [ "$RC" -eq 0 ] || FAILS="validate.sh exited $RC without a verdict: $(printf '%s\n' "$OUTPUT" | tail -3)"
[ -n "$FAILS" ] || exit 0

COUNT="$(printf '%s\n' "$FAILS" | grep -c . || true)"

MESSAGE="tools/validate.sh reports ${COUNT} FAIL(s) in the machine records:

${FAILS}

Run /audit for the full picture and the proposed corrections."

if command -v jq >/dev/null 2>&1; then
  jq -n --arg m "$MESSAGE" '{systemMessage: $m}'
else
  printf '%s\n' "$MESSAGE" >&2
fi

exit 0
