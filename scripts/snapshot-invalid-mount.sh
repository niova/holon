#!/usr/bin/env bash
#
# SNAP-14 / EXT-13: Mount an invalid or deleted snapshot.
#
# Verify:
#   - Mount by nonexistent snapshot name fails.
#   - Mount by nonexistent snapshot ID fails.
#   - A valid snapshot can be mounted by name and ID.
#   - Mount by deleted snapshot ID fails.
#   - Mount by deleted snapshot name fails.
#   - No stale RO devices or local client processes remain.
#   - The original live RW client remains operational.

set -euo pipefail

: "${VDEV_UUID:?VDEV_UUID is required}"
: "${LIVE_DEVICE:?LIVE_DEVICE is required}"
: "${NIOVA_SNAPSHOT:?NIOVA_SNAPSHOT is required}"
: "${NIOVA_UBLK:?NIOVA_UBLK is required}"
: "${TEST_LOGDIR:?TEST_LOGDIR is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SNAPSHOT_TEST_HELPERS="${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

source "${SNAPSHOT_TEST_HELPERS}"

SNAPSHOT_S1="${SNAPSHOT_S1:-invalid-mount-s1}"

INVALID_SNAPSHOT_NAME="nonexistent-$(python3 -c 'import uuid; print(uuid.uuid4())')"
INVALID_SNAPSHOT_ID="${INVALID_SNAPSHOT_ID:-999999999}"

INVALID_MOUNT_TIMEOUT="${INVALID_MOUNT_TIMEOUT:-30}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
IO_TIMEOUT="${IO_TIMEOUT:-60}"
MOUNT_SETTLE_TIME="${MOUNT_SETTLE_TIME:-2}"

MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-4000}"
MYSQL_USER="${MYSQL_USER:-root}"

DB_SCHEMA=""
INITIAL_MOUNT_COUNTER=""
INITIAL_ACTIVE_MOUNTS=""

PATTERN_A="${TEST_LOGDIR}/pattern-a.bin"
PATTERN_B="${TEST_LOGDIR}/pattern-b.bin"
PATTERN_C="${TEST_LOGDIR}/pattern-c.bin"

TEST_OFFSET=0

S1_ID=""
NEGATIVE_MOUNT_PID=""
NEGATIVE_CLIENT_UUID=""
INITIAL_VDEV_MOUNT_METADATA=""

NEGATIVE_TEST_COUNT=0

require_command "${NIOVA_SNAPSHOT}"
require_command "${NIOVA_UBLK}"
require_command python3
require_command curl
require_command dd
require_command sha256sum
require_command timeout
require_command setsid
require_command blockdev
require_command mysql

require_block_device "${LIVE_DEVICE}"

# ------------------------------------------------------------
# Helper: Return the current ublk device inventory.
# ------------------------------------------------------------

get_device_inventory()
{
    list_ublk_devices |
        sed '/^$/d' |
        sort
}

# ------------------------------------------------------------
# Helper: Retrieve the original live client identity.
#
# The common snapshot setup starts one live niova-ublk
# client in an isolated test environment.
# ------------------------------------------------------------

get_live_client_identity()
{
    sudo python3 - <<'PY'
import glob
import json
import os

clients = []

for path in glob.glob("/proc/[0-9]*"):
    try:
        with open(os.path.join(path, "comm")) as f:
            name = f.read().strip()

        if name != "niova-ublk":
            continue

        with open(os.path.join(path, "stat")) as f:
            stat = f.read()

        fields = stat[stat.rfind(")") + 2:].split()

        if fields[0] in ("Z", "X"):
            continue

        clients.append({
            "pid": int(os.path.basename(path)),
            "start_time": fields[19]
        })

    except (FileNotFoundError, ProcessLookupError):
        continue

if len(clients) != 1:
    raise SystemExit(
        f"Expected exactly one live niova-ublk client, "
        f"found {len(clients)}: {clients}"
    )

print(json.dumps(clients[0], sort_keys=True))
PY
}

# ------------------------------------------------------------
# Helper: Verify that the original live client remains active.
#
# Call only when no successful RO mount is active.
# ------------------------------------------------------------

verify_live_client()
{
    local tag="$1"
    local current_identity

    require_block_device "${LIVE_DEVICE}"

    current_identity="$(get_live_client_identity)" ||
        fail "${tag}: Unable to identify original live client"

    [[ "${current_identity}" == "${LIVE_CLIENT_IDENTITY}" ]] ||
        fail "${tag}: Original live client crashed or restarted"

    log "${tag}: Original live RW client remains active"
}

# ------------------------------------------------------------
# Helper: Find niova-ublk processes belonging to a particular
# client UUID.
#
# This detects processes that remain after the launch
# process has exited.
# ------------------------------------------------------------

find_client_processes()
{
    local client_uuid="$1"

    sudo python3 - "${client_uuid}" <<'PY'
import glob
import os
import sys

client_uuid = sys.argv[1].encode()

for path in glob.glob("/proc/[0-9]*"):
    try:
        with open(os.path.join(path, "comm")) as f:
            name = f.read().strip()

        if name != "niova-ublk":
            continue

        with open(os.path.join(path, "cmdline"), "rb") as f:
            args = f.read().split(b"\0")

        if client_uuid in args:
            print(os.path.basename(path))

    except (FileNotFoundError, ProcessLookupError):
        continue
PY
}

