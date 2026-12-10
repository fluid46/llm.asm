#!/bin/sh
# One-shot boot cycling for the BC-250 bare-metal GPU image.
#
# The trigger is Limine's Boot Loader Interface variable LoaderEntryOneShot: the
# firmware BootOrder is never touched, Limine boots the normal default entry
# (Linux) except for the single boot where a one-shot request names another
# entry, and it erases that request as it consumes it. So a wedged bring-up can
# never become the permanent boot target - the next power-on lands on Linux.
#
#   bc250-cycle.sh setup            add the cycle entries, make one-shot safe
#   bc250-cycle.sh arm ENTRY        boot ENTRY once, at the next reboot
#   bc250-cycle.sh unarm            cancel a pending one-shot
#   bc250-cycle.sh arm-reboot ENTRY arm, then reboot
#   bc250-cycle.sh status           what Limine/our image last did
#   bc250-cycle.sh fix-default [ID] pin Linux as default by BLI id (see below)
#   bc250-cycle.sh safe-default on  make the amdgpu-free entry the DEFAULT (run this
#                                   before any GPU deploy: recovery must not depend
#                                   on the image doing anything)
#   bc250-cycle.sh safe-default off restore the normal Linux default
#   bc250-cycle.sh remember-linux   point Limine back at Linux (before any reboot)
#   bc250-cycle.sh reboot          remember-linux, then reboot
#
# Requires root on the board. ESP defaults to /boot (this board's ESP; /boot/efi
# is a leftover directory inside it, not a mountpoint).
set -eu

