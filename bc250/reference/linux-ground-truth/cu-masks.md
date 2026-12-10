# CU / WGP enumeration, the 40-CU question, and power gating

| register | local | **abs** | cold (V) | live (V) | meaning |
|---|---|---|---|---|---|
| `CC_GC_SHADER_ARRAY_CONFIG` | `0x100f` | `0x0226f` | `0xfff80000` | `0xffe00000` | **fuse**: `INACTIVE_WGPS[31:16]`, one bit per WGP in the shader array |
| `CC_GC_SHADER_ARRAY_CONFIG_GEN0` | `0x100b` | `0x0226b` | – | – | the same fuse for a Gen0 link, unused here |
| `GC_USER_SHADER_ARRAY_CONFIG` | `0x1010` | `0x02270` | `0x00000000` | `0x00000000` | VBIOS/user harvest override, same layout |
| `SPI_PG_ENABLE_STATIC_WGP_MASK` | `0x1277` | `0x024d7` | `0x0000ffff` | `0x0000001f` | SPI's **dispatch** gate: `WGP_MASK[4:0]` |
| `RLC_PG_ALWAYS_ON_WGP_MASK` | `0x4c53` | `0x0ec53` | `0x00000003` | `0x0000001f` | RLC power-gating: which WGPs may never be switched off |
| `GB_ADDR_CONFIG` | `0x13de` | `0x0263e` | `0x00000044` | `0x00000044` | topology: `NUM_PIPES=4`, `MAX_COMPRESSED_FRAGS=1`, … |

The three mask registers are GC **segment 0** for `CC`/`GC_USER`/`SPI`, segment **1**
for `RLC_PG_ALWAYS_ON_WGP_MASK` — the one all-three-same-base assumption that
would silently break the unlock.

## What the fuse says, and why 24 is the honest cold reading (V)

`0xfff80000` → `INACTIVE_WGPS = 0xfff8` → 16-bit field with bits 3..15 set → **3
active WGP per shader array** = 6 CU/array. With 2 SE × 2 SH = 4 arrays that is
**24 CU**. So the part is *fused* to 24, and the community "40 CU unlock" does not
restore latent capacity — it overrides a real fuse. Whether the 16 extra CUs
execute correctly is a separate question (the community A/B/A benchmark, (R)).

After our own writes the same register reads `0xffe00000`
(`INACTIVE_WGPS = 0xffe0` → 5 WGP/array → 40 CU) and `SPI=0x1f`,
`RLC_PG_ALWAYS_ON_WGP_MASK=0x1f`: the writes demonstrably land at BAR5.

## The enumeration formula (S, and what it depends on)

`gfx_v10_0_get_wgp_active_bitmap_per_sh()` (`gfx_v10_0.c:10075`):

```c
u32 disabled_mask = ~amdgpu_gfx_create_bitmask(adev->gfx.config.max_cu_per_sh >> 1);
efuse_setting = CC_GC_SHADER_ARRAY_CONFIG.INACTIVE_WGPS;
vbios_setting = GC_USER_SHADER_ARRAY_CONFIG.INACTIVE_WGPS;
disabled_mask |= efuse_setting | vbios_setting;
return ~disabled_mask;
```

`amdgpu_gfx_create_bitmask(n) = (1 << n) - 1`, so the result is
`~(~0 | CC_fuse | USER_fuse) & ((1 << (max_cu_per_sh/2)) - 1)` — i.e. the fuse can
only *reduce* the count below **`max_cu_per_sh`**, which comes from the GPU_INFO
firmware blob (`amdgpu_device.c:2417`, `gpu_info_fw->gc_num_cu_per_sh`).

That gives two possible worlds, and the observed KFD count picks one:

| `max_cu_per_sh` | fuse `0xfff8` (stock) | `CC = 0` (patched) |
|---|---|---|
| 6 | 24 CU (6/array) | **24 CU** — the patch would do nothing |
| 10 | 24 CU (3/array) | **40 CU** (5/array) |

The community patch (R, `duggasco/bc250-40cu-unlock`) reports 24 → 40, so on this
board `max_cu_per_sh` is **10** and the fuse alone produces the 24.

