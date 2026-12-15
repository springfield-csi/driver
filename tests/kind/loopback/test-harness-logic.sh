#!/usr/bin/env bash
# Logic-level tests for harness.sh, runnable without docker or kind.
#
# A `docker` stub simulates kind node containers (filesystem, loop devices,
# LVM objects as flat-file state) so the full setup/teardown lifecycle and
# its edge cases can be exercised anywhere, including CI. The harness and
# its template are copied into a sandbox directory, so the test never
# touches generated/ artifacts in the source tree.
#
# Usage: ./test-harness-logic.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d /tmp/springfield-harness-test.XXXXXX)"
STUB_BIN="$T/bin"
STATE="$T/state"
HARNESS_HOME="$T/harness"
mkdir -p "$STUB_BIN" "$STATE" "$HARNESS_HOME"

trap 'rm -rf "$T"' EXIT

# Run the harness from a sandbox copy so generated/ stays out of the repo.
cp "$SCRIPT_DIR/harness.sh" "$SCRIPT_DIR/storage-class.template.yaml" "$HARNESS_HOME/"
chmod +x "$HARNESS_HOME/harness.sh"
HARNESS="$HARNESS_HOME/harness.sh"
GENERATED_SC="$HARNESS_HOME/generated/storage-class-lvm.yaml"

NODES="$STATE/nodes.txt"
printf '%s\n' springfield-cluster-control-plane springfield-cluster-worker > "$NODES"

# ---------------------------------------------------------------------------
# docker stub
# ---------------------------------------------------------------------------
cat > "$STUB_BIN/docker" <<'STUB'
#!/usr/bin/env bash
# Simulates: docker ps --format '{{.Names}}'  and  docker exec NODE CMD...
# State lives in flat files under $HARNESS_TEST_STATE/NODE/.
#
# Failure injection (set by the test via the environment):
#   FAIL_PVCREATE_NODE  - pvcreate fails on this node
#   FAIL_VGREMOVE_NODE  - vgremove fails on this node
set -u
STATE="${HARNESS_TEST_STATE:?HARNESS_TEST_STATE not set}"
NODES_FILE="$STATE/nodes.txt"

fail() { printf '%s\n' "$*" >&2; exit 1; }

if [[ "${1:-}" == "ps" ]]; then
    # validate the invocation shape: the harness must ask for bare names
    [[ "${2:-}" == "--format" && "${3:-}" == "{{.Names}}" ]] \
        || fail "stub docker ps: unexpected arguments: $*"
    cat "$NODES_FILE"
    exit 0
fi
[[ "${1:-}" == "exec" ]] || fail "docker stub: unsupported command: $*"
node="$2"
shift 2
root="$STATE/$node/root"
mkdir -p "$root"
loops="$STATE/$node/loops"; touch "$loops"
pvs="$STATE/$node/pvs"; touch "$pvs"
vgs="$STATE/$node/vgs"; touch "$vgs"
lvs="$STATE/$node/lvs"; touch "$lvs"

realpath_in_root() { # translate an in-container path to the stub root
    printf '%s' "$root$1"
}

