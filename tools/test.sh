#!/usr/bin/env bash
#
# test.sh — regression tests for the tools in this directory and the Stop hook.
#
# Builds a throwaway fleet (two hypervisors reusing the same guest ID, a Docker host
# nested in an LXC, a cloud VM, a Windows guest) in a temp directory with a stub `ssh`
# first in PATH. Never touches machines/ nor the network.
#
# Usage: tools/test.sh        Exit: 0 all passed, 1 otherwise.

set -uo pipefail
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/tuneladora-test.XXXXXX")"
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/repo/machines" "$T/bin" "$T/probe"
cp -r "$SRC/tools" "$SRC/SPEC.md" "$T/repo/"
mkdir -p "$T/repo/.claude" && cp -r "$SRC/.claude/hooks" "$T/repo/.claude/"
cd "$T/repo" || exit 1
git init -q .

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || sed 's/^/        /' <<< "$2" | head -15; }
has()  { if grep -qE -- "$3" <<< "$2"; then ok; else bad "$1 (expected /$3/)" "$2"; fi; }
hasnt(){ if grep -qE -- "$3" <<< "$2"; then bad "$1 (did not expect /$3/)" "$2"; else ok; fi; }
rc()   { if [[ "$2" == "$3" ]]; then ok; else bad "$1 (exit $2, expected $3)"; fi; }
setk() { # <machine> <key> <value>
  local f; f="$(tools/fleet.sh path "$1")/STATE.md"; sed -i "s|^$2:.*|$2: $3|" "$f"; }

# The stub answers `ssh <opts> <alias> <cmd>` from $T/probe/<alias>; no file = down.
cat > "$T/bin/ssh" <<STUB
#!/usr/bin/env bash
while [[ "\${1:-}" == -* ]]; do case "\$1" in -o) shift 2 ;; *) shift ;; esac; done
a="\$1"; shift
[[ -f "$T/probe/\$a" ]] || exit 255
case "\$*" in
  "sh -s"*) if grep -q NOSHELL "$T/probe/\$a"; then exit 1; fi; cat "$T/probe/\$a"; grep -q CUTOFF "$T/probe/\$a" || echo PROBE_END ;;
  "echo TUNELADORA_UP") echo TUNELADORA_UP ;;
  *TUNELADORA_SH*) grep -q NOSHELL "$T/probe/\$a" || echo TUNELADORA_SH ;;
  *) echo "\$a ran: \$*"; [[ "\$*" != *boom* ]] ;;
esac
STUB
chmod +x "$T/bin/ssh"; export PATH="$T/bin:$PATH"
probe() { local a="$1"; shift; printf '%b\n' "$@" > "$T/probe/$a"; }

# --- new_machine.sh ----------------------------------------------------------
N=tools/new_machine.sh
for a in "hv1" "hv2" "web1 --type lxc --parent hv1" "web2 --type lxc --parent hv2" \
         "dock --type lxc --parent hv1 --hosts-children" "app --type docker --parent dock" \
         "vps --type vm" "win --type vm --parent hv2"; do
  # shellcheck disable=SC2086  # word splitting is the point
  out="$($N $a 2>&1)"; rc "new_machine $a" $? 0
done
[[ -d machines/hv1/CTs/LXC/dock/CTs/Docker/app ]] && ok || bad "nested parent resolves to its real folder"
[[ -d machines/vps ]] && ok || bad "a vm without --parent is a root node"
$N web1 --type lxc --parent hv2 >/dev/null 2>&1; rc "duplicate name refused" $? 1
$N x --type lxc >/dev/null 2>&1;                 rc "lxc needs a parent" $? 1
$N x --type lxc --parent nope >/dev/null 2>&1;   rc "unknown parent refused" $? 1
$N x --parent hv1 >/dev/null 2>&1;               rc "bare-metal takes no parent" $? 1
out="$(tools/validate.sh)"; rc "fresh scaffold validates" $? 0
hasnt "fresh scaffold has no FAIL" "$out" '^FAIL'
grep -q 'Verification' machines/hv1/vault/03_TASK_LOG.md && ok || bad "scaffolded log entry has all fields"

