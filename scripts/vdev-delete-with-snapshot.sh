#!/usr/bin/env bash
# VD-04: prepare and verify an applied snapshot before VDEV deletion.
set -Eeuo pipefail
: "${LIVE_DEVICE:?LIVE_DEVICE is required}"
: "${SNAPSHOT_NAME:?SNAPSHOT_NAME is required}"
source "${SNAPSHOT_TEST_HELPERS:?SNAPSHOT_TEST_HELPERS is required}"
trap 'stop_snapshot_mount' EXIT
for cmd in fio curl python3 sha256sum dd "$NIOVA_SNAPSHOT" "$NIOVA_UBLK"; do
    require_command "$cmd"
done
require_block_device "$LIVE_DEVICE"
fio_write_generation "$LIVE_DEVICE" data-A 1001 "$SNAP_OFFSET" "$SNAP_SIZE" "$SNAP_BS" 0xAAAAAAAA
fio_verify_generation "$LIVE_DEVICE" data-A 1001 "$SNAP_OFFSET" "$SNAP_SIZE" "$SNAP_BS" 0xAAAAAAAA pre-delete
A_HASH="$(region_sha256 "$LIVE_DEVICE")"
[[ "$A_HASH" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid generation A hash'
snapshot_create "$SNAPSHOT_NAME"
cp_login
wait_for_snapshot_applied "$SNAPSHOT_NAME" "$LAST_CLI_SNAPSHOT_ID" vd04
start_snapshot_mount "$SNAPSHOT_NAME" vd04
fio_verify_generation "$RO_DEVICE" data-A 1001 "$SNAP_OFFSET" "$SNAP_SIZE" "$SNAP_BS" 0xAAAAAAAA snapshot-A
[[ "$(region_sha256 "$RO_DEVICE")" == "$A_HASH" ]] || fail 'Snapshot data mismatch'
stop_snapshot_mount
printf '%s\n' "$A_HASH" > "$TEST_LOGDIR/generation-A.sha256"
echo 'PASS: VD-04 snapshot preparation'
