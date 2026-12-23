#!/usr/bin/env bash
#
# SNAP-13: Reject snapshot creation on an empty VDEV.
#
# Verify:
#   - Snapshot creation on an unwritten VDEV fails gracefully.
#   - S1 is not recorded as applied in CP.
#   - The original live RW client remains healthy.
#   - Writing data after the failed snapshot succeeds.
#   - Subsequent snapshot creation succeeds.
#   - S2 preserves the expected data.

set -euo pipefail

: "${VDEV_UUID:?VDEV_UUID is required}"
: "${LIVE_DEVICE:?LIVE_DEVICE is required}"
: "${NIOVA_SNAPSHOT:?NIOVA_SNAPSHOT is required}"
: "${NIOVA_UBLK:?NIOVA_UBLK is required}"
: "${TEST_LOGDIR:?TEST_LOGDIR is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SNAPSHOT_TEST_HELPERS="${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

source "${SNAPSHOT_TEST_HELPERS}"

SNAPSHOT_S1="${SNAPSHOT_S1:-empty-vdev-s1}"
SNAPSHOT_S2="${SNAPSHOT_S2:-empty-vdev-s2}"

EMPTY_CREATE_TIMEOUT="${EMPTY_CREATE_TIMEOUT:-60}"
IO_TIMEOUT="${IO_TIMEOUT:-60}"

TEST_OFFSET=0
PATTERN_A="${TEST_LOGDIR}/pattern-a.bin"

S1_STATE=""
S2_ID=""

trap stop_snapshot_mount EXIT

require_command "${NIOVA_SNAPSHOT}"
require_command "${NIOVA_UBLK}"
require_command python3
require_command curl
require_command dd
require_command sha256sum
require_command timeout
require_command pgrep

require_block_device "${LIVE_DEVICE}"

[[ "${LIVE_DEVICE}" == /dev/ublkb* ]] ||
    fail "Unexpected live device: ${LIVE_DEVICE}"

# ------------------------------------------------------------
# Helper: Retrieve the identity of the original RW client.
#
# The common setup removes stale niova-ublk processes and
# starts exactly one live RW client.
#
# Store both PID and process start time to detect restarts.
# ------------------------------------------------------------

get_live_client_identity()
{
    sudo python3 - <<'PY'
import glob
import json
import os
import sys

clients = []

for proc in glob.glob("/proc/[0-9]*"):
    try:
        with open(os.path.join(proc, "comm")) as f:
            name = f.read().strip()

        if name != "niova-ublk":
            continue

        with open(os.path.join(proc, "stat")) as f:
            stat = f.read()

        fields = stat[stat.rfind(")") + 2:].split()

        state = fields[0]
        start_time = fields[19]

        if state in ("Z", "X"):
            continue

        clients.append({
            "pid": int(os.path.basename(proc)),
            "start_time": start_time
        })

    except (FileNotFoundError, ProcessLookupError):
        continue

if len(clients) != 1:
    print(
        f"Expected exactly one live niova-ublk process, "
        f"found {len(clients)}: {clients}",
        file=sys.stderr
    )
    sys.exit(1)

print(json.dumps(clients[0], sort_keys=True))
PY
}

# ------------------------------------------------------------
# Helper: Verify that the original RW client is still running.
#
# Checking only the device file is insufficient because
# a stale block device may remain after a client crash.
# ------------------------------------------------------------

verify_live_client()
{
    local tag="$1"
    local current_identity

    require_block_device "${LIVE_DEVICE}"

    current_identity="$(get_live_client_identity)" ||
        fail "${tag}: Unable to identify live RW client"

    log "${tag}: original client=${LIVE_CLIENT_IDENTITY}"
    log "${tag}: current client=${current_identity}"

    [[ "${current_identity}" == "${LIVE_CLIENT_IDENTITY}" ]] ||
        fail "${tag}: Original RW client crashed or restarted"

    log "${tag}: Original RW client remains healthy"
}

# ------------------------------------------------------------
# Helper: Retrieve the CP snapshot list.
#
# Unlike individual snapshot lookup, this endpoint returns
# snapshots in all states, including deleting.
# ------------------------------------------------------------

get_cp_snapshot_list()
{
    local output_file="$1"

    curl \
        --fail \
        --silent \
        --show-error \
        --max-time 15 \
        --header "Authorization: Bearer ${CP_TOKEN}" \
        --get \
        --data-urlencode "vdev_id=${VDEV_UUID}" \
        "${MDSVC_API_URL}/api/snapshot/list" \
        > "${output_file}" ||
        fail "Unable to retrieve CP snapshot list"

    python3 - "${output_file}" "${VDEV_UUID}" <<'PY'
import json
import sys

path, expected_vdev = sys.argv[1:]

with open(path) as f:
    response = json.load(f)

if response.get("status") != 0:
    raise SystemExit(
        f"Unexpected CP status: {response}"
    )

payload = response.get("payload")

if not isinstance(payload, dict):
    raise SystemExit("Missing CP snapshot list payload")

if payload.get("vdev_id") != expected_vdev:
    raise SystemExit(
        f"Unexpected VDEV in snapshot response: {payload}"
    )

if not isinstance(payload.get("snapshots"), list):
    raise SystemExit(
        "CP snapshots field is not an array"
    )
PY
}

# ------------------------------------------------------------
# Helper: Retrieve the state of a named snapshot from the
# CP snapshot list.
#
# If the snapshot has no CP record, return "not-found".
# ------------------------------------------------------------

get_snapshot_state_from_list()
{
    local snapshot_name="$1"
    local response_file="$2"

    python3 - \
        "${snapshot_name}" \
        "${response_file}" <<'PY'
import json
import sys

name, path = sys.argv[1:]

with open(path) as f:
    response = json.load(f)

snapshots = response["payload"]["snapshots"]

matches = [
    snapshot
    for snapshot in snapshots
    if snapshot.get("snapshot_name") == name
]

if not matches:
    print("not-found")
    sys.exit(0)

if len(matches) != 1:
    raise SystemExit(
        f"Multiple CP records found for snapshot {name}"
    )

state = matches[0].get("state")

if not isinstance(state, str) or not state:
    raise SystemExit(
        f"Invalid state for snapshot {name}: {state}"
    )

print(state)
PY
}

# ------------------------------------------------------------
# Helper: Verify the VDEV initially has no snapshots.
# ------------------------------------------------------------

verify_initial_snapshot_list()
{
    local response_file="${TEST_LOGDIR}/initial-snapshot-list.json"

    get_cp_snapshot_list "${response_file}"

    python3 - "${response_file}" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    response = json.load(f)

snapshots = response["payload"]["snapshots"]

if snapshots:
    raise SystemExit(
        f"Expected a fresh VDEV with no snapshots: {snapshots}"
    )
PY

    log "Initial CP snapshot list is empty"
}

# ------------------------------------------------------------
# Helper: Attempt snapshot creation on an empty VDEV.
#
# Do not use snapshot_create() here because failure
# is the expected outcome.
# ------------------------------------------------------------

attempt_empty_snapshot()
{
    local log_file="${TEST_LOGDIR}/${SNAPSHOT_S1}-create.log"
    local rc

    log "Attempting snapshot creation on an unwritten VDEV"

    if sudo -E timeout \
        --signal=TERM \
        --kill-after=5s \
        "${EMPTY_CREATE_TIMEOUT}s" \
        "${NIOVA_SNAPSHOT}" \
        --vdev "${VDEV_UUID}" \
        --op create \
        --snapshot-name "${SNAPSHOT_S1}" \
        --keep \
        > "${log_file}" 2>&1; then

        rc=0

    else

        rc=$?

    fi

    cat "${log_file}"

    printf '%s\n' "${rc}" \
        > "${TEST_LOGDIR}/s1-create-rc.txt"

    log "Empty VDEV snapshot creation returned rc=${rc}"

    # Success is unexpected.
    [[ "${rc}" -ne 0 ]] ||
        fail "Snapshot creation succeeded on an empty VDEV"

    # A timeout, execution error or process termination is
    # not considered a graceful application-level rejection.
    [[ "${rc}" -lt 124 ]] ||
        fail "Snapshot utility timed out, crashed or failed to execute: rc=${rc}"

    log "Empty VDEV snapshot creation returned a controlled failure"
}

# ------------------------------------------------------------
# Helper: Wait until S1 is confirmed not applied.
#
# Valid outcomes:
#   - No CP record exists.
#   - CP records a failed snapshot.
#   - CP records an abandoned snapshot.
#
# A pending record is allowed temporarily while CP processes
# the failure, but it must not remain pending indefinitely.
# ------------------------------------------------------------

verify_empty_snapshot_rejected()
{
    local response_file="${TEST_LOGDIR}/s1-cp-snapshot-list.json"
    local deadline=$((SECONDS + SNAPSHOT_TIMEOUT))

    cp_login

    while (( SECONDS < deadline )); do

        get_cp_snapshot_list "${response_file}"

        S1_STATE="$(
            get_snapshot_state_from_list \
                "${SNAPSHOT_S1}" \
                "${response_file}"
        )"

        log "Empty VDEV snapshot S1 state=${S1_STATE}"

        case "${S1_STATE}" in

            not-found|failed|abandoned)

                printf '%s\n' "${S1_STATE}" \
                    > "${TEST_LOGDIR}/s1-final-state.txt"

                log "S1 was not applied"

                return 0
                ;;

            applied)

                fail "CP incorrectly recorded S1 as applied"
                ;;

            pending|deleting)

                log "Waiting for S1 lifecycle to settle"
                ;;

            *)

                fail "Unexpected S1 state: ${S1_STATE}"
                ;;

        esac

        sleep 1

    done

    fail "S1 did not reach an acceptable rejection state"
}