# --- fill in the fleet -------------------------------------------------------
for m in hv1 hv2 web1 web2 dock app vps win; do setk $m status running; setk $m ip_assignment dhcp; done
setk web1 container_id 100; setk web2 container_id 100; setk dock container_id 101
setk win container_id 102;  setk app container_id app-ct
setk hv1 ip 10.0.0.1; setk hv2 ip 10.0.1.1; setk web1 ip 10.0.0.10; setk web2 ip 10.0.1.10
setk dock ip 10.0.0.11; setk vps ip 203.0.113.5
for m in hv1 hv2 web1 web2 dock vps win; do setk $m os '"Debian 13 (trixie)"'; done
setk hv1 os '"Hyper OS 9.2 (Debian GNU/Linux 13 trixie)"   # trailing comment'
sed -i 's/^last_reconciled:/site: bcn\ntags: [prod, web]\nlast_reconciled:/' machines/hv1/CTs/LXC/web1/STATE.md
sed -i 's/^depends_on: \[\]/depends_on:\n  - machine: web1\n    role: api\n    detail: "x"/' machines/vps/STATE.md
inv() { f="$1/vault/08_CONTAINERS.md"; shift; for r in "$@"; do sed -i "s#^| \*(none yet).*#$r\n&#" "$f"; done; sed -i '/(none yet)/d' "$f"; }
inv machines/hv1 "| web1 | lxc | 100 | 10.0.0.10 | proxyjump | running (seen 2026-01-01) | machines/hv1/CTs/LXC/web1 |" \
                 "| dock | lxc | 101 | — | proxyjump | running | machines/hv1/CTs/LXC/dock |"
inv machines/hv2 "| web2 | lxc | 100 | — | proxyjump | running | machines/hv2/CTs/LXC/web2 |" \
                 "| win | vm | 102 | — | direct | running | machines/hv2/VMs/win |"
inv machines/hv1/CTs/LXC/dock "| app | docker | app-ct | — | docker-exec | running | machines/hv1/CTs/LXC/dock/CTs/Docker/app |" \
                              "| sidecar | docker | — | — | — | Running (healthy) | — |"
sed -i 's/^| \*(TBD)\*.*/| Web | 80 | `nginx`, `php` | running |\n| Old | — | `legacy` | disabled 2026-01-01 |\n| App | 1 | compose | healthy |/' machines/hv1/CTs/LXC/web1/STATE.md
os='OS\tDebian GNU/Linux 13 (trixie)'
probe hv1  'HOSTNAME\thv1.example.com' "$os" 'IP\t172.17.0.1/16' 'IP\t10.0.0.1/24' 'DISK\t40\t9G\t/' \
           'GUEST\tlxc\t100\trunning\tweb1' 'GUEST\tlxc\t101\trunning\tdock' 'GUESTS_OK\tlxc'
probe hv2  'HOSTNAME\thv2' "$os" 'IP\t10.0.1.1/24' 'GUEST\tlxc\t100\trunning\tweb2' 'GUESTS_OK\tlxc' \
           'GUEST\tvm\t102\trunning\twin' 'GUESTS_OK\tvm'
probe web1 'HOSTNAME\tweb1' "$os" 'IP\t10.0.0.10/24' 'SVC\tnginx\tactive' 'SVC\tphp\tactive' 'SVC\tlegacy\tinactive'
probe web2 'HOSTNAME\tweb2' "$os" 'IP\t10.0.1.10/24'
probe dock 'HOSTNAME\tdock' "$os" 'IP\t10.0.0.11/24' 'DOCKER_OK\tyes' 'DOCKER\tapp-ct' 'DOCKER\tsidecar'
probe vps  'HOSTNAME\tvps' "$os" 'IP\t203.0.113.5/24'
probe win  NOSHELL

