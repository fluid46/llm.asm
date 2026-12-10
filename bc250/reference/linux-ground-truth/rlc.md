# RLC — RunList Controller (GC segment 1)

**Block:** GC, `base_address[1] = 0xa000` (V — live IP discovery). Every register
here carries `_BASE_IDX 1` in `gc_10_1_0_offset.h`; using the segment-0 base
(`0x1260`) instead was a real bug that made every RLC write vanish.

| register | local | **abs** | cold (V) | live (V) | we write | meaning |
|---|---|---|---|---|---|---|
| `RLC_CNTL` | `0x4c00` | `0x0ec00` | `0x0` | `0x1` | `RLC_ENABLE_F32=1` | RLC run/stop. Bit 0 only |
| `RLC_GPM_STAT` | `0x4e6e` | `0x0ee6e` | `0x00f40016` | `0x00b40016` | read-only | **the RLC success criterion**: bit 22 `RLC_EXEC_ROM_CODE` = 1 in ROM, 0 running loaded microcode |
| `RLC_PG_CNTL` | `0x4c43` | `0x0ec43` | `0x0` | `0x0` | `0`, later `[23]=1` | power gating / SMU handshake. Bit 23 = "do not talk to SMU" |
| `RLC_CGCG_CGLS_CTRL` | `0x4c49` | `0x0ec49` | `0x0001003c` | `0x0` | `0` | clock gating; the *firmware* leaves it on, the driver turns it off before start |
| `RLC_SPM_MC_CNTL` | `0x4c71` | `0x0ec71` | `0x0` | `0xf` | `0xf` | SPM vmid. 15 = unmapped vmid, i.e. "SPM has no page tables" |
| `RLC_RLCS_BOOTLOAD_STATUS` | `0x4e8d` | `0x0ee8d` | `0x0` | **`0x0`** | read-only | not a success signal: **0 on a working GPU** |
| `RLC_CSIB_ADDR_LO` | `0x4ca2` | `0x0eca2` | `0x0` | `0x1ffeb000` | not programmed | clear-state buffer base |
| `RLC_CSIB_ADDR_HI` | `0x4ca3` | `0x0eca3` | `0x0` | `0xf4` | not programmed | … |
| `RLC_CSIB_LENGTH` | `0x4ca4` | `0x0eca4` | `0x0` | `0x3b5` | not programmed | DWORD length of the CSB |
| `RLC_GPM_UCODE_ADDR` | `0x5b61` | `0x0fb61` | `0xffffffff` | `0xffffffff` | (direct path only) | write-only port: **reads back `0xffffffff` even while working** |
| `RLC_GPM_UCODE_DATA` | `0x5b62` | `0x0fb62` | `0xffffffff` | `0xffffffff` | (direct path only) | write-only ucode data port |

`RLC_PG_ALWAYS_ON_WGP_MASK` lives here too (`local 0x4c53`, abs `0x0ec53`) — see
`cu-masks.md`.

## The sequence that brings the RLC up (S, then V on silicon)

`gfx_v10_0_rlc_resume()`, the `else` branch — which is the branch this part takes,
because `autoload_supported == false` even though the load type is PSP:

```
rlc.stop()                       RLC_CNTL[0] = 0
RLC_CGCG_CGLS_CTRL = 0           clock gating off
RLC_PG_CNTL        = 0           power gating off
[ PSP mode: no ucode load here — LOAD_IP_FW already did it ]
init_csb()                       RLC_CSIB_ADDR_LO/HI, LENGTH  (we skip it)
update_spm_vmid(0xf)             RLC_SPM_MC_CNTL = 0xf
rlc.start()                      RLC_CNTL[0] = 1
```

and `gfx_v10_0_rlc_start()` first calls
`gfx_v10_0_rlc_smu_handshake_cntl(adev, false)`, i.e. **`RLC_PG_CNTL[23] = 1`**,
"the RLC will not issue any message to the SMU and GFXOFF stays off". This board
has no SMU IP block at all, so that bit is mandatory, not optional.
`gfx_v10_0_rlc_stop()` is a read-modify-write of `RLC_CNTL` (only bit 0 cleared) —
the first version of our `rlc_stop` wrote a constant and clobbered the rest.

Then `gfx_v10_0_wait_for_rlc_autoload_complete()` is **not** reached (autoload is
unsupported), so nothing waits for `RLC_RLCS_BOOTLOAD_STATUS`. Good: it is 0 on a
working GPU, so waiting for `BOOTLOAD_COMPLETE` could never succeed. Our stage-5
wait was wrong and is now diagnostic-only.

### Measured result (V)

```
cold : RLC_CNTL=0x00000000  RLC_GPM_STAT=0x00f40016  RLC_PG_CNTL=0x00000000
      RLC_CGCG_CGLS_CTRL=0x0001003c  RLC_SPM_MC_CNTL=0x0
after: RLC_CNTL=0x00000001  RLC_GPM_STAT=0x00b40016  RLC_PG_CNTL=0x00800000
      RLC_CGCG_CGLS_CTRL=0x00000000  RLC_SPM_MC_CNTL=0xf
```

`0x00b40016` is *bit-identical* to the working Linux GPU, so the RLC on our
image is running the microcode the PSP loaded, with no OS:

- `GFX_POWER_STATUS=1`, `GFX_CLOCK_STATUS=1`, `RLC_BUSY=0`, `RLC_EXEC_ROM_CODE=0`.

`RLC_GPM_STAT[22]` is therefore the one register to read to know whether the RLC
half of the bring-up worked. (Raw dumps: `reference/rlc-up-LLMR{1,3,5}.DAT`.)

## What the RLC is *not* needed for, and what it is

- It is not needed for the register writes themselves: with the RLC in ROM our
  `CC`/`SPI` writes landed (`cu-masks.md`).
- It **is** needed for the GPM ucode port to drain, for CP queues to run, and for
  anything the CP does on a VMID.

## The direct ucode load is not a path on this silicon (V)

Writing `RLC_GPM_UCODE_ADDR = 0x2000` then streaming to `RLC_GPM_UCODE_DATA`
stalls inside the first 1024 dwords and wedges the board; forcing the kernel onto
the same path (`amdgpu.fw_load_type=0`) fails `ring kiq test (-110)` instead. The
port is not armed unless something before us arms it, and on this part that
something is the PSP. **Never retry it.**
