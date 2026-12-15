#!/usr/bin/env bash
#
# SNAP-08: Multiple readers of the same snapshot.
#
# Verify:
#   - Two independent RO clients can mount the same snapshot.
#   - Both clients return the original snapshot data.
#   - Stopping C1 does not affect C2.
#   - Subsequent live writes do not affect C2.
#   - Snapshot deletion succeeds after both clients unmount.

set -euo pipefail

: "${VDEV_UUID:?VDEV_UUID is required}"
: "${LIVE_DEVICE:?LIVE_DEVICE is required}"
: "${NIOVA_SNAPSHOT:?NIOVA_SNAPSHOT is required}"
: "${NIOVA_UBLK:?NIOVA_UBLK is required}"
: "${TEST_LOGDIR:?TEST_LOGDIR is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SNAPSHOT_TEST_HELPERS="${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

source "${SNAPSHOT_TEST_HELPERS}"

SNAPSHOT_S1="${SNAPSHOT_S1:-multiple-ro-s1}"

DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
IO_TIMEOUT="${IO_TIMEOUT:-60}"

TEST_OFFSET=0

PATTERN_A="${TEST_LOGDIR}/pattern-a.bin"
PATTERN_B="${TEST_LOGDIR}/pattern-b.bin"
PATTERN_C="${TEST_LOGDIR}/pattern-c.bin"

S1_ID=""

# Maintain independent state for both RO clients.
declare -A CLIENT_UUID
declare -A CLIENT_PID
declare -A CLIENT_DEVICE

CLIENT_UUID[C1]=""
CLIENT_UUID[C2]=""

CLIENT_PID[C1]=""
CLIENT_PID[C2]=""

CLIENT_DEVICE[C1]=""
CLIENT_DEVICE[C2]=""

require_command "${NIOVA_SNAPSHOT}"
require_command "${NIOVA_UBLK}"
require_command python3
require_command curl
require_command dd
require_command sha256sum
require_command timeout
require_command setsid
require_command blockdev

require_block_device "${LIVE_DEVICE}"

# ------------------------------------------------------------
# Helper: Check whether a specific RO client remains alive.
# ------------------------------------------------------------

verify_ro_client_alive()
{
    local client="$1"
    local pid="${CLIENT_PID[$client]}"
    local device="${CLIENT_DEVICE[$client]}"

    [[ -n "${pid}" ]] ||
        fail "${client}: Client PID is missing"

    [[ -n "${device}" ]] ||
        fail "${client}: Client device is missing"

    kill -0 "${pid}" 2>/dev/null ||
        fail "${client}: Client process is no longer running"

    require_block_device "${device}"

    [[ "${device}" != "${LIVE_DEVICE}" ]] ||
        fail "${client}: Snapshot device matches live device"

    log "${client} remains active:"
    log "  UUID=${CLIENT_UUID[$client]}"
    log "  PID=${pid}"
    log "  device=${device}"
}

# ------------------------------------------------------------
# Helper: Mount a snapshot using an independent RO client.
#
# Unlike start_snapshot_mount() in snapshot_helper.sh,
# this function does not stop any existing snapshot mounts.
#
# Each client receives:
#   - A unique client UUID.
#   - A separate process group.
#   - A separate ublk device.
#   - Its own log files.
# ------------------------------------------------------------

start_ro_client()
{
    local client="$1"
    local snapshot_name="$2"

    local before_file
    local after_file
    local log_file
    local deadline
    local new_devices

    [[ -z "${CLIENT_PID[$client]}" ]] ||
        fail "${client}: Client is already mounted"

    CLIENT_UUID[$client]="$(
        python3 -c 'import uuid; print(uuid.uuid4())'
    )"

    before_file="${TEST_LOGDIR}/${client}-ublk-before.txt"
    after_file="${TEST_LOGDIR}/${client}-ublk-after.txt"
    log_file="${TEST_LOGDIR}/${client}-snapshot-ublk.log"

    list_ublk_devices |
        sed '/^$/d' |
        sort > "${before_file}"

    log "Starting RO client ${client}"
    log "  snapshot=${snapshot_name}"
    log "  client UUID=${CLIENT_UUID[$client]}"

    setsid sudo -E "${NIOVA_UBLK}" \
        -t cp \
        -v "${VDEV_UUID}" \
        -u "${CLIENT_UUID[$client]}" \
        -k "snapshot_name=${snapshot_name}" \
        -q 128 \
        -b 1048576 \
        > "${log_file}" 2>&1 &

    CLIENT_PID[$client]=$!

    deadline=$((SECONDS + UBLK_TIMEOUT))

    while (( SECONDS < deadline )); do

        if ! kill -0 "${CLIENT_PID[$client]}" 2>/dev/null; then

            tail -100 "${log_file}" >&2 || true

            fail "${client}: niova-ublk exited before creating a device"

        fi

        list_ublk_devices |
            sed '/^$/d' |
            sort > "${after_file}"

        new_devices="$(
            comm -13 "${before_file}" "${after_file}"
        )"

        local device_count

        device_count="$(
            printf '%s\n' "${new_devices}" |
                sed '/^$/d' |
                wc -l
        )"

        if [[ "${device_count}" -gt 1 ]]; then

            fail "${client}: Multiple unexpected new ublk devices: ${new_devices}"

        fi

        if [[ "${device_count}" -eq 1 ]]; then

            CLIENT_DEVICE[$client]="${new_devices}"

            if [[ ! -b "${CLIENT_DEVICE[$client]}" ]]; then
                sleep 0.2
                continue
            fi

            [[ "${CLIENT_DEVICE[$client]}" != "${LIVE_DEVICE}" ]] ||
                fail "${client}: Snapshot device is the live device"

            # Verify the kernel reports this device as read-only.
            [[ "$(
                sudo blockdev --getro "${CLIENT_DEVICE[$client]}"
            )" == "1" ]] ||
                fail "${client}: Snapshot device is not read-only"

            printf '%s\n' "${CLIENT_UUID[$client]}" \
                > "${TEST_LOGDIR}/${client}-uuid.txt"

            printf '%s\n' "${CLIENT_PID[$client]}" \
                > "${TEST_LOGDIR}/${client}-pid.txt"

            printf '%s\n' "${CLIENT_DEVICE[$client]}" \
                > "${TEST_LOGDIR}/${client}-device.txt"

            log "${client} mounted successfully"
            log "  UUID=${CLIENT_UUID[$client]}"
            log "  PID=${CLIENT_PID[$client]}"
            log "  device=${CLIENT_DEVICE[$client]}"

            return 0

        fi

        sleep 0.2

    done

    tail -100 "${log_file}" >&2 || true

    fail "${client}: Timed out waiting for snapshot device"
}

