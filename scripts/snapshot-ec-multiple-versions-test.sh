#!/usr/bin/env bash
# Regression test for niova-block issue #1327.
# Creating a second snapshot on an EC VDEV must not
# crash the original RW niova-ublk client.
#
# Requires a fresh, dedicated EC test VDEV.

set -Eeuo pipefail

: "${VDEV_UUID:?VDEV_UUID must be set}"
: "${LIVE_DEVICE:?LIVE_DEVICE must be set}"

SNAPSHOT1_NAME="${SNAPSHOT1_NAME:-snapshot-ec-1-$$}"
SNAPSHOT2_NAME="${SNAPSHOT2_NAME:-snapshot-ec-2-$$}"

NIOVA_SNAPSHOT="${NIOVA_SNAPSHOT:-scripts/niova-snapshot}"
NIOVA_UBLK="${NIOVA_UBLK:-niova-ublk}"

TEST_LOGDIR="${TEST_LOGDIR:-/tmp/snapshot-ec-multiple-versions}"
SNAPSHOT_TIMEOUT="${SNAPSHOT_TIMEOUT:-30}"
UBLK_TIMEOUT="${UBLK_TIMEOUT:-30}"
IO_TIMEOUT="${IO_TIMEOUT:-120}"

DELETE_SNAPSHOTS_ON_SUCCESS="${DELETE_SNAPSHOTS_ON_SUCCESS:-1}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SNAPSHOT_TEST_HELPERS="${SNAPSHOT_TEST_HELPERS:-${SCRIPT_DIR}/snapshot_helper.sh}"

[[ -r "${SNAPSHOT_TEST_HELPERS}" ]] || {
    echo "Missing helper: ${SNAPSHOT_TEST_HELPERS}" >&2
    exit 1
}

source "${SNAPSHOT_TEST_HELPERS}"

# Approximate the workload reported in issue #1327.
TEST_OFFSET="1G"
ROUND1_SIZE="2560K"
ROUND2_SIZE="15M"
TEST_BS="4k"

SEED_A=1001
SEED_B=1002
SEED_C=1003

PATTERN_A=0xAAAAAAAA
PATTERN_B=0xBBBBBBBB
PATTERN_C=0xCCCCCCCC

SNAPSHOT1_ID=""
SNAPSHOT2_ID=""

RW_PID=""
RW_START_TIME=""

SNAPSHOT1_CREATED=0
SNAPSHOT2_CREATED=0
TEST_PASSED=0

TEST_STAGE="initialization"

# ------------------------------------------------------------
# Locate the original RW client.
# ------------------------------------------------------------

find_rw_client()
{
    sudo python3 - "${VDEV_UUID}" <<'PY'
import os
import sys
from pathlib import Path

vdev_uuid = sys.argv[1]
matches = []

for entry in Path("/proc").iterdir():
    if not entry.name.isdigit():
        continue

    try:
        args = [
            arg.decode(errors="replace")
            for arg in (entry / "cmdline").read_bytes().split(b"\0")
            if arg
        ]

        if not args:
            continue

        if os.path.basename(args[0]) not in (
            "niova-ublk", "niova-block-test"
        ):
            continue

        opts = {}

        for i, arg in enumerate(args):
            if "=" in arg:
                key, value = arg.split("=", 1)
                opts[key] = value
            elif arg in ("-v", "-u", "-k"):
                if i + 1 < len(args):
                    opts[arg] = args[i + 1]

        if opts.get("-v") != vdev_uuid:
            continue

        # Exclude snapshot mounts.
        if "-k" in opts:
            continue

        matches.append(entry.name)

    except (OSError, ValueError):
        continue

if len(matches) != 1:
    print(
        f"Expected exactly one RW client, found {matches}",
        file=sys.stderr
    )
    sys.exit(1)

print(matches[0])
PY
}

get_process_start_time()
{
    sudo python3 - "$1" <<'PY'
import sys
from pathlib import Path

stat = Path(f"/proc/{sys.argv[1]}/stat").read_text()

# Fields following the process name begin at field 3.
fields = stat[stat.rfind(")") + 2:].split()

if fields[0] in ("Z", "X"):
    sys.exit(1)

# Field 22: process start time.
print(fields[19])
PY
}

# ------------------------------------------------------------
# Verify the original client has not crashed or restarted.
# ------------------------------------------------------------