# ------------------------------------------------------------
# Helper: Cleanup a failed or unexpected mount attempt.
#
# Only terminate the process group and client UUID created
# by the current negative mount attempt.
# ------------------------------------------------------------

cleanup_negative_mount()
{
    local remaining_pids
    local pid

    if [[ -n "${NEGATIVE_MOUNT_PID}" ]]; then

        sudo kill -TERM -- "-${NEGATIVE_MOUNT_PID}" \
            2>/dev/null || true

        sleep 1

        sudo kill -KILL -- "-${NEGATIVE_MOUNT_PID}" \
            2>/dev/null || true

        wait "${NEGATIVE_MOUNT_PID}" 2>/dev/null || true

    fi

    if [[ -n "${NEGATIVE_CLIENT_UUID}" ]]; then

        remaining_pids="$(
            find_client_processes "${NEGATIVE_CLIENT_UUID}"
        )" || true

        for pid in ${remaining_pids}; do

            sudo kill -TERM "${pid}" 2>/dev/null || true

        done

        sleep 1

        remaining_pids="$(
            find_client_processes "${NEGATIVE_CLIENT_UUID}"
        )" || true

        for pid in ${remaining_pids}; do

            sudo kill -KILL "${pid}" 2>/dev/null || true

        done

    fi

    NEGATIVE_MOUNT_PID=""
    NEGATIVE_CLIENT_UUID=""
}

# ------------------------------------------------------------
# Cleanup test-owned mount processes on exit.
# ------------------------------------------------------------

cleanup()
{
    local rc=$?

    trap - EXIT

    cleanup_negative_mount || true
    stop_snapshot_mount || true

    exit "${rc}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------
# Helper: Generate deterministic data patterns.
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
        fail "Generated patterns are not distinct"

    log "Pattern A SHA-256: ${A_HASH}"
    log "Pattern B SHA-256: ${B_HASH}"
    log "Pattern C SHA-256: ${C_HASH}"
}

# ------------------------------------------------------------
# Helper: Write one pattern to the live RW device.
# ------------------------------------------------------------

write_pattern()
{
    local pattern_file="$1"

    require_block_device "${LIVE_DEVICE}"

    sudo timeout \
        --kill-after=5s \
        "${IO_TIMEOUT}s" \
        dd \
        if="${pattern_file}" \
        of="${LIVE_DEVICE}" \
        bs=1M \
        seek="${TEST_OFFSET}" \
        count=1 \
        oflag=direct \
        conv=notrunc,fsync \
        status=none ||
        fail "Live write failed: ${pattern_file}"

    log "Written $(basename "${pattern_file}") to ${LIVE_DEVICE}"
}

# ------------------------------------------------------------
# Helper: Calculate the checksum of the test region.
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
# Helper: Verify device data.
# ------------------------------------------------------------

verify_data()
{
    local device="$1"
    local expected_hash="$2"
    local tag="$3"

    local actual_hash

    actual_hash="$(region_hash "${device}")" ||
        fail "${tag}: Read operation failed"

    log "${tag}: device=${device}"
    log "${tag}: expected=${expected_hash}"
    log "${tag}: actual=${actual_hash}"

    [[ "${actual_hash}" == "${expected_hash}" ]] ||
        fail "${tag}: Data checksum mismatch"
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
# Helper: Retrieve the number of snapshots in a validated
# CP snapshot list.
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
# Helper: Confirm an invalid or deleted snapshot reference
# returns HTTP 404 and StatusNotFound=300.
# ------------------------------------------------------------

verify_snapshot_not_found()
{
    local selector="$1"
    local value="$2"
    local tag="$3"

    local response_file
    local http_status
    local cp_status

    response_file="${TEST_LOGDIR}/${tag}-cp-lookup.json"

    http_status="$(
        curl \
            --silent \
            --show-error \
            --max-time 15 \
            --output "${response_file}" \
            --write-out '%{http_code}' \
            --header "Authorization: Bearer ${CP_TOKEN}" \
            --get \
            --data-urlencode "vdev_id=${VDEV_UUID}" \
            --data-urlencode "${selector}=${value}" \
            "${MDSVC_API_URL}/api/snapshot"
    )" ||
        fail "${tag}: CP lookup request failed"

    [[ "${http_status}" == "404" ]] ||
        fail "${tag}: Expected HTTP 404, got ${http_status}"

    cp_status="$(
        json_get_field status < "${response_file}"
    )" ||
        fail "${tag}: Missing CP application status"

    [[ "${cp_status}" == "300" ]] ||
        fail "${tag}: Expected StatusNotFound=300, got ${cp_status}"

    log "${tag}: CP confirmed snapshot reference does not exist"
}

# ------------------------------------------------------------
# Execute a TiDB query.
# ------------------------------------------------------------

mysql_query()
{
    mysql \
        --protocol=TCP \
        --host="${MYSQL_HOST}" \
        --port="${MYSQL_PORT}" \
        --user="${MYSQL_USER}" \
        --connect-timeout=5 \
        --batch \
        --skip-column-names \
        --raw \
        "$@"
}

