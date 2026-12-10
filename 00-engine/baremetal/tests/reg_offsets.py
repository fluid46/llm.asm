#!/usr/bin/env python3
"""Check every AMD register define in the driver against the AMD register database.

The bare-metal driver addresses BAR5 by *absolute dword offset*
(base_address[BASE_IDX] + mmOFFSET). A missing or wrong base is invisible to the
unit tests, which use the same constant on both sides, so this check compares the
constants themselves against the headers Linux uses, and the IP block bases
against the live board's IP discovery table.

Sources (all optional; each group reports what it could not check):
  * <kernel_refs>/gc_10_1_0_offset.h     GC register offsets + BASE_IDX
  * <kernel_refs>/gc_10_1_0_sh_mask.h    GC field shifts/masks
  * <kernel_refs>/mp_11_0_8_offset.h     PSP (MP0) mailbox offsets
  * <kernel_refs>/thm_10_0_offset.h      THM (thermal) offsets
  * bc250/reference/ip-discovery.json    live IP block bases (umr -ddt capture)

The community checkout is not part of this repo:
    REG_HEADER=~/dev/bc250-community/kernel_refs/gc_10_1_0_offset.h
Without the headers the check prints "skipped" per group and still validates the
IP block bases from the committed discovery table.

Usage:
    python3 reg_offsets.py [gc_offset_header] [-v]
"""
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
DRIVER_DIR = os.path.join(HERE, "..", "drivers", "amd_gfx1013")
DEFAULT_HEADER = os.path.expanduser(
    "~/dev/bc250-community/kernel_refs/gc_10_1_0_offset.h")
KERNEL_REFS = os.path.dirname(DEFAULT_HEADER)
DISCOVERY = os.path.join(REPO, "bc250", "reference", "ip-discovery.json")

# Register names that differ between the driver and the header.
ALIAS = {
    "CP_STAT": "CP_STAT",
    "GCVM_CONTEXT0_PT_LO32": "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32",
    "GCVM_CONTEXT0_PT_HI32": "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_HI32",
    "GCVM_INVALIDATE_ENG0_REQ_REG": "GCVM_INVALIDATE_ENG0_REQ",
    "THM_TCON_CUR_TMP": "THM_TCON_CUR_TMP",
}

# Driver prefixes, longest first. Stripping one yields the register name.
PREFIXES = ("AMD_LOC_", "AMD_MM_", "AMD_RLC_", "AMD_GCVM_", "AMD_CP_",
            "AMD_MP0_", "AMD_GRBM_", "AMD_SH_MEM_", "AMD_GB_", "AMD_THM_",
            "AMD_SPI_", "AMD_CC_", "AMD_GC_USER_", "AMD_")

# Defines that look like register offsets but are constants. Each one is listed
# here deliberately, so a new unverifiable define cannot slip in silently.
NOT_A_REGISTER = {
    # field / bit values (no register behind them)
    "AMD_RLC_ENABLE_F32", "AMD_RLC_BOOTLOAD_COMPLETE",
    "AMD_RLC_PG_NO_SMU_HANDSHAKE", "AMD_GCVM_CONTEXT_CNTL_ENABLE",
    "AMD_GCVM_CONTEXT_CNTL_VAL", "AMD_GCVM_INVAL_L2_PTES",
    "AMD_GCVM_INVAL_L2_PDE0", "AMD_GCVM_INVAL_L2_PDE1",
    "AMD_GCVM_INVAL_L2_PDE2", "AMD_GCVM_INVAL_L1_PTES",
    "AMD_HQD_ACTIVE_IDX", "AMD_HQD_BLOCK_REGS", "AMD_HQD_DOORBELL_EN",
    "AMD_HQD_EOP_RPTR_IDX", "AMD_HQD_EOP_INIT_FETCHER",
    "AMD_IC_INVALIDATE_CACHE", "AMD_IC_INVALIDATE_COMPLETE",
    "AMD_IC_ADDRESS_CLAMP", "AMD_IC_EXE_DISABLE", "AMD_IC_CACHE_POLICY",
    "AMD_IC_VMID_MASK", "AMD_PTE_VALID", "AMD_PTE_SYSTEM",
    "AMD_PTE_SNOOPED", "AMD_PTE_EXECUTABLE", "AMD_PTE_READABLE",
    "AMD_PTE_WRITEABLE", "AMD_PTE_MTYPE_CC", "AMD_MTYPE_CC",
    "AMD_SH_MEM_CONFIG_DEFAULT", "AMD_SH_MEM_BASES_DEFAULT",
    "AMD_GRBM_BROADCAST_ALL", "AMD_GRBM_GUI_ACTIVE", "AMD_GRBM_CP_BUSY",
    "AMD_GCVM_INVALIDATE_REQ_VAL",
}