ESP=${ESP:-/boot}
CONF=$ESP/limine.conf
MARKER=$ESP/LLMBOOT.DAT
BLI_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
LIMINE_GUID=03884334-1756-4978-9c8c-86fb8998b4ea
LINUX_ENTRY_PATH=CachyOS/linux-cachyos-bc250
# Entry used as the fallback after a GPU cycle. It must NOT load amdgpu: once a
# cycle has wedged part-way through GPU init, amdgpu's probe can hang the box on
# the next boot (the akandr rebind-recovery logs show the same "host stops
# answering"), which turns a recoverable wedge into a power cycle. Booting with
# amdgpu blacklisted always comes up; reboot into the normal entry afterwards.
LINUX_SAFE_PATH=Linux-no-amdgpu
ENTRY_LLM=LLM-ASM-BC250
ENTRY_NOAMD=Linux-no-amdgpu
EFI_BIN=$ESP/EFI/LLM-ASM-BC250/BOOTX64.EFI
KVER_DIR=$(ls -d "$ESP"/*/linux-cachyos-bc250 2>/dev/null | head -1)

need_root() {
    [ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
}

efivar_set() {   # name, value (empty value = delete)
    python3 - "$1" "$BLI_GUID" "$2" <<'PY'
import os, sys, struct
name, guid, value = sys.argv[1], sys.argv[2], sys.argv[3]
path = f"/sys/firmware/efi/efivars/{name}-{guid}"
if value == "":
    if os.path.exists(path):
        os.unlink(path)
    sys.exit(0)
data = struct.pack("<I", 0x7) + value.encode("utf-16-le") + b"\0\0"
with open(path, "wb") as fh:
    fh.write(data)
PY
}

# Point Limine's remembered entry at Linux. Must run before every reboot: if it
# still names the bare-metal entry, an unarmed reboot runs the image again.
cmd_remember_linux() {
    need_root
    python3 - "$LIMINE_GUID" "${1:-$LINUX_ENTRY_PATH}" <<'PYVAR'
import os, subprocess, sys, struct
guid, path = sys.argv[1], sys.argv[2]
target = f"/sys/firmware/efi/efivars/LimineLastBootedEntry-{guid}"
data = struct.pack("<I", 0x7) + path.encode("ascii") + b"\0"
if os.path.exists(target):
    subprocess.run(["chattr", "-i", target], check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
# efivarfs is not seekable and does not support truncate: one write() at offset 0.
fd = os.open(target, os.O_WRONLY | os.O_CREAT, 0o644)
try:
    os.write(fd, data)
finally:
    os.close(fd)
print(f"LimineLastBootedEntry = {path}")
PYVAR
}

efivar_get() {   # name -> stdout (empty if unset)
    python3 - "$1" "$BLI_GUID" <<'PY'
import glob, sys
name, guid = sys.argv[1], sys.argv[2]
for path in glob.glob(f"/sys/firmware/efi/efivars/{name}-*"):
    raw = open(path, "rb").read()[4:]
    print(raw.decode("utf-16-le", "replace").rstrip("\0"))
    break
PY
}

cmd_setup() {
    need_root
    [ -f "$CONF" ] || { echo "no $CONF" >&2; exit 1; }
    [ -f "$CONF.bc250-cycle.bak" ] || cp "$CONF" "$CONF.bc250-cycle.bak"
    [ -n "${KVER_DIR:-}" ] || { echo "no linux-cachyos-bc250 kernel dir under $ESP" >&2; exit 1; }

    # Leave autoboot exactly as the install set it up. The wedge-loop hazard is
    # handled inside the image instead: amd_remember_linux_entry() rewrites
    # Limine's own remembered-entry variable to the Linux entry before the first
    # GPU access, so a wedged run still resumes into Linux, and a bad value
    # degrades to default_entry.
    if grep -q '^remember_last_entry' "$CONF"; then
        sed -i 's/^remember_last_entry:.*/remember_last_entry: yes/' "$CONF"
    else
        printf 'remember_last_entry: yes\n' >> "$CONF"
    fi

    python3 - "$CONF" "$KVER_DIR" "$EFI_BIN" "$ENTRY_LLM" "$ENTRY_NOAMD" <<'PY'
import os, re, sys
conf, kdir, efi_bin, entry_llm, entry_namd = sys.argv[1:6]
text = open(conf).read()

# Pull kernel/initramfs paths + cmdline from the generated bc250 entry so the
# dump entry cannot drift from the real one.
m = re.search(r"^  //linux-cachyos-bc250\n(?:(?:  #.*|  comment:.*)\n)*"
              r"  protocol: linux\n  module_path: (\S+)\n  path: (\S+)\n"
              r"  cmdline: (.*)$", text, re.M)
if not m:
    sys.exit("could not parse the //linux-cachyos-bc250 entry")
initramfs, vmlinuz, cmdline = m.groups()

block = f"""
# --- bc250 bare-metal GPU cycle entries --------------------------------
# Written by bc250/tools/bc250-cycle.sh. One-shot only: armed through the Boot
# Loader Interface LoaderEntryOneShot variable, which Limine erases when used.
/{entry_llm}
    comment: bare-metal GPU bring-up, then hand back to Limine
    protocol: efi
    path: boot():/EFI/LLM-ASM-BC250/BOOTX64.EFI

/{entry_namd}
    comment: cold-state register dump, amdgpu not loaded (VBIOS state preserved)
    protocol: linux
    module_path: {initramfs}
    path: {vmlinuz}
    cmdline: {cmdline} module_blacklist=amdgpu amdgpu.modeset=0

/Linux-amdgpu-direct
    comment: reference trace - force amdgpu to load RLC/CP directly (no PSP)
    protocol: linux
    module_path: {initramfs}
    path: {vmlinuz}
    cmdline: {cmdline} amdgpu.fw_load_type=0

/Linux-amdgpu-backdoor
    comment: reference trace - force amdgpu to use the RLC backdoor autoload
    protocol: linux
    module_path: {initramfs}
    path: {vmlinuz}
    cmdline: {cmdline} amdgpu.fw_load_type=3
"""
# Drop any previous cycle block, then append the fresh one.
text = re.sub(r"\n*# --- bc250 bare-metal GPU cycle entries.*?(?=\Z)", "", text, flags=re.S)
open(conf, "w").write(text.rstrip("\n") + "\n" + block)
print(f"entries: /{entry_llm}, /{entry_namd}")
PY
    echo "remember_last_entry: $(grep -m1 '^remember_last_entry' "$CONF")"
    echo "default_entry:       $(grep -m1 '^default_entry' "$CONF")"
    if [ -f "$EFI_BIN" ]; then
        echo "image:  $(md5sum "$EFI_BIN" | cut -d' ' -f1)  $(stat -c %y "$EFI_BIN")"
    else
        echo "image:  MISSING $EFI_BIN"
    fi
}