assert_rw_client_alive()
{
    local stage="$1"
    local current_start_time
    local current_pid

    log "Checking RW client: ${stage}"

    current_pid="$(find_rw_client)" ||
        fail "RW client missing at ${stage}"

    [[ "${current_pid}" == "${RW_PID}" ]] ||
        fail "RW client PID changed at ${stage}"

    current_start_time="$(get_process_start_time "${RW_PID}")" ||
        fail "RW client is no longer running at ${stage}"

    [[ "${current_start_time}" == "${RW_START_TIME}" ]] ||
        fail "RW client restarted at ${stage}"

    require_block_device "${LIVE_DEVICE}"

    sudo timeout 5 dd \
        if="${LIVE_DEVICE}" \
        of=/dev/null \
        bs=4k \
        count=1 \
        iflag=direct \
        status=none ||
        fail "Live device read failed at ${stage}"

    log "Original RW client remains operational: pid=${RW_PID}"
}

# ------------------------------------------------------------
# Hash the specified region.
#
# The existing region_sha256 helper defaults to 128 MiB.
# This test uses smaller regions to match the reported workload.
# ------------------------------------------------------------

hash_region()
{
    local device="$1"
    local blocks="$2"

    require_block_device "${device}"

    sudo timeout "${IO_TIMEOUT}" dd \
        if="${device}" \
        bs=4k \
        skip=262144 \
        count="${blocks}" \
        iflag=direct \
        status=none |
        sha256sum |
        awk '{print $1}'
}

# 2560 KiB / 4 KiB = 640 blocks.
# 15 MiB / 4 KiB = 3840 blocks.

ROUND1_BLOCKS=640
ROUND2_BLOCKS=3840

# ------------------------------------------------------------
# Create snapshot with bounded execution.
# ------------------------------------------------------------

create_snapshot_checked()
{
    local snapshot_name="$1"
    local tag="$2"
    local log_file="${TEST_LOGDIR}/${tag}-create.log"
    local rc=0

    LAST_CLI_SNAPSHOT_ID=""

    log "Creating snapshot ${snapshot_name}"

    sudo -E timeout --kill-after=5s "${SNAPSHOT_TIMEOUT}" \
        "${NIOVA_SNAPSHOT}" \
        --vdev "${VDEV_UUID}" \
        --op create \
        --snapshot-name "${snapshot_name}" \
        --keep \
        >"${log_file}" 2>&1 || rc=$?

    cat "${log_file}"

    # Check the client before reporting the CLI error.
    # This distinguishes a client crash from a CLI timeout.
    assert_rw_client_alive "${tag}-create"

    [[ "${rc}" -eq 0 ]] ||
        fail "Snapshot create failed: ${snapshot_name}, rc=${rc}"

    LAST_CLI_SNAPSHOT_ID="$(
        sed -nE \
            's/.*[Ss]napshot id[=: ]+([0-9]+).*/\1/p' \
            "${log_file}" | head -1
    )"

    cp_login

    wait_for_snapshot_applied \
        "${snapshot_name}" \
        "${LAST_CLI_SNAPSHOT_ID}" \
        "${tag}"

    assert_rw_client_alive "${tag}-applied"
}

# ------------------------------------------------------------
# Failure diagnostics.
# ------------------------------------------------------------

collect_diagnostics()
{
    {
        echo "=== Test stage ==="
        echo "${TEST_STAGE}"

        echo "=== Original RW client ==="
        echo "PID=${RW_PID}"
        echo "Start time=${RW_START_TIME}"

        echo "=== UBLK processes ==="
        pgrep -af niova-ublk || true

        echo "=== UBLK devices ==="
        sudo timeout 5 ublk list || true

        echo "=== Block devices ==="
        ls -l /dev/ublkb* || true

        echo "=== Original client journal ==="
        if [[ -n "${RW_PID}" ]]; then
            sudo timeout 10 journalctl \
                "_PID=${RW_PID}" \
                --no-pager -n 200 || true
        fi

        echo "=== Kernel messages ==="
        sudo dmesg | tail -100 || true

    } >"${TEST_LOGDIR}/failure-diagnostics.log" 2>&1

    cat "${TEST_LOGDIR}/failure-diagnostics.log"
}

# ------------------------------------------------------------
# Cleanup.
# ------------------------------------------------------------

cleanup()
{
    local rc=$?

    trap - EXIT
    set +e

    if [[ "${rc}" -ne 0 ]]; then
        collect_diagnostics
    fi

    stop_snapshot_mount || true

    if [[ "${TEST_PASSED}" -eq 1 &&
          "${DELETE_SNAPSHOTS_ON_SUCCESS}" -eq 1 ]]; then

        if [[ "${SNAPSHOT2_CREATED}" -eq 1 ]]; then
            snapshot_delete "${SNAPSHOT2_NAME}" || rc=1
        fi

        if [[ "${SNAPSHOT1_CREATED}" -eq 1 ]]; then
            snapshot_delete "${SNAPSHOT1_NAME}" || rc=1
        fi
    fi

    if [[ "${rc}" -ne 0 ]]; then
        log "Test failed at stage: ${TEST_STAGE}"
        log "Logs retained under ${TEST_LOGDIR}"
    fi

    exit "${rc}"
}