used_loop_numbers() { # kernel-global loop minors currently attached, one per line
    awk -F'\t' '{split($1, a, "loop"); printf "%d\n", a[2]}' "$STATE"/*/loops 2>/dev/null | sort -nu
}

cmd="$1"; shift
case "$cmd" in
    sh)
        # only used as: sh -c 'command -v lvs >/dev/null 2>&1'
        [[ "$2" == *'command -v lvs'* ]] || fail "stub sh: unexpected: $*"
        exit 0
        ;;
    mkdir)
        [[ "$1" == "-p" ]] || fail "stub mkdir: $*"
        mkdir -p "$(realpath_in_root "$2")"
        ;;
    test)  [[ -e "$(realpath_in_root "$2")" ]] ;;
    truncate)
        [[ "$1" == "-s" ]] || fail "stub truncate: $*"
        size="$2"; file="$(realpath_in_root "$3")"
        mkdir -p "$(dirname "$file")"
        printf '%s' "$size" > "${file}.size"   # record requested size
        touch "$file"
        ;;
    losetup)
        case "$1" in
            -j)
                file="$2"
                awk -F'\t' -v f="$file" '$2 == f {print $1 ": " $2}' "$loops"
                exit 0
                ;;
            -f)
                [[ "$2" == "--show" ]] || fail "stub losetup: $*"
                file="$3"
                [[ -e "$(realpath_in_root "$file")" ]] || fail "losetup: $file: no such file"
                # kernel allocator semantics: lowest free minor, globally
                # across node containers (they share one kernel)
                n=0
                while used_loop_numbers | grep -qx "$n"; do n=$((n + 1)); done
                printf '/dev/loop%d\t%s\n' "$n" "$file" >> "$loops"
                printf '/dev/loop%d\n' "$n"
                ;;
            -d)
                dev="$2"
                grep -q "^${dev}$(printf '\t')" "$loops" || fail "losetup: $dev: not attached"
                sed -i "\|^${dev}$(printf '\t')|d" "$loops"
                ;;
            *) fail "stub losetup: $*" ;;
        esac
        ;;
    pvcreate)
        [[ "$1" == "-fy" ]] || fail "stub pvcreate: $*"
        [[ "${FAIL_PVCREATE_NODE:-}" == "$node" ]] && fail "pvcreate: simulated failure"
        dev="$2"
        grep -qx "$dev" "$pvs" && exit 0
        printf '%s\n' "$dev" >> "$pvs"
        ;;
    pvs)
        # pvs --noheadings -o pv_name
        cat "$pvs"
        ;;
    vgcreate)
        # vgcreate --yes VG DEV
        [[ "$1" == "--yes" ]] || fail "stub vgcreate: $*"
        vg="$2"; dev="$3"
        grep -q "^$vg " "$vgs" && fail "vgcreate: volume group \"$vg\" already exists"
        grep -qx "$dev" "$pvs" || fail "vgcreate: physical volume \"$dev\" not initialized"
        printf '%s %s\n' "$vg" "$dev" >> "$vgs"
        ;;
    vgremove)
        [[ "$1" == "-ffy" ]] || fail "stub vgremove: $*"
        [[ "${FAIL_VGREMOVE_NODE:-}" == "$node" ]] && fail "vgremove: simulated failure"
        vg="$2"
        grep -q "^$vg " "$vgs" || fail "vgremove: volume group \"$vg\" not found"
        sed -i "/^$vg /d" "$vgs"
        sed -i "/^$vg /d" "$lvs"
        ;;
    vgs)
        # vgs --noheadings [--units g] -o FIELD [--] [VG]
        field=""; vg=""
        args=("$@")
        i=0
        while [ $i -lt ${#args[@]} ]; do
            case "${args[$i]}" in
                -o) field="${args[$((i+1))]}"; i=$((i+2)); continue ;;
                --noheadings|--units|-q) i=$((i+1)); continue ;;
                --) i=$((i+1)); continue ;;
                *) vg="${args[$i]}" ;;
            esac
            i=$((i+1))
        done
        if [[ -n "$vg" ]]; then
            lines="$(grep "^$vg " "$vgs" || true)"
            [[ -n "$lines" ]] || { printf 'Volume group "%s" not found\n' "$vg" >&2; exit 1; }
            case "$field" in
                vg_name) printf '%s\n' "$vg" ;;
                pv_name) awk '{print $2}' <<<"$lines" ;;
                vg_free) printf '7.50g\n' ;;
                *) fail "stub vgs: field $field" ;;
            esac
            exit 0
        fi
        case "$field" in
            "") exit 0 ;; # bare `vgs`: list nothing, succeed (health check)
            vg_name) awk '{print $1}' "$vgs" ;;
            pv_name) awk '{print $2}' "$vgs" ;;
            *) fail "stub vgs: field $field" ;;
        esac
        ;;
    lvcreate)
        # lvcreate --yes -T -L SIZE -n NAME VG
        [[ "$1" == "--yes" ]] || fail "stub lvcreate: $*"
        size=""; name=""; vg=""
        args=("$@")
        for ((i=0; i<${#args[@]}; i++)); do
            case "${args[$i]}" in
                -T) : ;;
                -L) size="${args[$((i+1))]}"; i=$((i+1)) ;;
                -n) name="${args[$((i+1))]}"; i=$((i+1)) ;;
                *) vg="${args[$i]}" ;;
            esac
        done
        grep -q "^$vg " "$vgs" || fail "lvcreate: volume group \"$vg\" not found"
        grep -q "^$vg $name$" "$lvs" && fail "lvcreate: logical volume \"$name\" already exists in volume group \"$vg\""
        printf '%s %s\n' "$vg" "$name" >> "$lvs"
        ;;
    lvs)
        # lvs --noheadings -o lv_name VG
        [[ "$1" == "--noheadings" && "$2" == "-o" ]] || fail "stub lvs: $*"
        field="$3"; vg="$4"
        grep "^$vg " "$lvs" | awk '{print $2}'
        ;;
    pvremove)
        [[ "$1" == "-fy" ]] || fail "stub pvremove: $*"
        dev="$2"
        grep -q " $dev\$" "$vgs" && fail "pvremove: physical volume \"$dev\" is in volume group"
        sed -i "\|^$dev\$|d" "$pvs"
        ;;
    rm)
        [[ "$1" == "-f" ]] || fail "stub rm: $*"
        rm -f "$(realpath_in_root "$2")" "$(realpath_in_root "$2").size"
        ;;
    rmdir)
        rmdir "$(realpath_in_root "$2")" 2>/dev/null || true
        ;;
    apt-get) exit 0 ;;
    *) fail "docker stub: unimplemented command: $cmd $*" ;;
esac
STUB
chmod +x "$STUB_BIN/docker"

export HARNESS_TEST_STATE="$STATE"
export PATH="$STUB_BIN:$PATH"
export CLUSTER_NAME=springfield-cluster
export BACKING_DIR=/var/lib/springfield-harness
unset FAIL_PVCREATE_NODE FAIL_VGREMOVE_NODE

CP=springfield-cluster-control-plane
WK=springfield-cluster-worker

pass=0; fail=0
check() {
    if [[ "$2" == "true" ]]; then
        pass=$((pass+1)); printf 'ok   %s\n' "$1"
    else
        fail=$((fail+1)); printf 'FAIL %s\n' "$1" >&2
    fi
}
state_has() { grep -q "$3" "$STATE/$1/$2" 2>/dev/null; }
fs_has()    { [[ -e "$STATE/$1/root$2" ]]; }

log() { printf '\n== %s ==\n' "$*" >&2; }

# ---------------------------------------------------------------------------
log "preflight: no matching cluster gives a friendly error"
if CLUSTER_NAME=nonexistent-cluster "$HARNESS" setup >"$T/out.log" 2>"$T/err.log"; then
    check "no-match setup exits nonzero" "false"
else
    check "no-match setup exits nonzero" "true"
fi
check "no-match setup prints guidance" "$(grep -q 'no running kind node containers' "$T/err.log" && echo true || echo false)"

log "setup: fresh cluster"
"$HARNESS" setup >/dev/null 2>&1
check "control-plane: backing file created" "$(fs_has "$CP" /var/lib/springfield-harness/backing.img && echo true || echo false)"
check "worker: backing file created" "$(fs_has "$WK" /var/lib/springfield-harness/backing.img && echo true || echo false)"
check "control-plane: loop attached" "$(state_has "$CP" loops '/dev/loop0' && echo true || echo false)"
check "worker: loop attached" "$(state_has "$WK" loops '/dev/loop' && echo true || echo false)"
check "control-plane: VG csi-vg-lvm created" "$(state_has "$CP" vgs '^csi-vg-lvm ' && echo true || echo false)"
check "control-plane: thin pool created" "$(state_has "$CP" lvs '^csi-vg-lvm thinpool$' && echo true || echo false)"
check "generated storage class exists" "$([[ -f "$GENERATED_SC" ]] && echo true || echo false)"
check "storage class disks populated" "$(grep -q 'disks: "/dev/loop0,/dev/loop1"' "$GENERATED_SC" && echo true || echo false)"

log "setup: idempotent re-run"
before_pv=$(cat "$STATE/$CP/pvs")
"$HARNESS" setup >/dev/null 2>&1
check "no duplicate loop attach" "$( [[ $(wc -l < "$STATE/$CP/loops") -eq 1 ]] && echo true || echo false)"
check "PV list unchanged" "$([[ "$(cat "$STATE/$CP/pvs")" == "$before_pv" ]] && echo true || echo false)"
check "no duplicate VG" "$([[ $(grep -c '^csi-vg-lvm ' "$STATE/$CP/vgs") -eq 1 ]] && echo true || echo false)"
check "no duplicate thin pool" "$([[ $(grep -c '^csi-vg-lvm thinpool$' "$STATE/$CP/lvs") -eq 1 ]] && echo true || echo false)"

log "status"
"$HARNESS" status >/dev/null 2>&1
check "status runs cleanly" "$("$HARNESS" status >/dev/null 2>&1 && echo true || echo false)"

log "teardown"
"$HARNESS" teardown >/dev/null 2>&1 && rc=0 || rc=$?
check "teardown exits zero" "$([[ $rc -eq 0 ]] && echo true || echo false)"
check "teardown re-run is clean" "$("$HARNESS" teardown >/dev/null 2>&1 && echo true || echo false)"
check "control-plane: VG removed" "$( ! state_has "$CP" vgs 'csi-vg-lvm' && echo true || echo false)"
check "control-plane: PV removed" "$( ! state_has "$CP" pvs '/dev/loop' && echo true || echo false)"
check "control-plane: loop detached" "$( ! state_has "$CP" loops '/dev/loop' && echo true || echo false)"
check "control-plane: backing file removed" "$( ! fs_has "$CP" /var/lib/springfield-harness/backing.img && echo true || echo false)"
check "generated storage class removed" "$([[ ! -f "$GENERATED_SC" ]] && echo true || echo false)"

log "setup: recovery from partial teardown (file exists, no loop)"
mkdir -p "$STATE/$WK/root/var/lib/springfield-harness"
touch "$STATE/$WK/root/var/lib/springfield-harness/backing.img"
"$HARNESS" setup >/dev/null 2>&1
check "worker: reuses existing file (no truncate)" "$( ! fs_has "$WK" /var/lib/springfield-harness/backing.img.size && echo true || echo false)"
check "worker: loop re-attached" "$(state_has "$WK" loops '/dev/loop' && echo true || echo false)"
check "worker: VG recreated" "$(state_has "$WK" vgs '^csi-vg-lvm ' && echo true || echo false)"
# kernel-like lowest-free allocation: after full teardown, loop numbers restart
check "loop numbers reused after free (kernel-like)" "$(state_has "$CP" loops '/dev/loop0' && echo true || echo false)"
"$HARNESS" teardown >/dev/null 2>&1

log "setup failure aborts loudly instead of silently skipping the node"
FAIL_PVCREATE_NODE="$WK" "$HARNESS" setup >"$T/sfail.log" 2>&1 && rc=0 || rc=$?
check "failed setup exits nonzero" "$([[ $rc -ne 0 ]] && echo true || echo false)"
check "failed setup names the node" "$(grep -q "setup failed on node $WK" "$T/sfail.log" && echo true || echo false)"
check "failed setup did not create worker VG" "$( ! state_has "$WK" vgs '^csi-vg-lvm ' && echo true || echo false)"
check "failed setup left control-plane configured" "$(state_has "$CP" vgs '^csi-vg-lvm ' && echo true || echo false)"
unset FAIL_PVCREATE_NODE
"$HARNESS" teardown >/dev/null 2>&1

log "NODES override"
NODES="$WK" "$HARNESS" setup >/dev/null 2>&1
check "NODES override: only worker touched" "$( ! state_has "$CP" loops '/dev/loop' && echo true || echo false)"
check "NODES override: worker configured" "$(state_has "$WK" vgs '^csi-vg-lvm ' && echo true || echo false)"
NODES="$WK" "$HARNESS" teardown >/dev/null 2>&1

log "safety: VG entirely on a foreign device is left alone"
"$HARNESS" setup >/dev/null 2>&1
sed -i 's|^csi-vg-lvm .*|csi-vg-lvm /dev/sdz|' "$STATE/$WK/vgs"
"$HARNESS" setup >"$T/setup2.log" 2>&1
check "foreign VG: setup still succeeds" "true"
check "foreign VG: setup warns" "$(grep -q 'non-harness devices' "$T/setup2.log" && echo true || echo false)"
"$HARNESS" teardown >"$T/teardown2.log" 2>&1 && rc=0 || rc=$?
check "foreign VG: teardown exits nonzero" "$([[ $rc -ne 0 ]] && echo true || echo false)"
check "foreign VG: not removed by teardown" "$(state_has "$WK" vgs '^csi-vg-lvm /dev/sdz$' && echo true || echo false)"
check "foreign VG: teardown warns" "$(grep -q 'has non-harness PVs' "$T/teardown2.log" && echo true || echo false)"
check "foreign VG: teardown did not remove worker loop" "$(state_has "$WK" loops '/dev/loop' && echo true || echo false)"
check "foreign VG: teardown did not remove worker backing file" "$(fs_has "$WK" /var/lib/springfield-harness/backing.img && echo true || echo false)"
# manual recovery, as the warning suggests
sed -i '/^csi-vg-lvm /d' "$STATE/$WK/vgs"
rm -f "$STATE/$WK/root/var/lib/springfield-harness/backing.img"
"$HARNESS" teardown >/dev/null 2>&1

log "safety: VG extended onto a foreign device is left completely alone"
"$HARNESS" setup >/dev/null 2>&1
# simulate: vgextend csi-vg-lvm /dev/sdz inside the worker node container
printf 'csi-vg-lvm /dev/sdz\n' >> "$STATE/$WK/vgs"
printf '/dev/sdz\n' >> "$STATE/$WK/pvs"
"$HARNESS" teardown >"$T/teardown3.log" 2>&1 && rc=0 || rc=$?
check "extended VG: teardown exits nonzero" "$([[ $rc -ne 0 ]] && echo true || echo false)"
check "extended VG: VG not removed" "$(state_has "$WK" vgs '^csi-vg-lvm ' && echo true || echo false)"
check "extended VG: harness loop not detached" "$(state_has "$WK" loops '/dev/loop' && echo true || echo false)"
check "extended VG: backing file intact" "$(fs_has "$WK" /var/lib/springfield-harness/backing.img && echo true || echo false)"
# manual recovery
sed -i '/^csi-vg-lvm /d' "$STATE/$WK/vgs"
sed -i '\|^/dev/sdz$|d' "$STATE/$WK/pvs"
"$HARNESS" teardown >/dev/null 2>&1

log "teardown failure does not wedge the node"
"$HARNESS" setup >/dev/null 2>&1
FAIL_VGREMOVE_NODE="$WK" "$HARNESS" teardown >"$T/tfail.log" 2>&1 && rc=0 || rc=$?
check "failed teardown exits nonzero" "$([[ $rc -ne 0 ]] && echo true || echo false)"
check "failed teardown keeps worker loop attached" "$(state_has "$WK" loops '/dev/loop' && echo true || echo false)"
check "failed teardown keeps worker backing file" "$(fs_has "$WK" /var/lib/springfield-harness/backing.img && echo true || echo false)"
check "failed teardown warns about worker" "$(grep -q "teardown failed on node $WK" "$T/tfail.log" && echo true || echo false)"
unset FAIL_VGREMOVE_NODE
# recovery: teardown succeeds now that the failure is gone
"$HARNESS" teardown >/dev/null 2>&1
check "node recovers cleanly after transient failure" "$( ! state_has "$WK" vgs 'csi-vg-lvm' && ! state_has "$WK" loops '/dev/loop' && echo true || echo false)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
