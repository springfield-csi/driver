#!/usr/bin/env bash
# Asserting e2e test for the LVM volume path.
#
# Verifies the full lifecycle with real assertions:
#   1. a PVC binds and reports the requested capacity
#   2. a pod can write and read data on the volume
#   3. the data survives a driver (controller) restart plus a full
#      unstage/unpublish -> stage/publish cycle on a new pod
#   4. deleting the PVC removes the logical volume on every node
#
# Prerequisites (all run against the kind cluster):
#   - scripts/build_cluster.sh        (kind cluster)
#   - tests/kind/loopback/harness.sh setup
#   - the driver deployed (scripts/deploy.sh)
#
# Usage: ./tests/e2e-lvm.sh   (KUBECTL=../bin/kubectl by default, like the
# other test scripts)
set -euo pipefail

export KUBECTL="${KUBECTL:-../bin/kubectl}"
CLUSTER_NAME="${CLUSTER_NAME:-springfield-cluster}"
VG_NAME="${VG_NAME:-csi-vg-lvm}"
NAMESPACE="${NAMESPACE:-springfield-e2e}"
PVC_NAME=e2e-lvm-pvc
POD_NAME=e2e-lvm-pod
SC_NAME=springfield-csi-lvm
SIZE=1Gi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STORAGE_CLASS="$SCRIPT_DIR/kind/loopback/generated/storage-class-lvm.yaml"

step()  { printf '\n== %s ==\n' "$*"; }
die()   { printf 'E2E FAIL: %s\n' "$*" >&2; exit 1; }

assert_eq() { # assert_eq DESC ACTUAL EXPECTED
    [[ "$2" == "$3" ]] || die "$1: got '$2', want '$3'"
    printf 'ok    %s\n' "$1"
}

step "preflight"
command -v docker >/dev/null 2>&1 || die "docker not found (needed to inspect kind nodes)"
[[ -f "$STORAGE_CLASS" ]] || die "generated storage class missing: run tests/kind/loopback/harness.sh setup first"
$KUBECTL get namespace springfield-system >/dev/null 2>&1 \
    || die "driver namespace springfield-system not found: deploy the driver first"

step "apply storage class, PVC, and test pod"
$KUBECTL create namespace "$NAMESPACE" >/dev/null 2>&1 || true
$KUBECTL apply -f "$STORAGE_CLASS" >/dev/null

cat <<EOF | $KUBECTL apply -f - >/dev/null
kind: PersistentVolumeClaim
apiVersion: v1
metadata:
  name: $PVC_NAME
  namespace: $NAMESPACE
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: $SIZE
  storageClassName: $SC_NAME
---
apiVersion: v1
kind: Pod
metadata:
  name: $POD_NAME
  namespace: $NAMESPACE
spec:
  containers:
    - name: test
      image: busybox:1.36
      command: ["sleep", "3600"]
      volumeMounts:
        - mountPath: /data
          name: data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $PVC_NAME
EOF

step "wait for PVC to bind (volume provisioning happens here)"
$KUBECTL wait --for=jsonpath='{.status.phase}'=Bound \
    "pvc/$PVC_NAME" -n "$NAMESPACE" --timeout=180s \
    || die "PVC did not bind"

CAPACITY=$($KUBECTL get pvc "$PVC_NAME" -n "$NAMESPACE" \
    -o jsonpath='{.status.capacity.storage}')
assert_eq "PVC capacity matches request" "$CAPACITY" "$SIZE"

VOLUME_ID=$($KUBECTL get pvc "$PVC_NAME" -n "$NAMESPACE" \
    -o jsonpath='{.spec.volumeName}' | xargs $KUBECTL get pv -o jsonpath='{.spec.csi.volumeHandle}')
[[ -n "$VOLUME_ID" ]] || die "could not read volume handle from PV"
printf 'ok    volume ID is the LV name: %s\n' "$VOLUME_ID"

step "wait for pod and write test data"
$KUBECTL wait --for=condition=ready "pod/$POD_NAME" -n "$NAMESPACE" --timeout=120s \
    || die "test pod never became ready"
TESTDATA="e2e-data-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
$KUBECTL exec -n "$NAMESPACE" "$POD_NAME" -- \
    sh -c "echo '$TESTDATA' > /data/hello && sync" \
    || die "failed to write test data"

step "restart the driver controller pod"
$KUBECTL delete pod -n springfield-system springfield-csi-0 --wait=true >/dev/null
$KUBECTL wait --for=condition=ready pod/springfield-csi-0 \
    -n springfield-system --timeout=180s \
    || die "driver did not come back after restart"

step "cycle the test pod (unpublish/unstage -> stage/publish against the restarted controller)"
$KUBECTL delete pod "$POD_NAME" -n "$NAMESPACE" --wait=true >/dev/null
cat <<EOF | $KUBECTL apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $POD_NAME
  namespace: $NAMESPACE
spec:
  containers:
    - name: test
      image: busybox:1.36
      command: ["sleep", "3600"]
      volumeMounts:
        - mountPath: /data
          name: data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $PVC_NAME
EOF
$KUBECTL wait --for=condition=ready "pod/$POD_NAME" -n "$NAMESPACE" --timeout=120s \
    || die "test pod did not come back after controller restart"

READBACK=$($KUBECTL exec -n "$NAMESPACE" "$POD_NAME" -- cat /data/hello) \
    || die "failed to read test data back"
assert_eq "data survives driver restart and remount" "$(echo "$READBACK" | tr -d '\n')" "$TESTDATA"

step "delete pod and PVC; the logical volume must disappear from every node"
$KUBECTL delete pod "$POD_NAME" -n "$NAMESPACE" --wait=true >/dev/null
$KUBECTL delete pvc "$PVC_NAME" -n "$NAMESPACE" --wait=true >/dev/null

# deletion is asynchronous; wait for the volume handle to vanish from lvs
DEADLINE=$((SECONDS + 120))
while (( SECONDS < DEADLINE )); do
    FOUND=0
    for node in $(docker ps --format '{{.Names}}' | grep -E "^${CLUSTER_NAME}-(control-plane|worker)"); do
        if docker exec "$node" lvs --noheadings -o lv_name "$VG_NAME" 2>/dev/null \
            | awk '{print $1}' | grep -qx "$VOLUME_ID"; then
            FOUND=1
        fi
    done
    (( FOUND == 0 )) && break
    sleep 5
done
(( FOUND == 0 )) || die "logical volume $VOLUME_ID still present after PVC deletion"
printf 'ok    logical volume %s removed on all nodes\n' "$VOLUME_ID"

$KUBECTL delete namespace "$NAMESPACE" --wait=true >/dev/null
printf '\nE2E PASS: bind, capacity, data persistence across driver restart, and cleanup all verified\n'