# ------------------------------------------------------------
# Helper: Stop only the specified RO client.
#
# Do not use pkill niova-ublk because that would also
# terminate the other RO client and the live RW client.
# ------------------------------------------------------------

stop_ro_client()
{
    local client="$1"

    local pid="${CLIENT_PID[$client]}"
    local device="${CLIENT_DEVICE[$client]}"
    local deadline

    [[ -n "${pid}" ]] || return 0

    log "Stopping RO client ${client}: pid=${pid}, device=${device}"

    if kill -0 "${pid}" 2>/dev/null; then

        sudo kill -TERM -- "-${pid}" 2>/dev/null ||
            sudo kill -TERM "${pid}" 2>/dev/null ||
            true

        deadline=$((SECONDS + 10))

        while kill -0 "${pid}" 2>/dev/null &&
              (( SECONDS < deadline )); do

            sleep 0.2

        done

        # Use SIGKILL only as a cleanup fallback.
        # Return failure because normal unmount did not succeed.
        if kill -0 "${pid}" 2>/dev/null; then

            log "${client}: Graceful stop timed out"

            sudo kill -KILL -- "-${pid}" 2>/dev/null ||
                sudo kill -KILL "${pid}" 2>/dev/null ||
                true

            return 1

        fi

    fi

    wait "${pid}" 2>/dev/null || true

    # Process termination alone does not prove the ublk
    # device has been removed.
    if [[ -n "${device}" ]]; then

        deadline=$((SECONDS + UBLK_TIMEOUT))

        while [[ -e "${device}" ]]; do

            if (( SECONDS >= deadline )); then

                log "${client}: Device still exists: ${device}" >&2

                return 1

            fi

            sleep 0.2

        done

    fi

    CLIENT_PID[$client]=""
    CLIENT_DEVICE[$client]=""

    log "${client} successfully unmounted"
}