cmd_arm() {
    need_root
    [ $# -eq 1 ] || { echo "usage: arm ENTRY" >&2; exit 2; }
    grep -q "^/$1\$" "$CONF" || { echo "no entry /$1 in $CONF" >&2; exit 1; }
    efivar_set LoaderEntryOneShot "$1"
    echo "armed: next boot -> /$1 ($(efivar_get LoaderEntryOneShot))"
}

cmd_unarm() {
    need_root
    efivar_set LoaderEntryOneShot ""
    echo "one-shot cleared"
}

marker_name() {
    case "$1" in
    224) echo "e0 firmware staging";;
    225) echo "e1 entered amd_early_init";;
    226) echo "e2 GPU found";;
    230) echo "e6 AMD_FW.BIN staged";;
    232) echo "e8 entering amd_gpu_bringup";;
    234) echo "ea watchdog armed";;
    2209) echo "8a1 PSP mailbox: sOS ready";;
    2210) echo "8a2 PSP mailbox: no response";;
    2113) echo "841 RLC running loaded microcode (GPM_STAT[22]=0)";;
    2114) echo "842 RLC still in ROM code (GPM_STAT[22]=1) - ucode not loaded";;
    2257) echo "8d1 LOAD_IP_FW CP_ME";;
    2258) echo "8d2 LOAD_IP_FW CP_PFP";;
    2259) echo "8d3 LOAD_IP_FW CP_CE";;
    2260) echo "8d4 LOAD_IP_FW CP_MEC";;
    2261) echo "8d5 LOAD_IP_FW CP_MEC_ME1 (JT)";;
    2264) echo "8d8 LOAD_IP_FW RLC_G";;
    2265) echo "8d9 LOAD_IP_FW SDMA0";;
    2283) echo "8eb amd_psp_load_cur entered";;
    2284) echo "8ec firmware header parsed";;
    2285) echo "8ed image copied to the fw buffer";;
    2286) echo "8ee about to call LOAD_IP_FW";;
    2289) echo "8f1 firmware copy destination (payload)";;
    2290) echo "8f2 firmware copy source (payload)";;
    2291) echo "8f3 firmware copy completed";;
    2273) echo "8e1 submit: reading C2PMSG_67";;
    2275) echo "8e3 submit: writing C2PMSG_67";;
    2276) echo "8e4 submit: wptr written";;
    2249) echo "8c9 about to issue LOAD_IP_FW";;
    2241|2242|2243|2244|2245|2246|2247) echo "8cN GPUVM map of firmware blob $(( $1 - 2241 ))";;
    2266) echo "8da LOAD_IP_FW SDMA1";;
    2249) echo "8c9 about to issue LOAD_IP_FW";;
    129|130|131|132|133|134|135|136|137|138|139|140) echo "stage entered (see runbook)";;
    33553) echo "8311 before RLC_GPM_UCODE_ADDR=0x2000";;
    33554) echo "8312 after RLC_GPM_UCODE_ADDR=0x2000";;
    33555) echo "8313 after last ucode dword";;
    33556) echo "8314 after version write";;
    235) echo "e9 bring-up returned";;
    3595) echo "e0b tco: WDT_CONTROL read back after our arming (payload)";;
    3596) echo "e0c tco: WDT_COUNT read back after our arming (payload)";;
    3597) echo "e0d tco: armed and HELD across the chainload (\\LLMTCOHOLD)";;
    3598) echo "e0e probe: LLMR8.DAT pre-init snapshot written";;
    2292) echo "8f4 about to write the BAR2 doorbell";;
    2293) echo "8f5 doorbell write returned";;
    3591) echo "e07 hqd_load: about to enable doorbell logic";;
    3592) echo "e08 hqd_load: about to arm the wptr poller mask";;
    3593) echo "e09 hqd_load: about to start the EOP fetcher";;
    3594) echo "e0a hqd_load: about to activate the queue";;
    2129) echo "851 bootload probe: complete";;
    2130) echo "852 bootload probe: not complete (diagnostic only)";;
    61440|61441|61442|61443|61444|61445|61446|61447|61448|61449|61450|61451|61452|61453)
        case $(( $1 - 61440 )) in
        0)  echo "f000 bring-up returned: success";;
        13) echo "f00d bring-up returned: diagnostic stop (no ucode load attempted)";;
        20) echo "f014 return: GPUVM map of firmware/queue memory failed (see LLMFAIL.DAT)";;
        *)  echo "f00n bring-up returned: failure stage $(( $1 - 61440 ))";;
        esac;;
    *) echo "";;
    esac
}

# Pin Linux as the default entry by the identifier Limine itself publishes
# (LoaderEntrySelected / LoaderEntries), and drop the index-based default_entry
# that cannot be verified without a screen. Recovery tool only: normal cycles do
# not need it, because the image rewrites Limine's remembered entry to Linux.
cmd_fix_default() {
    need_root
    id=${1:-}
    if [ -z "$id" ]; then
        id=$(efivar_get LoaderEntrySelected)
    fi
    [ -n "$id" ] || { echo "no LoaderEntrySelected and no id given" >&2; exit 1; }
    case $id in
    *llm*|*LLM*) echo "refusing to pin a non-Linux entry ($id)" >&2; exit 1 ;;
    esac
    efivar_set LoaderEntryDefault "$id"
    cp "$CONF" "$CONF.bc250-default.bak"
    sed -i '/^default_entry:/d' "$CONF"
    echo "LoaderEntryDefault = $(efivar_get LoaderEntryDefault)"
    echo "default_entry: line removed (Limine uses the variable only when unset)"
    echo "remember_last_entry: $(grep -m1 '^remember_last_entry' "$CONF" || echo 'unset')"
}

