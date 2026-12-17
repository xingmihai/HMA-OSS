#!/system/bin/sh

# INFO: Conservative boot-failure guard for HMA-OSS Zygisk.
#
# Invoked from hmaoss.sh (installed to /data/adb/boot-completed.d/hmaoss.sh)
# near the end of the boot-completed stage, in the background. It can also be
# run by hand: `sh boot_guard.sh` waits for the status file first, while
# `sh boot_guard.sh resolved` assumes the caller already waited.
#
# Rules (deliberately conservative):
#   workMode=1 (loaded)            -> healthy, reset counter
#   workMode=2 (sick), 0, malformed -> neutral, reset counter
#   workMode=3 (still loading)     -> failure after the boot wait
#   workMode=4 (crashed)           -> failure
#   no current-boot status.json    -> failure
# Only status.json files carrying this boot's bootId are considered. The
# failure counter is idempotent per boot: rerunning the guard in one boot does
# not count that boot twice. After 3 consecutive failed boots the module's
# `disable` file is created so the next boot does not load the module. Nothing
# else is modified or deleted. When the module is already disabled the counter
# is cleared, so re-enabling starts from a fresh state. Updates/installs also
# clear it (see customize.d/40-setup-module-status.sh).
#
# Known limitation: this runs at boot-completed. A hard bootloop where
# boot-completed never runs (or the status dir never appears while the device
# loops before that stage) cannot be detected or stopped by this script.

# Resolve the module directory even when invoked as `sh boot_guard.sh` (no slash).
if [ "${0%/*}" = "$0" ]; then
    MODDIR="$(pwd)"
else
    MODDIR="${0%/*}"
fi
DISABLE="$MODDIR/disable"
STATE="$MODDIR/boot_guard.state"
LOG="$MODDIR/boot_guard.log"
MAX_FAILURES=3

read_boot_id() {
    boot_id=""
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        boot_id=$(tr -d '\n\r' < /proc/sys/kernel/random/boot_id 2>/dev/null)
    fi

    if [ -z "$boot_id" ] && [ -r /proc/1/stat ]; then
        # Field 22 (starttime) is field 20 after the comm field and its ')'.
        boot_id=$(sed 's/.*) //' /proc/1/stat 2>/dev/null | cut -d' ' -f20)
    fi

    printf '%s' "$boot_id"
}

BOOT_ID=$(read_boot_id)

log_msg() {
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || ts="?"
    printf '%s [boot_guard] %s\n' "$ts" "$1" >> "$LOG" 2>/dev/null || true

    lines=$(wc -l < "$LOG" 2>/dev/null) || lines=0
    case "$lines" in
        ''|*[!0-9]*) lines=0 ;;
    esac
    if [ "$lines" -gt 200 ]; then
        if tail -n 100 "$LOG" > "$LOG.tmp.$$" 2>/dev/null; then
            mv -f "$LOG.tmp.$$" "$LOG" 2>/dev/null || rm -f "$LOG.tmp.$$"
        else
            rm -f "$LOG.tmp.$$"
        fi
    fi
}

status_boot_id() {
    tr -d '\n\r' < "$1" 2>/dev/null |
        sed -n 's/.*"bootId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
        head -n 1
}

status_is_current() {
    [ -n "$BOOT_ID" ] || return 1
    [ -f "$1" ] && [ -s "$1" ] || return 1
    file_boot=$(status_boot_id "$1")
    [ -n "$file_boot" ] && [ "$file_boot" = "$BOOT_ID" ]
}

# Module disabled: clear the counter so a later re-enable gets a fresh start.
if [ -f "$DISABLE" ]; then
    rm -f "$STATE"
    exit 0
fi

# Wait for a status file from this boot unless the caller already waited.
if [ "${1:-}" != "resolved" ]; then
    sleep 5
    wait_i=0
    while [ "$wait_i" -lt 10 ]; do
        found=0
        for f in /data/misc/hide_my_applist_*/status.json; do
            if status_is_current "$f"; then
                found=1
                break
            fi
        done
        [ "$found" -eq 1 ] && break
        sleep 1
        wait_i=$((wait_i + 1))
    done
fi

