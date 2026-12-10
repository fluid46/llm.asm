#!/bin/sh
# Prove the AMD FCH TCO watchdog actually resets the SoC - the thing every GPU
# cycle has been assuming and nobody has verified.
#
# Safe by construction: kernel.panic=N makes panic() spin in a delay loop and
# then call emergency_restart() itself, so the machine comes back even if the
# watchdog is dead. The *time* it takes back tells you which one did it:
#   ~ the watchdog timeout  -> the TCO fired, our arming contract holds
#   ~ the panic timeout     -> the TCO did not fire; a hung SoC means a power cycle
#
# Run as root on the board. It reboots the machine.
set -u
# The gap has to dwarf POST time, or the two outcomes look alike: a 30 s watchdog
# plus ~15 s of POST is the same wall-clock as a 45 s panic backstop plus none.
# 20 vs 120 leaves a minute of daylight between them.
WDT_TIMEOUT=${WDT_TIMEOUT:-20}
PANIC_TIMEOUT=${PANIC_TIMEOUT:-120}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

echo "== watchdog devices"
ls -l /dev/watchdog* 2>/dev/null || echo "  none present"

if [ ! -e /dev/watchdog ] && [ ! -e /dev/watchdog0 ]; then
    echo "== loading sp5100_tco"
    modprobe sp5100_tco 2>&1 || echo "  modprobe failed"
    sleep 1
fi

dev=$(ls /dev/watchdog 2>/dev/null | head -1)
[ -n "$dev" ] || { echo "no /dev/watchdog - cannot test this way" >&2; exit 1; }

echo "== identity"
cat /sys/class/watchdog/watchdog0/identity 2>/dev/null || true
cat /sys/class/watchdog/watchdog0/timeout_left 2>/dev/null || true

echo "== arming $dev with timeout ${WDT_TIMEOUT}s, panic backstop ${PANIC_TIMEOUT}s"
sysctl -w "kernel.panic=$PANIC_TIMEOUT" >/dev/null || { echo "cannot set kernel.panic" >&2; exit 1; }
python3 - "$dev" "$WDT_TIMEOUT" <<'PY'
import fcntl, os, struct, sys
dev, timeout = sys.argv[1], int(sys.argv[2])
WDIOC_SETTIMEOUT = 0xC0045706
f = os.open(dev, os.O_WRONLY)
os.write(f, b"1")                      # start the device
fcntl.ioctl(f, WDIOC_SETTIMEOUT, struct.pack("i", timeout))
print(f"  watchdog running, timeout now {struct.unpack('i', fcntl.ioctl(f, WDIOC_SETTIMEOUT, struct.pack('i', timeout)))[0]}s")
print("  leaving the fd open; the kernel core pets it until the panic below")
PY

echo "== record the time, then panic (the watchdog is the only thing that can save it)"
{
    echo "PANIC_EPOCH=$(date +%s)"
    echo "PANIC_TIME=$(date -Is)"
    echo "WDT_TIMEOUT=$WDT_TIMEOUT"
    echo "PANIC_TIMEOUT=$PANIC_TIMEOUT"
} > /var/log/bc250-tco-test.stamp
echo "   panic at $(date -Is); TCO -> back in ~$((WDT_TIMEOUT+15))s incl. POST, backstop -> ~$((PANIC_TIMEOUT+15))s" | tee -a /var/log/bc250-tco-test.stamp
sync
echo c > /proc/sysrq-trigger
sleep 300