# Make the safe amdgpu-free entry the DEFAULT, so recovery no longer depends on
# anything the GPU image does.
#
# The old arrangement had remember_last_entry: yes, and relied on the image
# rewriting Limine's remembered entry to Linux *before* its first GPU access. If
# the image dies before that write - a fault in early init, a failing EFI
# variable write, a full NVRAM - the remembered entry stays LLM-ASM-BC250, the
# next boot runs the image again, and a deterministic early fault loops forever
# until someone picks an entry by hand. That is a power cycle, i.e. exactly what
# this is meant to prevent.
#
# With remember_last_entry: no and LoaderEntryDefault pointing at the
# amdgpu-free entry, the fallback is a property of the bootloader config, not of
# the payload: whatever happens to the SoC, the next boot lands on Linux without
# amdgpu. Experiments are armed only through LoaderEntryOneShot, which Limine
# erases as it consumes.
cmd_safe_default() {
    need_root
    case "${1:-on}" in
    on)
        # The target must exist. Pointing LoaderEntryDefault at a missing entry
        # can fall through to the first entry in the file - which is the image -
        # so the safety mechanism would cause the very loop it prevents. If the
        # cycle entries are absent (fresh install, regenerated limine.conf),
        # generate them first: setup is idempotent and backs the config up.
        if ! grep -q "^/$ENTRY_NOAMD\$" "$CONF" 2>/dev/null; then
            echo "entry /$ENTRY_NOAMD missing - generating the cycle entries first"
            cmd_setup
        fi
        grep -q "^/$ENTRY_NOAMD\$" "$CONF" \
            || { echo "refusing: /$ENTRY_NOAMD still missing from $CONF" >&2; exit 1; }
        [ -f "$CONF.bc250-safe.bak" ] || cp "$CONF" "$CONF.bc250-safe.bak"
        if grep -q '^remember_last_entry' "$CONF"; then
            sed -i 's/^remember_last_entry:.*/remember_last_entry: no/' "$CONF"
        else
            printf 'remember_last_entry: no\n' >> "$CONF"
        fi
        sed -i '/^default_entry:/d' "$CONF"
        efivar_set LoaderEntryDefault "$ENTRY_NOAMD"
        efivar_set LoaderEntryOneShot ""
        echo "remember_last_entry: $(grep -m1 '^remember_last_entry' "$CONF")"
        echo "LoaderEntryDefault = $(efivar_get LoaderEntryDefault)"
        echo "one-shot           = $(efivar_get LoaderEntryOneShot || true)"
        ;;
    off)
        if grep -q '^remember_last_entry' "$CONF"; then
            sed -i 's/^remember_last_entry:.*/remember_last_entry: yes/' "$CONF"
        else
            printf 'remember_last_entry: yes\n' >> "$CONF"
        fi
        efivar_set LoaderEntryDefault "$LINUX_ENTRY_PATH"
        echo "remember_last_entry: $(grep -m1 '^remember_last_entry' "$CONF")"
        echo "LoaderEntryDefault = $(efivar_get LoaderEntryDefault)"
        ;;
    *) echo "usage: safe-default [on|off]" >&2; exit 2 ;;
    esac
}

cmd_status() {
    need_root
    echo "one-shot request : $(efivar_get LoaderEntryOneShot || true)"
    echo "selected entry   : $(efivar_get LoaderEntrySelected || true)"
    if [ -f "$MARKER" ]; then
        set -- $(od -An -tu4 -N16 "$MARKER")
        stage=$2
        printf 'boot marker      : %s (%s)  magic=%s  written=%s\n' \
            "$(printf '0x%04x' "$stage")" "$(marker_name "$stage")" "$1" \
            "$(stat -c %y "$MARKER")"
    else
        echo "boot marker      : absent (image never ran)"
    fi
    [ -f "$EFI_BIN" ] && echo "image            : $(md5sum "$EFI_BIN" | cut -d' ' -f1) $(stat -c %y "$EFI_BIN")"
    echo "entries          : $(grep -c '^/' "$CONF") in $CONF"
}

case "${1:-}" in
setup)      shift; cmd_setup "$@" ;;
arm)        shift; cmd_arm "$@" ;;
unarm)      shift; cmd_unarm "$@" ;;
arm-reboot) shift; cmd_arm "$@"; cmd_remember_linux "$LINUX_SAFE_PATH"; sync; systemctl reboot ;;
reboot)     shift; cmd_remember_linux; sync; systemctl reboot ;;
remember-linux) shift; cmd_remember_linux ;;
fix-default) shift; cmd_fix_default "$@" ;;
safe-default) shift; cmd_safe_default "$@" ;;
status)     shift; cmd_status "$@" ;;
*)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 2 ;;
esac