db_query()
{
    mysql_query \
        --database="${DB_SCHEMA}" \
        --execute="$1"
}

# ------------------------------------------------------------
# Resolve the tenant database containing the test VDEV.
# ------------------------------------------------------------

resolve_db_schema()
{
    local schemas schema count
    local matches=()

    [[ "${VDEV_UUID}" =~ ^[0-9a-fA-F-]{36}$ ]] ||
        fail "Invalid VDEV UUID: ${VDEV_UUID}"

    schemas="$(
        mysql_query --execute="
            SELECT TABLE_SCHEMA
            FROM information_schema.TABLES
            WHERE TABLE_NAME = 'vdev_active_mounts';
        "
    )"

    [[ -n "${schemas}" ]] ||
        fail "No active-mount tracking table found"

    while IFS= read -r schema; do

        [[ -n "${schema}" ]] || continue

        count="$(
            mysql_query \
                --database="${schema}" \
                --execute="
                    SELECT COUNT(*)
                    FROM vdev
                    WHERE id = '${VDEV_UUID}';
                "
        )"

        if [[ "${count}" == "1" ]]; then
            matches+=("${schema}")
        fi

    done <<< "${schemas}"

    [[ "${#matches[@]}" -eq 1 ]] ||
        fail "Expected exactly one tenant schema for ${VDEV_UUID}"

    DB_SCHEMA="${matches[0]}"

    log "Resolved tenant database: ${DB_SCHEMA}"
}

# ------------------------------------------------------------
# Retrieve the current VDEV mount counter.
# ------------------------------------------------------------

get_vdev_mount_counter()
{
    db_query "
        SELECT mount_counter
        FROM vdev
        WHERE id = '${VDEV_UUID}';
    "
}

# ------------------------------------------------------------
# Retrieve VDEV mount metadata.
# ------------------------------------------------------------

get_vdev_mount_metadata()
{
    db_query "
        SELECT
            mount_counter,
            last_mounted_at,
            last_unmounted_at
        FROM vdev
        WHERE id = '${VDEV_UUID}';
    "
}

# ------------------------------------------------------------
# Retrieve all active-mount records belonging to the VDEV.
# ------------------------------------------------------------

get_active_mounts()
{
    db_query "
        SELECT
            mount_counter,
            client_id,
            client_ip_addr,
            mounted_at
        FROM vdev_active_mounts
        WHERE vdev_id = '${VDEV_UUID}'
        ORDER BY mount_counter, client_id;
    "
}

# ------------------------------------------------------------
# Count active records for the current RW mount counter.
# ------------------------------------------------------------

get_current_active_mount_count()
{
    db_query "
        SELECT COUNT(*)
        FROM vdev_active_mounts AS am
        JOIN vdev AS v
          ON v.id = am.vdev_id
         AND v.mount_counter = am.mount_counter
        WHERE v.id = '${VDEV_UUID}';
    "
}

# ------------------------------------------------------------
# Count active-mount records for a particular client UUID.
# ------------------------------------------------------------

get_client_active_mount_count()
{
    local client_uuid="$1"

    [[ "${client_uuid}" =~ ^[0-9a-fA-F-]{36}$ ]] ||
        fail "Invalid client UUID: ${client_uuid}"

    db_query "
        SELECT COUNT(*)
        FROM vdev_active_mounts
        WHERE vdev_id = '${VDEV_UUID}'
          AND client_id = '${client_uuid}';
    "
}

# ------------------------------------------------------------
# Capture the original RW mount state before attempting
# invalid snapshot mounts.
# ------------------------------------------------------------

capture_initial_mount_state()
{
    INITIAL_MOUNT_COUNTER="$(get_vdev_mount_counter)"
    INITIAL_ACTIVE_MOUNTS="$(get_active_mounts)"
    INITIAL_VDEV_MOUNT_METADATA="$(get_vdev_mount_metadata)"

    [[ -n "${INITIAL_VDEV_MOUNT_METADATA}" ]] ||
        fail "Initial VDEV mount metadata is missing"

    printf '%s\n' "${INITIAL_VDEV_MOUNT_METADATA}" \
        > "${TEST_LOGDIR}/initial-vdev-mount-metadata.txt"

    [[ "${INITIAL_MOUNT_COUNTER}" =~ ^[0-9]+$ ]] ||
        fail "Invalid initial VDEV mount counter"

    [[ -n "${INITIAL_ACTIVE_MOUNTS}" ]] ||
        fail "Original RW active-mount record is missing"

    [[ "$(get_current_active_mount_count)" == "1" ]] ||
        fail "Expected exactly one current RW active mount"

    printf '%s\n' "${INITIAL_MOUNT_COUNTER}" \
        > "${TEST_LOGDIR}/initial-mount-counter.txt"

    printf '%s\n' "${INITIAL_ACTIVE_MOUNTS}" \
        > "${TEST_LOGDIR}/initial-active-mounts.txt"

    log "Initial RW mount counter: ${INITIAL_MOUNT_COUNTER}"
    log "Initial active-mount records:"
    printf '%s\n' "${INITIAL_ACTIVE_MOUNTS}"
}

