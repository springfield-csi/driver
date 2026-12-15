#!/usr/bin/env bash
# Loopback-backed LVM test harness for the Springfield CSI driver.
#
# Creates a sparse-file-backed loop device, an LVM physical volume, volume
# group, and thin pool INSIDE each kind node container. The driver's
# nsenter-based executor resolves binaries and device paths in the node
# container's mount namespace, so all LVM state must live there. This gives
# the driver real, disposable LVM to work with without touching any real
# device on the developer's machine.
#
# Usage:
#   ./harness.sh setup     # create loop + PV + VG + thin pool on every node
#   ./harness.sh teardown  # remove everything (idempotent, safe to re-run)
#   ./harness.sh status    # show per-node harness state
#
# The setup also writes generated/storage-class-lvm.yaml with the loop
# devices filled in, ready for `kubectl apply`.
#
# Environment overrides:
#   CLUSTER_NAME    kind cluster name                  (default: springfield-cluster)
#   VG_NAME         volume group to create             (default: csi-vg-lvm)
#                   MUST match the lvmVolumeGroup constant in pkg/controller/controller.go
#   THINPOOL_NAME   thin pool LV name                  (default: thinpool)
#   LOOP_SIZE       apparent size of the sparse file   (default: 32G)
#   THINPOOL_SIZE   thin pool size; the remainder of   (default: 24G)
#                   the VG stays free for thick LVs (the driver's
#                   current lvcreate -L path)
#   BACKING_DIR     dir inside each node container     (default: /var/lib/springfield-harness)
#   NODES           explicit comma-separated node container names
#                   (default: all kind nodes of CLUSTER_NAME)

set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-springfield-cluster}"
VG_NAME="${VG_NAME:-csi-vg-lvm}"
THINPOOL_NAME="${THINPOOL_NAME:-thinpool}"
LOOP_SIZE="${LOOP_SIZE:-32G}"
THINPOOL_SIZE="${THINPOOL_SIZE:-24G}"
BACKING_DIR="${BACKING_DIR:-/var/lib/springfield-harness}"
BACKING_FILE="${BACKING_FILE:-$BACKING_DIR/backing.img}"
NODES="${NODES:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/storage-class.template.yaml"
GENERATED_DIR="$SCRIPT_DIR/generated"
GENERATED_SC="$GENERATED_DIR/storage-class-lvm.yaml"

# Progress and diagnostics go to stderr: setup_node returns the loop device
# on stdout, and log lines must not pollute the captured value.
log()  { printf '[harness] %s\n' "$*" >&2; }
warn() { printf '[harness] WARNING: %s\n' "$*" >&2; }
die()  { printf '[harness] ERROR: %s\n' "$*" >&2; exit 1; }

# Run a command inside a kind node container.
node_exec() {
    local node="$1"; shift
    docker exec "$node" "$@"
}

# All loop devices attached to our backing file in a node (one per line).
loops_for_node() {
    local node="$1"
    # losetup exits 1 when nothing is attached; treat that as empty.
    node_exec "$node" losetup -j "$BACKING_FILE" 2>/dev/null | cut -d: -f1 || true
}

vg_exists_on() {
    local node="$1"
    node_exec "$node" vgs --noheadings -o vg_name 2>/dev/null | awk '{print $1}' | grep -qx "$VG_NAME"
}

# PVs backing our VG in a node (one per line). Empty if the VG is absent.
pvs_of_vg_on() {
    local node="$1"
    node_exec "$node" vgs --noheadings -o pv_name "$VG_NAME" 2>/dev/null | awk '{print $1}' || true
}

# True only if the VG exists AND every one of its PVs is a loop device
# attached to the harness backing file. A VG that was vgextend-ed onto
# foreign devices is NOT ours and must never be removed by the harness.
vg_is_entirely_ours() {
    local node="$1"
    local pvs pv
    pvs="$(pvs_of_vg_on "$node")"
    [[ -n "$pvs" ]] || return 1
    local loops
    loops="$(loops_for_node "$node")"
    [[ -n "$loops" ]] || return 1
    while IFS= read -r pv; do
        [[ -n "$pv" ]] || continue
        echo "$loops" | grep -qx "$pv" || return 1
    done <<< "$pvs"
    return 0
}

ensure_lvm_installed_on() {
    local node="$1"
    if node_exec "$node" sh -c 'command -v lvs >/dev/null 2>&1'; then
        return 0
    fi
    log "$node: installing lvm2 and thin-provisioning-tools"
    node_exec "$node" apt-get update -qq
    node_exec "$node" apt-get install -y -qq lvm2 thin-provisioning-tools
}