# --- Sections ----------------------------------------------------------------
# Independent of each other, so they run in parallel, each on its own copy.
R=tools/reconcile.sh; F=tools/fleet.sh
section() { # <function>: run it in a private copy of the fleet and its stub hosts
  local d="$T/$1"
  mkdir -p "$d"; cp -r "$T/repo" "$T/probe" "$T/bin" "$d/"
  sed -i "s#$T/probe#$d/probe#g" "$d/bin/ssh"
  ( T="$d"; PATH="$d/bin:$PATH"; PASS=0; FAIL=0; cd "$d/repo" && "$1"; echo "$PASS $FAIL" > "$d/count" ) > "$d/out" 2>&1 &
}
again() { rm -rf "$T/probe"; cp -r "$T/probe.ok" "$T/probe"; }

t_reconcile_guests() {
out="$($R)"; rc "consistent fleet has no drift" $? 0
hasnt "no DRIFT on a consistent fleet" "$out" '^DRIFT'
has "a host without a POSIX shell is reachable, not down" "$out" 'win probe: reachable'

cp -r "$T/probe" "$T/probe.ok"
sed -i 's/100\trunning\tweb2/100\tstopped\tweb2/' "$T/probe/hv2"
out="$($R)"; has "same guest ID on two hosts: right one drifts" "$out" "DRIFT web2 status: documented='running' actual='stopped'"
hasnt "same guest ID on two hosts: other one does not" "$out" 'DRIFT web1'
out="$($R --machine web2)"; has "a guest alone is judged from its parent" "$out" 'DRIFT web2 status'
hasnt "probing a parent adds none of its findings" "$out" ' hv2 '
again; sed -i '/^GUEST/d' "$T/probe/hv1"; sed -i '/^GUESTS_OK/d' "$T/probe/hv1"
hasnt "failed guest listing orphans nobody" "$($R)" 'orphan'
again; printf 'LIST_FAILED\tpct list\n' >> "$T/probe/hv1"; has "failed listing is reported" "$($R)" 'WARN +hv1 guest list'
again; rm "$T/probe/dock"
has "docker machine is not clean when its parent is down" "$($R --machine app)" 'WARN +app live state: not checked'
again; echo CUTOFF >> "$T/probe/web1"; has "a probe cut short is not clean" "$($R)" 'WARN +web1 probe: reachable, but'
again; sed -i '/\tweb1$/d' "$T/probe/hv1"; printf 'GUEST\tlxc\t150\trunning\tweb1\n' >> "$T/probe/hv2"
has "migrated guest is recognised" "$($R)" "DRIFT web1 parent: documented='hv1' actual='hv2'"
}

t_reconcile_services() {
cp -r "$T/probe" "$T/probe.ok"
printf 'SVC\tnginx\tnot-found\nSVC\tphp\tinactive\nSVC\tlegacy\tactive\n' > "$T/s"; sed -i '/^SVC/d' "$T/probe/web1"; cat "$T/s" >> "$T/probe/web1"
out="$($R)"; has "a unit gone from the host drifts" "$out" 'DRIFT web1 service:nginx'
has "every unit in a cell is checked" "$out" 'DRIFT web1 service:php'
has "a unit documented as disabled but active drifts" "$out" "service:legacy: documented='inactive' actual='active'"
again; sed -i 's/DOCKER\tapp-ct/DOCKER\tstray/; /sidecar/d' "$T/probe/dock"
out="$($R)"; has "docker machine matched by container_id" "$out" "DRIFT app status: documented='running' actual='stopped'"
has "inventory container missing" "$out" 'container:sidecar'; has "undocumented container" "$out" 'undocumented containers: stray'
again; sed -i 's/linux 13/Linux 12/I; s/DISK\t40/DISK\t91/' "$T/probe/hv1"
out="$($R)"; has "os major change drifts" "$out" 'DRIFT hv1 os'; has "disk alert names the mount" "$out" 'ALERT +hv1 disk: 91% used'
}