# ------------------------------------------------------------
# Verify that the original RW mount state remains unchanged.
# ------------------------------------------------------------

verify_rw_mount_state()
{
    local tag="$1"

    local current_mount_counter
    local current_active_mounts
    local current_vdev_mount_metadata

    current_mount_counter="$(get_vdev_mount_counter)"
    current_active_mounts="$(get_active_mounts)"

    printf '%s\n' "${current_mount_counter}" \
        > "${TEST_LOGDIR}/${tag}-mount-counter.txt"

    printf '%s\n' "${current_active_mounts}" \
        > "${TEST_LOGDIR}/${tag}-active-mounts.txt"

    log "${tag}: Initial mount counter=${INITIAL_MOUNT_COUNTER}"
    log "${tag}: Current mount counter=${current_mount_counter}"

    [[ "${current_mount_counter}" == "${INITIAL_MOUNT_COUNTER}" ]] ||
        fail "${tag}: RW mount counter changed"

    [[ "${current_active_mounts}" == "${INITIAL_ACTIVE_MOUNTS}" ]] ||
        fail "${tag}: Active-mount records changed"

    [[ "$(get_current_active_mount_count)" == "1" ]] ||
        fail "${tag}: Original current RW active mount is missing"

    current_vdev_mount_metadata="$(get_vdev_mount_metadata)"

    printf '%s\n' "${current_vdev_mount_metadata}" \
        > "${TEST_LOGDIR}/${tag}-vdev-mount-metadata.txt"

    [[ "${current_vdev_mount_metadata}" == \
    "${INITIAL_VDEV_MOUNT_METADATA}" ]] ||
        fail "${tag}: VDEV mount timestamps or counter changed"

    log "${tag}: VDEV mount metadata remains unchanged"

    log "${tag}: Original RW mount state remains unchanged"
}

# ------------------------------------------------------------
# Verify that a rejected snapshot mount did not register
# an active-mount record for the attempted client.
# ------------------------------------------------------------

verify_no_client_attachment()
{
    local client_uuid="$1"
    local tag="$2"
    local attachment_count

    attachment_count="$(
        get_client_active_mount_count "${client_uuid}"
    )"

    printf '%s\n' "${attachment_count}" \
        > "${TEST_LOGDIR}/${tag}-attachment-count.txt"

    [[ "${attachment_count}" == "0" ]] ||
        fail "${tag}: Rejected client has a stale CP active-mount record"

    log "${tag}: No CP active-mount record for client ${client_uuid}"
}

# ------------------------------------------------------------
# Verify that CP explicitly rejects a nonexistent or
# deleted snapshot mount request.
#
# Expected:
#   HTTP status:        200
#   Application status: 300 (StatusNotFound)
#   Error message:      nonempty
#   Mount payload:      absent
# ------------------------------------------------------------

verify_cp_mount_rejected()
{
    local selector="$1"
    local value="$2"
    local client_uuid="$3"
    local tag="$4"

    local request_body
    local response_file
    local http_status

    response_file="${TEST_LOGDIR}/${tag}-cp-mount-response.json"

    cp_login

    request_body="$(
        python3 - \
            "${VDEV_UUID}" \
            "${selector}" \
            "${value}" \
            "${client_uuid}" <<'PY'
import json
import sys

vdev_id, selector, value, client_id = sys.argv[1:]

body = {
    "vdev_id": vdev_id,
    "client_id": client_id,
    "read_only": 1,
    "snapshot_id": 0,
    "snapshot_name": ""
}

if selector == "snapshot_id":
    body["snapshot_id"] = int(value)

    if body["snapshot_id"] <= 0:
        raise SystemExit("Expected a positive snapshot ID")

elif selector == "snapshot_name":
    body["snapshot_name"] = value

else:
    raise SystemExit(f"Unsupported snapshot selector: {selector}")

print(json.dumps(body))
PY
    )" ||
        fail "${tag}: Failed to construct CP mount request"

    printf '%s\n' "${request_body}" \
        > "${TEST_LOGDIR}/${tag}-cp-mount-request.json"

    http_status="$(
        curl \
            --silent \
            --show-error \
            --max-time 15 \
            --request POST \
            --header "Authorization: Bearer ${CP_TOKEN}" \
            --header "Content-Type: application/json" \
            --data "${request_body}" \
            --output "${response_file}" \
            --write-out '%{http_code}' \
            "${MDSVC_API_URL}/api/vdev/mount"
    )" ||
        fail "${tag}: CP mount request failed"

    printf '%s\n' "${http_status}" \
        > "${TEST_LOGDIR}/${tag}-cp-mount-http-status.txt"

    [[ "${http_status}" == "200" ]] ||
        fail "${tag}: Expected HTTP 200, got ${http_status}"

    python3 - "${response_file}" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    response = json.load(f)

if response.get("status") != 300:
    raise SystemExit(
        f"Expected StatusNotFound=300, got {response}"
    )

error = response.get("error")

if not isinstance(error, str) or not error.strip():
    raise SystemExit(
        f"Missing explicit mount rejection error: {response}"
    )