# ------------------------------------------------------------
# Helper: Verify live read I/O succeeds without writing data.
# ------------------------------------------------------------

verify_live_read()
{
    require_block_device "${LIVE_DEVICE}"

    sudo timeout \
        --kill-after=5s \
        "${IO_TIMEOUT}s" \
        dd \
        if="${LIVE_DEVICE}" \
        of=/dev/null \
        bs=4k \
        count=1 \
        iflag=direct,fullblock \
        status=none ||
        fail "Live RW client could not service a read"

    log "Live RW client successfully serviced read I/O"
}

# ------------------------------------------------------------
# Helper: Generate deterministic pattern A.
#
# This only creates a local test file, not a VDEV write.
# ------------------------------------------------------------

generate_pattern_a()
{
    python3 - "${PATTERN_A}" <<'PY'
import sys

with open(sys.argv[1], "wb") as f:
    f.write(b"A" * 1024 * 1024)
PY

    A_HASH="$(sha256sum "${PATTERN_A}" | awk '{print $1}')"

    log "Pattern A SHA-256: ${A_HASH}"
}

# ------------------------------------------------------------
# Helper: Write pattern A to the live VDEV.
#
# This must only be called after the negative snapshot test
# and client health verification are complete.
# ------------------------------------------------------------

write_pattern_a()
{
    sudo timeout \
        --kill-after=5s \
        "${IO_TIMEOUT}s" \
        dd \
        if="${PATTERN_A}" \
        of="${LIVE_DEVICE}" \
        bs=1M \
        seek="${TEST_OFFSET}" \
        count=1 \
        oflag=direct \
        conv=notrunc,fsync \
        status=none ||
        fail "Write failed after rejected empty VDEV snapshot"

    log "Pattern A successfully written to ${LIVE_DEVICE}"
}

