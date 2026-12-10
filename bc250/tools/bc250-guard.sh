#!/bin/sh
# Steady-state invariant for the BC-250 bare-metal GPU experiment.
#
# Runs once per boot from bc250-guard.service. It does not touch the GPU and does
# not depend on the experiment image having run. Its job is to make sure that,
# once Linux is up, the machine cannot be sent back into the experiment by
# accident, and that the evidence from the previous boot survives.
#
# Invariant enforced here:
#   * LoaderEntryOneShot is clear. Limine erases it as it consumes it, so if it is
#     still set once Linux is running, something did not consume it - and a
#     one-shot that never clears is a wedge loop: every boot runs the image again
#     and a deterministic early fault repeats forever.
#   * The DEFAULT entry is the amdgpu-free one. This is belt and braces: the
#     default is set on the board by `bc250-cycle.sh safe-default on`, but if
#     anything rewrites it (an operator, a kernel update regenerating
#     limine.conf), the fallback silently becomes the amdgpu entry again and a
#     wedged GPU turns the next boot into a hung kernel.
#
# Evidence, appended to the log and to the journal:
#   * LimineLastBootedEntry - which entry the firmware actually ran
#   * the boot marker from the ESP, decoded the same way the cycle tool does
set -u

ESP=${ESP:-/boot}
LOG=${LOG:-/var/log/bc250-guard.log}
TOOLS=${TOOLS:-/root/bc250-tools/bc250-cycle.sh}
SAFE_ENTRY=Linux-no-amdgpu
BLI_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
EVF=${EVF:-/sys/firmware/efi/efivars}
LIMINE_GUID=03884334-1756-4978-9c8c-86fb8998b4ea

say() { printf '%s %s\n' "$(date -Is)" "$*" >>"$LOG"; }

efivar_get() {   # name -> stdout (empty if unset)
    python3 - "$1" "$BLI_GUID" <<'PY'
import glob, os, sys
name, guid = sys.argv[1], sys.argv[2]
for path in glob.glob(os.path.join(os.environ.get("EVF","/sys/firmware/efi/efivars"), f"{name}-*")):
    print(open(path, "rb").read()[4:].decode("utf-16-le", "replace").rstrip("\0"))
    break
PY
}

last_booted() {
    python3 - "$LIMINE_GUID" <<'PY'
import glob, os, sys
for path in glob.glob(os.path.join(os.environ.get("EVF","/sys/firmware/efi/efivars"), "LimineLastBootedEntry-*")):
    print(open(path, "rb").read()[4:].decode("ascii", "replace").rstrip("\0"))
    break
PY
}

: >"$LOG" 2>/dev/null || true
say "guard start: last booted entry = $(last_booted)"
if [ -f "$TOOLS" ]; then
    "$TOOLS" status >>"$LOG" 2>&1 || say "status failed"
fi

onshot=$(efivar_get LoaderEntryOneShot || true)
if [ -n "${onshot:-}" ]; then
    say "STALE one-shot '$onshot' survived into Linux - clearing (this would have looped)"
    if [ -x "$TOOLS" ]; then
        "$TOOLS" unarm >>"$LOG" 2>&1 || say "unarm failed"
    fi
fi

default=$(efivar_get LoaderEntryDefault || true)
if [ "${default:-}" != "$SAFE_ENTRY" ]; then
    say "default entry is '${default:-unset}', not $SAFE_ENTRY - correcting"
    if [ -x "$TOOLS" ]; then
        "$TOOLS" safe-default on >>"$LOG" 2>&1 || say "safe-default failed"
    fi
fi

# If the watchdog test's stamp is present but unmeasured, this boot is the one that
# followed the panic: record the delay now. Preflight must not compute it later from
# the current uptime, because any further reboot makes the stamp stale and the
# arithmetic meaningless (it reported a 440 s 'backstop' after two unrelated
# cycles).
stamp=/var/log/bc250-tco-test.stamp
if [ -f "$stamp" ] && ! grep -q '^MEASURED_DELAY=' "$stamp"; then
    panic_epoch=$(sed -n 's/^PANIC_EPOCH=//p' "$stamp" | head -1)
    if [ -n "${panic_epoch:-}" ]; then
        now=$(date +%s)
        delay=$((now - panic_epoch))
        # Only meaningful if this boot actually followed the panic.
        if [ "$delay" -ge 0 ] && [ "$delay" -lt 600 ]; then
            {
                echo "MEASURED_DELAY=$delay"
                echo "MEASURED_AT=$(date -Is)"
            } >>"$stamp"
            say "watchdog test measured: reset ~${delay}s after the panic"
        fi
    fi
fi

# A \LLMTCOHOLD cycle leaves the FCH TCO armed across the chainload so that a
# hanging amdgpu probe resets the board. On a boot that worked, it must be cleared
# or the timer would fire later. Magic-close is the documented way to stop it.
if [ ! -e /dev/watchdog ]; then
    modprobe sp5100_tco 2>/dev/null || true
    sleep 1
fi
if [ -e /dev/watchdog ]; then
    { exec 3>/dev/watchdog; printf 'V' >&3; exec 3>&-; } 2>/dev/null \
        && say "watchdog timer cleared (magic close)" \
        || say "could not clear the watchdog timer"
fi

say "guard done: default=$(efivar_get LoaderEntryDefault || true) one-shot=$(efivar_get LoaderEntryOneShot || true)"
exit 0
