#!/usr/bin/env bash
# Regression for issue #1328. Use only a disposable test VDEV.
set -Eeuo pipefail
export LC_ALL=C
: "${VDEV_UUID:?VDEV_UUID required}"
: "${TEST_LOGDIR:?TEST_LOGDIR required}"
NIOVA_UBLK="${NIOVA_UBLK:-niova-ublk}"
IO_TIMEOUT="${IO_TIMEOUT:-30}"
UBLK_TIMEOUT="${UBLK_TIMEOUT:-30}"
mkdir -p "$TEST_LOGDIR"
declare -A PIDS STARTS DEVS UUIDS LAUNCH
fail() { echo "FAIL: $*" >&2; exit 1; }
log() { echo "[$(date +%T)] $*"; }
identity() { awk '$3 != "Z" && $3 != "X" {print $22}' "/proc/$1/stat" 2>/dev/null; }
alive() { [[ -n "${PIDS[$1]:-}" && -n "${STARTS[$1]:-}" && "$(identity "${PIDS[$1]}")" == "${STARTS[$1]}" ]]; }
cleanup() {
    local rc=$? c
    trap - EXIT
    for c in B A; do
        if alive "$c"; then sudo kill -TERM "${PIDS[$c]}" || true; fi
    done
    for c in B A; do
        for ((i=0;i<50;i++)); do alive "$c" || break; sleep .2; done
        if alive "$c"; then sudo kill -KILL "${PIDS[$c]}" || true; fi
    done
    ((rc == 0)) || echo "Logs retained: $TEST_LOGDIR" >&2
    exit "$rc"
}
trap cleanup EXIT
for cmd in sudo timeout dd python3 sha256sum pgrep comm "$NIOVA_UBLK"; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
sudo -n true || fail 'Passwordless sudo required'
list_devices() { find /dev -maxdepth 1 -type b -name 'ublkb*' | sort; }
mount_client() {
    local c=$1 deadline pid
    local -a devices matches
    UUIDS[$c]=$(python3 -c 'import uuid; print(uuid.uuid4())')
    list_devices > "$TEST_LOGDIR/$c-before"
    setsid sudo -n -E "$NIOVA_UBLK" -t cp -v "$VDEV_UUID" -u "${UUIDS[$c]}" -q 128 -b 1048576 -T > "$TEST_LOGDIR/$c-ublk.log" 2>&1 &
    LAUNCH[$c]=$!
    deadline=$((SECONDS + UBLK_TIMEOUT))
    while ((SECONDS < deadline)); do
        mapfile -t matches < <(pgrep -x niova-ublk || true)
        for pid in "${matches[@]}"; do
            if tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -Fxq "${UUIDS[$c]}"; then
                PIDS[$c]=$pid
                STARTS[$c]=$(identity "$pid")
            fi
        done
        list_devices > "$TEST_LOGDIR/$c-after"
        mapfile -t devices < <(comm -13 "$TEST_LOGDIR/$c-before" "$TEST_LOGDIR/$c-after")
        ((${#devices[@]} <= 1)) || fail 'Unexpected concurrent ublk creation'
        if ((${#devices[@]} == 1)) && alive "$c"; then
            DEVS[$c]=${devices[0]}
            log "Client $c mounted: ${DEVS[$c]}, pid=${PIDS[$c]}"
            return
        fi
        kill -0 "${LAUNCH[$c]}" 2>/dev/null || fail "Client $c exited during mount"
        sleep .2
    done
    fail "Client $c mount timed out"
}
# One aligned 4 KiB block at 1 GiB. Direct I/O avoids cached reads.
python3 - "$TEST_LOGDIR" <<'PY'
import pathlib, sys
p=pathlib.Path(sys.argv[1])
for name, byte in [('A', 0xaa), ('B', 0xbb), ('C', 0xcc)]:
    (p / ('pattern-'+name)).write_bytes(bytes([byte])*4096)
PY
write_block() { timeout -k 5 "$IO_TIMEOUT" sudo -n dd if="$TEST_LOGDIR/pattern-$2" of="${DEVS[$1]}" bs=4096 seek=262144 count=1 oflag=direct conv=notrunc status=none; }
read_block() { timeout -k 5 "$IO_TIMEOUT" sudo -n dd if="${DEVS[$1]}" of="$2" bs=4096 skip=262144 count=1 iflag=direct status=none; }
verify_block() {
    local c=$1 pattern=$2 tag=$3
    read_block "$c" "$TEST_LOGDIR/$tag.bin" || fail "Read failed: $tag"
    cmp "$TEST_LOGDIR/pattern-$pattern" "$TEST_LOGDIR/$tag.bin" || fail "Data mismatch: $tag"
}
expect_error() {
    local op=$1 rc=0
    alive A || fail "Stale client exited before $op"
    if [[ $op == write ]]; then
        write_block A B > "$TEST_LOGDIR/stale-$op.log" 2>&1 || rc=$?
    else
        read_block A "$TEST_LOGDIR/stale-read.bin" > "$TEST_LOGDIR/stale-$op.log" 2>&1 || rc=$?
    fi
    alive A || fail "Stale client aborted during $op (rc=$rc)"
    [[ $rc == 1 ]] || fail "Expected dd I/O failure for $op, got rc=$rc"
    grep -Eiq 'Input/output error|Permission denied|Operation not permitted' "$TEST_LOGDIR/stale-$op.log" || fail "Unexpected error for stale $op"
    log "Stale $op rejected; original client remains alive"
}
mount_client A
write_block A A || fail 'Initial write failed'
verify_block A A initial-A
mount_client B
verify_block B A new-client-A
expect_error write
expect_error read
verify_block B A after-fencing-A
write_block B C || fail 'New client write failed'
verify_block B C new-client-C
sleep 2
alive A || fail 'Stale client exited after I/O rejection'
alive B || fail 'New client exited'
echo 'PASS: fenced client I/O failure without abort'