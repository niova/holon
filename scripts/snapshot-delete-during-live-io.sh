#!/usr/bin/env bash
# Delete S1 and S2 while fio writes to the live VDEV; retain S3.
set -euo pipefail
: "${VDEV_UUID:?}" "${LIVE_DEVICE:?}" "${NIOVA_SNAPSHOT:?}" "${NIOVA_UBLK:?}" "${TEST_LOGDIR:?}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

SNAPSHOT_S1="${SNAPSHOT_S1:-live-io-s1}"
SNAPSHOT_S2="${SNAPSHOT_S2:-live-io-s2}"
SNAPSHOT_S3="${SNAPSHOT_S3:-live-io-s3}"
MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-4000}"
MYSQL_USER="${MYSQL_USER:-root}"
FIO_RUNTIME="${FIO_RUNTIME:-240}"
FIO_RATE_IOPS="${FIO_RATE_IOPS:-2000}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
IO_TIMEOUT="${IO_TIMEOUT:-90}"
MARKER_OFFSET=0
FIXED_OFFSET=64
FIO_OFFSET=2048
FIO_SIZE=512
FIO_PID=""
FIO_JSON="${TEST_LOGDIR}/background-fio.json"
DB_SCHEMA=""
S1_ID=""; S2_ID=""; S3_ID=""

cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n "${FIO_PID}" ]]; then
        sudo kill -TERM -- "-${FIO_PID}" 2>/dev/null || true
        sleep 1
        sudo kill -KILL -- "-${FIO_PID}" 2>/dev/null || true
        wait "${FIO_PID}" 2>/dev/null || true
    fi
    stop_snapshot_mount || true
    exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for cmd in "${NIOVA_SNAPSHOT}" "${NIOVA_UBLK}" mysql python3 fio curl dd sha256sum timeout setsid blockdev; do
    require_command "${cmd}"
done
require_block_device "${LIVE_DEVICE}"
[[ "${LIVE_DEVICE}" == /dev/ublkb* ]] || fail "Unexpected live device"
[[ "${VDEV_UUID}" =~ ^[0-9a-fA-F-]{36}$ ]] || fail "Invalid VDEV UUID"
[[ "${FIO_RUNTIME}" =~ ^[1-9][0-9]*$ && "${FIO_RATE_IOPS}" =~ ^[1-9][0-9]*$ ]] || fail "Invalid fio configuration"
[[ "$(sudo blockdev --getro "${LIVE_DEVICE}")" == 0 ]] || fail "Live device is read-only"
(( $(sudo blockdev --getsize64 "${LIVE_DEVICE}") >= (FIO_OFFSET + FIO_SIZE) * 1048576 )) || fail "VDEV too small for test regions"

mysql_query() {
    timeout 15s mysql --protocol=TCP --host="${MYSQL_HOST}" --port="${MYSQL_PORT}" \
        --user="${MYSQL_USER}" --connect-timeout=5 --batch --skip-column-names --raw "$@"
}
db_query() { mysql_query --database="${DB_SCHEMA}" --execute="$1"; }
resolve_db_schema() {
    local schemas schema count
    local -a matches=()
    schemas="$(mysql_query --execute="SELECT TABLE_SCHEMA FROM information_schema.TABLES WHERE TABLE_NAME='snapshot_delete_event';")"
    while IFS= read -r schema; do
        [[ -n "${schema}" ]] || continue
        count="$(mysql_query --database="${schema}" --execute="SELECT COUNT(*) FROM vdev WHERE id='${VDEV_UUID}';")"
        if [[ "${count}" == 1 ]]; then matches+=("${schema}"); fi
    done <<< "${schemas}"
    [[ "${#matches[@]}" == 1 ]] || fail "Expected exactly one tenant schema"
    DB_SCHEMA="${matches[0]}"
    # Fail early if the cleanup-job schema differs from the expected contract.
    db_query 'SELECT job_type, resource_id, status, completed_at FROM cp_cleanup_job LIMIT 0;' >/dev/null
}