# ------------------------------------------------------------
# Cleanup only the clients created by this test.
# ------------------------------------------------------------

cleanup_ro_clients()
{
    local rc=$?

    trap - EXIT

    stop_ro_client C2 || true
    stop_ro_client C1 || true

    exit "${rc}"
}

trap cleanup_ro_clients EXIT

trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------
# Helper: Generate three deterministic 1 MiB patterns.
# ------------------------------------------------------------

generate_patterns()
{
    python3 - \
        "${PATTERN_A}" \
        "${PATTERN_B}" \
        "${PATTERN_C}" <<'PY'
import sys

for path, pattern in zip(
    sys.argv[1:],
    (b"A", b"B", b"C")
):
    with open(path, "wb") as f:
        f.write(pattern * 1024 * 1024)
PY

    A_HASH="$(sha256sum "${PATTERN_A}" | awk '{print $1}')"
    B_HASH="$(sha256sum "${PATTERN_B}" | awk '{print $1}')"
    C_HASH="$(sha256sum "${PATTERN_C}" | awk '{print $1}')"

    [[ "${A_HASH}" != "${B_HASH}" &&
       "${A_HASH}" != "${C_HASH}" &&
       "${B_HASH}" != "${C_HASH}" ]] ||
        fail "Data patterns are not distinct"

    log "Pattern A SHA-256: ${A_HASH}"
    log "Pattern B SHA-256: ${B_HASH}"
    log "Pattern C SHA-256: ${C_HASH}"
}

# ------------------------------------------------------------
# Helper: Write one pattern to the live RW device.
# ------------------------------------------------------------

write_pattern()
{
    local source_file="$1"

    require_block_device "${LIVE_DEVICE}"

    sudo timeout \
        --kill-after=5s \
        "${IO_TIMEOUT}s" \
        dd \
        if="${source_file}" \
        of="${LIVE_DEVICE}" \
        bs=1M \
        seek="${TEST_OFFSET}" \
        count=1 \
        oflag=direct \
        conv=notrunc,fsync \
        status=none ||
        fail "Write failed for ${source_file}"

    log "Written $(basename "${source_file}") to ${LIVE_DEVICE}"
}

# ------------------------------------------------------------
# Helper: Calculate SHA-256 of the test region.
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
# Helper: Verify a device contains the expected data.
# ------------------------------------------------------------

verify_data()
{
    local device="$1"
    local expected_hash="$2"
    local tag="$3"

    local actual_hash

    actual_hash="$(region_hash "${device}")" ||
        fail "${tag}: Read or checksum calculation failed"

    log "${tag}: device=${device}"
    log "${tag}: expected=${expected_hash}"
    log "${tag}: actual=${actual_hash}"

    [[ "${actual_hash}" == "${expected_hash}" ]] ||
        fail "${tag}: Data checksum mismatch"

    log "${tag}: Data verification succeeded"
}

# ------------------------------------------------------------
# Helper: Verify CP still reports the original snapshot
# as applied, with the same snapshot ID.
# ------------------------------------------------------------

verify_snapshot_applied()
{
    local tag="$1"

    cp_login

    wait_for_snapshot_applied \
        "${SNAPSHOT_S1}" \
        "${S1_ID}" \
        "${tag}"

    [[ "${LAST_CP_SNAPSHOT_ID}" == "${S1_ID}" ]] ||
        fail "${tag}: Snapshot ID changed"
}

# ------------------------------------------------------------
# Helper: Retrieve and validate the CP snapshot list.
# ------------------------------------------------------------

