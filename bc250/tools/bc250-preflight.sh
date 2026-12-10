#!/bin/sh
# Refuse to deploy a GPU image onto a board that cannot recover itself.
#
# Written because the recovery story was, until now, a set of good intentions:
# a watchdog whose firing had never been observed, and a boot fallback that only
# worked if the payload managed to rewrite an EFI variable before touching the
# GPU. A board that needs a physical power cycle is the one thing a hardware
# cycle must never produce.
#
# Read-only. Prints PASS/FAIL per check; exit 0 only if all hard checks pass.
#   bc250-preflight.sh            check
#   bc250-preflight.sh --explain  also print why each check exists
set -u
ESP=${ESP:-/boot}
CONF=$ESP/limine.conf
SAFE_ENTRY=Linux-no-amdgpu
BLI_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
EVF=${EVF:-/sys/firmware/efi/efivars}
EXPLAIN=0
GUARD_UNIT=${GUARD_UNIT:-/etc/systemd/system/bc250-guard.service}
BOOT_EPOCH=${BOOT_EPOCH:-}
[ "${1:-}" = "--explain" ] && EXPLAIN=1

fails=0
pass() { printf '  PASS  %s\n' "$1"; }
warn() { printf '  WARN  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fails=$((fails + 1)); }
why()  { [ "$EXPLAIN" = 1 ] && printf '        %s\n' "$1"; return 0; }

efivar_get() {
    python3 - "$1" "$BLI_GUID" <<'PY'
import glob, os, sys
name, guid = sys.argv[1], sys.argv[2]
for path in glob.glob(os.path.join(os.environ.get("EVF","/sys/firmware/efi/efivars"), f"{name}-*")):
    print(open(path, "rb").read()[4:].decode("utf-16-le", "replace").rstrip("\0"))
    break
PY
}

echo "== recovery preflight ($CONF)"

# 1. The safe entry must exist and must not load amdgpu.
if grep -q "^/$SAFE_ENTRY\$" "$CONF" 2>/dev/null; then
    pass "entry /$SAFE_ENTRY exists"
    why "this is the entry every failure has to land on"
else
    bad "entry /$SAFE_ENTRY missing from $CONF"
    why "without it there is nothing to fall back to that will not probe the GPU"
fi
# The blacklist must actually be there. An entry *named* Linux-no-amdgpu that
# does not blacklist amdgpu is worse than no safe entry at all, because the name
# is what everyone trusts. Note amdgpu.modeset=0 is NOT sufficient - it still
# loads and probes the driver, which is the part that hangs on a wedged GPU.
safe_cmd=$(awk -v e="/$SAFE_ENTRY" '$0==e{f=1;next} /^\//{f=0} f && /cmdline:/' "$CONF" 2>/dev/null)
if printf '%s' "$safe_cmd" | grep -qE 'module_blacklist=amdgpu|modprobe\.blacklist=amdgpu'; then
    pass "/$SAFE_ENTRY blacklists the amdgpu module"
    why "amdgpu's probe on a half-initialised GPU is what hung the box before"
else
    bad "/$SAFE_ENTRY does not blacklist amdgpu"
    why "the entry name promises a GPU-free boot; the kernel has to actually not load it"
fi

# 2. The default must be the safe entry, and remembered entries must be off.
if grep -q '^remember_last_entry: *no' "$CONF" 2>/dev/null; then
    pass "remember_last_entry: no"
    why "otherwise the last booted entry wins forever, including our image"
else
    bad "remember_last_entry is not 'no'"
    why "with it on, the fallback is whatever the payload last wrote - a payload that dies before writing loops forever"
fi
def=$(efivar_get LoaderEntryDefault || true)
if [ "${def:-}" = "$SAFE_ENTRY" ]; then
    pass "LoaderEntryDefault = $SAFE_ENTRY"
else
    bad "LoaderEntryDefault = '${def:-unset}' (want $SAFE_ENTRY)"
    why "the default is what a reset or power cycle actually boots"
fi

# 3. No stale one-shot.
onshot=$(efivar_get LoaderEntryOneShot || true)
if [ -z "${onshot:-}" ]; then
    pass "no pending one-shot"
else
    bad "stale one-shot '$onshot' armed"
    why "Limine erases it when consumed; one that persists runs the image every boot"
fi

# 4. The guard unit.
if [ -f "$GUARD_UNIT" ] && { [ "${SKIP_SYSTEMCTL:-0}" = 1 ] || systemctl is-enabled bc250-guard.service >/dev/null 2>&1; }; then
    pass "bc250-guard.service installed and enabled"
    why "enforces the two invariants above at every boot, whatever else changes"
else
    bad "bc250-guard.service not installed/enabled"
fi

# 5. The watchdog must have been OBSERVED to fire.
stamp=${STAMP:-/var/log/bc250-tco-test.stamp}
if [ -f "$stamp" ]; then
    panic_epoch=$(sed -n 's/^PANIC_EPOCH=//p' "$stamp" | head -1)
    wdt=$(sed -n 's/^WDT_TIMEOUT=//p' "$stamp" | head -1)
    pan=$(sed -n 's/^PANIC_TIMEOUT=//p' "$stamp" | head -1)
    # The guard records the delay once, at the boot that followed the panic. Doing
    # the arithmetic here instead only works until the next unrelated reboot, after
    # which the stamp is stale and every number computed from it is nonsense.
    # The guard records the delay once, at the boot that followed the panic. Doing
    # the arithmetic here instead only works until the next unrelated reboot, after
    # which the stamp is stale and every number computed from it is nonsense.
    delay=$(sed -n 's/^MEASURED_DELAY=//p' "$stamp" | head -1)
    boot_epoch=${BOOT_EPOCH:-$(date -d "$(uptime -s)" +%s 2>/dev/null || echo 0)}
    if [ -z "${delay:-}" ] && [ "${panic_epoch:-0}" -gt 0 ] \
       && [ "$boot_epoch" -gt "$panic_epoch" ]; then
        delay=$((boot_epoch - panic_epoch))   # provisional: this boot followed it
    fi

    if [ -z "${delay:-}" ]; then
        bad "watchdog test not measured (no MEASURED_DELAY in $stamp)"
        why "boot once after running bc250-tco-test.sh; the guard records the delay then"
    elif [ "$delay" -gt 300 ]; then
        # Only reachable without a recorded measurement: the stamp predates
        # unrelated reboots, so the arithmetic is meaningless. Say that rather than
        # crying "backstop", which would be a lie about the hardware.
        bad "watchdog stamp is stale (delay reads ${delay}s) - rerun bc250-tco-test.sh"
        why "a stale stamp and a failed watchdog must not look alike"
    elif [ "$delay" -lt $(( (wdt + pan) / 2 )) ]; then
        # The delay includes POST, so the gap between the outcomes matters more than
        # either number: TCO gives wdt+POST, the backstop gives pan+POST.
        pass "reset ~${delay}s after the panic - the TCO fired (timeout ${wdt}s + POST)"
        why "observed, not assumed: a hung SoC will reset itself"
    elif [ "$delay" -ge $((pan - 10)) ]; then
        bad "reset came at ~${delay}s - the panic backstop (${pan}s), NOT the watchdog"
        why "a hard hang has no software backstop; a wedge would need a power cycle"
    else
        warn "reset came at ~${delay}s, ambiguous between ${wdt}s+POST and ${pan}s+POST"
    fi
else
    bad "no watchdog test evidence ($stamp)"
    why "run bc250-tco-test.sh; this is the check that turns a wedge from fatal into routine"
fi

# 6. A restorable copy of the boot config.
if ls "$CONF".bc250-*.bak >/dev/null 2>&1; then
    pass "boot config backups present"
else
    warn "no $CONF.bc250-*.bak"
fi

echo
if [ "$fails" -eq 0 ]; then
    echo "PREFLIGHT: PASS - the board can recover itself; deploying is reasonable."
    exit 0
fi
echo "PREFLIGHT: FAIL - $fails hard check(s). Do not deploy a GPU image." >&2
exit 1