if response.get("payload") is not None:
    raise SystemExit(
        f"Rejected mount unexpectedly returned a payload: {response}"
    )

print(f"CP mount rejection verified: {error}")
PY

    log "${tag}: CP mount rejected with StatusNotFound=300"
}

# ------------------------------------------------------------
# Helper: Verify that an invalid snapshot cannot be mounted.
#
# Expected:
#   - niova-ublk exits with a nonzero status.
#   - niova-ublk does not crash or hang.
#   - No new ublk device is observed.
#   - No local process remains for the attempted client UUID.
#   - Existing ublk devices remain unchanged.
#   - Original live RW client remains active.
#
# Usage:
#   expect_mount_failure snapshot_name NAME TAG
#   expect_mount_failure snapshot_id ID TAG
# ------------------------------------------------------------

expect_mount_failure()
{
    local selector="$1"
    local value="$2"
    local tag="$3"

    local before_inventory
    local after_inventory
    local log_file
    local deadline
    local rc
    local remaining_pids

    before_inventory="$(get_device_inventory)"

    printf '%s\n' "${before_inventory}" \
        > "${TEST_LOGDIR}/${tag}-devices-before.txt"

    NEGATIVE_CLIENT_UUID="$(
        python3 -c 'import uuid; print(uuid.uuid4())'
    )"

    printf '%s\n' "${NEGATIVE_CLIENT_UUID}" \
        > "${TEST_LOGDIR}/${tag}-client-uuid.txt"

    log_file="${TEST_LOGDIR}/${tag}-mount.log"

    log "${tag}: Attempting invalid snapshot mount"
    log "${tag}: selector=${selector}"
    log "${tag}: value=${value}"
    log "${tag}: client UUID=${NEGATIVE_CLIENT_UUID}"

    # Verify the expected CP application-level rejection
    # independently of the niova-ublk process.

    verify_cp_mount_rejected \
        "${selector}" \
        "${value}" \
        "${NEGATIVE_CLIENT_UUID}" \
        "${tag}"

    verify_no_client_attachment \
        "${NEGATIVE_CLIENT_UUID}" \
        "${tag}-cp-request"

    verify_rw_mount_state "${tag}-cp-request"

    setsid sudo -E "${NIOVA_UBLK}" \
        -t cp \
        -v "${VDEV_UUID}" \
        -u "${NEGATIVE_CLIENT_UUID}" \
        -k "${selector}=${value}" \
        -q 128 \
        -b 1048576 \
        > "${log_file}" 2>&1 &

    NEGATIVE_MOUNT_PID=$!

    deadline=$((SECONDS + INVALID_MOUNT_TIMEOUT))

    # Observe the device inventory while waiting for the
    # rejected mount process to exit.

    while kill -0 "${NEGATIVE_MOUNT_PID}" 2>/dev/null; do

        after_inventory="$(get_device_inventory)"

        if [[ "${after_inventory}" != "${before_inventory}" ]]; then

            printf '%s\n' "${after_inventory}" \
                > "${TEST_LOGDIR}/${tag}-unexpected-devices.txt"

            fail "${tag}: Device inventory changed during invalid mount"

        fi

        if (( SECONDS >= deadline )); then

            tail -100 "${log_file}" >&2 || true

            fail "${tag}: Invalid mount attempt did not exit"

        fi

        sleep 0.2

    done

    rc=0

    wait "${NEGATIVE_MOUNT_PID}" || rc=$?

    NEGATIVE_MOUNT_PID=""

    printf '%s\n' "${rc}" \
        > "${TEST_LOGDIR}/${tag}-mount-rc.txt"

    cat "${log_file}"

    log "${tag}: Mount command returned rc=${rc}"

    # A successful exit is not an explicit mount rejection.

    [[ "${rc}" -ne 0 ]] ||
        fail "${tag}: Invalid snapshot mount returned success"

    # Reject execution failures, timeout-like return codes,
    # and conventional signal-derived exit statuses.

    [[ "${rc}" -lt 124 ]] ||
        fail "${tag}: Mount utility crashed or failed to execute: rc=${rc}"

    # Preserve an explicit diagnostic from the mount utility.

    [[ -s "${log_file}" ]] ||
        fail "${tag}: Mount rejection produced no diagnostic output"

    # Allow asynchronous cleanup to settle.

    sleep "${MOUNT_SETTLE_TIME}"

    after_inventory="$(get_device_inventory)"

    printf '%s\n' "${after_inventory}" \
        > "${TEST_LOGDIR}/${tag}-devices-after.txt"

    [[ "${after_inventory}" == "${before_inventory}" ]] ||
        fail "${tag}: Stale or unexpected ublk device remains"

    remaining_pids="$(
        find_client_processes "${NEGATIVE_CLIENT_UUID}"
    )" ||
        fail "${tag}: Unable to inspect client processes"

    [[ -z "${remaining_pids}" ]] ||
        fail "${tag}: Stale client processes remain: ${remaining_pids}"

    # Verify the failed mount did not leave a CP active-mount
    # record associated with the attempted client UUID.

    verify_no_client_attachment \
        "${NEGATIVE_CLIENT_UUID}" \
        "${tag}"

    # Verify the original RW active mount remains unaffected.

    verify_rw_mount_state "${tag}"

    NEGATIVE_CLIENT_UUID=""

    verify_live_client "${tag}"

    NEGATIVE_TEST_COUNT=$((NEGATIVE_TEST_COUNT + 1))

    log "${tag}: Invalid snapshot mount rejected successfully"
    log "${tag}: No stale local client or block device remains"
}