get_cp_snapshot_list()
{
    local response_file="$1"

    curl \
        --fail \
        --silent \
        --show-error \
        --max-time 15 \
        --header "Authorization: Bearer ${CP_TOKEN}" \
        --get \
        --data-urlencode "vdev_id=${VDEV_UUID}" \
        "${MDSVC_API_URL}/api/snapshot/list" \
        > "${response_file}" ||
        fail "Unable to retrieve CP snapshot list"

    python3 - "${response_file}" "${VDEV_UUID}" <<'PY'
import json
import sys

path, expected_vdev = sys.argv[1:]

with open(path) as f:
    response = json.load(f)

if response.get("status") != 0:
    raise SystemExit(f"Unexpected CP status: {response}")

payload = response.get("payload")

if not isinstance(payload, dict):
    raise SystemExit("Missing CP snapshot list payload")

if payload.get("vdev_id") != expected_vdev:
    raise SystemExit(f"Unexpected VDEV: {payload}")

if not isinstance(payload.get("snapshots"), list):
    raise SystemExit("CP snapshots field is not an array")
PY
}

# ------------------------------------------------------------
# Helper: Retrieve snapshot count from a validated CP list.
# ------------------------------------------------------------

cp_snapshot_count()
{
    local response_file="$1"

    python3 - "${response_file}" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    response = json.load(f)

print(len(response["payload"]["snapshots"]))
PY
}

# ------------------------------------------------------------
# Helper: Wait for complete asynchronous snapshot removal.
#
# GET /api/snapshot/list includes deleting snapshots.
# Therefore, wait until the snapshot list is empty rather
# than relying on a normal lookup returning not-found.
# ------------------------------------------------------------

wait_for_snapshot_deleted()
{
    local response_file="${TEST_LOGDIR}/s1-delete-cp-list.json"
    local deadline=$((SECONDS + DELETE_TIMEOUT))
    local snapshot_count

    cp_login

    while (( SECONDS < deadline )); do

        get_cp_snapshot_list "${response_file}"

        snapshot_count="$(cp_snapshot_count "${response_file}")"

        log "Waiting for S1 deletion: CP snapshot count=${snapshot_count}"

        if [[ "${snapshot_count}" == "0" ]]; then

            log "CP snapshot list is empty"

            return 0

        fi

        sleep 1

    done

    cat "${response_file}" >&2 || true

    fail "Snapshot deletion did not complete within ${DELETE_TIMEOUT}s"
}

# ------------------------------------------------------------
# Step 1: Verify initial state and generate test data.
# ------------------------------------------------------------

cp_login

INITIAL_LIST="${TEST_LOGDIR}/initial-snapshot-list.json"

get_cp_snapshot_list "${INITIAL_LIST}"

[[ "$(cp_snapshot_count "${INITIAL_LIST}")" == "0" ]] ||
    fail "Expected a fresh VDEV without snapshots"

# The RW device must not itself be read-only.
[[ "$(sudo blockdev --getro "${LIVE_DEVICE}")" == "0" ]] ||
    fail "Live device is unexpectedly read-only"

generate_patterns

# ------------------------------------------------------------
# Step 2: Write pattern A and create S1.
# ------------------------------------------------------------

write_pattern "${PATTERN_A}"

verify_data \
    "${LIVE_DEVICE}" \
    "${A_HASH}" \
    "Live before S1 creation"

snapshot_create "${SNAPSHOT_S1}"

cp_login

wait_for_snapshot_applied \
    "${SNAPSHOT_S1}" \
    "${LAST_CLI_SNAPSHOT_ID}" \
    s1

S1_ID="${LAST_CP_SNAPSHOT_ID}"

printf '%s\n' "${S1_ID}" \
    > "${TEST_LOGDIR}/s1-id.txt"

log "Snapshot S1 applied: id=${S1_ID}"

# ------------------------------------------------------------
# Step 3: Overwrite the live device with pattern B.
#
# Expected:
#   Live = B
#   S1   = A
# ------------------------------------------------------------

write_pattern "${PATTERN_B}"

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live after writing B"

# ------------------------------------------------------------
# Step 4: Mount S1 using read-only client C1.
# ------------------------------------------------------------

start_ro_client C1 "${SNAPSHOT_S1}"

verify_ro_client_alive C1

verify_data \
    "${CLIENT_DEVICE[C1]}" \
    "${A_HASH}" \
    "C1 initial snapshot read"