trap cleanup EXIT

# ------------------------------------------------------------
# Preconditions.
# ------------------------------------------------------------

require_command fio
require_command curl
require_command python3
require_command sha256sum
require_command dd
require_command timeout
require_command "${NIOVA_SNAPSHOT}"
require_command "${NIOVA_UBLK}"

require_block_device "${LIVE_DEVICE}"

cp_login

RW_PID="$(find_rw_client)" ||
    fail "Unable to identify original RW client"

RW_START_TIME="$(get_process_start_time "${RW_PID}")" ||
    fail "Unable to obtain RW client start time"

log "EC snapshot regression test: issue #1327"
log "VDEV UUID: ${VDEV_UUID}"
log "Live device: ${LIVE_DEVICE}"
log "RW client PID: ${RW_PID}"

assert_rw_client_alive "initialization"

# ------------------------------------------------------------
# Round 1: Write approximately 2.5 MiB.
# ------------------------------------------------------------

TEST_STAGE="round1-write"

fio_write_generation \
    "${LIVE_DEVICE}" data-A "${SEED_A}" \
    "${TEST_OFFSET}" "${ROUND1_SIZE}" \
    "${TEST_BS}" "${PATTERN_A}"

fio_verify_generation \
    "${LIVE_DEVICE}" data-A "${SEED_A}" \
    "${TEST_OFFSET}" "${ROUND1_SIZE}" \
    "${TEST_BS}" "${PATTERN_A}" live-A

A_HASH="$(hash_region "${LIVE_DEVICE}" "${ROUND1_BLOCKS}")"

# ------------------------------------------------------------
# Create snapshot 1.
# ------------------------------------------------------------

TEST_STAGE="snapshot1-create"

create_snapshot_checked "${SNAPSHOT1_NAME}" snapshot1

SNAPSHOT1_CREATED=1
SNAPSHOT1_ID="${LAST_CP_SNAPSHOT_ID}"

# ------------------------------------------------------------
# Verify snapshot 1 before creating snapshot 2.
# ------------------------------------------------------------

TEST_STAGE="snapshot1-initial-verification"

start_snapshot_mount "${SNAPSHOT1_NAME}" snapshot1-initial

fio_verify_generation \
    "${RO_DEVICE}" data-A "${SEED_A}" \
    "${TEST_OFFSET}" "${ROUND1_SIZE}" \
    "${TEST_BS}" "${PATTERN_A}" snapshot1-initial-A

SNAP1_HASH="$(hash_region "${RO_DEVICE}" "${ROUND1_BLOCKS}")"

[[ "${SNAP1_HASH}" == "${A_HASH}" ]] ||
    fail "Snapshot 1 does not preserve generation A"

FIRST_RO_DEVICE="${RO_DEVICE}"

stop_snapshot_mount

# Wait until the RO block device disappears.
deadline=$((SECONDS + UBLK_TIMEOUT))

while [[ -b "${FIRST_RO_DEVICE}" ]]; do
    (( SECONDS < deadline )) ||
        fail "Snapshot 1 RO device did not disappear"

    sleep 0.2
done

assert_rw_client_alive "snapshot1-unmounted"

# ------------------------------------------------------------
# Round 2: Write approximately 15 MiB.
#
# This overwrites the original region and extends beyond it.
# ------------------------------------------------------------

TEST_STAGE="round2-write"

fio_write_generation \
    "${LIVE_DEVICE}" data-B "${SEED_B}" \
    "${TEST_OFFSET}" "${ROUND2_SIZE}" \
    "${TEST_BS}" "${PATTERN_B}"

fio_verify_generation \
    "${LIVE_DEVICE}" data-B "${SEED_B}" \
    "${TEST_OFFSET}" "${ROUND2_SIZE}" \
    "${TEST_BS}" "${PATTERN_B}" live-B

B_HASH="$(hash_region "${LIVE_DEVICE}" "${ROUND2_BLOCKS}")"

B_PREFIX_HASH="$(
    hash_region "${LIVE_DEVICE}" "${ROUND1_BLOCKS}"
)"

[[ "${B_PREFIX_HASH}" != "${A_HASH}" ]] ||
    fail "Round 2 did not overwrite generation A"

assert_rw_client_alive "before-snapshot2"

# ------------------------------------------------------------
# Create snapshot 2.
#
# Primary regression point for issue #1327.
# The original RW client must not assert or abort.
# ------------------------------------------------------------

TEST_STAGE="snapshot2-create"

log "Regression checkpoint: creating second EC snapshot"

create_snapshot_checked "${SNAPSHOT2_NAME}" snapshot2