# ------------------------------------------------------------
# Helper: Calculate SHA-256 of the 1 MiB test region.
# ------------------------------------------------------------

region_hash()
{
    local device="$1"

    require_block_device "${device}"

    sudo timeout \
        --kill-after=5s \
        "${IO_TIMEOUT}s" \
        dd \
        if="${device}" \
        bs=1M \
        skip="${TEST_OFFSET}" \
        count=1 \
        iflag=direct,fullblock \
        status=none |
        sha256sum |
        awk '{print $1}'
}

# ------------------------------------------------------------
# Helper: Verify pattern A.
# ------------------------------------------------------------

verify_pattern_a()
{
    local device="$1"
    local tag="$2"
    local actual_hash

    actual_hash="$(region_hash "${device}")"

    log "${tag}: device=${device}"
    log "${tag}: expected SHA-256=${A_HASH}"
    log "${tag}: actual SHA-256=${actual_hash}"

    [[ "${actual_hash}" == "${A_HASH}" ]] ||
        fail "${tag}: Data checksum mismatch"

    log "${tag}: Data verification succeeded"
}

# ------------------------------------------------------------
# Helper: Stop snapshot mount and wait for device removal.
# ------------------------------------------------------------

unmount_and_wait()
{
    local device="${RO_DEVICE:-}"

    stop_snapshot_mount

    [[ -n "${device}" ]] || return 0

    local deadline=$((SECONDS + UBLK_TIMEOUT))

    while [[ -e "${device}" ]]; do

        (( SECONDS < deadline )) ||
            fail "Snapshot device did not disappear: ${device}"

        sleep 0.2

    done
}

