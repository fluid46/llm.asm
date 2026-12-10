#!/bin/sh
# First contact: pull the read-only live capture off the board and compare.
#
# This is the one thing worth doing the instant the board answers, because it
# cannot wedge anything (umr pokes the working Linux GPU through the kernel
# driver's own interfaces, it does not touch the CP) and it settles questions
# that would otherwise cost hardware cycles:
#   * CP_PQ_WPTR_POLL_CNTL / _CNTL1 / CP_PQ_STATUS - does the working queue arm
#     the wptr poller, or does it rely on a doorbell alone?
#   * CP_MEC_DOORBELL_RANGE_LOWER/UPPER - which doorbell indices are the MEC's
#   * the PSP mailbox state on a working GPU
#
# Runs from this checkout; drives the board over ssh; changes nothing on it.
#
#   bc250/tools/bc250-capture.sh            capture, compare, leave the TSV here
#   bc250/tools/bc250-capture.sh --commit   also commit the snapshot
set -eu
HOST=${HOST:-bc250@192.168.50.222}
SECRET=${SECRET:-/home/dan/.t3/userdata/secrets/files/f7c3ada47f015b6513befd4235d6db6e}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
STAMP=$(date +%F)
OUT=$REPO/bc250/emulation/live-$STAMP.tsv
COMMIT=0
[ "${1:-}" = "--commit" ] && COMMIT=1

say() { printf '%s\n' "$*" >&2; }

say "== reachable?"
ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" 'echo ok' >/dev/null || {
    say "board not reachable at $HOST - nothing done"; exit 1; }

say "== is the GPU healthy on Linux first?"
ssh -o BatchMode=yes "$HOST" 'cat /sys/class/drm/card*/device/product_name 2>/dev/null; lsmod | grep -c "^amdgpu" || true; lspci -nn | grep -i "1002:13fe" || true' || true

say "== shipping the capture script (the repo copy is authoritative)"
REMOTE=/tmp/bc250-read-live.py
scp -q "$REPO/bc250/emulation/read_live.py" "$HOST:$REMOTE" || {
    say "scp failed - is the board still reachable?"; exit 1; }
scp -q "$REPO/bc250/emulation/report.py" "$HOST:/tmp/bc250-report.py" || true

say "== capture (read-only, umr)"
if [ -f "$SECRET" ]; then
    ssh "$HOST" "sudo -S -p '' python3 $REMOTE" <"$SECRET" >"$OUT.tmp"
else
    say "no secret file at $SECRET - assuming passwordless sudo"
    ssh "$HOST" "sudo -n python3 $REMOTE" >"$OUT.tmp"
fi

if [ ! -s "$OUT.tmp" ]; then
    say "capture produced nothing - check umr and the secret file"
    rm -f "$OUT.tmp"; exit 1
fi
mv "$OUT.tmp" "$OUT"
say "== wrote $OUT ($(grep -c . "$OUT") lines)"

say "== compare against the driver"
python3 "$REPO/bc250/emulation/report.py" || true

if [ "$COMMIT" = 1 ]; then
    cd "$REPO"
    git add "bc250/emulation/live-$STAMP.tsv"
    git commit -q -m "bc250: live capture $STAMP

Read-only umr capture from the working Linux GPU, taken before any further
hardware cycle. Fills the gaps in PENDING-CAPTURE.txt - in particular the CP wptr
poller registers and the MEC doorbell range, which decide whether the doorbell-
free submit is even a real path on this part."
    git push -q origin bc250-gfx1013
    say "== committed and pushed"
fi