# Geometry constants: our own policy numbers, not register facts.
GEOMETRY = {"AMD_MAX_SHADER_ENGINES", "AMD_MAX_SH_PER_SE", "AMD_MAX_CU_PER_SH",
            "AMD_CU_PER_WGP"}

# driver constant -> (register, field, kind). See the check for what each kind
# means. Every bitfield constant in amd_regs.inc is listed; a new one that is not
# listed here is reported as unchecked rather than silently passing.
FIELD_EXPECT = {
    "AMD_GRBM_INSTANCE_INDEX_SHIFT": ("GRBM_GFX_INDEX", "INSTANCE_INDEX", "shift"),
    "AMD_GRBM_SA_INDEX_SHIFT": ("GRBM_GFX_INDEX", "SA_INDEX", "shift"),
    "AMD_GRBM_SE_INDEX_SHIFT": ("GRBM_GFX_INDEX", "SE_INDEX", "shift"),
    "AMD_GRBM_SA_BROADCAST_SHIFT": ("GRBM_GFX_INDEX", "SA_BROADCAST_WRITES", "shift"),
    "AMD_GRBM_INSTANCE_BROADCAST_SHIFT": ("GRBM_GFX_INDEX",
                                          "INSTANCE_BROADCAST_WRITES", "shift"),
    "AMD_GRBM_SE_BROADCAST_SHIFT": ("GRBM_GFX_INDEX", "SE_BROADCAST_WRITES", "shift"),
    "AMD_GRBM_GFX_CNTL_VMID_SHIFT": ("GRBM_GFX_CNTL", "VMID", "shift"),
    "AMD_INACTIVE_WGPS_SHIFT": ("CC_GC_SHADER_ARRAY_CONFIG", "INACTIVE_WGPS", "shift"),
    "AMD_INACTIVE_WGPS_MASK": ("CC_GC_SHADER_ARRAY_CONFIG", "INACTIVE_WGPS", "mask"),
    "AMD_GC_USER_INACTIVE_WGPS_SHIFT": ("GC_USER_SHADER_ARRAY_CONFIG",
                                        "INACTIVE_WGPS", "shift"),
    "AMD_GC_USER_INACTIVE_WGPS_MASK": ("GC_USER_SHADER_ARRAY_CONFIG",
                                       "INACTIVE_WGPS", "mask"),
    # 0x1f is a *value* (5 WGP in this shader array), not the field mask: the
    # header field is 16 bits wide because a full part has up to 16 WGP/array.
    "AMD_SPI_WGP_MASK": ("SPI_PG_ENABLE_STATIC_WGP_MASK", "WGP_MASK", "within"),
    "AMD_SPI_WGP_MASK_SHIFT": ("SPI_PG_ENABLE_STATIC_WGP_MASK", "WGP_MASK", "shift"),
    # = SA|INSTANCE|SE broadcast strobes of GRBM_GFX_INDEX, i.e. one write that
    # reaches every instance/SA/SE.
    "AMD_GRBM_BROADCAST_ALL": ("GRBM_GFX_INDEX",
                               ("SA_BROADCAST_WRITES", "INSTANCE_BROADCAST_WRITES",
                                "SE_BROADCAST_WRITES"), "union"),
    "AMD_GRBM_GUI_ACTIVE": ("GRBM_STATUS", "GUI_ACTIVE", "bit"),
    "AMD_GRBM_CP_BUSY": ("GRBM_STATUS", "CP_BUSY", "bit"),
    # DEFAULT_SH_MEM_CONFIG / DEFAULT_SH_MEM_BASES from gfx_v10_0.c, decoded.
    "AMD_SH_MEM_CONFIG_DEFAULT": ("SH_MEM_CONFIG", {
        "ADDRESS_MODE": 0,            # SH_MEM_ADDRESS_MODE_64
        "ALIGNMENT_MODE": 3,          # SH_MEM_ALIGNMENT_MODE_UNALIGNED
        "DEFAULT_MTYPE": 0,
        "RETRY_MODE": 0,              # SH_MEM_RETRY_MODE_ALL
        "INITIAL_INST_PREFETCH": 3,
    }, "compose"),
    "AMD_SH_MEM_BASES_DEFAULT": ("SH_MEM_BASES", {
        "PRIVATE_BASE": 0x6000,       # DEFAULT_SH_MEM_BASES
        "SHARED_BASE": 0x6000,
    }, "compose"),
}