# ------------------------------------------------------------
# Step 5: Mount S1 using read-only client C2.
#
# C1 must remain mounted while C2 is being started.
# ------------------------------------------------------------

start_ro_client C2 "${SNAPSHOT_S1}"

verify_ro_client_alive C1
verify_ro_client_alive C2

# Verify the mounts are independent.

[[ "${CLIENT_UUID[C1]}" != "${CLIENT_UUID[C2]}" ]] ||
    fail "C1 and C2 have the same client UUID"

[[ "${CLIENT_PID[C1]}" != "${CLIENT_PID[C2]}" ]] ||
    fail "C1 and C2 have the same launch PID"

[[ "${CLIENT_DEVICE[C1]}" != "${CLIENT_DEVICE[C2]}" ]] ||
    fail "C1 and C2 have the same block device"

[[ "${CLIENT_DEVICE[C1]}" != "${LIVE_DEVICE}" ]] ||
    fail "C1 device matches live device"

[[ "${CLIENT_DEVICE[C2]}" != "${LIVE_DEVICE}" ]] ||
    fail "C2 device matches live device"

log "Verified independent snapshot readers"

# Save identities before unmounting either client.

C1_UUID="${CLIENT_UUID[C1]}"
C1_PID="${CLIENT_PID[C1]}"
C1_DEVICE="${CLIENT_DEVICE[C1]}"

C2_UUID="${CLIENT_UUID[C2]}"
C2_PID="${CLIENT_PID[C2]}"
C2_DEVICE="${CLIENT_DEVICE[C2]}"

# ------------------------------------------------------------
# Step 6: Verify both readers return A while simultaneously
# mounted.
#
# Run the two read operations in parallel.
# ------------------------------------------------------------

verify_data \
    "${C1_DEVICE}" \
    "${A_HASH}" \
    "C1 simultaneous read" \
    > "${TEST_LOGDIR}/C1-simultaneous-read.log" 2>&1 &

C1_READ_PID=$!

verify_data \
    "${C2_DEVICE}" \
    "${A_HASH}" \
    "C2 simultaneous read" \
    > "${TEST_LOGDIR}/C2-simultaneous-read.log" 2>&1 &

C2_READ_PID=$!

C1_READ_RC=0
C2_READ_RC=0

wait "${C1_READ_PID}" || C1_READ_RC=$?
wait "${C2_READ_PID}" || C2_READ_RC=$?

cat "${TEST_LOGDIR}/C1-simultaneous-read.log"
cat "${TEST_LOGDIR}/C2-simultaneous-read.log"

[[ "${C1_READ_RC}" == "0" ]] ||
    fail "C1 simultaneous read failed"

[[ "${C2_READ_RC}" == "0" ]] ||
    fail "C2 simultaneous read failed"

verify_ro_client_alive C1
verify_ro_client_alive C2

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live while both RO clients are mounted"

verify_snapshot_applied "s1-two-readers"

# ------------------------------------------------------------
# Step 7: Unmount C1 only.
#
# C2 must remain active with the same UUID, PID and device.
# ------------------------------------------------------------

stop_ro_client C1 ||
    fail "C1 did not unmount gracefully"

[[ ! -e "${C1_DEVICE}" ]] ||
    fail "C1 device still exists after unmount"

verify_ro_client_alive C2

[[ "${CLIENT_UUID[C2]}" == "${C2_UUID}" ]] ||
    fail "C2 UUID changed after stopping C1"

[[ "${CLIENT_PID[C2]}" == "${C2_PID}" ]] ||
    fail "C2 PID changed after stopping C1"

[[ "${CLIENT_DEVICE[C2]}" == "${C2_DEVICE}" ]] ||
    fail "C2 device changed after stopping C1"

log "Stopping C1 did not remove or restart C2"

# ------------------------------------------------------------
# Step 8: Verify C2 continues to return A.
# ------------------------------------------------------------

verify_data \
    "${C2_DEVICE}" \
    "${A_HASH}" \
    "C2 after C1 unmount"

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live after C1 unmount"

verify_snapshot_applied "s1-after-c1-unmount"