t_reconcile_write() {
cp -r "$T/probe" "$T/probe.ok"
rm "$T/probe/vps"; setk vps status stopped
$R --write >/dev/null
has "--write stamps a probed machine" "$(cat machines/hv1/STATE.md)" "last_reconciled: $(date +%F)"
has "--write never stamps an unreachable machine" "$(cat machines/vps/STATE.md)" 'last_reconciled: null'
has "--write never stamps on the parent's word" "$(cat machines/hv2/VMs/win/STATE.md)" 'last_reconciled: null'
again; setk vps status running
echo x > machines/vps/TOOLS/helper.py; has "unmapped tool" "$($R)" 'UNMAPPED vps TOOLS/helper.py'
echo 'helper.py -' > machines/vps/TOOLS/DEPLOY.map; hasnt "DEPLOY.map '-' silences it" "$($R)" 'helper.py'
if ($R --json || true) | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then ok; else bad "--json is valid JSON"; fi

}

t_fleet() {
l() { $F list "$@" --format names 2>/dev/null | paste -sd' '; }
[[ "$(l --tag prod --site bcn)" == web1 ]] && ok || bad "tag + site selector" "$(l --tag prod --site bcn)"
[[ "$(l --under hv1)" == "dock app web1" ]] && ok || bad "--under is recursive" "$(l --under hv1)"
[[ "$(l --type lxc --parent hv2)" == web2 ]] && ok || bad "type + parent selector"
setk hv1 last_reconciled "$(date +%F)"
[[ "$(l --stale 1)" == *vps* && "$(l --stale 1)" != *hv1* ]] && ok || bad "--stale includes never-reconciled only" "$(l --stale 1)"
[[ "$(l --machine web1 --machine 'web2, vps')" == "web1 web2 vps" ]] && ok || bad "--machine repeats and trims" "$(l --machine web1 --machine 'web2, vps')"
$F list --parent typo >/dev/null 2>&1; rc "typo in a selector is an error" $? 1
out="$($F impact hv1)"; has "impact: hosted" "$out" 'web1 +hosted on hv1'; has "impact: nested" "$out" 'app +hosted on dock'
has "impact: dependents of a guest" "$out" 'vps +needs web1 \(api\)'; hasnt "impact: unrelated" "$out" 'web2'
has "brief includes the parent digest" "$($F brief web1)" '===== parent: hv1'
$F run -- true >/dev/null 2>&1; rc "run refuses an implicit whole fleet" $? 2
out="$($F run --machine web1,vps -- boom 2>&1)"; rc "run reports failure" $? 1; has "run names the failures" "$out" '0 ok, 2 failed \(web1 vps\)'
has "docker machine runs through its parent" "$($F run --machine app -- id)" 'dock ran: sudo -n docker exec app-ct sh -c id'

setk vps ssh_alias admin@vps
has "run refuses an alias carrying a user" "$($F run --machine vps -- id)" 'vps  SKIPPED'
has "validate refuses it too" "$(tools/validate.sh --quiet --machine vps)" 'not a plain Host alias'
}

