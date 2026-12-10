#!/bin/sh
# One command to resume work on the board.
#
# The next session should not begin by re-reading a document to remember the
# order, or by discovering halfway through that a safety gate was never armed.
# This checks reachability, takes the read-only capture if it can, and prints the
# ordered plan with the live status of each precondition.
#
#   bc250/tools/bc250-resume.sh            status + plan
#   bc250/tools/bc250-resume.sh --capture  also run the read-only umr capture
set -u
HOST=${HOST:-bc250@192.168.50.222}
SECRET=${SECRET:-/home/dan/.t3/userdata/secrets/files/f7c3ada47f015b6513befd4235d6db6e}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
CAPTURE=0
[ "${1:-}" = "--capture" ] && CAPTURE=1

say() { printf '%s\n' "$*"; }
hr()  { printf '%s\n' "------------------------------------------------------------"; }

reachable() {
    timeout 8 ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" 'echo ok' 2>/dev/null | grep -q ok
}

remote() {   # run a shell snippet on the board as root
    if [ -f "$SECRET" ]; then
        timeout 90 ssh -o BatchMode=yes "$HOST" "sudo -S -p '' sh -c '$1'" <"$SECRET" 2>/dev/null
    else
        timeout 90 ssh -o BatchMode=yes "$HOST" "sudo -n sh -c '$1'" 2>/dev/null
    fi
}

hr
say "BC-250 resume  ($(date -Is))"
hr

if ! reachable; then
    say "BOARD UNREACHABLE at $HOST"
    say ""
    say "Nothing can be done remotely. Before the next GPU cycle, from a console on"
    say "the board (or once it is back on the network), the order is:"
    say ""
    say "  1. cp /root/bc250-tools/*.sh /root/bc250-tools/   # if not already there"
    say "  2. bc250-cycle.sh setup          # idempotent; adds the cycle entries"
    say "  3. bc250-cycle.sh safe-default on"
    say "     reboot; confirm it lands on Linux-no-amdgpu, reboot again, still there"
    say "  4. bc250-tco-test.sh             # the box panics; ~30 s back = TCO fired"
    say "  5. arm LLM-ASM-BC250 with \\LLMTCO on the ESP, read the two markers"
    say "  6. bc250-preflight.sh            # must print PASS"
    say "  7. only then: bc250-deploy.sh <image>, then the baseline M2 cycle"
    say ""
    say "See bc250/SESSION_2026-12-10.md (why) and bc250/IDEAS_next_session.md (what"
    say "to try in the cycle)."
    exit 1
fi

say "board reachable"
say ""

if [ "$CAPTURE" = 1 ]; then
    say "taking the read-only capture (cannot wedge anything)"
    "$REPO/bc250/tools/bc250-capture.sh" && say "capture done" || say "capture failed"
    say ""
fi

hr
say "safety preconditions (read-only)"
hr
remote '/root/bc250-tools/bc250-preflight.sh --explain 2>&1 || true' | sed 's/^/  /'

hr
say "last run"
hr
remote '/root/bc250-tools/bc250-cycle.sh status 2>&1 || true' | sed 's/^/  /'

hr
say "ESP flags present"
hr
remote 'ls /boot 2>/dev/null | grep -i "^LLM" || echo "  (none)"' | sed 's/^/  /'

hr
say "next steps"
hr
cat <<'PLAN'
  1. If preflight did not print PASS, fix that first. It is the whole point.
  2. No LLM* flags -> baseline cycle: bring-up + M2 with nothing extra.
     Expect either the M2 value (marker 0x8f9) or a failure code in LLMFAIL.DAT.
  3. Read LLMBOOT.DAT, LLMFAIL.DAT, LLMR0.DAT before deciding anything.
     New evidence to look at in this image: CP_HQD_ERROR (why the queue failed),
     CP_PQ_STATUS, CP_PQ_WPTR_POLL_CNTL, and marker 0x8fb (the rptr word the CP
     itself writes into our memory - zero means it never fetched the ring).
  4. Wedge during the load? The last marker names the step: 0x8e7 doorbell,
     0x8e8 poller, 0x8e9 EOP fetcher, 0x8ea activation.
PLAN