DEFINE_RE = re.compile(r"^%define\s+(AMD_[A-Z0-9_]+)\s+(.*)$")
OFFSET_RE = re.compile(r"#define mm(\w+)\s+(0x[0-9a-fA-F]+)")
BASEIDX_RE = re.compile(r"#define mm(\w+)_BASE_IDX\s+(\d+)")
SHIFT_RE = re.compile(r"#define (\w+)__(\w+)__SHIFT\s+(0x[0-9a-fA-F]+)")
MASK_RE = re.compile(r"#define (\w+)__(\w+)_MASK\s+(0x[0-9a-fA-F]+)L?")


def strip_comments(line):
    return line.split(";")[0]


def read_defines():
    """[(file, lineno, symbol, expression)] for every AMD_* define in the driver."""
    out = []
    for path in sorted(glob.glob(os.path.join(DRIVER_DIR, "*.asm")) +
                       glob.glob(os.path.join(DRIVER_DIR, "*.inc"))):
        for lineno, line in enumerate(open(path), 1):
            m = DEFINE_RE.match(line)
            if not m or line.lstrip().startswith("%ifndef") or "%define" in m.group(2):
                continue
            expr = strip_comments(m.group(2)).strip()
            if not expr or not re.match(r"^[-(0-9A-Za-z_]", expr):
                continue
            out.append((os.path.basename(path), lineno, m.group(1), expr))
    return out


def load_offsets(path):
    if not os.path.exists(path):
        return None, None
    src = open(path).read()
    offsets = {m.group(1): int(m.group(2), 16) for m in OFFSET_RE.finditer(src)}
    base_idx = {m.group(1): int(m.group(2)) for m in BASEIDX_RE.finditer(src)}
    return offsets, base_idx


def load_field_masks(path):
    """{REG: {FIELD: {"shift": n, "mask": n}}} from gc_10_1_0_sh_mask.h."""
    if not os.path.exists(path):
        return {}
    src = open(path).read()
    out = {}
    for m in SHIFT_RE.finditer(src):
        out.setdefault(m.group(1), {}).setdefault(m.group(2), {})["shift"] = \
            int(m.group(3), 16)
    for m in MASK_RE.finditer(src):
        out.setdefault(m.group(1), {}).setdefault(m.group(2), {})["mask"] = \
            int(m.group(3), 16)
    return out


def register_name(symbol):
    """Driver symbol -> header register name, or None when it is not one.

    Returns (kind, name) where kind is "gc" (GC block, offset table decides the
    segment), "mp0" (PSP mailbox) or "thm". The prefix strip is tried for every
    prefix from longest to shortest because the driver mixes conventions:
    AMD_RLC_GPM_UCODE_ADDR strips to RLC_GPM_UCODE_ADDR (only the plain AMD_
    prefix works), while AMD_MM_RLC_CNTL strips all the way to RLC_CNTL.
    """
    name = symbol[:-4] if symbol.endswith("_REG") else symbol
    candidates = []
    for prefix in PREFIXES:
        if not name.startswith(prefix):
            continue
        rest = name[len(prefix):]
        candidates.append(rest)
        if prefix == "AMD_MP0_":
            candidates.append("MP0_SMN_" + rest)
    return candidates


