#!/usr/bin/env bash
# SNAP-15 / EXT-14: a mounted snapshot must reject deletion and retain its data.
# Run only on a fresh, dedicated test VDEV created by tidb_snapshot_setup.yml.
set -euo pipefail

: "${VDEV_UUID:?}" "${LIVE_DEVICE:?}" "${NIOVA_SNAPSHOT:?}" "${NIOVA_UBLK:?}" "${TEST_LOGDIR:?}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

SNAPSHOT_S1="${SNAPSHOT_S1:-mounted-delete-$$}"
MOUNTED_DELETE_POLICY="${MOUNTED_DELETE_POLICY:-reject}"
MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-4000}"
MYSQL_USER="${MYSQL_USER:-root}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-90}"
IO_TIMEOUT="${IO_TIMEOUT:-30}"
READER_RUNTIME="${READER_RUNTIME:-180}"
POST_REJECTION_SECONDS="${POST_REJECTION_SECONDS:-10}"
INVALID_MOUNT_TIMEOUT="${INVALID_MOUNT_TIMEOUT:-30}"
# Adjust only if the local NISD executable has a different process name.
NISD_PROCESS_NAMES="${NISD_PROCESS_NAMES:-nisd,niova-nisd,niova-block,niova-block-nisd}"
# CLI diagnostic text may differ by build. Optional stricter rejection matcher.
MOUNTED_DELETE_ERROR_REGEX="${MOUNTED_DELETE_ERROR_REGEX:-}"
REGION_OFFSET_MIB=64
REGION_SIZE_MIB=16
DB_SCHEMA=""
S1_ID=""
RO_CLIENT_ID=""
MOUNT_PID=""
RO_DEVICE=""
READER_PID=""
READER_STOP="${TEST_LOGDIR}/reader.stop"
READER_COUNT="${TEST_LOGDIR}/reader-count.txt"

cleanup_mount() {
    if [[ -n "${MOUNT_PID}" ]]; then
        if kill -0 "${MOUNT_PID}" 2>/dev/null; then
            sudo kill -TERM -- "-${MOUNT_PID}" 2>/dev/null || true
            local deadline=$((SECONDS + UBLK_TIMEOUT))
            while kill -0 "${MOUNT_PID}" 2>/dev/null && (( SECONDS < deadline )); do
                sleep 0.2
            done
            if kill -0 "${MOUNT_PID}" 2>/dev/null; then
                sudo kill -KILL -- "-${MOUNT_PID}" 2>/dev/null || true
            fi
        fi
        wait "${MOUNT_PID}" 2>/dev/null || true
        MOUNT_PID=""
    fi
    # A launcher can exit while its child remains. Scope fallback cleanup to
    # the UUID created by this test, never to all niova-ublk processes.
    if [[ -n "${RO_CLIENT_ID}" ]] && declare -F process_identity >/dev/null; then
        local pid started remaining
        remaining="$(process_identity niova-ublk "${RO_CLIENT_ID}" 2>/dev/null)" || remaining=""
        while read -r pid started; do
            [[ -n "${pid}" ]] || continue
            sudo kill -TERM "${pid}" 2>/dev/null || true
        done <<< "${remaining}"
        if [[ -n "${remaining}" ]]; then
            sleep 1
            remaining="$(process_identity niova-ublk "${RO_CLIENT_ID}" 2>/dev/null)" || remaining=""
            while read -r pid started; do
                [[ -n "${pid}" ]] || continue
                sudo kill -KILL "${pid}" 2>/dev/null || true
            done <<< "${remaining}"
        fi
    fi
}

cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n "${READER_PID}" ]]; then
        touch "${READER_STOP}"
        wait "${READER_PID}" 2>/dev/null || true
    fi
    cleanup_mount
    exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for cmd in "${NIOVA_SNAPSHOT}" "${NIOVA_UBLK}" mysql python3 curl dd sha256sum timeout setsid blockdev; do
    require_command "${cmd}"