discover_nodes() {
    # Never fail: an empty result is handled by the caller's [[ -n ]] check.
    # (pipefail+errexit would otherwise abort before the friendly die.)
    if [[ -n "$NODES" ]]; then
        echo "$NODES" | tr ',' '\n' | sed 's/[[:space:]]//g' | grep -v '^$' || true
        return
    fi
    docker ps --format '{{.Names}}' \
        | grep -E "^${CLUSTER_NAME}-(control-plane|worker)" \
        | sort || true
}

preflight() {
    command -v docker >/dev/null 2>&1 || die "docker not found in PATH; the harness drives kind nodes via 'docker exec'"
    local nodes
    nodes="$(discover_nodes)"
    [[ -n "$nodes" ]] || die "no running kind node containers for cluster '$CLUSTER_NAME' (start it with scripts/build_cluster.sh, or set CLUSTER_NAME/NODES)"
    echo "$nodes"
}

# Detach every loop device attached to our backing file.
detach_loops_on() {
    local node="$1" loop failed=0
    while IFS= read -r loop; do
        [[ -n "$loop" ]] || continue
        log "$node: detaching $loop"
        node_exec "$node" losetup -d "$loop" || failed=1
    done < <(loops_for_node "$node")
    # errexit is suspended while this function runs (it is invoked in a
    # conditional context), so track failures explicitly.
    return "$failed"
}

setup_node() {
    local node="$1"
    local loop

    ensure_lvm_installed_on "$node"

    if vg_exists_on "$node"; then
        # Idempotent re-run. Make sure the VG is entirely ours; warn loudly
        # if any PV is not a harness loop device.
        if ! vg_is_entirely_ours "$node"; then
            warn "$node: VG '$VG_NAME' exists on non-harness devices: $(pvs_of_vg_on "$node" | tr '\n' ' ')"
            warn "$node: leaving it untouched; harness commands would operate on your data"
            return 0
        fi
        log "$node: VG '$VG_NAME' already present, reusing"
    else
        node_exec "$node" mkdir -p "$BACKING_DIR"
        if [[ -z "$(loops_for_node "$node")" ]]; then
            if ! node_exec "$node" test -f "$BACKING_FILE"; then
                log "$node: creating sparse backing file ($LOOP_SIZE) at $BACKING_FILE"
                node_exec "$node" truncate -s "$LOOP_SIZE" "$BACKING_FILE" || return 1
            else
                log "$node: reusing existing backing file $BACKING_FILE"
            fi
            log "$node: attaching loop device"
            loop="$(node_exec "$node" losetup -f --show "$BACKING_FILE")" || return 1
        else
            loop="$(loops_for_node "$node" | head -1)"
            log "$node: reusing attached loop $loop"
        fi

        if node_exec "$node" pvs --noheadings -o pv_name 2>/dev/null | awk '{print $1}' | grep -qx "$loop"; then
            log "$node: PV already exists on $loop (orphaned from a previous run)"
        else
            log "$node: creating PV on $loop"
            node_exec "$node" pvcreate -fy "$loop" >/dev/null || return 1
        fi

        log "$node: creating volume group '$VG_NAME'"
        node_exec "$node" vgcreate --yes "$VG_NAME" "$loop" >/dev/null || return 1
    fi

    loop="$(loops_for_node "$node" | head -1)"
    [[ -n "$loop" ]] || { warn "$node: no loop device found after setup"; return 0; }

    # Thin pool for the (upcoming) snapshot/clone path; the driver's current
    # thick `lvcreate -L` path uses the remaining free extents.
    if node_exec "$node" lvs --noheadings -o lv_name "$VG_NAME" 2>/dev/null | awk '{print $1}' | grep -qx "$THINPOOL_NAME"; then
        log "$node: thin pool '$VG_NAME/$THINPOOL_NAME' already present"
    else
        log "$node: creating thin pool '$VG_NAME/$THINPOOL_NAME' ($THINPOOL_SIZE)"
        node_exec "$node" lvcreate --yes -T -L "$THINPOOL_SIZE" -n "$THINPOOL_NAME" "$VG_NAME" >/dev/null || return 1
    fi

    # NOTE: errexit is suspended while this function runs (it is invoked in a
    # conditional context), so every failure path above returns explicitly.
    # Reaching this echo means every step succeeded.
    echo "$loop"
}

generate_storage_class() {
    local disks="$1"
    mkdir -p "$GENERATED_DIR"
    sed "s|@LVM_DISKS@|$disks|" "$TEMPLATE" > "$GENERATED_SC"
    log "generated $GENERATED_SC (disks: $disks)"
}