This also explains the "24 vs 40 CU" confusion in `../RESEARCH.md` §0: the driver
enumerates from a register the *fuse* owns, so a stock boot reports 24 no matter
what the SPI/RLC masks say; the unlock writes three registers, not one.

## What the community patch actually does (R, quoted)

It hooks `gfx_v10_0_get_cu_info()`, and *before* the enumeration loop, per SE/SH:

```c
gfx_v10_0_select_se_sh(adev, bc_se, bc_sh, 0xffffffff, 0);
bc_cc_orig = RREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG);
WREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG, 0);          /* clear the fuse */
WREG32_SOC15(GC, 0, mmSPI_PG_ENABLE_STATIC_WGP_MASK, 0x1f);   /* dispatch gate  */
WREG32_SOC15(GC, 0, mmRLC_PG_ALWAYS_ON_WGP_MASK, 0x1f);       /* never power-gate */
```

`gfx_v10_0_select_se_sh()` is a `GRBM_GFX_INDEX` write with the SE/SH index — the
`CC`/`SPI` registers are per shader array, so the selection matters. Our
`amd_enable_all_cus` writes the same three registers with the same broadcast
(no SE/SH selection: it relies on the write reaching all of them, which the
`0xffe00000`/`0x1f` readback supports (V)).

The patch's `bc250_cc_write_mode` is the reason the board is ambiguous: it is **0**
by default, i.e. the running module does not write these registers at all, so
whatever the boot left in `CC` is what the driver enumerates from. Which brings us
to the one genuinely unexplained observation.

## The open anomaly: live `CC` is `0xffe00000` but cold `CC` is `0xfff80000` (V, ? cause)

Our image reads `0xfff80000` *cold* — before it writes anything, on every boot.
A Linux boot with amdgpu reads `0xffe00000`. amdgpu never writes that register in
stock code (`grep` over `gfx_v10_0.c` finds only *reads*), so something between
our cold read and the live read changes it. Candidates:

1. **The PSP/bootloader** programs it while loading `RLC_G` (nothing in the
   kernel's PSP command stream does this directly, but the RLC firmware could).
2. **Residual register state across a warm reboot** — the board is cycled with
   `bc250-cycle.sh`, which reboots rather than power-cycles, and a prior EFI run
   wrote `0xffe00000`. A cold-boot reading would then differ from a warm one.
3. A community `umr` script/service writing it at startup (the board carries
   `~/bc250-cu-live-manager.sh` and a systemd unit, (V) file present).

Distinguishing these is cheap and matters, because it decides whether a bare-metal
boot must do the unlock itself (it already does) and whether the *live* reference
for `CC` is trustworthy at all:

```
# after a real power cycle (not a reboot), before amdgpu:
sudo umr -r cyan_skillfish.gfx1013.CC_GC_SHADER_ARRAY_CONFIG
# then after a plain Linux boot, same command
# and check whether anything writes it:
grep -rn 'CC_GC_SHADER_ARRAY_CONFIG' /usr/lib/modules/*/build 2>/dev/null | grep -v 'RREG32'
systemctl list-units | grep -i bc250
```

Until that is answered, treat `CC_GC_SHADER_ARRAY_CONFIG` as **(V) fuse =
`0xfff80000`** and the live `0xffe00000` as "state whose writer is unidentified".

## The `SPI` mask is a dispatch gate, not an enumeration gate (S)

`SPI_PG_ENABLE_STATIC_WGP_MASK` cold reads `0xffff` (all 16 WGP nominally enabled)
while the fuse says 3 are live. That is not a contradiction: the SPI mask gates
*dispatch* into a WGP, and a harvested WGP still has to be gated off by the
harness. Writing `0x1f` there un-gates the five WGPs the CC override made visible.
The two registers must agree, which is why the community needs both.

`WGP_MASK` is a 16-bit field in the header (`0xffff`) but only 5 bits exist in a
108-CU-class part; `0x1f` is a *value*, not the field mask — our driver's
`AMD_SPI_WGP_MASK 0x1f` is named as if it were the mask. `tests/reg_offsets.py`
checks it as "value must fit the field".
