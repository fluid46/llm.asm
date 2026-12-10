#!/bin/sh
# Offline tests for the recovery logic: bc250-preflight.sh and bc250-guard.sh.
#
# These scripts are the reason a wedged GPU is not fatal, so "it looks right" is
# not good enough: every rule gets a fixture that must make it fail, and the
# healthy fixture must pass. No board, no root, no EFI.
#
#   sh bc250/tools/test-recovery.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
FAILS=0
CASES=0

setup() {
    T=$(mktemp -d)
    export ESP=$T/boot EVF=$T/efivars STAMP=$T/stamp
    mkdir -p "$ESP" "$EVF" "$T/unit"
    export GUARD_UNIT=$T/unit/bc250-guard.service SKIP_SYSTEMCTL=1
    : >"$GUARD_UNIT"
    cat >"$ESP/limine.conf" <<'EOF'
remember_last_entry: no

/CachyOS/linux-cachyos-bc250
    protocol: linux
    path: boot():/linux/vmlinuz-linux-cachyos-bc250
    cmdline: root=UUID=abc rw

/Linux-no-amdgpu
    protocol: linux
    path: boot():/linux/vmlinuz-linux-cachyos-bc250
    cmdline: root=UUID=abc rw module_blacklist=amdgpu amdgpu.modeset=0
EOF
}

put_efivar() {   # name value
    python3 - "$EVF" "$1" "$2" <<'PY'
import os, struct, sys
evf, name, value = sys.argv[1:4]
with open(os.path.join(evf, f"{name}-test"), "wb") as fh:
    fh.write(struct.pack("<I", 0x7) + value.encode("utf-16-le") + b"\0\0")
PY
}

# healthy: default is the safe entry, watchdog was observed to fire
healthy() {
    put_efivar LoaderEntryDefault Linux-no-amdgpu
    boot=$(( $(date +%s) - 100 ))
    printf 'PANIC_EPOCH=%s\nWDT_TIMEOUT=30\nPANIC_TIMEOUT=45\n' "$((boot - 30))" >"$STAMP"
    export BOOT_EPOCH=$boot
}

check() {   # want label
    want=$1; label=$2
    CASES=$((CASES + 1))
    out=$("$HERE/bc250-preflight.sh" 2>&1); got=$?
    if [ "$got" = "$want" ]; then
        printf '  ok    %s\n' "$label"
    else
        printf '  FAIL  %s: wanted exit %s, got %s\n' "$label" "$want" "$got"
        printf '%s\n' "$out" | sed 's/^/          /'
        FAILS=$((FAILS + 1))
    fi
}

echo "== preflight: the healthy board passes"
setup; healthy;            check 0 "safe default, no stale one-shot, watchdog observed"

echo "== preflight: each way of losing the safety net must fail"
setup; healthy
put_efivar LoaderEntryDefault CachyOS/linux-cachyos-bc250
                           check 1 "default is the amdgpu entry"
setup; healthy
sed -i 's/^remember_last_entry: no/remember_last_entry: yes/' "$ESP/limine.conf"
                           check 1 "remember_last_entry: yes (fallback = last booted)"
setup; healthy
put_efivar LoaderEntryOneShot LLM-ASM-BC250
                           check 1 "stale one-shot would loop the image"
setup; healthy
rm -f "$GUARD_UNIT";       check 1 "guard unit missing"
setup; healthy
printf 'PANIC_EPOCH=%s\nWDT_TIMEOUT=30\nPANIC_TIMEOUT=45\n' "$(( $(date +%s) - 145 ))" >"$STAMP"
export BOOT_EPOCH=$(( $(date +%s) - 100 ))
                           check 1 "reset came from the panic backstop, not the TCO"
setup; healthy
rm -f "$STAMP";            check 1 "watchdog never tested"
setup; healthy
sed -i '/^\/Linux-no-amdgpu$/,/cmdline:/ s/module_blacklist=amdgpu amdgpu.modeset=0//' "$ESP/limine.conf"
                           check 1 "safe entry would bind amdgpu"

echo "== guard: re-asserts the invariants"
setup
put_efivar LoaderEntryOneShot LLM-ASM-BC250
put_efivar LoaderEntryDefault Linux-no-amdgpu
ESP=$ESP EVF=$EVF TOOLS=/nonexistent TMPTOOLS=1 LOG=$T/guard.log \
    "$HERE/bc250-guard.sh" >/dev/null 2>&1
CASES=$((CASES + 1))
if grep -q 'STALE one-shot' "$T/guard.log"; then
    echo "  ok    detects a one-shot that survived into Linux"
else
    echo "  FAIL  did not notice a stale one-shot"
    FAILS=$((FAILS + 1))
fi
CASES=$((CASES + 1))
if grep -q 'last booted entry' "$T/guard.log"; then
    echo "  ok    records which entry the firmware ran"
else
    echo "  FAIL  did not record the booted entry"
    FAILS=$((FAILS + 1))
fi

rm -rf "$T"
echo
if [ "$FAILS" -eq 0 ]; then
    echo "recovery logic: $CASES/$CASES checks passed"
    exit 0
fi
echo "recovery logic: $FAILS of $CASES failed" >&2
exit 1