do_setup() {
    local nodes
    nodes="$(preflight)"
    local all_loops=()
    local node loop
    while IFS= read -r node; do
        [[ -n "$node" ]] || continue
        # setup_node returns nonzero on any failed step (errexit is
        # suspended here, so its internal checks are explicit).
        if ! loop="$(setup_node "$node")"; then
            die "setup failed on node $node (see errors above)"
        fi
        if [[ -n "$loop" ]]; then
            all_loops+=("$loop")
        fi
    done < <(echo "$nodes")

    [[ ${#all_loops[@]} -gt 0 ]] || die "no loop devices were created"
    local disks
    disks="$(printf '%s\n' "${all_loops[@]}" | sort -u | paste -sd, -)"
    generate_storage_class "$disks"

    log "setup complete on ${#all_loops[@]} node(s)"
    log "apply the generated storage class when the driver is running:"
    log "  kubectl apply -f $GENERATED_SC"
}

teardown_node() {
    local node="$1"
    local loop pvs

    # If we cannot even query LVM state, abort this node's teardown: blindly
    # detaching loops under an unqueryable VG would wedge the node.
    ensure_lvm_installed_on "$node"
    if ! node_exec "$node" vgs >/dev/null 2>&1; then
        warn "$node: cannot query LVM state (vgs failed); skipping teardown for this node"
        return 1
    fi

    loop="$(loops_for_node "$node" | head -1)"

    if vg_exists_on "$node"; then
        # Only remove the VG if EVERY one of its PVs is a harness loop.
        # A VG extended onto real devices is left completely alone: removing
        # our loop or backing file would wedge the foreign part too.
        if vg_is_entirely_ours "$node"; then
            log "$node: removing VG '$VG_NAME' (this destroys all harness LVs)"
            node_exec "$node" vgremove -ffy "$VG_NAME" >/dev/null || return 1
        else
            warn "$node: VG '$VG_NAME' has non-harness PVs: $(pvs_of_vg_on "$node" | tr '\n' ' ')"
            warn "$node: not removing the VG, PV, loop, or backing file; resolve manually with:"
            warn "$node:   docker exec $node vgremove -ffy $VG_NAME"
            return 1
        fi
    fi

    if [[ -n "$loop" ]]; then
        if node_exec "$node" pvs --noheadings -o pv_name 2>/dev/null | awk '{print $1}' | grep -qx "$loop"; then
            log "$node: removing PV on $loop"
            node_exec "$node" pvremove -fy "$loop" >/dev/null || return 1
        fi
        detach_loops_on "$node" || return 1
    fi

    if node_exec "$node" test -f "$BACKING_FILE"; then
        log "$node: removing backing file $BACKING_FILE"
        node_exec "$node" rm -f "$BACKING_FILE"
    fi
    node_exec "$node" rmdir "$BACKING_DIR" 2>/dev/null || true
    log "$node: teardown complete"
    # errexit is suspended while this function runs (it is invoked in a
    # conditional context); every failure path above returns explicitly.
    return 0
}

do_teardown() {
    local nodes
    nodes="$(preflight)"
    local node failed=0
    while IFS= read -r node; do
        [[ -n "$node" ]] || continue
        if ! teardown_node "$node"; then
            warn "teardown failed on node $node (continuing with other nodes)"
            failed=1
        fi
    done < <(echo "$nodes")
    rm -f "$GENERATED_SC"
    log "teardown complete; remove test PVCs/pods before re-running setup"
    if [[ "$failed" -ne 0 ]]; then
        exit 1
    fi
}

do_status() {
    local nodes
    nodes="$(preflight)"
    local node loop vg free
    printf '%-40s %-14s %-12s %-12s %s\n' "NODE" "LOOP" "VG" "FREE" "THINPOOL"
    while IFS= read -r node; do
        [[ -n "$node" ]] || continue
        loop="$(loops_for_node "$node" | head -1)"
        if vg_exists_on "$node"; then
            vg="present"
            free="$(node_exec "$node" vgs --noheadings --units g -o vg_free -- "$VG_NAME" 2>/dev/null | awk '{print $1}' || true)"
            if node_exec "$node" lvs --noheadings -o lv_name "$VG_NAME" 2>/dev/null | awk '{print $1}' | grep -qx "$THINPOOL_NAME"; then
                vg="$vg+pool"
            fi
        else
            vg="absent"
            free="-"
        fi
        printf '%-40s %-14s %-12s %-12s %s\n' \
            "$node" "${loop:--}" "$vg" "${free:--}" "$THINPOOL_NAME"
    done < <(echo "$nodes")
}

main() {
    [[ -f "$TEMPLATE" ]] || die "missing template: $TEMPLATE"
    local cmd="${1:-}"
    case "$cmd" in
        setup)    do_setup ;;
        teardown) do_teardown ;;
        status)   do_status ;;
        *) die "usage: $0 {setup|teardown|status}" ;;
    esac
}

main "$@"