# ------------------------------------------------------------
# Helper: Unmount an existing snapshot and wait for its
# block device to disappear.
# ------------------------------------------------------------

unmount_and_wait()
{
    local device="${RO_DEVICE:-}"
    local deadline

    stop_snapshot_mount

    [[ -n "${device}" ]] || return 0

    deadline=$((SECONDS + UBLK_TIMEOUT))

    while [[ -e "${device}" ]]; do

        (( SECONDS < deadline )) ||
            fail "Snapshot device did not disappear: ${device}"

        sleep 0.2

    done
}

# ------------------------------------------------------------
# Helper: Mount a valid snapshot using its ID.
#
# This positive control ensures that snapshot_id is a valid
# mount selector before testing a deleted snapshot ID.
# ------------------------------------------------------------

start_snapshot_mount_by_id()
{
    local snapshot_id="$1"
    local tag="$2"

    local client_uuid
    local before_file
    local after_file
    local log_file
    local new_devices
    local device_count
    local deadline

    stop_snapshot_mount

    client_uuid="$(
        python3 -c 'import uuid; print(uuid.uuid4())'
    )"

    before_file="${TEST_LOGDIR}/${tag}-devices-before.txt"
    after_file="${TEST_LOGDIR}/${tag}-devices-after.txt"
    log_file="${TEST_LOGDIR}/${tag}-mount.log"

    get_device_inventory > "${before_file}"

    printf '%s\n' "${client_uuid}" \
        > "${TEST_LOGDIR}/${tag}-client-uuid.txt"

    log "Mounting valid snapshot ID ${snapshot_id}"

    setsid sudo -E "${NIOVA_UBLK}" \
        -t cp \
        -v "${VDEV_UUID}" \
        -u "${client_uuid}" \
        -k "snapshot_id=${snapshot_id}" \
        -q 128 \
        -b 1048576 \
        > "${log_file}" 2>&1 &

    RO_LAUNCH_PID=$!
    RO_DEVICE=""

    deadline=$((SECONDS + UBLK_TIMEOUT))

    while (( SECONDS < deadline )); do

        if ! kill -0 "${RO_LAUNCH_PID}" 2>/dev/null; then

            tail -100 "${log_file}" >&2 || true

            fail "Valid snapshot ID mount failed"

        fi

        get_device_inventory > "${after_file}"

        new_devices="$(
            comm -13 "${before_file}" "${after_file}"
        )"

        device_count="$(
            printf '%s\n' "${new_devices}" |
                sed '/^$/d' |
                wc -l
        )"

        [[ "${device_count}" -le 1 ]] ||
            fail "Multiple unexpected ublk devices created"

        if [[ "${device_count}" -eq 1 ]]; then

            RO_DEVICE="${new_devices}"

            require_block_device "${RO_DEVICE}"

            [[ "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] ||
                fail "Snapshot ID mount returned the live device"

            log "Valid snapshot ID mounted as ${RO_DEVICE}"

            return 0

        fi

        sleep 0.2

    done

    tail -100 "${log_file}" >&2 || true

    fail "Timed out mounting valid snapshot ID ${snapshot_id}"
}

# ------------------------------------------------------------
# Helper: Wait for complete asynchronous snapshot deletion.
#
# The CP list endpoint includes snapshots in deleting state.
# Therefore, wait until the list is actually empty.
# ------------------------------------------------------------

wait_for_snapshot_deleted()
{
    local response_file="${TEST_LOGDIR}/s1-delete-cp-list.json"
    local deadline=$((SECONDS + DELETE_TIMEOUT))
    local count

    cp_login

    while (( SECONDS < deadline )); do

        get_cp_snapshot_list "${response_file}"

        count="$(cp_snapshot_count "${response_file}")"

        log "Waiting for deletion: CP snapshot count=${count}"

        if [[ "${count}" == "0" ]]; then

            log "Snapshot deletion completed"

            return 0

        fi

        sleep 1

    done

    cat "${response_file}" >&2 || true

    fail "Snapshot deletion did not complete"
}

# ------------------------------------------------------------
# Verify that a snapshot device is exposed as read-only.
# ------------------------------------------------------------

verify_snapshot_read_only()
{
    local device="$1"
    local tag="$2"
    local read_only

    require_block_device "${device}"

    read_only="$(sudo blockdev --getro "${device}")" ||
        fail "${tag}: Unable to retrieve read-only device state"

    [[ "${read_only}" == "1" ]] ||
        fail "${tag}: Snapshot device is not read-only"

    log "${tag}: Snapshot device is read-only"
}

# ------------------------------------------------------------
# Step 1: Verify initial VDEV and live RW client state.
# ------------------------------------------------------------

cp_login

INITIAL_LIST="${TEST_LOGDIR}/initial-snapshot-list.json"

get_cp_snapshot_list "${INITIAL_LIST}"

[[ "$(cp_snapshot_count "${INITIAL_LIST}")" == "0" ]] ||
    fail "Expected a fresh VDEV with no snapshots"

LIVE_CLIENT_IDENTITY="$(get_live_client_identity)" ||
    fail "Unable to identify original live client"

resolve_db_schema

capture_initial_mount_state

printf '%s\n' "${LIVE_CLIENT_IDENTITY}" \
    > "${TEST_LOGDIR}/live-client-before.json"

INITIAL_DEVICES="$(get_device_inventory)"

printf '%s\n' "${INITIAL_DEVICES}" \
    > "${TEST_LOGDIR}/initial-devices.txt"

generate_patterns

# ------------------------------------------------------------
# Step 2: Attempt mount using a nonexistent snapshot name.
# ------------------------------------------------------------

verify_snapshot_not_found \
    name \
    "${INVALID_SNAPSHOT_NAME}" \
    nonexistent-name

expect_mount_failure \
    snapshot_name \
    "${INVALID_SNAPSHOT_NAME}" \
    nonexistent-name

# ------------------------------------------------------------
# Step 3: Attempt mount using a nonexistent snapshot ID.
# ------------------------------------------------------------

cp_login

verify_snapshot_not_found \
    snapshot_id \
    "${INVALID_SNAPSHOT_ID}" \
    nonexistent-id

expect_mount_failure \
    snapshot_id \
    "${INVALID_SNAPSHOT_ID}" \
    nonexistent-id

# ------------------------------------------------------------
# Verify failed mount attempts did not create CP snapshots.
# ------------------------------------------------------------

get_cp_snapshot_list \
    "${TEST_LOGDIR}/after-invalid-mounts-list.json"

[[ "$(
    cp_snapshot_count \
        "${TEST_LOGDIR}/after-invalid-mounts-list.json"
)" == "0" ]] ||
    fail "Invalid mount attempts created unexpected snapshot records"

# ------------------------------------------------------------
# Step 4: Write pattern A and create S1.
#
# Successful write proves the original live client remains
# operational after the two invalid mount attempts.
# ------------------------------------------------------------

write_pattern "${PATTERN_A}"

verify_data \
    "${LIVE_DEVICE}" \
    "${A_HASH}" \
    "Live after nonexistent snapshot mount attempts"

snapshot_create "${SNAPSHOT_S1}"

cp_login

wait_for_snapshot_applied \
    "${SNAPSHOT_S1}" \
    "${LAST_CLI_SNAPSHOT_ID}" \
    s1

S1_ID="${LAST_CP_SNAPSHOT_ID}"

# ------------------------------------------------------------
# Step 5: Record S1 name and ID.
# ------------------------------------------------------------

printf '%s\n' "${SNAPSHOT_S1}" \
    > "${TEST_LOGDIR}/s1-name.txt"

printf '%s\n' "${S1_ID}" \
    > "${TEST_LOGDIR}/s1-id.txt"

log "Created valid snapshot ${SNAPSHOT_S1}, id=${S1_ID}"

# ------------------------------------------------------------
# Overwrite live data so snapshot reads can be distinguished
# from an accidental read-only mount of the live VDEV.
# ------------------------------------------------------------

write_pattern "${PATTERN_B}"

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live after overwrite before valid snapshot mounts"

# ------------------------------------------------------------
# Step 6: Mount S1 by name and verify pattern A.
# ------------------------------------------------------------

start_snapshot_mount \
    "${SNAPSHOT_S1}" \
    s1-valid-name

[[ "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] ||
    fail "Valid snapshot mount returned the live device"

verify_snapshot_read_only \
    "${RO_DEVICE}" \
    "Valid snapshot mount by name"

verify_data \
    "${RO_DEVICE}" \
    "${A_HASH}" \
    "Valid snapshot mount by name"

verify_rw_mount_state "during-valid-name-mount"

unmount_and_wait

verify_rw_mount_state "after-valid-name-unmount"

verify_live_client "After valid mount by name"

# ------------------------------------------------------------
# Additional positive control:
# Mount the existing snapshot using its ID.
# ------------------------------------------------------------

start_snapshot_mount_by_id \
    "${S1_ID}" \
    s1-valid-id

verify_snapshot_read_only \
    "${RO_DEVICE}" \
    "Valid snapshot mount by ID"

verify_data \
    "${RO_DEVICE}" \
    "${A_HASH}" \
    "Valid snapshot mount by ID"

verify_rw_mount_state "during-valid-id-mount"

unmount_and_wait

verify_rw_mount_state "after-valid-id-unmount"

verify_live_client "After valid mount by ID"

# ------------------------------------------------------------
# Step 7: Delete S1 after both valid mounts are removed.
# ------------------------------------------------------------

[[ "$(get_device_inventory)" == "${INITIAL_DEVICES}" ]] ||
    fail "Unexpected device remains before snapshot deletion"

log "Deleting snapshot ${SNAPSHOT_S1}, id=${S1_ID}"

sudo -E timeout \
    --kill-after=5s \
    "${DELETE_TIMEOUT}s" \
    "${NIOVA_SNAPSHOT}" \
    --vdev "${VDEV_UUID}" \
    --op delete \
    --snapshot-id "${S1_ID}" \
    --keep \
    2>&1 | tee "${TEST_LOGDIR}/s1-delete.log"

# ------------------------------------------------------------
# Step 8: Wait for complete snapshot deletion.
# ------------------------------------------------------------

wait_for_snapshot_deleted

cp_login

verify_snapshot_not_found \
    snapshot_id \
    "${S1_ID}" \
    deleted-id-before-mount

verify_snapshot_not_found \
    name \
    "${SNAPSHOT_S1}" \
    deleted-name-before-mount

# ------------------------------------------------------------
# Step 9: Attempt to mount deleted S1 using its ID.
# ------------------------------------------------------------

expect_mount_failure \
    snapshot_id \
    "${S1_ID}" \
    deleted-id

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live data after deleted snapshot ID mount attempt"

# ------------------------------------------------------------
# Step 10: Attempt to mount deleted S1 using its name.
# ------------------------------------------------------------

expect_mount_failure \
    snapshot_name \
    "${SNAPSHOT_S1}" \
    deleted-name

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Live data after deleted snapshot name mount attempt"

# ------------------------------------------------------------
# Step 11: Verify the live VDEV remains fully operational.
# ------------------------------------------------------------

verify_live_client "Before final live write"

verify_data \
    "${LIVE_DEVICE}" \
    "${B_HASH}" \
    "Final live data before overwrite"

write_pattern "${PATTERN_C}"

verify_data \
    "${LIVE_DEVICE}" \
    "${C_HASH}" \
    "Final live data after overwrite"

verify_live_client "After final live write"

get_live_client_identity \
    > "${TEST_LOGDIR}/live-client-after.json"

# ------------------------------------------------------------
# Step 12: Verify final CP snapshot state.
#
# Invalid mount requests must not recreate S1.
# ------------------------------------------------------------

cp_login

FINAL_LIST="${TEST_LOGDIR}/final-snapshot-list.json"

get_cp_snapshot_list "${FINAL_LIST}"

[[ "$(cp_snapshot_count "${FINAL_LIST}")" == "0" ]] ||
    fail "Invalid mount attempt recreated snapshot metadata"

verify_snapshot_not_found \
    snapshot_id \
    "${S1_ID}" \
    deleted-id-final

verify_snapshot_not_found \
    name \
    "${SNAPSHOT_S1}" \
    deleted-name-final

# ------------------------------------------------------------
# Step 13: Verify no leaked devices or local clients remain.
# ------------------------------------------------------------

FINAL_DEVICES="$(get_device_inventory)"

printf '%s\n' "${FINAL_DEVICES}" \
    > "${TEST_LOGDIR}/final-devices.txt"

[[ "${FINAL_DEVICES}" == "${INITIAL_DEVICES}" ]] ||
    fail "Final ublk device inventory differs from initial state"

[[ "${NEGATIVE_TEST_COUNT}" == "4" ]] ||
    fail "Expected exactly four successful negative mount tests"

verify_live_client "Final client verification"

printf '%s\n' "${NEGATIVE_TEST_COUNT}" \
    > "${TEST_LOGDIR}/negative-test-count.txt"

# ------------------------------------------------------------
# Verify final CP active-mount state.
# ------------------------------------------------------------

verify_rw_mount_state "final"

for tag in \
    nonexistent-name \
    nonexistent-id \
    deleted-id \
    deleted-name; do

    client_uuid="$(
        cat "${TEST_LOGDIR}/${tag}-client-uuid.txt"
    )"

    verify_no_client_attachment \
        "${client_uuid}" \
        "${tag}-final"

done

log "All rejected client UUIDs have no CP active-mount records"

# ------------------------------------------------------------
# Step 14: Report successful execution.
# ------------------------------------------------------------

cat <<EOF
PASS: snapshot invalid mount test
  vdev:                         ${VDEV_UUID}
  live device:                  ${LIVE_DEVICE}

  nonexistent snapshot name:   ${INVALID_SNAPSHOT_NAME}
  nonexistent snapshot ID:     ${INVALID_SNAPSHOT_ID}

  nonexistent name mount:      rejected
  nonexistent ID mount:        rejected

  valid snapshot name:         ${SNAPSHOT_S1}
  valid snapshot ID:           ${S1_ID}

  valid mount by name:         verified
  valid mount by ID:           verified
  valid snapshot data:         A

  snapshot deletion:           completed

  deleted ID mount:            rejected
  deleted name mount:          rejected

  negative mount tests:        ${NEGATIVE_TEST_COUNT}
  stale RO devices:            none
  stale local RO processes:    none

  CP snapshot count:           0
  original RW client:          unchanged
  live data after rejection:   A
  final live write:            succeeded
  final live data:             B

  CP active-mount records:      unchanged
  stale CP active mounts:       none for rejected clients
  initial RW mount counter:     ${INITIAL_MOUNT_COUNTER}
  final RW mount counter:       $(get_vdev_mount_counter)
EOF