# ------------------------------------------------------------
# Step 1: Verify the fresh VDEV and original live client.
#
# No reads or writes have been issued by this test yet.
# ------------------------------------------------------------

cp_login

verify_initial_snapshot_list

LIVE_CLIENT_IDENTITY="$(get_live_client_identity)" ||
    fail "Unable to identify original live RW client"

printf '%s\n' "${LIVE_CLIENT_IDENTITY}" \
    > "${TEST_LOGDIR}/live-client-before.json"

log "Original live client: ${LIVE_CLIENT_IDENTITY}"
log "Live device: ${LIVE_DEVICE}"

# ------------------------------------------------------------
# Step 2: Do not write anything to the VDEV.
#
# Attempt S1 creation immediately on the unwritten VDEV.
# ------------------------------------------------------------

attempt_empty_snapshot

# ------------------------------------------------------------
# Step 3: Verify the original client did not crash.
# ------------------------------------------------------------

verify_live_client "After failed S1 creation"

# ------------------------------------------------------------
# Step 4: Verify CP did not record S1 as applied.
# ------------------------------------------------------------

verify_empty_snapshot_rejected

# ------------------------------------------------------------
# Step 5: Verify the original live RW client remains healthy.
#
# Perform a read only after the empty snapshot attempt.
# ------------------------------------------------------------

verify_live_client "After CP rejection verification"

verify_live_read

verify_live_client "After live read verification"

# ------------------------------------------------------------
# Step 6: Write pattern A to the live VDEV.
# ------------------------------------------------------------

generate_pattern_a

write_pattern_a

verify_pattern_a \
    "${LIVE_DEVICE}" \
    "Live data after failed S1 creation"

verify_live_client "After writing pattern A"

# ------------------------------------------------------------
# Step 7: Create S2 after writing data.
#
# This snapshot creation must succeed.
# ------------------------------------------------------------

snapshot_create "${SNAPSHOT_S2}"

cp_login

wait_for_snapshot_applied \
    "${SNAPSHOT_S2}" \
    "${LAST_CLI_SNAPSHOT_ID}" \
    s2

S2_ID="${LAST_CP_SNAPSHOT_ID}"

printf '%s\n' "${S2_ID}" \
    > "${TEST_LOGDIR}/s2-id.txt"

