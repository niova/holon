#!/usr/bin/env bash
# Regression for niova-block #1328.
# Run only on a fresh, disposable 8 GiB VDEV in an isolated test stack.
set -Eeuo pipefail
export LC_ALL=C

: "${VDEV_UUID:?VDEV_UUID is required}"
: "${TEST_LOGDIR:?TEST_LOGDIR is required}"
NIOVA_UBLK="${NIOVA_UBLK:-niova-ublk}"
IO_TIMEOUT="${IO_TIMEOUT:-30}"
UBLK_TIMEOUT="${UBLK_TIMEOUT:-45}"
EXIT_TIMEOUT="${EXIT_TIMEOUT:-30}"
# CP requires five seconds between RW mounts. Six allows clock granularity.
MOUNT_COOLDOWN_SEC="${MOUNT_COOLDOWN_SEC:-6}"
EXPECTED_STALE_EXIT_CODE="${EXPECTED_STALE_EXIT_CODE:-116}" # Linux ESTALE; proposed policy
EXPECTED_VDEV_SIZE="${EXPECTED_VDEV_SIZE:-8589934592}"

fail() { echo "FAIL: $*" >&2; exit 1; }
log() { echo "[$(date +%T)] $*"; }

for n in "$IO_TIMEOUT" "$UBLK_TIMEOUT" "$EXIT_TIMEOUT" "$MOUNT_COOLDOWN_SEC"; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || fail "Invalid timeout: $n"
done
((MOUNT_COOLDOWN_SEC >= 6)) || fail "Mount cooldown must be at least 6 seconds"
[[ "$EXPECTED_STALE_EXIT_CODE" =~ ^[1-9][0-9]*$ ]] &&
    ((EXPECTED_STALE_EXIT_CODE > 0 && EXPECTED_STALE_EXIT_CODE < 128)) ||
    fail "Invalid expected stale-client exit code"
for cmd in sudo timeout dd python3 cmp grep sort mktemp blockdev "$NIOVA_UBLK"; do
    command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
done
sudo -n true || fail "Passwordless sudo is required"
mkdir -p "$TEST_LOGDIR"
RUN_DIR=$(mktemp -d "$TEST_LOGDIR/fence-run.XXXXXX")
log "Test artifacts: $RUN_DIR"

declare -A PIDS STARTS DEVS UUIDS LAUNCH
LAST_MOUNT_READY=-1
IO_LAUNCH=""
IO_PID=""
IO_START=""
IO_READY=""
IO_GO=""
IO_LOG=""