# Fixed 1 MiB data and markers. No fio write can overlap these offsets.
python3 - "${TEST_LOGDIR}" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
for name in ('b', 'm1', 'm2', 'm3', 'm4'):
    pattern = name.encode()
    (p / (name + '.bin')).write_bytes((pattern * (1048576 // len(pattern) + 1))[:1048576])
PY
file_hash() { sha256sum "$1" | awk '{print $1}'; }
write_pattern() {
    sudo timeout --kill-after=5s "${IO_TIMEOUT}s" dd if="${TEST_LOGDIR}/$1.bin" \
        of="${LIVE_DEVICE}" bs=1M seek="$2" count=1 oflag=direct conv=notrunc,fsync status=none
    log "Wrote $1 at $2 MiB"
}
region_hash() {
    local device="$1" offset="$2" count="${3:-1}"
    require_block_device "${device}"
    sudo timeout --kill-after=5s "${IO_TIMEOUT}s" dd if="${device}" bs=1M \
        skip="${offset}" count="${count}" iflag=direct,fullblock status=none | sha256sum | awk '{print $1}'
}
verify_pattern() {
    local device="$1" pattern="$2" offset="$3" tag="$4" actual expected
    actual="$(region_hash "${device}" "${offset}")" || fail "${tag}: read failed"
    expected="$(file_hash "${TEST_LOGDIR}/${pattern}.bin")"
    [[ "${actual}" == "${expected}" ]] || fail "${tag}: ${pattern} checksum mismatch"
    log "${tag}: ${pattern} verified (${actual})"
}

# Linux block stat field 7 counts sectors written. During deletion no marker
# writes are issued, so progress in this isolated test comes from fio.
written_sectors() { awk '{print $7}' "/sys/class/block/${LIVE_DEVICE##*/}/stat"; }
assert_fio_running() {
    [[ -n "${FIO_PID}" ]] && kill -0 "${FIO_PID}" 2>/dev/null || fail "fio exited before $1"
}
wait_for_write_progress() {
    local before="$1" tag="$2" deadline=$((SECONDS + 15)) now
    while (( SECONDS < deadline )); do
        assert_fio_running "${tag}"
        now="$(written_sectors)"
        if (( now > before )); then
            log "${tag}: live write sectors advanced ${before} -> ${now}"
            return 0
        fi
        sleep 0.2
    done
    fail "${tag}: no live write progress"
}
start_fio() {
    local before
    before="$(written_sectors)"
    setsid sudo fio --name=snapshot-live-io --filename="${LIVE_DEVICE}" \
        --rw=randwrite --bs=4k --offset="${FIO_OFFSET}M" --size="${FIO_SIZE}M" \
        --ioengine=io_uring --iodepth=32 --direct=1 --time_based=1 --runtime="${FIO_RUNTIME}" \
        --rate_iops="${FIO_RATE_IOPS}" --randseed=5001 --verify=none --group_reporting \
        --eta=never --output-format=json >"${FIO_JSON}" 2>"${TEST_LOGDIR}/background-fio.err" &
    FIO_PID=$!
    wait_for_write_progress "${before}" "fio startup"
}
finish_fio() {
    local rc=0
    wait "${FIO_PID}" || rc=$?
    FIO_PID=""
    [[ "${rc}" == 0 ]] || fail "fio failed: rc=${rc}"
    python3 - "${FIO_JSON}" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    jobs = json.load(f)['jobs']
if not jobs or any(j['error'] != 0 or j['write']['io_bytes'] <= 0 for j in jobs):
    raise SystemExit(f'fio job failure or no writes: {jobs}')
print('fio completed successfully; bytes written:', sum(j['write']['io_bytes'] for j in jobs))
PY
}
create_snapshot() {
    local name="$1" tag="$2"
    assert_fio_running "${tag} creation"
    snapshot_create "${name}"
    cp_login
    wait_for_snapshot_applied "${name}" "${LAST_CLI_SNAPSHOT_ID}" "${tag}"
    printf '%s\n' "${LAST_CP_SNAPSHOT_ID}" >"${TEST_LOGDIR}/${tag}-id.txt"
    assert_fio_running "${tag} applied"
}

get_delete_events() {
    local id="$1"
    db_query "SELECT nisd_id, COUNT(*), SUM(expire_at IS NOT NULL),
        SUM(JSON_TYPE(JSON_EXTRACT(params,'$.snapshot_id')) IN ('INTEGER','UNSIGNED INTEGER'))
        FROM nisd_event WHERE action=6
        AND JSON_UNQUOTE(JSON_EXTRACT(params,'$.vdev_id'))='${VDEV_UUID}'
        AND JSON_UNQUOTE(JSON_EXTRACT(params,'$.snapshot_id'))='${id}'
        GROUP BY nisd_id ORDER BY nisd_id;"
}
# A completed job must exist, be marked done, and have completed_at set.
# Scope by snapshot resource ID, not by global queue counts.
get_cleanup_jobs() {
    db_query "SELECT COUNT(*), COALESCE(SUM(status=2 AND completed_at IS NOT NULL),0),
        COALESCE(SUM(status=3),0) FROM cp_cleanup_job
        WHERE job_type=6 AND resource_id='${VDEV_UUID}:$1';"
}
wait_for_delete() {
    local id="$1" tag="$2" deadline=$((SECONDS + DELETE_TIMEOUT))
    local rows tracking events nisd_id total ack numeric all_acked actual_nisds jobs done failed
    while (( SECONDS < deadline )); do
        assert_fio_running "${tag} deletion completion"
        rows="$(db_query "SELECT COUNT(*) FROM snapshot WHERE vdev_id='${VDEV_UUID}' AND snapshot_id=${id};")"
        tracking="$(db_query "SELECT COUNT(*) FROM snapshot_delete_event WHERE vdev_id='${VDEV_UUID}' AND snapshot_id=${id};")"
        events="$(get_delete_events "${id}")"
        IFS=$'\t' read -r jobs done failed <<< "$(get_cleanup_jobs "${id}")"
        [[ "${failed}" == 0 ]] || fail "${tag}: snapshot cleanup job failed"
        all_acked=1
        actual_nisds="$(printf '%s\n' "${events}" | cut -f1)"
        if [[ -z "${events}" || "${actual_nisds}" != "${EXPECTED_NISDS}" ]]; then all_acked=0; fi
        if [[ -n "${events}" ]]; then
            while IFS=$'\t' read -r nisd_id total ack numeric; do
                [[ "${total}" == 1 ]] || fail "${tag}: duplicate Action-6 events for ${nisd_id}"
                [[ "${numeric}" == 1 ]] || fail "${tag}: invalid snapshot ID in event"
                if [[ "${ack}" != 1 ]]; then all_acked=0; fi
            done <<< "${events}"
        fi
        log "${tag}: snapshot=${rows}, tracking=${tracking}, acked=${all_acked}, jobs=${jobs}, done=${done}"
        if [[ "${rows}" == 0 && "${tracking}" == 0 && "${all_acked}" == 1 && "${jobs}" -gt 0 && "${jobs}" == "${done}" ]]; then
            printf '%s\n' "${events}" >"${TEST_LOGDIR}/${tag}-final-delete-events.txt"
            printf '%s\t%s\t%s\n' "${jobs}" "${done}" "${failed}" >"${TEST_LOGDIR}/${tag}-cleanup-jobs.txt"
            return 0
        fi
        sleep 1
    done
    fail "${tag}: asynchronous deletion or cleanup job did not complete"
}
delete_while_writing() {
    local id="$1" tag="$2" before after
    assert_fio_running "${tag} delete request"
    before="$(written_sectors)"
    sudo -E timeout --kill-after=5s "${DELETE_TIMEOUT}s" "${NIOVA_SNAPSHOT}" \
        --vdev "${VDEV_UUID}" --op delete --snapshot-id "${id}" --keep \
        2>&1 | tee "${TEST_LOGDIR}/${tag}-delete.log"
    wait_for_delete "${id}" "${tag}"
    after="$(written_sectors)"
    assert_fio_running "${tag} cleanup finished"
    (( after > before )) || fail "${tag}: no live writes completed during deletion interval"
    log "${tag}: write sectors advanced ${before} -> ${after} during deletion interval"
    printf '%s\t%s\n' "${before}" "${after}" >"${TEST_LOGDIR}/${tag}-write-progress.txt"
}
verify_only_s3() {
    local result
    result="$(db_query "SELECT snapshot_id,state FROM snapshot WHERE vdev_id='${VDEV_UUID}' ORDER BY snapshot_id;")"
    [[ "${result}" == "${S3_ID}"$'\t'applied ]] || fail "Unexpected snapshot rows: ${result}"
}
verify_final_cleanup() {
    local tracking pending id jobs done failed
    verify_only_s3
    tracking="$(db_query "SELECT COUNT(*) FROM snapshot_delete_event WHERE vdev_id='${VDEV_UUID}';")"
    pending="$(db_query "SELECT COUNT(*) FROM nisd_event WHERE action=6 AND expire_at IS NULL AND JSON_UNQUOTE(JSON_EXTRACT(params,'$.vdev_id'))='${VDEV_UUID}';")"
    [[ "${tracking}" == 0 && "${pending}" == 0 ]] || fail "Stale snapshot deletion tracking or unacknowledged events"
    for id in "${S1_ID}" "${S2_ID}"; do
        IFS=$'\t' read -r jobs done failed <<< "$(get_cleanup_jobs "${id}")"
        [[ "${jobs}" -gt 0 && "${jobs}" == "${done}" && "${failed}" == 0 ]] || fail "Cleanup jobs incomplete for ${id}"
    done
}

resolve_db_schema
EXPECTED_NISDS="$(db_query "SELECT DISTINCT nisd_id FROM vdev_chunk WHERE vdev_id='${VDEV_UUID}' ORDER BY nisd_id;")"
[[ -n "${EXPECTED_NISDS}" ]] || fail "No expected NISDs"
[[ "$(db_query "SELECT COUNT(*) FROM snapshot WHERE vdev_id='${VDEV_UUID}';")" == 0 ]] || fail "VDEV already has snapshots"
cp_login
write_pattern b "${FIXED_OFFSET}"
verify_pattern "${LIVE_DEVICE}" b "${FIXED_OFFSET}" initial
start_fio

write_pattern m1 "${MARKER_OFFSET}"
create_snapshot "${SNAPSHOT_S1}" s1
S1_ID="${LAST_CP_SNAPSHOT_ID}"
write_pattern m2 "${MARKER_OFFSET}"
create_snapshot "${SNAPSHOT_S2}" s2
S2_ID="${LAST_CP_SNAPSHOT_ID}"
write_pattern m3 "${MARKER_OFFSET}"
create_snapshot "${SNAPSHOT_S3}" s3
S3_ID="${LAST_CP_SNAPSHOT_ID}"
(( S1_ID < S2_ID && S2_ID < S3_ID )) || fail "Unexpected snapshot ID ordering"
write_pattern m4 "${MARKER_OFFSET}"

# Keep the same S3 mount active across both deletions.
start_snapshot_mount "${SNAPSHOT_S3}" s3-before-delete
[[ "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] || fail "Snapshot returned live device"
[[ "$(sudo blockdev --getro "${RO_DEVICE}")" == 1 ]] || fail "S3 device is not read-only"
verify_pattern "${RO_DEVICE}" m3 "${MARKER_OFFSET}" s3-before-delete
verify_pattern "${RO_DEVICE}" b "${FIXED_OFFSET}" s3-before-delete
S3_HASH="$(region_hash "${RO_DEVICE}" "${FIO_OFFSET}" "${FIO_SIZE}")"
printf '%s\n' "${S3_HASH}" >"${TEST_LOGDIR}/s3-before.sha256"
assert_fio_running "S3 baseline verification"

delete_while_writing "${S1_ID}" s1
delete_while_writing "${S2_ID}" s2
verify_final_cleanup

verify_pattern "${RO_DEVICE}" m3 "${MARKER_OFFSET}" s3-after-delete
verify_pattern "${RO_DEVICE}" b "${FIXED_OFFSET}" s3-after-delete
AFTER_HASH="$(region_hash "${RO_DEVICE}" "${FIO_OFFSET}" "${FIO_SIZE}")"
printf '%s\n' "${AFTER_HASH}" >"${TEST_LOGDIR}/s3-after.sha256"
[[ "${AFTER_HASH}" == "${S3_HASH}" ]] || fail "S3 background-I/O region changed"
assert_fio_running "S3 post-delete verification"
finish_fio
verify_pattern "${LIVE_DEVICE}" m4 "${MARKER_OFFSET}" live-final
verify_pattern "${LIVE_DEVICE}" b "${FIXED_OFFSET}" live-final
verify_pattern "${RO_DEVICE}" m3 "${MARKER_OFFSET}" s3-final
verify_pattern "${RO_DEVICE}" b "${FIXED_OFFSET}" s3-final
[[ "$(region_hash "${RO_DEVICE}" "${FIO_OFFSET}" "${FIO_SIZE}")" == "${S3_HASH}" ]] || fail "S3 changed after fio completed"
RO_DEV_BEFORE="${RO_DEVICE}"
stop_snapshot_mount
end=$((SECONDS + UBLK_TIMEOUT))
while [[ -e "${RO_DEV_BEFORE}" ]]; do
    (( SECONDS < end )) || fail "S3 device did not disappear"
    sleep 0.2
done
verify_final_cleanup
cp_login
wait_for_snapshot_applied "${SNAPSHOT_S3}" "${S3_ID}" s3-final
log "PASS: snapshot delete during live I/O test"