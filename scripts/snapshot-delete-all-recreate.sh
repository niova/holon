#!/usr/bin/env bash
#
# SNAP-06: Delete all snapshots and recreate.
#
# Phase 1:
#   Write A, create S1.
#   Write B, create S2.
#   Write C, create S3.
#   Delete S1, S2 and S3 sequentially.
#   Verify deletion events and metadata cleanup.
#   Verify live data remains C.
#
# Phase 2:
#   Verify no previous snapshots remain.
#   Write D, create S4.
#   Overwrite live data with E.
#   Mount S4 and verify D.
#   Verify live data remains E.

set -euo pipefail

: "${VDEV_UUID:?VDEV_UUID is required}"
: "${LIVE_DEVICE:?LIVE_DEVICE is required}"
: "${NIOVA_SNAPSHOT:?NIOVA_SNAPSHOT is required}"
: "${NIOVA_UBLK:?NIOVA_UBLK is required}"
: "${TEST_LOGDIR:?TEST_LOGDIR is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SNAPSHOT_TEST_HELPERS="${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

source "${SNAPSHOT_TEST_HELPERS}"

SNAPSHOT_S1="${SNAPSHOT_S1:-recreate-s1}"
SNAPSHOT_S2="${SNAPSHOT_S2:-recreate-s2}"
SNAPSHOT_S3="${SNAPSHOT_S3:-recreate-s3}"
SNAPSHOT_S4="${SNAPSHOT_S4:-recreate-s4}"

MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-4000}"
MYSQL_USER="${MYSQL_USER:-root}"

DELETE_RETRIES="${DELETE_RETRIES:-90}"

TEST_PHASE="${1:-}"

TEST_OFFSET=0

DB_SCHEMA=""

PATTERN_A="${TEST_LOGDIR}/pattern-a.bin"
PATTERN_B="${TEST_LOGDIR}/pattern-b.bin"
PATTERN_C="${TEST_LOGDIR}/pattern-c.bin"
PATTERN_D="${TEST_LOGDIR}/pattern-d.bin"
PATTERN_E="${TEST_LOGDIR}/pattern-e.bin"

trap stop_snapshot_mount EXIT

require_command "${NIOVA_SNAPSHOT}"
require_command "${NIOVA_UBLK}"
require_command mysql
require_command python3
require_command curl
require_command dd
require_command md5sum

require_block_device "${LIVE_DEVICE}"

# ------------------------------------------------------------
# Execute TiDB queries.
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
# Resolve the tenant database containing the VDEV.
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
            WHERE TABLE_NAME = 'snapshot_delete_event';
        "
    )"

    [[ -n "${schemas}" ]] ||
        fail "No snapshot deletion schema found"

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
# Retrieve the NISDs hosting chunks of the test VDEV.
# ------------------------------------------------------------

get_expected_nisds()
{
    db_query "
        SELECT DISTINCT nisd_id
        FROM vdev_chunk
        WHERE vdev_id = '${VDEV_UUID}'
        ORDER BY nisd_id;
    "
}

# ------------------------------------------------------------
# Retrieve all chunk placements belonging to the test VDEV.
# ------------------------------------------------------------

get_expected_chunk_placements()
{
    db_query "
        SELECT
            nisd_id,
            chunk_idx,
            replica_idx,
            block_type
        FROM vdev_chunk
        WHERE vdev_id = '${VDEV_UUID}'
        ORDER BY nisd_id, chunk_idx, replica_idx;
    "
}

# ------------------------------------------------------------
# Generate five distinct 1 MiB data patterns.
# ------------------------------------------------------------

generate_patterns()
{
    python3 - \
        "${PATTERN_A}" \
        "${PATTERN_B}" \
        "${PATTERN_C}" \
        "${PATTERN_D}" \
        "${PATTERN_E}" <<'PYDATA'
import sys

for path, pattern in zip(
    sys.argv[1:],
    (b"A", b"B", b"C", b"D", b"E")
):
    with open(path, "wb") as f:
        f.write(pattern * 1024 * 1024)
PYDATA

    log "Generated patterns A, B, C, D and E"
}