done
[[ "${MOUNTED_DELETE_POLICY}" == reject ]] || fail "Unsupported mounted deletion policy; confirm the contract first"
[[ "${VDEV_UUID}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || fail "Invalid VDEV UUID"
[[ "${SNAPSHOT_S1}" =~ ^[a-zA-Z0-9_-]+$ ]] || fail "Invalid snapshot name"
for value in "${DELETE_TIMEOUT}" "${IO_TIMEOUT}" "${READER_RUNTIME}" "${POST_REJECTION_SECONDS}" "${INVALID_MOUNT_TIMEOUT}" "${UBLK_TIMEOUT}"; do
    [[ "${value}" =~ ^[1-9][0-9]*$ ]] || fail "Invalid timeout: ${value}"
done
(( READER_RUNTIME > DELETE_TIMEOUT + POST_REJECTION_SECONDS + 2 * IO_TIMEOUT )) ||
    fail "Reader runtime is too short for the deletion and verification window"
[[ "${LIVE_DEVICE}" =~ ^/dev/ublkb[0-9]+$ ]] || fail "Unexpected live device"
require_block_device "${LIVE_DEVICE}"
[[ "$(sudo timeout 5s blockdev --getro "${LIVE_DEVICE}")" == 0 ]] || fail "Live device is read-only"
(( $(sudo timeout 5s blockdev --getsize64 "${LIVE_DEVICE}") >= (REGION_OFFSET_MIB + REGION_SIZE_MIB) * 1048576 )) ||
    fail "Live device is too small"

mysql_query() {
    timeout --kill-after=3s 15s mysql --protocol=TCP --host="${MYSQL_HOST}" --port="${MYSQL_PORT}" \
        --user="${MYSQL_USER}" --connect-timeout=5 --batch --skip-column-names --raw "$@"
}
db_query() { mysql_query --database="${DB_SCHEMA}" --execute="$1"; }
resolve_db_schema() {
    local schemas schema count
    local -a matches=()
    schemas="$(mysql_query --execute="SELECT TABLE_SCHEMA FROM information_schema.TABLES WHERE TABLE_NAME='snapshot_active_mounts';")"
    while IFS= read -r schema; do
        [[ -n "${schema}" ]] || continue
        count="$(mysql_query --database="${schema}" --execute="SELECT COUNT(*) FROM vdev WHERE id='${VDEV_UUID}';")"
        [[ "${count}" != 1 ]] || matches+=("${schema}")
    done <<< "${schemas}"
    [[ "${#matches[@]}" == 1 ]] || fail "Expected exactly one tenant schema for test VDEV"
    DB_SCHEMA="${matches[0]}"
    db_query 'SELECT ro_mount_refcnt FROM snapshot LIMIT 0;' >/dev/null
    db_query 'SELECT ro_active_mounts,mount_counter FROM vdev LIMIT 0;' >/dev/null
    db_query 'SELECT snapshot_id,client_id FROM snapshot_active_mounts LIMIT 0;' >/dev/null
    db_query 'SELECT snapshot_id FROM snapshot_delete_event LIMIT 0;' >/dev/null
    db_query 'SELECT job_type,resource_id,status,completed_at FROM cp_cleanup_job LIMIT 0;' >/dev/null
}

snapshot_row() {
    db_query "SELECT state,ro_mount_refcnt FROM snapshot WHERE vdev_id='${VDEV_UUID}' AND snapshot_id=${S1_ID};"
}
attachment_rows() {
    db_query "SELECT client_id FROM snapshot_active_mounts WHERE vdev_id='${VDEV_UUID}' AND snapshot_id=${S1_ID} ORDER BY client_id;"
}
vdev_mount_state() {
    db_query "SELECT mount_counter,ro_active_mounts FROM vdev WHERE id='${VDEV_UUID}';"
}
tracking_count() {
    db_query "SELECT COUNT(*) FROM snapshot_delete_event WHERE vdev_id='${VDEV_UUID}' AND snapshot_id=${S1_ID};"
}
delete_events() {
    db_query "SELECT nisd_id,COUNT(*),SUM(expire_at IS NOT NULL) FROM nisd_event
        WHERE action=6 AND JSON_UNQUOTE(JSON_EXTRACT(params,'$.vdev_id'))='${VDEV_UUID}'
        AND JSON_UNQUOTE(JSON_EXTRACT(params,'$.snapshot_id'))='${S1_ID}'
        GROUP BY nisd_id ORDER BY nisd_id;"
}
cleanup_jobs() {
    db_query "SELECT COUNT(*),COALESCE(SUM(status=2 AND completed_at IS NOT NULL),0),
        COALESCE(SUM(status=3),0) FROM cp_cleanup_job
        WHERE job_type=6 AND resource_id='${VDEV_UUID}:${S1_ID}';"
}
assert_no_delete_side_effects() {
    local tag="$1" tracking events jobs
    tracking="$(tracking_count)"
    events="$(delete_events)"
    jobs="$(cleanup_jobs)"
    printf 'tracking=%s\nevents=%s\njobs=%s\n' "${tracking}" "${events}" "${jobs}" >"${TEST_LOGDIR}/${tag}-deletion-metadata.txt"
    [[ "${tracking}" == 0 && -z "${events}" && "${jobs}" == $'0\t0\t0' ]] ||
        fail "${tag}: rejected deletion created tracking, removal events or cleanup jobs"
}

# Every background read checks the actual bytes against a known SHA256,
# not merely whether the kernel accepted the request.
python3 - "${TEST_LOGDIR}" "${REGION_SIZE_MIB}" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
size = int(sys.argv[2])
for name, value in (("a", 0xAA), ("b", 0xBB)):
    with (p / (name + ".bin")).open("wb") as f:
        for _ in range(size):
            f.write(bytes([value]) * 1048576)
PY
A_HASH="$(sha256sum "${TEST_LOGDIR}/a.bin" | awk '{print $1}')"
B_HASH="$(sha256sum "${TEST_LOGDIR}/b.bin" | awk '{print $1}')"
[[ "${A_HASH}" != "${B_HASH}" ]] || fail "Patterns A and B match"

write_pattern() {
    sudo timeout --kill-after=5s "${IO_TIMEOUT}s" dd if="${TEST_LOGDIR}/$1.bin" of="${LIVE_DEVICE}" \
        bs=1M seek="${REGION_OFFSET_MIB}" count="${REGION_SIZE_MIB}" oflag=direct conv=notrunc,fsync status=none
}
region_hash() {
    sudo timeout --kill-after=5s "${IO_TIMEOUT}s" dd if="$1" bs=1M skip="${REGION_OFFSET_MIB}" \
        count="${REGION_SIZE_MIB}" iflag=direct,fullblock status=none | sha256sum | awk '{print $1}'
}
verify_hash() {
    local device="$1" expected="$2" tag="$3" actual
    actual="$(region_hash "${device}")" || fail "${tag}: read failed"
    printf '%s\n' "${actual}" >"${TEST_LOGDIR}/${tag}.sha256"
    [[ "${actual}" == "${expected}" ]] || fail "${tag}: checksum mismatch, expected=${expected}, got=${actual}"
    log "${tag}: SHA256 verified (${actual})"
}

# PID and Linux process start time detect exit/restart and PID reuse.
# The recipe runs in an isolated environment with one RW client and its NISD.
process_identity() {
    sudo python3 - "$1" "${2:-}" <<'PY'
import pathlib, sys
names = set(sys.argv[1].split(","))
client_id = sys.argv[2].encode()
for p in sorted(pathlib.Path("/proc").glob("[0-9]*"), key=lambda x: int(x.name)):
    try:
        if (p / "comm").read_text().strip() not in names:
            continue
        if client_id and client_id not in (p / "cmdline").read_bytes().split(b"\0"):
            continue
        fields = (p / "stat").read_text().rsplit(")", 1)[1].split()
        if fields[0] not in ("Z", "X"):
            print(p.name, fields[19])
    except (FileNotFoundError, ProcessLookupError):
        continue
PY
}
assert_services_alive() {
    local tag="$1" clients nisd
    clients="$(process_identity niova-ublk)"
    nisd="$(process_identity "${NISD_PROCESS_NAMES}")"
    printf 'ublk:\n%s\nnisd:\n%s\n' "${clients}" "${nisd}" >"${TEST_LOGDIR}/${tag}-processes.txt"
    grep -Fxq "${LIVE_IDENTITY}" <<<"${clients}" || fail "${tag}: original live client exited or restarted"
    [[ "${nisd}" == "${NISD_IDENTITY}" ]] || fail "${tag}: NISD process set changed"
}
device_inventory() {
    local device
    for device in /dev/ublkb*; do
        if [[ -b "${device}" ]]; then printf '%s\n' "${device}"; fi
    done | sort
}
start_mount() {
    local selector="$1" value="$2" tag="$3"
    RO_CLIENT_ID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    printf '%s\n' "${RO_CLIENT_ID}" >"${TEST_LOGDIR}/${tag}-client-id.txt"
    setsid sudo -E "${NIOVA_UBLK}" -t cp -v "${VDEV_UUID}" -u "${RO_CLIENT_ID}" \
        -k "${selector}=${value}" -q 128 -b 1048576 >"${TEST_LOGDIR}/${tag}-mount.log" 2>&1 &
    MOUNT_PID=$!
}
mount_s1() {
    local before current new capacity deadline=$((SECONDS + UBLK_TIMEOUT))
    before="$(device_inventory)"
    start_mount snapshot_name "${SNAPSHOT_S1}" s1
    while (( SECONDS < deadline )); do
        kill -0 "${MOUNT_PID}" 2>/dev/null || fail "S1 mount exited before ready; see s1-mount.log"
        current="$(device_inventory)"
        new="$(comm -13 <(printf '%s\n' "${before}") <(printf '%s\n' "${current}"))"
        if [[ -n "${new}" ]]; then
            [[ "${new}" != *$'\n'* ]] || fail "Multiple unexpected ublk devices"
            if [[ "$(sudo timeout 3s blockdev --getro "${new}" 2>/dev/null || true)" == 1 ]] &&
               capacity="$(sudo timeout 3s blockdev --getsize64 "${new}" 2>/dev/null)" &&
               [[ "${capacity}" =~ ^[1-9][0-9]*$ ]] &&
               (( capacity >= (REGION_OFFSET_MIB + REGION_SIZE_MIB) * 1048576 )) &&
               sudo timeout 3s dd if="${new}" of=/dev/null bs=4096 count=1 iflag=direct status=none 2>/dev/null &&
               [[ "$(snapshot_row)" == $'applied\t1' ]] &&
               [[ "$(attachment_rows)" == "${RO_CLIENT_ID}" ]]; then
                RO_DEVICE="${new}"
                return
            fi
        fi
        sleep 0.2
    done
    fail "S1 RO device or CP attachment did not become ready"
}
assert_mounted() {
    local tag="$1" row attachments vdev identity
    kill -0 "${MOUNT_PID}" 2>/dev/null || fail "${tag}: RO mount process exited"
    identity="$(process_identity niova-ublk "${RO_CLIENT_ID}")"
    [[ "${identity}" == "${RO_IDENTITY}" ]] || fail "${tag}: RO client exited or restarted"
    [[ -b "${RO_DEVICE}" && "${RO_DEVICE}" != "${LIVE_DEVICE}" ]] || fail "${tag}: RO device missing or aliases live"
    [[ "$(sudo timeout 5s blockdev --getro "${RO_DEVICE}")" == 1 ]] || fail "${tag}: snapshot device is not read-only"
    row="$(snapshot_row)"; attachments="$(attachment_rows)"; vdev="$(vdev_mount_state)"
    printf 'row=%s\nattachments=%s\nvdev=%s\n' "${row}" "${attachments}" "${vdev}" >"${TEST_LOGDIR}/${tag}-attachment.txt"
    [[ "${row}" == $'applied\t1' && "${attachments}" == "${RO_CLIENT_ID}" &&
       "${vdev}" == "${RW_MOUNT_COUNTER}"$'\t'1 ]] || fail "${tag}: mounted snapshot metadata changed"
    assert_services_alive "${tag}"
}

reader_loop() (
    # Do not inherit the parent's process cleanup.
    trap - EXIT INT TERM
    local count=0 actual deadline=$((SECONDS + READER_RUNTIME))
    while [[ ! -e "${READER_STOP}" ]]; do
        (( SECONDS < deadline )) || { echo "Reader runtime exhausted" >&2; return 1; }
        actual="$(region_hash "${RO_DEVICE}")" || { echo "Read failed" >&2; return 1; }
        [[ "${actual}" == "${A_HASH}" ]] || { echo "Read corruption: expected ${A_HASH}, got ${actual}" >&2; return 1; }
        count=$((count + 1))
        printf '%s\n' "${count}" >"${READER_COUNT}.tmp"
        mv -f "${READER_COUNT}.tmp" "${READER_COUNT}"
        printf '%s verified_read=%s sha256=%s\n' "$(date -Iseconds)" "${count}" "${actual}"
    done
)
reader_count() { cat "${READER_COUNT}"; }
assert_reader_running() {
    kill -0 "${READER_PID}" 2>/dev/null || {
        tail -20 "${TEST_LOGDIR}/reader.log" >&2 || true
        fail "Background reader exited unexpectedly"
    }
}
wait_for_reads() {
    local target="$1" deadline=$((SECONDS + IO_TIMEOUT)) count
    while (( SECONDS < deadline )); do
        assert_reader_running
        count="$(reader_count)"
        (( count >= target )) && return 0
        sleep 0.2
    done
    fail "Background reads did not progress to ${target}"
}
stop_reader() {
    touch "${READER_STOP}"
    local rc=0
    wait "${READER_PID}" || rc=$?
    READER_PID=""
    [[ "${rc}" == 0 ]] || { tail -20 "${TEST_LOGDIR}/reader.log" >&2; fail "Reader failed: rc=${rc}"; }
}

delete_snapshot_cli() {
    sudo -E timeout --kill-after=5s "${DELETE_TIMEOUT}s" "${NIOVA_SNAPSHOT}" \
        --vdev "${VDEV_UUID}" --op delete --snapshot-id "${S1_ID}" --keep
}
unmount_s1() {
    local deadline rc=0 device="${RO_DEVICE}"
    sudo kill -TERM -- "-${MOUNT_PID}" || fail "Unable to signal RO mount"
    deadline=$((SECONDS + UBLK_TIMEOUT))
    while kill -0 "${MOUNT_PID}" 2>/dev/null && (( SECONDS < deadline )); do sleep 0.2; done
    kill -0 "${MOUNT_PID}" 2>/dev/null && fail "RO unmount timed out"
    wait "${MOUNT_PID}" || rc=$?
    MOUNT_PID=""
    # A graceful shutdown may exit zero or report the requested SIGTERM.
    [[ "${rc}" == 0 || "${rc}" == 143 ]] || fail "RO unmount failed: rc=${rc}"
    deadline=$((SECONDS + UBLK_TIMEOUT))
    while (( SECONDS < deadline )); do
        if [[ ! -e "${device}" && -z "$(process_identity niova-ublk "${RO_CLIENT_ID}")" &&
              -z "$(attachment_rows)" && "$(snapshot_row)" == $'applied\t0' &&
              "$(vdev_mount_state)" == "${RW_MOUNT_COUNTER}"$'\t'0 ]]; then
            RO_DEVICE=""
            log "S1 unmounted and CP RO attachment released"
            return
        fi
        sleep 0.5
    done
    fail "Stale RO device, client, or attachment after unmount"
}

wait_for_delete() {
    local deadline=$((SECONDS + DELETE_TIMEOUT)) row tracking events jobs done failed nisd count ack all_acked
    while (( SECONDS < deadline )); do
        row="$(snapshot_row)"; tracking="$(tracking_count)"; events="$(delete_events)"
        IFS=$'\t' read -r jobs done failed <<< "$(cleanup_jobs)"
        [[ "${failed}" == 0 ]] || fail "S1 deletion cleanup job failed"
        all_acked=1
        [[ -n "${events}" && "$(cut -f1 <<<"${events}")" == "${EXPECTED_NISDS}" ]] || all_acked=0
        if [[ -n "${events}" ]]; then
            while IFS=$'\t' read -r nisd count ack; do
                [[ "${count}" == 1 ]] || fail "Duplicate Action-6 deletion event for ${nisd}"
                [[ "${ack}" == 1 ]] || all_acked=0
            done <<<"${events}"
        fi
        log "Delete completion: snapshot=${row:-absent}, tracking=${tracking}, acked=${all_acked}, jobs=${jobs}/${done}"
        if [[ -z "${row}" && "${tracking}" == 0 && "${all_acked}" == 1 && "${jobs}" -gt 0 && "${jobs}" == "${done}" ]]; then
            printf '%s\n' "${events}" >"${TEST_LOGDIR}/s1-final-delete-events.txt"
            printf '%s\t%s\t%s\n' "${jobs}" "${done}" "${failed}" >"${TEST_LOGDIR}/s1-final-cleanup-jobs.txt"
            return
        fi
        sleep 1
    done
    fail "S1 asynchronous deletion did not complete"
}

verify_cp_not_found() {
    local selector="$1" value="$2" http file="${TEST_LOGDIR}/deleted-${1}.json"
    http="$(curl --silent --show-error --max-time 10 --output "${file}" --write-out '%{http_code}' \
        -H "Authorization: Bearer ${CP_TOKEN}" --get --data-urlencode "vdev_id=${VDEV_UUID}" \
        --data-urlencode "${selector}=${value}" "${MDSVC_API_URL}/api/snapshot")"
    [[ "${http}" == 404 && "$(json_get_field status <"${file}")" == 300 ]] ||
        fail "Expected HTTP 404 / status 300 for deleted S1 by ${selector}; got HTTP ${http}"
}

expect_mount_failure() {
    local selector="$1" value="$2" tag="$3" before rc=0 deadline
    before="$(device_inventory)"
    start_mount "${selector}" "${value}" "${tag}"
    deadline=$((SECONDS + INVALID_MOUNT_TIMEOUT))
    while kill -0 "${MOUNT_PID}" 2>/dev/null; do
        [[ "$(device_inventory)" == "${before}" ]] || fail "${tag}: a new ublk device appeared"
        (( SECONDS < deadline )) || fail "${tag}: deleted snapshot mount did not exit"
        sleep 0.2
    done
    wait "${MOUNT_PID}" || rc=$?
    MOUNT_PID=""
    printf '%s\n' "${rc}" >"${TEST_LOGDIR}/${tag}-rc.txt"
    (( rc > 0 && rc < 124 )) || fail "${tag}: mount did not reject cleanly (rc=${rc})"
    [[ -s "${TEST_LOGDIR}/${tag}-mount.log" ]] || fail "${tag}: no mount failure diagnostic"
    sleep 1
    [[ "$(device_inventory)" == "${before}" && -z "$(process_identity niova-ublk "${RO_CLIENT_ID}")" ]] ||
        fail "${tag}: stale device or client process"
    [[ "$(db_query "SELECT COUNT(*) FROM snapshot_active_mounts WHERE vdev_id='${VDEV_UUID}' AND client_id='${RO_CLIENT_ID}';")" == 0 ]] ||
        fail "${tag}: stale CP attachment"
    assert_services_alive "${tag}"
}

# ------------------------------- Test flow -------------------------------
resolve_db_schema
[[ "$(db_query "SELECT COUNT(*) FROM snapshot WHERE vdev_id='${VDEV_UUID}';")" == 0 ]] || fail "Test VDEV already contains snapshots"
IFS=$'\t' read -r RW_MOUNT_COUNTER initial_ro <<<"$(vdev_mount_state)"
[[ "${RW_MOUNT_COUNTER}" =~ ^[1-9][0-9]*$ && "${initial_ro}" == 0 ]] || fail "Expected a mounted RW VDEV with no RO clients"
EXPECTED_NISDS="$(db_query "SELECT DISTINCT nisd_id FROM vdev_chunk WHERE vdev_id='${VDEV_UUID}' ORDER BY nisd_id;")"
[[ -n "${EXPECTED_NISDS}" ]] || fail "No NISD placements found"
LIVE_IDENTITY="$(process_identity niova-ublk)"
[[ -n "${LIVE_IDENTITY}" && "${LIVE_IDENTITY}" != *$'\n'* ]] || fail "Expected exactly one original niova-ublk in isolated setup"
NISD_IDENTITY="$(process_identity "${NISD_PROCESS_NAMES}")"
[[ -n "${NISD_IDENTITY}" ]] || fail "No NISD process found; check NISD_PROCESS_NAMES"
assert_services_alive baseline
cp_login

log "Write pattern A, create S1, overwrite live region with B"
write_pattern a
verify_hash "${LIVE_DEVICE}" "${A_HASH}" live-before-snapshot
snapshot_create "${SNAPSHOT_S1}"
cp_login
wait_for_snapshot_applied "${SNAPSHOT_S1}" "${LAST_CLI_SNAPSHOT_ID}" s1-created
S1_ID="${LAST_CP_SNAPSHOT_ID}"
[[ "${S1_ID}" =~ ^[1-9][0-9]*$ ]] || fail "Invalid S1 ID"
printf '%s\n' "${S1_ID}" >"${TEST_LOGDIR}/s1-id.txt"
write_pattern b
verify_hash "${LIVE_DEVICE}" "${B_HASH}" live-before-delete
mount_s1
RO_IDENTITY="$(process_identity niova-ublk "${RO_CLIENT_ID}")"
[[ -n "${RO_IDENTITY}" && "${RO_IDENTITY}" != *$'\n'* ]] || fail "Unable to identify mounted RO client"
assert_mounted before-delete
verify_hash "${RO_DEVICE}" "${A_HASH}" s1-before-delete
assert_no_delete_side_effects before-delete

rm -f "${READER_STOP}"
printf '0\n' >"${READER_COUNT}"
reader_loop >"${TEST_LOGDIR}/reader.log" 2>&1 &
READER_PID=$!
wait_for_reads 2

log "Attempt deletion with a live RO attachment and verified background reads"
before="$(reader_count)"
delete_rc=0
delete_snapshot_cli >"${TEST_LOGDIR}/s1-mounted-delete.log" 2>&1 || delete_rc=$?
printf '%s\n' "${delete_rc}" >"${TEST_LOGDIR}/s1-mounted-delete-rc.txt"
cat "${TEST_LOGDIR}/s1-mounted-delete.log"
(( delete_rc > 0 && delete_rc < 124 )) || fail "Mounted deletion must reject without crashing or timing out (rc=${delete_rc})"
[[ -s "${TEST_LOGDIR}/s1-mounted-delete.log" ]] || fail "Mounted deletion returned no diagnostic"
if [[ -n "${MOUNTED_DELETE_ERROR_REGEX}" ]]; then
    grep -Eiq -- "${MOUNTED_DELETE_ERROR_REGEX}" "${TEST_LOGDIR}/s1-mounted-delete.log" ||
        fail "Mounted deletion did not report the expected rejection reason"
fi
assert_reader_running
after_response="$(reader_count)"
assert_mounted immediately-after-rejection
wait_for_reads "$((after_response + 2))"
# Observe asynchronously delivered events and verify reads after the response.
deadline=$((SECONDS + POST_REJECTION_SECONDS))
while (( SECONDS < deadline )); do
    assert_reader_running
    assert_no_delete_side_effects after-rejection
    sleep 1
done
assert_mounted after-rejection
verify_hash "${RO_DEVICE}" "${A_HASH}" s1-after-rejection
verify_hash "${LIVE_DEVICE}" "${B_HASH}" live-after-rejection
cp_login
wait_for_snapshot_applied "${SNAPSHOT_S1}" "${S1_ID}" s1-after-rejection
assert_no_delete_side_effects final-rejection-check
assert_reader_running
after="$(reader_count)"
(( after > before )) || fail "No background read progress across rejection"
printf '%s\t%s\t%s\n' "${before}" "${after_response}" "${after}" >"${TEST_LOGDIR}/reader-progress.txt"
stop_reader
log "Reader completed successfully: $(reader_count) full-region checksum-verified reads"

unmount_s1
assert_no_delete_side_effects after-unmount
assert_services_alive after-unmount
log "Retry deletion after the RO attachment has been released"
delete_snapshot_cli >"${TEST_LOGDIR}/s1-unmounted-delete.log" 2>&1 || {
    cat "${TEST_LOGDIR}/s1-unmounted-delete.log" >&2
    fail "Deletion failed after unmount"
}
wait_for_delete
cp_login
verify_cp_not_found snapshot_id "${S1_ID}"
verify_cp_not_found name "${SNAPSHOT_S1}"
expect_mount_failure snapshot_name "${SNAPSHOT_S1}" deleted-name
expect_mount_failure snapshot_id "${S1_ID}" deleted-id
[[ -z "$(attachment_rows)" && "$(vdev_mount_state)" == "${RW_MOUNT_COUNTER}"$'\t'0 ]] || fail "Final stale snapshot attachment or changed RW mount"
[[ "$(tracking_count)" == 0 && -z "$(snapshot_row)" ]] || fail "Final stale deletion metadata"
final_events="$(delete_events)"
[[ -n "${final_events}" && "$(cut -f1 <<<"${final_events}")" == "${EXPECTED_NISDS}" ]] || fail "Final NISD delete event set changed"
while IFS=$'\t' read -r nisd count ack; do
    [[ "${count}" == 1 && "${ack}" == 1 ]] || fail "Final unacknowledged or duplicate delete event for ${nisd}"
done <<<"${final_events}"
IFS=$'\t' read -r jobs done failed <<<"$(cleanup_jobs)"
[[ "${jobs}" -gt 0 && "${jobs}" == "${done}" && "${failed}" == 0 ]] || fail "Final cleanup job is incomplete"
verify_hash "${LIVE_DEVICE}" "${B_HASH}" live-final
assert_services_alive final
log "PASS: mounted snapshot deletion test"