t_log() {
entry() { printf '## 2026-0%s-01 — %s\n**Requested by:** user\n**Status:** success\n**Summary:** s\n**Commands run:**\n- `x`\n**Verification:** %s\n**Rollback:** n/a\n**Notes:** none\n' "$1" "$2" "${3:-ok}"; }
L=tools/log_entry.sh; LOG=machines/hv1/vault/03_TASK_LOG.md
for i in 1 2 3 4 5 6 7; do entry $i "task $i" | $L --machine hv1 >/dev/null || bad "log entry $i"; done
[[ "$(grep -c '^## ' $LOG)" == 5 ]] && ok || bad "log is rotated to 5"
[[ "$(cat $LOG machines/hv1/vault/archive/*.md | grep -c '^## ')" == 8 ]] && ok || bad "no entry lost"
has "newest entry on top" "$(grep -m1 '^## ' $LOG)" 'task 7'
before="$(cat $LOG)"
entry 8 bad | grep -v Verification | $L --machine hv1 >/dev/null 2>&1; rc "missing field rejected" $? 1
entry 8 bad 'password = hunter2hunter2' | $L --machine hv1 >/dev/null 2>&1; rc "secret rejected" $? 1
entry 7 'task 7' | $L --machine hv1 >/dev/null 2>&1; rc "duplicate heading rejected" $? 1
[[ "$before" == "$(cat $LOG)" ]] && ok || bad "a rejected entry writes nothing"
for i in 1 2 3 4; do entry 8 "parallel $i" | $L --machine hv2 >/dev/null & done; wait
[[ "$(cat machines/hv2/vault/03_TASK_LOG.md machines/hv2/vault/archive/*.md 2>/dev/null | grep -c 'parallel [1-4]')" == 4 ]] && ok || bad "parallel writers lose nothing"

( for _ in $(seq 25); do tools/rotate_tasklog.sh --machine web1 >/dev/null; done ) &
for i in $(seq 8); do entry 9 "race $i" | $L --machine web1 >/dev/null; done; wait
[[ "$(cat machines/hv1/CTs/LXC/web1/vault/03_TASK_LOG.md machines/hv1/CTs/LXC/web1/vault/archive/*.md | grep -c '^## .*race')" == 8 ]] && ok || bad "rotation running alongside loses no entry"
}

t_validate() {
out="$(tools/validate.sh --quiet)"; rc "populated fleet validates" $? 0
hook() { echo '{}' | CLAUDE_PROJECT_DIR="$PWD" bash .claude/hooks/validate-repo.sh; }
[[ -z "$(hook)" ]] && ok || bad "hook is silent when clean"
sleep 0.05; setk web2 type nonsense
has "hook reports a new FAIL" "$(hook)" "invalid type"; has "hook keeps reporting it" "$(hook)" "invalid type"
setk web2 type lxc; [[ -z "$(hook)" ]] && ok || bad "hook is silent once fixed"
sleep 0.05; echo 'password = hunter2hunter2' > machines/00_FLEET.md; touch machines/vps/STATE.md
has "hook sees a file outside any machine" "$(hook)" '00_FLEET.md'; rm machines/00_FLEET.md; hook >/dev/null
sleep 0.05; mkdir "$T/gone"; mv machines/hv1/CTs/LXC/web1/STATE.md machines/hv1/CTs/LXC/web1/vault "$T/gone/"
has "hook sees references to a removed machine" "$(hook)" "unknown machine 'web1'"; mv "$T"/gone/* machines/hv1/CTs/LXC/web1/; hook >/dev/null
cp tools/lib.sh "$T/lib"; echo 'if (' >> tools/lib.sh; has "hook reports a crashed validator" "$(hook)" 'without a verdict'; cp "$T/lib" tools/lib.sh
sleep 0.05; mv machines/hv1/CTs/LXC/web1/STATE.md "$T/s1"; has "hook sees a deleted STATE.md" "$(hook)" 'web1/STATE.md'; mv "$T/s1" machines/hv1/CTs/LXC/web1/STATE.md
setk web1 site 'Bad Site'; has "malformed site" "$(tools/validate.sh --quiet)" "site 'Bad Site'"
setk web1 site bcn; setk vps type lxc; has "type must match the tree" "$(tools/validate.sh --quiet)" "type 'lxc' contradicts"
setk vps type vm; tools/fleet_index.sh --quiet && ok || bad "fleet index renders"

}

SECTIONS=(t_reconcile_guests t_reconcile_services t_reconcile_write t_fleet t_log t_validate)
for f in "${SECTIONS[@]}"; do section "$f"; done
wait
for f in "${SECTIONS[@]}"; do
  cat "$T/$f/out"
  read -r p q < "$T/$f/count" || { p=0; q=1; echo "FAIL  section $f died"; }
  PASS=$((PASS + p)); FAIL=$((FAIL + q))
done

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
