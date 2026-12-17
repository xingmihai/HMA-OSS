#!/system/bin/sh

# Resolve the module directory even when invoked as `sh update_desc.sh` (no slash).
if [ "${0%/*}" = "$0" ]; then
MODDIR="$(pwd)"
else
MODDIR="${0%/*}"
fi

read_boot_id() {
    boot_id=""
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        boot_id=$(tr -d '\n\r' < /proc/sys/kernel/random/boot_id 2>/dev/null)
    fi

    if [ -z "$boot_id" ] && [ -r /proc/1/stat ]; then
        boot_id=$(sed 's/.*) //' /proc/1/stat 2>/dev/null | cut -d' ' -f20)
    fi

    printf '%s' "$boot_id"
}

status_boot_id() {
    tr -d '\n\r' < "$1" 2>/dev/null |
        sed -n 's/.*"bootId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
        head -n 1
}

BOOT_ID=$(read_boot_id)

ORIG_DESC=$(grep "^description=" "$MODDIR/module.prop.bak" 2>/dev/null | cut -d= -f2-)
ORIG_DESC_FIX=$(printf '%s\n' "$ORIG_DESC" | sed 's/[&/\]/\\&/g')

# Pick the most meaningful current-boot status.json when several dirs happen
# to exist. Prefer healthy (1), then neutral (2/0), then a loading/crashed
# result (3/4), then unknown. Stale bootId files are ignored.
STATUS_FILE=""
MODE="0"
BEST_RANK=0

for f in /data/misc/hide_my_applist_*/status.json; do
    [ -f "$f" ] || continue
    [ -n "$BOOT_ID" ] || continue
    [ "$(status_boot_id "$f")" = "$BOOT_ID" ] || continue
    m=""
    if [ -s "$f" ]; then
        m=$(tr -d '\n\r' < "$f" 2>/dev/null | sed -n 's/.*"workMode"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    fi
    case "$m" in
        1) rank=4 ;;
        2|0) rank=3 ;;
        3|4) rank=2 ;;
        *) rank=0 ;;
    esac
    if [ "$rank" -gt "$BEST_RANK" ]; then
        BEST_RANK=$rank
        STATUS_FILE=$f
        MODE=$m
    fi
done

echo "Status file: ${STATUS_FILE:-<none>}"

case "$MODE" in
    1) STATUS="[✅ System service loaded]" ;;
    2) STATUS="[⚠️ Sick mode - Disabled hooks]" ;;
    3) STATUS="[⏳ Loading]" ;;
    4) STATUS="[❌ System service crashed]"  ;;
    *) STATUS="[❓ Unknown]" ;;
esac

echo "Detected status: $STATUS"

if [ -f "$MODDIR/module.prop" ]; then
    sed -i "s/^description=.*/description=$STATUS $ORIG_DESC_FIX/" "$MODDIR/module.prop"
fi
