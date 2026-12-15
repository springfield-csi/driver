# Loopback LVM Test Harness

Provides real, disposable LVM state for the Springfield CSI driver inside a
kind cluster, with **zero risk to real devices** on the host: a sparse file
per node is attached as a loop device, and a volume group (`csi-vg-lvm`) with
a thin pool is built on it — all *inside* the kind node containers.

Loopback is the fixture; LVM is the system under test. Once the driver's
known gaps are fixed (honest capacity from `vgs`, snapshots via the thin
pool, `lvextend` resize, raw block), every one of those capabilities can be
exercised for real here — the harness is built to make that testing honest,
not to fake it. See the driver's known limitations below for what does not
work yet.

## Quickstart

```bash
# 1. create the kind cluster (see scripts/build_cluster.sh)
./scripts/build_cluster.sh

# 2. create the loop-backed VG in every node container
./tests/kind/loopback/harness.sh setup

# 3. deploy the driver, then apply the generated storage class
kubectl apply -f tests/kind/loopback/generated/storage-class-lvm.yaml

# 4. run the asserting e2e test (uses ../bin/kubectl — install tools with
#    scripts/setup.sh, or substitute your own kubectl): binds a PVC, checks
#    capacity, verifies data survives a driver restart, and checks the LV
#    is removed on PVC deletion
cd tests && ./e2e-lvm.sh

# teardown (removes VG, PV, loop attach, and the sparse file)
./tests/kind/loopback/harness.sh teardown

# inspect current state
./tests/kind/loopback/harness.sh status
```

## Why the loop devices are created inside the node containers

1. **kind's `/dev` is a snapshot** ([kubernetes-sigs/kind#1248]): kind node
   containers receive a copy of the host `/dev` at creation. Loop devices
   created on the *host* after the cluster starts are invisible inside the
   node containers, and `losetup` fails intermittently. Creating the loop
   via `docker exec` inside each node container puts it exactly where the
   driver looks.

2. **The driver's executor resolves binaries and paths in the node
   container's mount namespace.** `pkg/storage/executor.go` runs
   `nsenter --mount=/host/proc/1/ns/mnt -- lvs ...` with bare binary names,
   so PATH resolution happens in the node container's filesystem. The
   harness installs `lvm2` and `thin-provisioning-tools` inside each node
   container if they are missing, and creates all LVM state there too.

3. **Device paths resolve through the pod's `/host/dev` mount.**
   `NodeStageVolume` receives a logical device path (`/dev/csi-vg-lvm/...`)
   from the controller and resolves it to `/host/dev/...` before mounting,
   because the node pod mounts the node container's `/dev` at `/host/dev`
   (`node-daemonset.yaml`). The harness creates all devices inside the
   node containers, so one consistent vocabulary works end to end.

## Layout

- `harness.sh` — `setup` / `teardown` / `status`. Idempotent; every step
  tolerates a partially torn-down or already-configured node.
- `storage-class.template.yaml` — storage class template; `setup` writes
  `generated/storage-class-lvm.yaml` with the loop devices filled in
  (gitignored).
- `test-harness-logic.sh` — logic-level tests for the harness itself, run
  against a `docker` stub that simulates kind node containers. Needs no
  docker or kind; wired into `make test` so CI can exercise the harness
  lifecycle (setup idempotency, teardown, recovery, safety guards) anywhere.
- `generated/` — generated artifacts; never edit or commit.

## Tuning

Environment overrides (see the top of `harness.sh`): `CLUSTER_NAME`,
`VG_NAME`, `THINPOOL_NAME`, `LOOP_SIZE` (default `32G` sparse),
`THINPOOL_SIZE` (default `24G`), `BACKING_DIR`, `NODES`.

The thin pool consumes `THINPOOL_SIZE`; the remainder of the VG stays free
for **thick** LVs, which is what the driver's current
`lvcreate -L` path creates (default volume size 3GiB, see
`pkg/controller/controller.go`). The thin pool exists so the upcoming
snapshot/clone work can be tested without harness changes.

## Safety properties

- **Teardown only touches harness artifacts.** It removes a VG only if it is
  backed by the harness's own loop device; a same-named VG on real devices
  is left untouched with a warning. Likewise only loops attached to the
  harness backing file are detached.
- **Idempotent setup.** Re-running `setup` on a configured node reuses the
  backing file, loop device, VG, and thin pool.
- **No real devices.** A destructive bug in the driver destroys a sparse
  file, not a disk.

## Known limitations

- **Teardown expects no test pods using harness volumes.** `vgremove -ffy`
  cannot remove volumes that are actively mounted; delete test pods/PVCs
  first (`./teardown && ./setup` round-trips cleanly).
- **Topology is not solved by the harness.** The driver's controller creates
  the LV on the node where the *controller pod* runs (via its own nsenter),
  so a test pod scheduled elsewhere will not find the LV. Until the driver's
  topology work is done, pin test pods to the controller's node.
- **Concurrent harness invocations are not supported.** Loop attachment is a
  check-then-act pair with no locking; run one `harness.sh` at a time.
- **Expansion is not supported yet:** the driver does not advertise
  `EXPAND_VOLUME` and the storage classes do not set
  `allowVolumeExpansion`, because expansion requires the `csi-resizer`
  sidecar and an honest `NodeExpandVolume` implementation (both pending).