log "S2 successfully created: id=${S2_ID}"

verify_live_client "After successful S2 creation"

# ------------------------------------------------------------
# Step 8: Mount S2 read-only and verify its data.
# ------------------------------------------------------------

start_snapshot_mount \
    "${SNAPSHOT_S2}" \
    s2-read-only

[[ "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] ||
    fail "Snapshot mount returned the live RW device"

verify_pattern_a \
    "${RO_DEVICE}" \
    "S2 snapshot data"

unmount_and_wait

# ------------------------------------------------------------
# Step 9: Verify the live VDEV remains unchanged.
# ------------------------------------------------------------

verify_pattern_a \
    "${LIVE_DEVICE}" \
    "Final live RW data"

verify_live_client "After S2 mount and verification"

get_live_client_identity \
    > "${TEST_LOGDIR}/live-client-after.json"

# ------------------------------------------------------------
# Step 10: Verify final CP snapshot state.
#
# S1 must not have become applied after writing data or
# creating S2.
# ------------------------------------------------------------

cp_login

FINAL_LIST="${TEST_LOGDIR}/final-snapshot-list.json"

get_cp_snapshot_list "${FINAL_LIST}"

FINAL_S1_STATE="$(
    get_snapshot_state_from_list \
        "${SNAPSHOT_S1}" \
        "${FINAL_LIST}"
)"

case "${FINAL_S1_STATE}" in

    not-found|failed|abandoned)
        log "Final S1 state: ${FINAL_S1_STATE}"
        ;;

    *)
        fail "Unexpected final S1 state: ${FINAL_S1_STATE}"
        ;;

esac

FINAL_S2_STATE="$(
    get_snapshot_state_from_list \
        "${SNAPSHOT_S2}" \
        "${FINAL_LIST}"
)"

[[ "${FINAL_S2_STATE}" == "applied" ]] ||
    fail "S2 is not applied in the final CP snapshot list"

# Verify S2 is the only applied snapshot of the VDEV.

python3 - \
    "${FINAL_LIST}" \
    "${SNAPSHOT_S2}" \
    "${S2_ID}" <<'PY'
import json
import sys

path, expected_name, expected_id = sys.argv[1:]

with open(path) as f:
    response = json.load(f)

snapshots = response["payload"]["snapshots"]

applied = [
    snapshot
    for snapshot in snapshots
    if snapshot.get("state") == "applied"
]

if len(applied) != 1:
    raise SystemExit(
        f"Expected exactly one applied snapshot: {applied}"
    )

snapshot = applied[0]

if snapshot.get("snapshot_name") != expected_name:
    raise SystemExit(
        f"Unexpected applied snapshot: {snapshot}"
    )

if str(snapshot.get("snapshot_id")) != expected_id:
    raise SystemExit(
        f"Unexpected applied snapshot ID: {snapshot}"
    )
PY

printf '%s\n' "${FINAL_S1_STATE}" \
    > "${TEST_LOGDIR}/s1-final-state.txt"

# ------------------------------------------------------------
# Step 11: Report successful execution.
# ------------------------------------------------------------

cat <<EOF
PASS: empty VDEV snapshot test
  vdev:                     ${VDEV_UUID}
  live device:              ${LIVE_DEVICE}
  empty snapshot:           ${SNAPSHOT_S1}
  empty snapshot CLI rc:    $(cat "${TEST_LOGDIR}/s1-create-rc.txt")
  empty snapshot CP state:  ${FINAL_S1_STATE}
  original RW client:       unchanged
  live read after failure:  succeeded
  live write after failure: succeeded
  successful snapshot:      ${SNAPSHOT_S2}
  successful snapshot ID:   ${S2_ID}
  successful snapshot state: applied
  applied snapshot count:   1
  pattern A SHA-256:         ${A_HASH}
  S2 snapshot data:          verified
  final live data:           verified
EOF