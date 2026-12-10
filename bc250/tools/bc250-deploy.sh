#!/bin/sh
# Deploy the bare-metal image to the file the boot path actually reads - and
# prove it. Written after losing a session to a stale copy: the ESP is /boot,
# /boot/efi is a leftover directory inside the same FAT32, so an image copied
# there is never booted and every hardware cycle tests the same old binary.
#
#   bc250-deploy.sh [BUILD]        copy + verify (default: build/BOOTX64_AMD.EFI)
#   bc250-deploy.sh --check [BUILD] report only, change nothing
#
# Targets are resolved from the boot configuration, not assumed:
#   * every limine entry with protocol efi and a `path: boot():...` of our image
#   * every firmware boot entry whose device path names the same file
# Duplicate copies of the same filename elsewhere on the ESP are reported as
# suspects, because that is exactly how the stale-binary trap happens.
set -eu
ESP=${ESP:-/boot}
CONF=$ESP/limine.conf
IMAGE_NAME=BOOTX64.EFI
CHECK=0
case ${1:-} in
--check) CHECK=1; shift ;;
esac
BUILD=${1:-$(dirname "$0")/../../../00-engine/baremetal/build/BOOTX64_AMD.EFI}
BUILD=$(cd "$(dirname "$BUILD")" && pwd)/$(basename "$BUILD")

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

# --- recovery gate ----------------------------------------------------------
# No GPU image goes onto a board that cannot get itself back. The check is
# mechanical on purpose: the one time it mattered, the recovery story was a
# watchdog nobody had seen fire plus a fallback that depended on the payload
# rewriting an EFI variable before it touched the GPU. See bc250-preflight.sh.
# NO_RECOVERY_CHECK=1 is for a rescue where the board is already unreachable;
# it has to be typed out, so it cannot happen by habit.
if [ "${NO_RECOVERY_CHECK:-0}" != 1 ]; then
    PREFLIGHT=$(dirname "$0")/bc250-preflight.sh
    [ -x "$PREFLIGHT" ] || fail "no $PREFLIGHT - refusing to deploy without a recovery check"
    "$PREFLIGHT" || fail "recovery preflight failed - refusing to deploy (NO_RECOVERY_CHECK=1 to override)"
fi

# --- targets named by the boot configuration -------------------------------
targets=$(awk '
    /^\/LLM-ASM/ { ours=1; next }
    /^\//       { ours=0 }
    ours && /path: *boot\(\):/ { sub(/.*boot\(\):/, ""); sub(/^\//, ""); print }
' "$CONF" 2>/dev/null | sort -u)
[ -n "$targets" ] || fail "no chainload entry for the image in $CONF"

# --- firmware boot entries must agree ---------------------------------------
fw_entries=$(efibootmgr -v 2>/dev/null | grep -i "$IMAGE_NAME" || true)
if [ -n "$fw_entries" ]; then
    while read -r line; do
        devpath=$(printf '%s\n' "$line" | sed -n 's/.*HD([^)]*)\/\(.*\)/\1/p')
        [ -n "$devpath" ] || continue
        devpath=$(printf '%s' "$devpath" | tr '\\' '/' | tr 'A-Z' 'a-z')
        matches=0
        for t in $targets; do
            [ "$devpath" = "$(printf '%s' "$t" | tr 'A-Z' 'a-z')" ] && matches=1
        done
        [ "$matches" = 1 ] || echo "WARN: firmware entry points at \\$devpath, which is not a deploy target"
    done <<EOF
$fw_entries
EOF
fi

# --- stale copies -----------------------------------------------------------
dup=$(find "$ESP" -mindepth 1 -iname "$IMAGE_NAME" 2>/dev/null | sed "s|^$ESP/||" | sort)
targets_norm=$(printf '%s\n' $targets | sed 's|^/||' | sort -u)
for f in $dup; do
    case " $(printf '%s' "$targets_norm" | tr '\n' ' ') " in
    *" $f "*) ;;
    *) echo "WARN: other copy on the ESP, not a boot target: $f" ;;
    esac
done

[ -f "$BUILD" ] || fail "no build at $BUILD"
wanted=$(md5sum "$BUILD" | cut -d' ' -f1)
[ "$(stat -c %s "$BUILD")" -gt 65536 ] || fail "$BUILD looks too small to be the image"

echo "build   $wanted  $(stat -c '%y' "$BUILD")  $(stat -c %s "$BUILD") bytes"

for t in $targets; do
    dst=$ESP/$t
    if [ "$CHECK" = 1 ]; then
        [ -f "$dst" ] || { echo "check: MISSING $dst"; continue; }
        got=$(md5sum "$dst" | cut -d' ' -f1)
        [ "$got" = "$wanted" ] && echo "check: ok      $dst" || echo "check: STALE   $dst ($got)"
        continue
    fi
    install -d "$(dirname "$dst")"
    install -m 700 "$BUILD" "$dst"
    got=$(md5sum "$dst" | cut -d' ' -f1)
    [ "$got" = "$wanted" ] || fail "$dst has $got after copy, expected $wanted"
    echo "deployed       $dst  $got"
done

# --- payloads the image reads from the ESP root -----------------------------
for p in AMD_FW.BIN KERNELS.BIN; do
    if [ -f "$ESP/$p" ]; then
        echo "payload        $ESP/$p  $(md5sum "$ESP/$p" | cut -d' ' -f1)  $(stat -c %y "$ESP/$p")"
    else
        echo "payload        $ESP/$p MISSING (bring-up will skip itself)"
    fi
done

# --- one-shot arming state --------------------------------------------------
[ "$CHECK" = 1 ] || echo "arm with: bc250-cycle.sh arm-reboot LLM-ASM-BC250"