calculate_pattern_hashes()
{
    A_HASH="$(md5sum "${PATTERN_A}" | awk '{print $1}')"
    B_HASH="$(md5sum "${PATTERN_B}" | awk '{print $1}')"
    C_HASH="$(md5sum "${PATTERN_C}" | awk '{print $1}')"
    D_HASH="$(md5sum "${PATTERN_D}" | awk '{print $1}')"
    E_HASH="$(md5sum "${PATTERN_E}" | awk '{print $1}')"

    [[ "$(
        printf '%s\n' \
            "${A_HASH}" \
            "${B_HASH}" \
            "${C_HASH}" \
            "${D_HASH}" \
            "${E_HASH}" |
            sort -u |
            wc -l
    )" -eq 5 ]] ||
        fail "Data patterns must be distinct"

    log "Pattern A MD5: ${A_HASH}"
    log "Pattern B MD5: ${B_HASH}"
    log "Pattern C MD5: ${C_HASH}"
    log "Pattern D MD5: ${D_HASH}"
    log "Pattern E MD5: ${E_HASH}"
}

# ------------------------------------------------------------
# Write one pattern to the live RW device.
# ------------------------------------------------------------

write_pattern()
{
    local source_file="$1"

    sudo dd \
        if="${source_file}" \
        of="${LIVE_DEVICE}" \
        bs=1M \
        seek="${TEST_OFFSET}" \
        count=1 \
        oflag=direct \
        conv=notrunc,fsync \
        status=none

    log "Written $(basename "${source_file}") to ${LIVE_DEVICE}"
}

# ------------------------------------------------------------
# Calculate the checksum of the test region.
# ------------------------------------------------------------

region_md5()
{
    local device="$1"

    require_block_device "${device}"

    sudo dd \
        if="${device}" \
        bs=1M \
        skip="${TEST_OFFSET}" \
        count=1 \
        iflag=direct,fullblock \
        status=none |
        md5sum |
        awk '{print $1}'
}

# ------------------------------------------------------------
# Verify data on a live or snapshot device.
# ------------------------------------------------------------

verify_data()
{
    local device="$1"
    local expected_hash="$2"
    local tag="$3"
    local actual_hash

    actual_hash="$(region_md5 "${device}")"

    log "${tag}: device=${device}"
    log "${tag}: expected=${expected_hash}"
    log "${tag}: actual=${actual_hash}"

    [[ "${actual_hash}" == "${expected_hash}" ]] ||
        fail "${tag}: Data checksum mismatch"

    log "${tag}: Data verification succeeded"
}

# ------------------------------------------------------------
# Count all snapshots belonging to the test VDEV.
# ------------------------------------------------------------

snapshot_count()
{
    db_query "
        SELECT COUNT(*)
        FROM snapshot
        WHERE vdev_id = '${VDEV_UUID}';
    "
}

# ------------------------------------------------------------
# Count the row for a specific snapshot ID.
# ------------------------------------------------------------

snapshot_row_count()
{
    local snapshot_id="$1"

    db_query "
        SELECT COUNT(*)
        FROM snapshot
        WHERE vdev_id = '${VDEV_UUID}'
          AND snapshot_id = ${snapshot_id};
    "
}

# ------------------------------------------------------------
# Count deletion tracking rows.
#
# Without an ID, count all deletion tracking rows for the VDEV.
# ------------------------------------------------------------

delete_tracking_count()
{
    local snapshot_id="${1:-}"

    if [[ -n "${snapshot_id}" ]]; then

        db_query "
            SELECT COUNT(*)
            FROM snapshot_delete_event
            WHERE vdev_id = '${VDEV_UUID}'
              AND snapshot_id = ${snapshot_id};
        "

    else

        db_query "
            SELECT COUNT(*)
            FROM snapshot_delete_event
            WHERE vdev_id = '${VDEV_UUID}';
        "

    fi
}

# ------------------------------------------------------------
# Retrieve Action-6 deletion events for a snapshot.
#
# Columns:
#   NISD ID
#   Total deletion events
#   Acknowledged events
#   Events with numeric snapshot IDs
# ------------------------------------------------------------

get_delete_events()
{
    local snapshot_id="$1"

    db_query "
        SELECT
            nisd_id,
            COUNT(*),
            SUM(expire_at IS NOT NULL),
            SUM(
                JSON_TYPE(
                    JSON_EXTRACT(params, '$.snapshot_id')
                ) IN ('INTEGER', 'UNSIGNED INTEGER')
            )
        FROM nisd_event
        WHERE action = 6
          AND JSON_UNQUOTE(
                JSON_EXTRACT(params, '$.vdev_id')
              ) = '${VDEV_UUID}'
          AND JSON_UNQUOTE(
                JSON_EXTRACT(params, '$.snapshot_id')
              ) = '${snapshot_id}'
        GROUP BY nisd_id
        ORDER BY nisd_id;
    "
}

# ------------------------------------------------------------
# Count all unacknowledged snapshot deletion events
# for the test VDEV.
# ------------------------------------------------------------

pending_delete_event_count()
{
    db_query "
        SELECT COUNT(*)
        FROM nisd_event
        WHERE action = 6
          AND expire_at IS NULL
          AND JSON_UNQUOTE(
                JSON_EXTRACT(params, '$.vdev_id')
              ) = '${VDEV_UUID}';
    "
}

# ------------------------------------------------------------
# Create a snapshot and wait until CP reports applied.
#
# The resulting snapshot ID is saved to a file.
# ------------------------------------------------------------

create_snapshot_and_wait()
{
    local snapshot_name="$1"
    local tag="$2"

    snapshot_create "${snapshot_name}"

    cp_login

    wait_for_snapshot_applied \
        "${snapshot_name}" \
        "${LAST_CLI_SNAPSHOT_ID}" \
        "${tag}"

    [[ "${LAST_CP_SNAPSHOT_ID}" =~ ^[0-9]+$ ]] ||
        fail "Invalid snapshot ID for ${snapshot_name}"

    printf '%s\n' "${LAST_CP_SNAPSHOT_ID}" \
        > "${TEST_LOGDIR}/${tag}-id.txt"

    log "${snapshot_name} is applied: id=${LAST_CP_SNAPSHOT_ID}"
}

# ------------------------------------------------------------
# Unmount a snapshot and wait until its device disappears.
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
# Mount a snapshot and verify its data.
# ------------------------------------------------------------

verify_snapshot_data()
{
    local snapshot_name="$1"
    local expected_hash="$2"
    local tag="$3"

    start_snapshot_mount "${snapshot_name}" "${tag}"

    [[ "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] ||
        fail "Snapshot mount returned the live RW device"

    verify_data \
        "${RO_DEVICE}" \
        "${expected_hash}" \
        "${tag}"

    unmount_and_wait
}

# ------------------------------------------------------------
# Wait for asynchronous deletion completion.
#
# Requirements:
#   Snapshot row removed.
#   Deletion tracking rows removed.
#   One deletion event per expected NISD.
#   All deletion events acknowledged.
#   Numeric snapshot IDs in event payloads.
# ------------------------------------------------------------

wait_for_snapshot_delete()
{
    local snapshot_id="$1"
    local tag="$2"

    local snapshot_rows tracking_rows
    local event_rows actual_nisds
    local all_acked valid_payloads
    local nisd_id event_count ack_count numeric_count
    local attempt

    for ((attempt=1; attempt<=DELETE_RETRIES; attempt++)); do

        snapshot_rows="$(snapshot_row_count "${snapshot_id}")"

        tracking_rows="$(delete_tracking_count "${snapshot_id}")"

        event_rows="$(get_delete_events "${snapshot_id}")"

        all_acked=1
        valid_payloads=1

        actual_nisds="$(
            printf '%s\n' "${event_rows}" | cut -f1
        )"

        if [[ -n "${event_rows}" ]]; then

            printf '%s\n' "${event_rows}" \
                >> "${TEST_LOGDIR}/${tag}-delete-events.log"

            while IFS=$'\t' read -r \
                nisd_id event_count ack_count numeric_count; do

                [[ "${event_count}" == "1" ]] ||
                    fail "${tag}: Duplicate deletion events for ${nisd_id}"

                [[ "${ack_count}" == "1" ]] ||
                    all_acked=0

                [[ "${numeric_count}" == "1" ]] ||
                    valid_payloads=0

            done <<< "${event_rows}"

        else

            all_acked=0
            valid_payloads=0

        fi

        log "${tag}: attempt=${attempt}"
        log "${tag}: snapshot_rows=${snapshot_rows}"
        log "${tag}: tracking_rows=${tracking_rows}"
        log "${tag}: all_acked=${all_acked}"

        if [[ "${snapshot_rows}" == "0" &&
              "${tracking_rows}" == "0" &&
              "${actual_nisds}" == "${EXPECTED_NISDS}" &&
              "${all_acked}" == "1" &&
              "${valid_payloads}" == "1" ]]; then

            printf '%s\n' "${event_rows}" \
                > "${TEST_LOGDIR}/${tag}-final-delete-events.txt"

            log "${tag}: All deletion events acknowledged"
            log "${tag}: Snapshot row removed"
            log "${tag}: Deletion tracking rows removed"

            return 0

        fi

        sleep 1

    done

    fail "${tag}: Asynchronous deletion did not complete"
}

# ------------------------------------------------------------
# Verify that CP returns StatusNotFound for a deleted snapshot.
# ------------------------------------------------------------

verify_cp_snapshot_not_found()
{
    local selector="$1"
    local value="$2"
    local tag="$3"

    local response_file http_status cp_status

    response_file="${TEST_LOGDIR}/${tag}-lookup-${selector}.json"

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
    )"

    [[ "${http_status}" == "404" ]] ||
        fail "${tag}: Expected HTTP 404, got ${http_status}"

    cp_status="$(json_get_field status < "${response_file}")"

    [[ "${cp_status}" == "300" ]] ||
        fail "${tag}: Expected StatusNotFound=300, got ${cp_status}"

    log "${tag}: Lookup by ${selector} correctly returned not found"
}

# ------------------------------------------------------------
# Verify a deleted snapshot is no longer accessible.
# ------------------------------------------------------------

verify_snapshot_removed()
{
    local snapshot_name="$1"
    local snapshot_id="$2"
    local tag="$3"

    cp_login

    verify_cp_snapshot_not_found \
        snapshot_id \
        "${snapshot_id}" \
        "${tag}"

    verify_cp_snapshot_not_found \
        name \
        "${snapshot_name}" \
        "${tag}"

    if snapshot_lookup "${snapshot_name}" \
        > "${TEST_LOGDIR}/${tag}-deleted-cli-lookup.log" 2>&1; then

        fail "${tag}: CLI lookup succeeded for a deleted snapshot"

    fi

    [[ "$(snapshot_row_count "${snapshot_id}")" == "0" ]] ||
        fail "${tag}: Deleted snapshot row still exists"

    [[ "$(delete_tracking_count "${snapshot_id}")" == "0" ]] ||
        fail "${tag}: Deletion tracking rows still exist"
}

# ------------------------------------------------------------
# Delete a snapshot by ID and wait for full cleanup.
# ------------------------------------------------------------

delete_snapshot_and_wait()
{
    local snapshot_name="$1"
    local snapshot_id="$2"
    local tag="$3"

    [[ "${snapshot_id}" =~ ^[0-9]+$ ]] ||
        fail "${tag}: Invalid snapshot ID"

    [[ "$(snapshot_row_count "${snapshot_id}")" == "1" ]] ||
        fail "${tag}: Snapshot does not exist before deletion"

    [[ "$(delete_tracking_count "${snapshot_id}")" == "0" ]] ||
        fail "${tag}: Unexpected deletion tracking before delete"

    [[ -z "$(get_delete_events "${snapshot_id}")" ]] ||
        fail "${tag}: Unexpected existing deletion events"

    log "Deleting ${snapshot_name}: id=${snapshot_id}"

    sudo -E "${NIOVA_SNAPSHOT}" \
        --vdev "${VDEV_UUID}" \
        --op delete \
        --snapshot-id "${snapshot_id}" \
        --keep \
        2>&1 | tee "${TEST_LOGDIR}/${tag}-delete.log"

    wait_for_snapshot_delete \
        "${snapshot_id}" \
        "${tag}"

    verify_snapshot_removed \
        "${snapshot_name}" \
        "${snapshot_id}" \
        "${tag}"

    log "${snapshot_name} successfully deleted"
}

# ------------------------------------------------------------
# Verify all CP snapshot metadata has been removed.
# ------------------------------------------------------------

verify_empty_snapshot_metadata()
{
    local remaining_snapshots
    local remaining_tracking
    local pending_events

    remaining_snapshots="$(snapshot_count)"
    remaining_tracking="$(delete_tracking_count)"
    pending_events="$(pending_delete_event_count)"

    log "Remaining CP snapshots: ${remaining_snapshots}"
    log "Remaining deletion tracking rows: ${remaining_tracking}"
    log "Pending deletion events: ${pending_events}"

    [[ "${remaining_snapshots}" == "0" ]] ||
        fail "CP database still contains snapshots"

    [[ "${remaining_tracking}" == "0" ]] ||
        fail "Stale snapshot deletion metadata remains"

    [[ "${pending_events}" == "0" ]] ||
        fail "Unacknowledged snapshot deletion events remain"

    log "All CP snapshot metadata cleaned up"
}

# ------------------------------------------------------------
# Phase 1: Create three snapshots and delete all of them.
# ------------------------------------------------------------

delete_all_phase()
{
    rm -f "${TEST_LOGDIR}/delete-all-completed"

    resolve_db_schema

    EXPECTED_NISDS="$(get_expected_nisds)"

    [[ -n "${EXPECTED_NISDS}" ]] ||
        fail "No NISDs found for VDEV ${VDEV_UUID}"

    printf '%s\n' "${EXPECTED_NISDS}" \
        > "${TEST_LOGDIR}/expected-nisds.txt"

    EXPECTED_CHUNK_PLACEMENTS="$(get_expected_chunk_placements)"

    [[ -n "${EXPECTED_CHUNK_PLACEMENTS}" ]] ||
        fail "No chunk placements found for VDEV ${VDEV_UUID}"

    printf '%s\n' "${EXPECTED_CHUNK_PLACEMENTS}" \
        > "${TEST_LOGDIR}/expected-chunk-placements.txt"

    log "Expected VDEV chunk placements:"

    printf '%s\n' "${EXPECTED_CHUNK_PLACEMENTS}"

    verify_empty_snapshot_metadata

    CURRENT_CHUNK_PLACEMENTS="$(get_expected_chunk_placements)"

    printf '%s\n' "${CURRENT_CHUNK_PLACEMENTS}" \
        > "${TEST_LOGDIR}/chunk-placements-after-delete.txt"

    [[ "${CURRENT_CHUNK_PLACEMENTS}" == "${EXPECTED_CHUNK_PLACEMENTS}" ]] ||
        fail "VDEV chunk placements changed after deleting snapshots"

    log "VDEV chunk placements remain unchanged"

    generate_patterns
    calculate_pattern_hashes

    # --------------------------------------------------------
    # Step 1: Write A and create S1.
    # --------------------------------------------------------

    write_pattern "${PATTERN_A}"

    verify_data \
        "${LIVE_DEVICE}" \
        "${A_HASH}" \
        "Live before S1 creation"

    create_snapshot_and_wait "${SNAPSHOT_S1}" s1

    S1_ID="${LAST_CP_SNAPSHOT_ID}"

    # --------------------------------------------------------
    # Step 2: Overwrite with B and create S2.
    # --------------------------------------------------------

    write_pattern "${PATTERN_B}"

    verify_data \
        "${LIVE_DEVICE}" \
        "${B_HASH}" \
        "Live before S2 creation"

    create_snapshot_and_wait "${SNAPSHOT_S2}" s2

    S2_ID="${LAST_CP_SNAPSHOT_ID}"

    # --------------------------------------------------------
    # Step 3: Overwrite with C and create S3.
    # --------------------------------------------------------

    write_pattern "${PATTERN_C}"

    verify_data \
        "${LIVE_DEVICE}" \
        "${C_HASH}" \
        "Live before S3 creation"

    create_snapshot_and_wait "${SNAPSHOT_S3}" s3

    S3_ID="${LAST_CP_SNAPSHOT_ID}"

    [[ "${S1_ID}" -lt "${S2_ID}" &&
       "${S2_ID}" -lt "${S3_ID}" ]] ||
        fail "Snapshot IDs are not monotonically increasing"

    [[ "$(snapshot_count)" == "3" ]] ||
        fail "Expected exactly three snapshots"

    # --------------------------------------------------------
    # Verify all snapshots before deleting them.
    # --------------------------------------------------------

    verify_snapshot_data \
        "${SNAPSHOT_S1}" \
        "${A_HASH}" \
        "s1-before-delete"

    verify_snapshot_data \
        "${SNAPSHOT_S2}" \
        "${B_HASH}" \
        "s2-before-delete"

    verify_snapshot_data \
        "${SNAPSHOT_S3}" \
        "${C_HASH}" \
        "s3-before-delete"

    # --------------------------------------------------------
    # Step 4: Delete S1.
    # Wait for complete deletion before deleting S2.
    # --------------------------------------------------------

    delete_snapshot_and_wait \
        "${SNAPSHOT_S1}" \
        "${S1_ID}" \
        s1

    [[ "$(snapshot_count)" == "2" ]] ||
        fail "Expected two snapshots after deleting S1"

    [[ "$(snapshot_row_count "${S2_ID}")" == "1" ]] ||
        fail "S2 was incorrectly removed"

    [[ "$(snapshot_row_count "${S3_ID}")" == "1" ]] ||
        fail "S3 was incorrectly removed"

    verify_data \
        "${LIVE_DEVICE}" \
        "${C_HASH}" \
        "Live after S1 deletion"

    # --------------------------------------------------------
    # Step 5: Delete S2.
    # --------------------------------------------------------

    delete_snapshot_and_wait \
        "${SNAPSHOT_S2}" \
        "${S2_ID}" \
        s2

    [[ "$(snapshot_count)" == "1" ]] ||
        fail "Expected one snapshot after deleting S2"

    [[ "$(snapshot_row_count "${S3_ID}")" == "1" ]] ||
        fail "S3 was incorrectly removed"

    verify_data \
        "${LIVE_DEVICE}" \
        "${C_HASH}" \
        "Live after S2 deletion"

    # --------------------------------------------------------
    # Step 6: Delete the last snapshot S3.
    # --------------------------------------------------------

    delete_snapshot_and_wait \
        "${SNAPSHOT_S3}" \
        "${S3_ID}" \
        s3

    # --------------------------------------------------------
    # Step 7: Verify all snapshot metadata is removed.
    # --------------------------------------------------------

    verify_empty_snapshot_metadata

    verify_snapshot_removed \
        "${SNAPSHOT_S1}" \
        "${S1_ID}" \
        s1-final

    verify_snapshot_removed \
        "${SNAPSHOT_S2}" \
        "${S2_ID}" \
        s2-final

    verify_snapshot_removed \
        "${SNAPSHOT_S3}" \
        "${S3_ID}" \
        s3-final

    # --------------------------------------------------------
    # Step 8: Verify the live RW device still contains C.
    # --------------------------------------------------------

    verify_data \
        "${LIVE_DEVICE}" \
        "${C_HASH}" \
        "Live after deleting all snapshots"

    touch "${TEST_LOGDIR}/delete-all-completed"

    cat <<EOF
PASS: snapshot delete all phase
  vdev:                   ${VDEV_UUID}
  deleted S1 ID:          ${S1_ID}
  deleted S2 ID:          ${S2_ID}
  deleted S3 ID:          ${S3_ID}
  CP snapshot rows:       0
  delete tracking rows:   0
  pending delete events:  0
  deletion acknowledgements: verified
  live data:              C
EOF
}

# ------------------------------------------------------------
# Phase 2: Recreate a snapshot after deleting all snapshots.
#
# Ansible must verify CP list and NISD count before invoking
# this phase.
# ------------------------------------------------------------

recreate_phase()
{
    [[ -f "${TEST_LOGDIR}/delete-all-completed" ]] ||
        fail "Delete-all phase has not completed"

    resolve_db_schema

    calculate_pattern_hashes

    S1_ID="$(cat "${TEST_LOGDIR}/s1-id.txt")"
    S2_ID="$(cat "${TEST_LOGDIR}/s2-id.txt")"
    S3_ID="$(cat "${TEST_LOGDIR}/s3-id.txt")"

    verify_empty_snapshot_metadata

    verify_data \
        "${LIVE_DEVICE}" \
        "${C_HASH}" \
        "Live before S4 creation"

    # --------------------------------------------------------
    # Step 9: Write D and create S4.
    # --------------------------------------------------------

    write_pattern "${PATTERN_D}"

    verify_data \
        "${LIVE_DEVICE}" \
        "${D_HASH}" \
        "Live before S4 creation"

    create_snapshot_and_wait "${SNAPSHOT_S4}" s4

    S4_ID="${LAST_CP_SNAPSHOT_ID}"

    [[ "$(snapshot_count)" == "1" ]] ||
        fail "Expected exactly one snapshot after recreation"

    [[ "$(snapshot_row_count "${S4_ID}")" == "1" ]] ||
        fail "Recreated S4 is missing"

    # --------------------------------------------------------
    # Step 10: Overwrite the live device with E.
    # --------------------------------------------------------

    write_pattern "${PATTERN_E}"

    verify_data \
        "${LIVE_DEVICE}" \
        "${E_HASH}" \
        "Live after writing E"

    # --------------------------------------------------------
    # Step 11: Mount S4 and verify that it contains D.
    # --------------------------------------------------------

    verify_snapshot_data \
        "${SNAPSHOT_S4}" \
        "${D_HASH}" \
        "s4-after-recreate"

    # --------------------------------------------------------
    # Step 12: Verify live data still contains E.
    # --------------------------------------------------------

    verify_data \
        "${LIVE_DEVICE}" \
        "${E_HASH}" \
        "Live after S4 verification"

    # --------------------------------------------------------
    # Step 13: Verify old snapshot names remain inaccessible.
    #
    # Verify old IDs as well unless snapshot IDs are reused.
    # --------------------------------------------------------

    cp_login

    verify_cp_snapshot_not_found \
        name \
        "${SNAPSHOT_S1}" \
        s1-after-recreate

    verify_cp_snapshot_not_found \
        name \
        "${SNAPSHOT_S2}" \
        s2-after-recreate

    verify_cp_snapshot_not_found \
        name \
        "${SNAPSHOT_S3}" \
        s3-after-recreate

    for old_id in "${S1_ID}" "${S2_ID}" "${S3_ID}"; do

        if [[ "${old_id}" != "${S4_ID}" ]]; then

            verify_cp_snapshot_not_found \
                snapshot_id \
                "${old_id}" \
                "old-${old_id}-after-recreate"

        fi

    done

    # --------------------------------------------------------
    # Step 14: Verify no stale deletion metadata remains.
    # --------------------------------------------------------

    [[ "$(snapshot_count)" == "1" ]] ||
        fail "Unexpected snapshot count after recreation"

    [[ "$(delete_tracking_count)" == "0" ]] ||
        fail "Stale deletion tracking rows remain"

    [[ "$(pending_delete_event_count)" == "0" ]] ||
        fail "Unexpected pending snapshot deletion events"

    cp_login

    wait_for_snapshot_applied \
        "${SNAPSHOT_S4}" \
        "${S4_ID}" \
        s4-final

    # --------------------------------------------------------
    # Verify VDEV chunk placements remain unchanged after
    # recreating a snapshot.
    # --------------------------------------------------------

    EXPECTED_CHUNK_PLACEMENTS="$(
        cat "${TEST_LOGDIR}/expected-chunk-placements.txt"
    )"

    CURRENT_CHUNK_PLACEMENTS="$(get_expected_chunk_placements)"

    printf '%s\n' "${CURRENT_CHUNK_PLACEMENTS}" \
        > "${TEST_LOGDIR}/chunk-placements-after-recreate.txt"

    [[ "${CURRENT_CHUNK_PLACEMENTS}" == "${EXPECTED_CHUNK_PLACEMENTS}" ]] ||
        fail "VDEV chunk placements changed after snapshot recreation"

    log "VDEV chunk placements remain unchanged after recreation"

    cat <<EOF
PASS: snapshot delete all recreate test
  vdev:                   ${VDEV_UUID}
  deleted S1 ID:          ${S1_ID}
  deleted S2 ID:          ${S2_ID}
  deleted S3 ID:          ${S3_ID}
  recreated snapshot:     ${SNAPSHOT_S4}
  recreated snapshot ID:  ${S4_ID}
  recreated state:        applied
  CP snapshot rows:       1
  delete tracking rows:   0
  pending delete events:  0
  S4 data:                D
  Live RW data:           E
EOF
}

# ------------------------------------------------------------
# Execute the requested test phase.
# ------------------------------------------------------------

case "${TEST_PHASE}" in

    delete-all)
        delete_all_phase
        ;;

    recreate)
        recreate_phase
        ;;

    *)
        fail "Usage: $0 {delete-all|recreate}"
        ;;

esac