def main(argv):
    header = DEFAULT_HEADER
    verbose = "-v" in argv
    args = [a for a in argv if not a.startswith("-")]
    if args:
        header = args[0]

    gc_off, gc_idx = load_offsets(header)
    mp_off, mp_idx = load_offsets(os.path.join(os.path.dirname(header),
                                               "mp_11_0_8_offset.h"))
    thm_off, _ = load_offsets(os.path.join(os.path.dirname(header),
                                           "thm_10_0_offset.h"))
    fields = load_field_masks(os.path.join(os.path.dirname(header),
                                           "gc_10_1_0_sh_mask.h"))

    if not os.path.exists(DISCOVERY):
        print(f"FAIL: no IP discovery table at {DISCOVERY}")
        return 1
    disc = json.load(open(DISCOVERY))

    def addr(value):
        """The table stores addresses as hex strings; accept both."""
        return int(value, 16) if isinstance(value, str) else int(value)

    segment_base = {i: addr(v) for i, v in enumerate(disc["gc"]["base"])}
    block_base = {
        "MP0": addr(disc["mp0"]["base"]),
        "THM": addr(disc["thm"]["base"]),
    }

    problems = []
    checked = {"offset": 0, "local": 0, "field": 0, "base": 0}
    validated = set()

    # --- the IP block bases the driver hardcodes -----------------------------
    base_expect = {
        "AMD_GC_BASE_DW": segment_base[0],
        "AMD_GC_SEG1_DW": segment_base[1],
        "AMD_GC_SEG2_DW": segment_base[2],
        "AMD_MP0_BASE_DW": block_base["MP0"],
        "AMD_THM_BASE_DW": block_base["THM"],
        "AMD_HDP_BASE_DW": addr(disc["hdp"]["base"]),
        "AMD_MMHUB_BASE_DW": addr(disc["mmhub"]["base"]),
        "AMD_OSSSYS_BASE_DW": addr(disc["osssys"]["base"]),
        "AMD_SMUIO_BASE_DW": addr(disc["smuio"]["base"]),
        "AMD_MMIO_BAR": disc["mmio_bar"],
    }
    env = {k: v for k, v in base_expect.items()}
    env.update(segment_base={})

    defines = read_defines()

    # Resolve the define graph (AMD_MM_* refer to AMD_LOC_*, which refer to
    # nothing else) so the checks below can evaluate every expression. Anything
    # left unresolved after the fixpoint is reported, never silently skipped.
    for _ in range(6):
        progress = False
        for _, _, symbol, expr in defines:
            if symbol in env:
                continue
            try:
                value = eval(expr, {"__builtins__": {}}, env)
            except Exception:
                continue
            if isinstance(value, int):
                env[symbol] = value
                progress = True
        if not progress:
            break
    for _, _, symbol, expr in defines:
        if symbol in base_expect:
            try:
                value = eval(expr, {"__builtins__": {}}, dict(env))
            except Exception:
                continue
            checked["base"] += 1
            validated.add(symbol)
            if value != base_expect[symbol]:
                problems.append(f"{symbol} = {value:#x}, live IP discovery says "
                                f"{base_expect[symbol]:#x}")

    if not gc_off:
        print(f"skipped: no gc register header at {header} "
              f"(pass the path to gc_10_1_0_offset.h to check registers)")
        print(f"ok: {checked['base']} IP block bases match the live IP discovery "
              f"table (register offsets not checked)")
        return 0

    # --- every register-offset define ---------------------------------------
    unresolved = []
    field_defs = []
    for fname, lineno, symbol, expr in defines:
        if symbol in base_expect or symbol in GEOMETRY:
            continue
        if symbol.endswith("_INC"):
            continue
        if symbol in NOT_A_REGISTER:
            # A bit/field/PTE constant. FIELD_EXPECT below checks the ones that
            # have a header field behind them.
            field_defs.append((fname, lineno, symbol, expr))
            continue
        src = offsets = idx = reg = None
        if not symbol.endswith("_INC"):
            for cand in register_name(symbol):
                cand = ALIAS.get(cand, cand)
                if gc_off and cand in gc_off:
                    src, offsets, idx, reg = "gc", gc_off, gc_idx, cand
                    break
                if mp_off and cand in mp_off:
                    src, offsets, idx, reg = "mp0", mp_off, mp_idx, cand
                    break
                if thm_off and cand in thm_off:
                    src, offsets, idx, reg = "thm", thm_off, {}, cand
                    break
        if src is None:
            # Not a register offset: either a field/bit value or a name we have
            # no header for. Field values are validated separately below.
            field_defs.append((fname, lineno, symbol, expr))
            continue
        try:
            value = eval(expr, {"__builtins__": {}}, dict(env))
        except Exception as exc:
            unresolved.append(f"{fname}:{lineno}: {symbol}: cannot evaluate "
                              f"'{expr}' ({exc})")
            continue
        if symbol.startswith("AMD_LOC_"):
            expected, kind = offsets[reg], "local"
        elif src == "mp0":
            expected, kind = block_base["MP0"] + offsets[reg], "offset"
        elif src == "thm":
            expected, kind = block_base["THM"] + offsets[reg], "offset"
        else:
            expected = segment_base.get(idx.get(reg, 0), 0) + offsets[reg]
            kind = "offset"
        checked[kind] += 1
        validated.add(symbol)
        if value != expected:
            seg = f"seg {idx.get(reg, 0)}" if src == "gc" and not \
                symbol.startswith("AMD_LOC_") else "local"
            problems.append(f"{fname}:{lineno}: {symbol} = {expr} -> {value:#x}, "
                            f"header {reg} ({seg}) = {expected:#x}")

    # --- bitfield defines the driver spells out itself -----------------------
    # The driver names field constants by meaning (AMD_INACTIVE_WGPS_MASK), not
    # by register, so the mapping back to a header field is explicit here. Kinds:
    #   shift  the constant is the field's __SHIFT
    #   mask   the constant is the field's _MASK
    #   bit    the constant is 1 << the field's __SHIFT
    #   within the constant is a value that must fit the field's mask
    #   compose a whole-register default: {field: expected decoded value}
    for fname, lineno, symbol, expr in field_defs:
        spec = FIELD_EXPECT.get(symbol)
        if spec is None or symbol not in env:
            continue
        reg, fld, kind = spec
        value = env[symbol]
        if kind == "compose":
            for sub, want in fld.items():
                here = fields.get(reg, {}).get(sub, {})
                if "shift" not in here or "mask" not in here:
                    continue
                got = (value & here["mask"]) >> here["shift"]
                checked["field"] += 1
                validated.add(symbol)
                if got != want:
                    problems.append(f"{fname}:{lineno}: {symbol} has {sub}={got}, "
                                    f"expected {want}")
            continue
        if kind == "union":
            want = 0
            for sub in fld:
                want |= fields.get(reg, {}).get(sub, {}).get("mask", 0)
            checked["field"] += 1
            validated.add(symbol)
            if value != want:
                problems.append(f"{fname}:{lineno}: {symbol} = {value:#x}, "
                                f"header {reg} broadcast masks OR to {want:#x}")
            continue
        here = fields.get(reg, {}).get(fld, {})
        if "shift" not in here:
            continue
        want = {"shift": here.get("shift"), "mask": here.get("mask"),
                "bit": 1 << here["shift"], "within": here.get("mask")}[kind]
        if want is None:
            continue
        checked["field"] += 1
        validated.add(symbol)
        if kind == "within":
            if value & ~want:
                problems.append(f"{fname}:{lineno}: {symbol} = {value:#x} does "
                                f"not fit {reg}__{fld} (mask {want:#x})")
        elif value != want:
            problems.append(f"{fname}:{lineno}: {symbol} = {value:#x}, header "
                            f"{reg}__{fld} says {want:#x}")

    # --- definitions that must never go unchecked --------------------------
    # Every AMD_LOC_/AMD_MM_ define is a register by construction in this driver;
    # finding one that the headers cannot explain means the name or the header
    # set is wrong, and silence there is how the 0x0e77 CP_HQD_ACTIVE survived.
    for fname, lineno, symbol, expr in defines:
        if symbol in validated or symbol in GEOMETRY or symbol.endswith("_INC"):
            continue
        if symbol.startswith(("AMD_LOC_", "AMD_MM_")):
            problems.append(f"{fname}:{lineno}: {symbol} is a register define the "
                            f"headers do not know")

    # amd_regs.inc is the project's register map, so every define in it must be
    # accounted for. Elsewhere the driver also holds struct offsets (MQD_*,
    # AMD_AQL_*, AMD_FW_*) that come from other sources and are pinned by
    # tests/amd_driver_smoke.asm instead.
    regs_total = [d for d in defines
                  if d[0] == "amd_regs.inc" and not d[2].endswith("_INC")]
    unaccounted = [d for d in regs_total
                   if d[2] not in validated and d[2] not in GEOMETRY]
    coverage = (len(regs_total) - len(unaccounted), len(regs_total),
                sum(1 for d in regs_total if d[2] in GEOMETRY))
    unknown = {p.split(":")[2].strip() for p in problems
               if "headers do not know" in p}
    for fname, lineno, symbol, expr in unaccounted:
        if symbol in unknown:
            continue
        problems.append(f"{fname}:{lineno}: {symbol} is not validated by any group")

    # --- report -------------------------------------------------------------
    for note in unresolved:
        print(f"  unresolved: {note}")

    skips = []
    for fname, lineno, symbol, expr in field_defs:
        if symbol.endswith("_SHIFT") or symbol.endswith("_MASK"):
            skips.append(f"{fname}:{lineno}: {symbol}")
    if skips and verbose:
        for s in skips:
            print(f"  not checked against the mask header: {s}")

    if problems:
        for p in problems:
            print(f"MISMATCH {p}")
        total = sum(checked.values())
        print(f"FAIL: {len(problems)} of {total} register facts disagree with "
              f"the hardware database")
        return 1
    print(f"amd_regs.inc: {coverage[1]} defines, {coverage[0] - coverage[2]} "
          f"validated against the headers, {coverage[2]} exempt (the part "
          f"topology constants AMD_MAX_*/AMD_CU_PER_WGP: no header defines them)")
    print(f"ok: {checked['offset']} absolute register offsets, "
          f"{checked['local']} local offsets, {checked['field']} bitfields, "
          f"{checked['base']} IP block bases - 0 mismatches "
          f"(gc={bool(gc_off)} mp0={bool(mp_off)} thm={bool(thm_off)})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