# Load the previous counter and the boot that produced it. The legacy
# integer-only state file is still accepted as a failure count.
fails=0
state_boot=""
if [ -f "$STATE" ]; then
    state_boot=$(sed -n 's/^boot_id=//p' "$STATE" 2>/dev/null | head -n 1)
    state_fails=$(sed -n 's/^fails=//p' "$STATE" 2>/dev/null | head -n 1)
    if [ -z "$state_fails" ]; then
        state_fails=$(tr -d '\n\r' < "$STATE" 2>/dev/null)
    fi
    case "$state_fails" in
        ''|*[!0-9]*)
            fails=0
            ;;
        *)
            trimmed=$(printf '%s\n' "$state_fails" | sed 's/^0*//')
            [ -n "$trimmed" ] && fails=$trimmed || fails=0
            ;;
    esac
fi
if [ "$fails" -gt "$MAX_FAILURES" ] 2>/dev/null; then
    fails=$MAX_FAILURES
fi

# Inspect every current-boot status.json. Missing current-boot file(s) = no status.
status_seen=0
healthy=0
neutral=0
crashed=0
modes=""

for f in /data/misc/hide_my_applist_*/status.json; do
    if ! status_is_current "$f"; then
        continue
    fi
    status_seen=1

    mode=""
    if [ -s "$f" ]; then
        mode=$(tr -d '\n\r' < "$f" 2>/dev/null | sed -n 's/.*"workMode"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    fi
    modes="$modes ${mode:-?}"

    case "$mode" in
        1) healthy=1 ;;
        3|4) crashed=1 ;;
        2|0) neutral=1 ;;
        *) neutral=1 ;;
    esac
done

save_state() {
    tmp="$STATE.tmp.$$"
    if printf 'boot_id=%s\nfails=%s\n' "$BOOT_ID" "$1" > "$tmp" 2>/dev/null; then
        if mv -f "$tmp" "$STATE" 2>/dev/null; then
            return 0
        fi
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    return 1
}

failure=0

record_failure() {
    failure=1

    # A boot may be evaluated more than once (e.g. manual rerun). Do not
    # increment the consecutive-boot counter for the same boot twice.
    if [ -n "$BOOT_ID" ] && [ "$state_boot" = "$BOOT_ID" ] && [ "$fails" -gt 0 ]; then
        log_msg "$1: failure already counted for this boot ($fails of $MAX_FAILURES)"
        return
    fi

    fails=$((fails + 1))
    if [ "$fails" -gt "$MAX_FAILURES" ]; then
        fails=$MAX_FAILURES
    fi
    if save_state "$fails"; then
        state_boot="$BOOT_ID"
        log_msg "$1: failure #$fails of $MAX_FAILURES"
    else
        log_msg "$1: failure #$fails of $MAX_FAILURES (could not persist state)"
    fi
}

reset_failure_state() {
    if [ "$fails" -ne 0 ] || [ -f "$STATE" ]; then
        rm -f "$STATE"
        state_boot=""
        log_msg "$1: failure counter reset from $fails to 0"
        fails=0
    else
        log_msg "$1: failure counter is 0"
    fi
}

if [ "$healthy" -eq 1 ]; then
    reset_failure_state "workMode=1 (modes:$modes)"
elif [ "$status_seen" -eq 0 ]; then
    record_failure "no current-boot status.json after wait"
elif [ "$neutral" -eq 1 ]; then
    reset_failure_state "neutral status (modes:$modes)"
elif [ "$crashed" -eq 1 ]; then
    record_failure "workMode=3/4 (modes:$modes)"
else
    reset_failure_state "unexpected status state (modes:$modes)"
fi

# After MAX_FAILURES consecutive failed boots, stop the boot loop by creating
# the module disable marker. Nothing is deleted, only the marker is added.
if [ "$failure" -eq 1 ] && [ "$fails" -ge "$MAX_FAILURES" ]; then
    if [ -f "$DISABLE" ]; then
        rm -f "$STATE"
    elif : > "$DISABLE" 2>/dev/null; then
        log_msg "created $DISABLE after $fails consecutive failed boots; module will not load next boot"
        rm -f "$STATE"
    else
        log_msg "failed to create $DISABLE; will retry next boot"
    fi
fi

exit 0
