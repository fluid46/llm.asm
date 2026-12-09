#!/usr/bin/env python3
"""Check every AMD register define against gc_10_1_0_offset.h.

The bare-metal driver addresses BAR0 by *absolute dword offset*
(base_address[BASE_IDX] + mmOFFSET). A missing base is invisible to the unit
tests, which use the same constant on both sides, so this check compares the
constants themselves against the register database Linux uses.

Needs the AMDGPU headers; they live in the community checkout, not this repo:
    REG_HEADER=~/dev/bc250-community/kernel_refs/gc_10_1_0_offset.h
Without them the check reports "skipped" and exits 0.
"""
import glob
import os
import re
import sys

DRIVER_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "..", "drivers", "amd_gfx1013")
DEFAULT_HEADER = os.path.expanduser(
    "~/dev/bc250-community/kernel_refs/gc_10_1_0_offset.h")

# base_address[] per GC segment, from the live board's IP discovery (umr -ddt)
SEGMENT_BASE = {0: 0x1260, 1: 0xA000, 2: 0x2402C00}

# local name -> header register name, where the names differ
ALIAS = {
    "AMD_GCVM_CONTEXT0_PT_LO32": "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32",
    "AMD_CP_STAT": "CP_STAT",
    "AMD_MM_CP_STAT": "CP_STAT",
}

DEFINE_RE = re.compile(r"%define\s+(AMD_(?:MM_|CP_|RLC_)?[A-Z0-9_]+)\s+(.+)")


def load_header(path):
    src = open(path).read()
    offsets = {m.group(1): int(m.group(2), 16)
               for m in re.finditer(r"#define mm(\w+)\s+(0x[0-9a-fA-F]+)", src)}
    base_idx = {m.group(1): int(m.group(2))
                for m in re.finditer(r"#define mm(\w+)_BASE_IDX\s+(\d+)", src)}
    return offsets, base_idx


def header_abs(name, offsets, base_idx):
    return SEGMENT_BASE.get(base_idx.get(name, 0), 0) + offsets[name]


def collect(
    header_path=DEFAULT_HEADER,
):
    if not os.path.exists(header_path):
        print(f"skipped: no register header at {header_path}")
        return 0

    offsets, base_idx = load_header(header_path)
    env = {f"AMD_{n}_BASE_DW": v for n, v in
           (("GC", 0x1260), ("GC_SEG1", 0xA000), ("GC_SEG2", 0x2402C00))}
    # driver name -> base value. The driver calls the GC segment bases
    # AMD_GC_SEG1_DW / AMD_GC_SEG2_DW, not AMD_GC_SEG1_BASE_DW, and without these
    # keys every segment-1 define (all RLC_*, the CP ucode ports, GRBM_GFX_INDEX)
    # failed to evaluate and was silently skipped.
    env.update(AMD_GC_SEG1_DW=0xA000, AMD_GC_SEG2_DW=0x2402C00)
    env.update(AMD_THM_BASE_DW=0x16600, AMD_HDP_BASE_DW=0x0F20,
               AMD_MMHUB_BASE_DW=0x1A000, AMD_OSSSYS_BASE_DW=0x10A0,
               AMD_SMUIO_BASE_DW=0x16800)

    # Local GC offsets (AMD_LOC_*). Without these the expression for a define
    # like `AMD_MM_SH_MEM_CONFIG (AMD_GC_BASE_DW + AMD_LOC_SH_MEM_CONFIG)` cannot
    # be evaluated and the define is SKIPPED - which silently hid most of the
    # register map from this check. Collect them first.
    loc_re = re.compile(r"%define\s+(AMD_LOC_[A-Z0-9_]+)\s+(0x[0-9a-fA-F]+)")
    for path in sorted(glob.glob(os.path.join(DRIVER_DIR, "*.inc")) +
                       glob.glob(os.path.join(DRIVER_DIR, "*.asm"))):
        for m in loc_re.finditer(open(path).read()):
            env[m.group(1)] = int(m.group(2), 16)

    bad = 0
    checked = 0
    skipped = []
    for path in sorted(glob.glob(os.path.join(DRIVER_DIR, "*.asm")) +
                       glob.glob(os.path.join(DRIVER_DIR, "*.inc"))):
        for lineno, line in enumerate(open(path), 1):
            m = DEFINE_RE.match(line)
            if not m:
                continue
            symbol, expr = m.group(1), m.group(2).split(";")[0].strip()
            reg = ALIAS.get(symbol) or (
                symbol[7:] if symbol.startswith("AMD_MM_") else symbol[4:])
            if reg not in offsets:
                if symbol.startswith("AMD_MM_"):
                    skipped.append(f"{symbol} ({reg} not in header)")
                continue
            try:
                value = eval(expr, {"__builtins__": {}}, dict(env))
            except Exception as exc:
                if symbol.startswith("AMD_MM_"):
                    skipped.append(f"{symbol}: {exc}")
                continue
            checked += 1
            expected = header_abs(reg, offsets, base_idx)
            if value != expected:
                bad += 1
                print(f"{os.path.basename(path)}:{lineno}: {symbol} = {expr} "
                      f"-> {value:#x}, header says {reg} = {expected:#x}")
    if bad:
        print(f"FAIL: {bad} of {checked} register defines disagree with the header")
        return 1
    for note in skipped:
        print(f"  skipped: {note}")
    print(f"ok: {checked} register defines match the header ({len(skipped)} skipped)")
    return 0


if __name__ == "__main__":
    sys.exit(collect(sys.argv[1] if len(sys.argv) > 1 else DEFAULT_HEADER))