# /proc start time prevents cleanup from signaling a reused PID.
identity() {
    local stat rest
    local -a fields
    stat=$(<"/proc/$1/stat") 2>/dev/null || return 1
    rest=${stat##*) }
    read -ra fields <<< "$rest"
    [[ ${fields[0]:-} != Z && ${fields[0]:-} != X ]] || return 1
    [[ -n "${fields[19]:-}" ]] || return 1
    printf '%s\n' "${fields[19]}"
}
same_process() {
    [[ -n "${1:-}" && -n "${2:-}" && "$(identity "$1" 2>/dev/null || true)" == "$2" ]]
}
alive() {
    same_process "${PIDS[$1]:-}" "${STARTS[$1]:-}"
}
running() {
    [[ -n "${1:-}" ]] && [[ -n "$(identity "$1" 2>/dev/null || true)" ]]
}
track_client() {
    local c=$1 pid start
    [[ -z "${PIDS[$c]:-}" && -s "$RUN_DIR/$c.pid" ]] || return 0
    read -r pid < "$RUN_DIR/$c.pid" || return 0
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
    start=$(identity "$pid" 2>/dev/null) || return 0
    PIDS[$c]=$pid
    STARTS[$c]=$start
}
track_io() {
    local pid start
    [[ -z "$IO_PID" && -n "$IO_READY" && -s "$IO_READY" ]] || return 0
    read -r pid < "$IO_READY" || return 0
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
    start=$(identity "$pid" 2>/dev/null) || return 0
    IO_PID=$pid
    IO_START=$start
}
cleanup() {
    local rc=$? c i
    trap - EXIT
    set +e
    track_io
    if same_process "$IO_PID" "$IO_START"; then
        sudo -n kill -TERM "$IO_PID" 2>/dev/null
    fi
    if running "$IO_LAUNCH"; then kill -TERM "$IO_LAUNCH" 2>/dev/null; fi
    for c in C B A; do
        track_client "$c"
        if alive "$c"; then sudo -n kill -TERM "${PIDS[$c]}" 2>/dev/null; fi
    done
    for ((i=0; i<50; i++)); do
        if ! alive A && ! alive B && ! alive C &&
           ! same_process "$IO_PID" "$IO_START"; then break; fi
        sleep .2
    done
    if same_process "$IO_PID" "$IO_START"; then
        sudo -n kill -KILL "$IO_PID" 2>/dev/null
    fi
    for c in C B A; do
        if alive "$c"; then sudo -n kill -KILL "${PIDS[$c]}" 2>/dev/null; fi
        if [[ -n "${LAUNCH[$c]:-}" ]] && ! running "${LAUNCH[$c]}"; then
            wait "${LAUNCH[$c]}" 2>/dev/null
        fi
    done
    if [[ -n "$IO_LAUNCH" ]] && ! running "$IO_LAUNCH"; then
        wait "$IO_LAUNCH" 2>/dev/null
    fi
    echo "Logs retained: $RUN_DIR"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mount_client() {
    local c=$1 deadline pid comm_name size remaining marker dev_id device other
    local -a markers
    if ((LAST_MOUNT_READY >= 0)); then
        remaining=$((LAST_MOUNT_READY + MOUNT_COOLDOWN_SEC - SECONDS))
        if ((remaining > 0)); then
            log "Waiting ${remaining}s for CP mount cooldown"
            sleep "$remaining"
        fi
    fi
    UUIDS[$c]=$(python3 -c 'import uuid; print(uuid.uuid4())')
    # Use a fresh instance-specific log and record the actual client PID.
    # Waiting on the sudo launcher retains its exit status.
    sudo -n -E bash -c 'umask 022; printf "%s\n" "$$" > "$1"; shift; exec "$@"' \
        _ "$RUN_DIR/$c.pid" "$NIOVA_UBLK" \
        -t cp -v "$VDEV_UUID" -u "${UUIDS[$c]}" \
        -q 128 -b 1048576 -T > "$RUN_DIR/$c-ublk.log" 2>&1 &
    LAUNCH[$c]=$!
    deadline=$((SECONDS + UBLK_TIMEOUT))
    while ((SECONDS < deadline)); do
        track_client "$c"
        # Source emits this only once the kernel device has started.
        mapfile -t markers < <(
            grep -Eo 'ublk-dev-ready: dev_id=[0-9]+ path=/dev/ublkb[0-9]+' \
                "$RUN_DIR/$c-ublk.log" | sort -u || true
        )
        (("${#markers[@]}" <= 1)) || fail "Ambiguous readiness marker for client $c"
        if (("${#markers[@]}" == 1)) && alive "$c"; then
            marker=${markers[0]}
            [[ "$marker" =~ ^ublk-dev-ready:\ dev_id=([0-9]+)\ path=(/dev/ublkb[0-9]+)$ ]] ||
                fail "Invalid readiness marker for client $c"
            dev_id=${BASH_REMATCH[1]}
            device=${BASH_REMATCH[2]}
            [[ "$device" == "/dev/ublkb$dev_id" ]] ||
                fail "Readiness marker device ID/path mismatch"
            for other in "${!DEVS[@]}"; do
                if [[ "$other" != "$c" && "${DEVS[$other]}" == "$device" ]] && alive "$other"; then
                    fail "Client $c reported the device of another live client"
                fi
            done
            pid=${PIDS[$c]}
            comm_name=$(cat "/proc/$pid/comm" 2>/dev/null || true)
            if [[ "$comm_name" == niova-ublk && -b "$device" ]] &&
               size=$(timeout -k 2 3 sudo -n blockdev --getsize64 "$device" 2>/dev/null) &&
               [[ "$size" == "$EXPECTED_VDEV_SIZE" ]]; then
                DEVS[$c]=$device
                LAST_MOUNT_READY=$SECONDS
                log "Client $c mounted: ${DEVS[$c]}, pid=$pid, uuid=${UUIDS[$c]}"
                return
            fi
        fi
        running "${LAUNCH[$c]}" || fail "Client $c exited during mount; see $c-ublk.log"
        sleep .2
    done
    fail "Client $c mount timed out; inspect the ublk-dev-ready marker in $c-ublk.log"
}

# Use a small aligned test region on the disposable VDEV only.
python3 - "$RUN_DIR" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
for name, byte in [('A', 0xaa), ('B', 0xbb), ('C', 0xcc), ('D', 0xdd)]:
    (p / ('pattern-' + name)).write_bytes(bytes([byte]) * 4096)
PY

write_block() {
    timeout -k 5 "$IO_TIMEOUT" sudo -n dd if="$RUN_DIR/pattern-$2" \
        of="${DEVS[$1]}" bs=4096 seek=262144 count=1 oflag=direct conv=notrunc status=none
}
read_block() {
    timeout -k 5 "$IO_TIMEOUT" sudo -n dd if="${DEVS[$1]}" \
        of="$2" bs=4096 skip=262144 count=1 iflag=direct status=none
}
verify_block() {
    local c=$1 pattern=$2 tag=$3
    read_block "$c" "$RUN_DIR/$tag.bin" || fail "Read failed: $tag"
    cmp "$RUN_DIR/pattern-$pattern" "$RUN_DIR/$tag.bin" || fail "Data mismatch: $tag"
    log "Verified $tag"
}

# Hold an open descriptor on the original device before another client mounts.
# The test issues exactly one direct I/O on that descriptor after the fence.
# This avoids mistaking disappearance of /dev/ublkbN for a failed I/O.
cat > "$RUN_DIR/stale-io.py" <<'PY'
import errno
import mmap
import os
from pathlib import Path
import stat
import sys
import time

device, operation, pattern, ready, go, gate_timeout = sys.argv[1:]
ready, go = Path(ready), Path(go)
flags = os.O_RDWR if operation == 'write' else os.O_RDONLY
fd = os.open(device, flags | os.O_DIRECT)
try:
    if not stat.S_ISBLK(os.fstat(fd).st_mode):
        raise RuntimeError('Not a block device')
    with mmap.mmap(-1, 4096) as buf:
        if operation == 'write':
            buf[:] = Path(pattern).read_bytes()
        # Atomic ready marker: the descriptor is already open.
        tmp = ready.with_suffix('.tmp')
        tmp.write_text(str(os.getpid()) + '\n')
        os.replace(tmp, ready)
        deadline = time.monotonic() + int(gate_timeout)
        while not go.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError('Timed out waiting for fencing trigger')
            time.sleep(0.02)
        print('Submitting stale ' + operation, flush=True)
        try:
            if operation == 'write':
                n = os.pwritev(fd, [buf], 1024**3)
            else:
                n = os.preadv(fd, [buf], 1024**3)
        except OSError as exc:
            print(f'STALE_IO_ERRNO={exc.errno} ({exc.strerror})', flush=True)
            sys.exit(0 if exc.errno == errno.EIO else 1)
        print(f'Unexpected stale I/O completion: {n} bytes', flush=True)
        sys.exit(1)
finally:
    os.close(fd)
PY

prepare_stale_io() {
    local c=$1 op=$2 deadline gate_timeout total_timeout
    alive "$c" || fail "Client $c is not alive before fencing"
    IO_PID=""
    IO_START=""
    IO_READY="$RUN_DIR/$c-$op.ready"
    IO_GO="$RUN_DIR/$c-$op.go"
    IO_LOG="$RUN_DIR/$c-stale-$op.log"
    gate_timeout=$((MOUNT_COOLDOWN_SEC + UBLK_TIMEOUT + 2 * IO_TIMEOUT + 10))
    total_timeout=$((gate_timeout + IO_TIMEOUT + 10))
    timeout -k 5 "$total_timeout" sudo -n python3 "$RUN_DIR/stale-io.py" \
        "${DEVS[$c]}" "$op" "$RUN_DIR/pattern-B" \
        "$IO_READY" "$IO_GO" "$gate_timeout" > "$IO_LOG" 2>&1 &
    IO_LAUNCH=$!
    deadline=$((SECONDS + IO_TIMEOUT))
    while ((SECONDS < deadline)); do
        track_io
        if same_process "$IO_PID" "$IO_START"; then
            log "Client $c: original descriptor ready for stale $op"
            return
        fi
        running "$IO_LAUNCH" || fail "Stale-I/O helper exited before opening: $IO_LOG"
        sleep .1
    done
    fail "Timed out opening original device: $IO_LOG"
}

expect_stale_io() {
    local c=$1 op=$2 deadline rc=0
    # A proactive fence is acceptable if the already-open descriptor fails
    # with EIO and the client exits with the expected stale status.
    touch "$IO_GO"
    deadline=$((SECONDS + IO_TIMEOUT))
    while running "$IO_LAUNCH"; do
        ((SECONDS < deadline)) || fail "Stale $op hung: $IO_LOG"
        sleep .1
    done
    wait "$IO_LAUNCH" || rc=$?
    [[ "$rc" == 0 ]] || fail "Stale $op did not fail with EIO (helper rc=$rc): $IO_LOG"
    grep -q '^STALE_IO_ERRNO=5 ' "$IO_LOG" || fail "Missing EIO evidence: $IO_LOG"
    IO_LAUNCH=""
    IO_PID=""
    IO_START=""
    log "Client $c: stale $op returned EIO"
}

expect_stale_exit() {
    local c=$1 deadline rc=0
    deadline=$((SECONDS + EXIT_TIMEOUT))
    while alive "$c" || running "${LAUNCH[$c]}"; do
        ((SECONDS < deadline)) || fail "Stale client $c failed to terminate gracefully"
        sleep .2
    done
    wait "${LAUNCH[$c]}" || rc=$?
    printf '%s\n' "$rc" > "$RUN_DIR/$c-exit-code"
    LAUNCH[$c]=""
    [[ "$rc" == "$EXPECTED_STALE_EXIT_CODE" ]] ||
        fail "Stale client $c exit=$rc; expected $EXPECTED_STALE_EXIT_CODE (see $c-ublk.log)"
    log "Client $c: exited with expected stale-client status $rc"
}

# Case 1: stale write on client A; client B must retain pattern A.
mount_client A
write_block A A || fail "Initial write through A failed"
verify_block A A original-A
prepare_stale_io A write
mount_client B
verify_block B A B-before-stale-write
expect_stale_io A write
expect_stale_exit A
verify_block B A B-after-stale-write
write_block B C || fail "Current client B could not write"
verify_block B C B-new-data
alive B || fail "Current client B exited"

# Case 2: a new fence allows an independent stale-read assertion.
# Reuse B as the original client and C as its replacement.
prepare_stale_io B read
mount_client C
verify_block C C C-before-stale-read
expect_stale_io B read
expect_stale_exit B
verify_block C C C-after-stale-read
write_block C D || fail "Current client C could not write"
verify_block C D C-new-data
alive C || fail "Current client C exited"

echo "PASS: independent stale writes and reads returned EIO; both stale clients exited with the expected status; the current client's data and I/O remain correct."