# ------------------------------------------------------------
# Step 9: Overwrite live data with pattern C.
#
# Expected:
#   Live = C
#   C2   = A
# ------------------------------------------------------------

write_pattern "${PATTERN_C}"

verify_data \
    "${LIVE_DEVICE}" \
    "${C_HASH}" \
    "Live after writing C"

verify_ro_client_alive C2

# ------------------------------------------------------------
# Step 10: Verify C2 remains unaffected by live writes.
# ------------------------------------------------------------

verify_data \
    "${C2_DEVICE}" \
    "${A_HASH}" \
    "C2 after live overwrite with C"

[[ "${CLIENT_UUID[C2]}" == "${C2_UUID}" ]] ||
    fail "C2 UUID changed after live overwrite"

[[ "${CLIENT_PID[C2]}" == "${C2_PID}" ]] ||
    fail "C2 PID changed after live overwrite"

[[ "${CLIENT_DEVICE[C2]}" == "${C2_DEVICE}" ]] ||
    fail "C2 device changed after live overwrite"

verify_snapshot_applied "s1-after-live-overwrite"

# ------------------------------------------------------------
# Step 11: Unmount C2.
# ------------------------------------------------------------

stop_ro_client C2 ||
    fail "C2 did not unmount gracefully"

[[ ! -e "${C1_DEVICE}" ]] ||
    fail "C1 device unexpectedly exists"

[[ ! -e "${C2_DEVICE}" ]] ||
    fail "C2 device still exists after unmount"

require_block_device "${LIVE_DEVICE}"

verify_data \
    "${LIVE_DEVICE}" \
    "${C_HASH}" \
    "Live after both RO clients unmount"

# ------------------------------------------------------------
# Step 12: Delete S1 after both RO clients have unmounted.
# ------------------------------------------------------------

log "Deleting S1 after all RO clients have unmounted"

sudo -E timeout \
    --kill-after=5s \
    "${DELETE_TIMEOUT}s" \
    "${NIOVA_SNAPSHOT}" \
    --vdev "${VDEV_UUID}" \
    --op delete \
    --snapshot-id "${S1_ID}" \
    --keep \
    2>&1 | tee "${TEST_LOGDIR}/s1-delete.log"

# Wait for asynchronous deletion to complete.

wait_for_snapshot_deleted

# ------------------------------------------------------------
# Step 13: Verify lookup of deleted snapshot fails.
# ------------------------------------------------------------

if snapshot_lookup "${SNAPSHOT_S1}" \
    > "${TEST_LOGDIR}/s1-deleted-lookup.log" 2>&1; then

    fail "Lookup unexpectedly succeeded for deleted S1"

fi

# ------------------------------------------------------------
# Step 14: Verify final live data remains C.
# ------------------------------------------------------------

verify_data \
    "${LIVE_DEVICE}" \
    "${C_HASH}" \
    "Final live data after S1 deletion"

# ------------------------------------------------------------
# Step 15: Report successful execution.
# ------------------------------------------------------------

cat <<EOF
PASS: snapshot multiple RO clients test
  vdev:                    ${VDEV_UUID}
  snapshot:                ${SNAPSHOT_S1}
  snapshot ID:             ${S1_ID}
  live device:             ${LIVE_DEVICE}

  C1 UUID:                 ${C1_UUID}
  C1 PID:                  ${C1_PID}
  C1 device:               ${C1_DEVICE}

  C2 UUID:                 ${C2_UUID}
  C2 PID:                  ${C2_PID}
  C2 device:               ${C2_DEVICE}

  independent UUIDs:       verified
  independent processes:   verified
  independent devices:     verified
  read-only devices:       verified

  C1 initial data:         A
  C2 initial data:         A
  simultaneous reads:      passed

  C2 after C1 unmount:     A
  C2 after live overwrite: A
  C2 identity:             unchanged

  C1 unmount:              successful
  C2 unmount:              successful
  S1 deletion:             completed
  CP snapshot count:       0

  final live data:         C
  pattern A SHA-256:       ${A_HASH}
  pattern B SHA-256:       ${B_HASH}
  pattern C SHA-256:       ${C_HASH}
EOF