SNAPSHOT2_CREATED=1
SNAPSHOT2_ID="${LAST_CP_SNAPSHOT_ID}"

[[ "${SNAPSHOT1_ID}" =~ ^[1-9][0-9]*$ ]] ||
    fail "Invalid snapshot 1 ID"

[[ "${SNAPSHOT2_ID}" =~ ^[1-9][0-9]*$ ]] ||
    fail "Invalid snapshot 2 ID"

[[ "${SNAPSHOT1_ID}" != "${SNAPSHOT2_ID}" ]] ||
    fail "Snapshot IDs were reused"

(( SNAPSHOT2_ID > SNAPSHOT1_ID )) ||
    fail "Snapshot 2 ID is not greater than snapshot 1 ID"

assert_rw_client_alive "after-snapshot2"

# ------------------------------------------------------------
# Round 3: Verify live writes continue after snapshot 2.
# ------------------------------------------------------------

TEST_STAGE="round3-write"

fio_write_generation \
    "${LIVE_DEVICE}" data-C "${SEED_C}" \
    "${TEST_OFFSET}" "${ROUND2_SIZE}" \
    "${TEST_BS}" "${PATTERN_C}"

fio_verify_generation \
    "${LIVE_DEVICE}" data-C "${SEED_C}" \
    "${TEST_OFFSET}" "${ROUND2_SIZE}" \
    "${TEST_BS}" "${PATTERN_C}" live-C

C_HASH="$(hash_region "${LIVE_DEVICE}" "${ROUND2_BLOCKS}")"

[[ "${C_HASH}" != "${B_HASH}" ]] ||
    fail "Generation C is identical to generation B"

assert_rw_client_alive "after-round3-write"

# ------------------------------------------------------------
# Verify snapshot 2 preserves generation B.
# ------------------------------------------------------------

TEST_STAGE="snapshot2-verification"

start_snapshot_mount "${SNAPSHOT2_NAME}" snapshot2

fio_verify_generation \
    "${RO_DEVICE}" data-B "${SEED_B}" \
    "${TEST_OFFSET}" "${ROUND2_SIZE}" \
    "${TEST_BS}" "${PATTERN_B}" snapshot2-B

SNAP2_HASH="$(hash_region "${RO_DEVICE}" "${ROUND2_BLOCKS}")"

[[ "${SNAP2_HASH}" == "${B_HASH}" ]] ||
    fail "Snapshot 2 does not preserve generation B"

[[ "${SNAP2_HASH}" != "${C_HASH}" ]] ||
    fail "Snapshot 2 exposes newer live data"

stop_snapshot_mount

# ------------------------------------------------------------
# Recheck snapshot 1 after snapshot 2 and further writes.
# ------------------------------------------------------------

TEST_STAGE="snapshot1-recheck"

start_snapshot_mount "${SNAPSHOT1_NAME}" snapshot1-recheck

fio_verify_generation \
    "${RO_DEVICE}" data-A "${SEED_A}" \
    "${TEST_OFFSET}" "${ROUND1_SIZE}" \
    "${TEST_BS}" "${PATTERN_A}" snapshot1-recheck-A

SNAP1_RECHECK_HASH="$(
    hash_region "${RO_DEVICE}" "${ROUND1_BLOCKS}"
)"

[[ "${SNAP1_RECHECK_HASH}" == "${A_HASH}" ]] ||
    fail "Snapshot 1 changed after snapshot 2 creation"

stop_snapshot_mount

# ------------------------------------------------------------
# Final live data and client verification.
# ------------------------------------------------------------

TEST_STAGE="final-verification"

LIVE_HASH="$(hash_region "${LIVE_DEVICE}" "${ROUND2_BLOCKS}")"

[[ "${LIVE_HASH}" == "${C_HASH}" ]] ||
    fail "Live device does not preserve generation C"

assert_rw_client_alive "final-verification"

TEST_STAGE="completed"
TEST_PASSED=1

cat <<EOF_SUMMARY
PASS: EC multiple snapshot regression test (#1327)

  VDEV:       ${VDEV_UUID}
  RW PID:     ${RW_PID}
  Live:       ${LIVE_DEVICE}

  Snapshot 1: ${SNAPSHOT1_NAME}
  ID:         ${SNAPSHOT1_ID}
  Hash A:     ${A_HASH}

  Snapshot 2: ${SNAPSHOT2_NAME}
  ID:         ${SNAPSHOT2_ID}
  Hash B:     ${B_HASH}

  Live hash:  ${C_HASH}

  Snapshot 1 recheck: ${SNAP1_RECHECK_HASH}

  Original RW client remained operational.
  Both snapshots preserve point-in-time data.
  Live writes continued after snapshot creation.
EOF_SUMMARY