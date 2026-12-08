# Reference register data (BC-250 / gfx1013)

Every file here was read from the live board. None of it is inferred. Decode the
`.dat` files with `bc250/tools/decode_regdump.py`; the JSON was produced by
`bc250/tools/pci_regdump.py` while the amdgpu driver held the GPU.

## Format

`.dat` (written by the image's `amd_reg_dump`, via the ESP):
`'MRG1' | tag | count | count * (dword offset, dword value)`.
Offsets are absolute BAR5 dwords (SOC15 `base_address[segment] + mmOFFSET`).
The ESP write path never touches the GPU, so the file survives a wedged MMIO
read - that is why the dump lives on the ESP rather than in a register log.

## The files

| file | when | what it shows |
|---|---|---|
| `amdgpu-postinit.json` | Linux, `amdgpu.fw_load_type=3`, GPU fully up (`card1`, `renderD128`) | **the working target state.** Loaded via PSP + RLC autoload |
| `run1-tag1-cold.dat` | our image, MMIO bound, nothing written | first honest cold reading; 30 registers, no PSP mailbox yet |
| `run1-tag2-poststop.dat` | after `rlc_stop` + CG/PG off | 40 CU unlock visible: `CC=0xffe00000`, `SPI=0x1f` |
| `run1-tag3-ucode-addr.dat` | after `RLC_GPM_UCODE_ADDR = 0x2000` | proves the port is write-only (`0xffffffff` on read) |
| `run2-tag1-cold-with-psp-mailbox.dat` | cold, with MP0 mailbox in the table | `C2PMSG_64 = 0x80000000` (sOS answering) |
| `run2-tag2-poststop.dat` | after stop + CG/PG off | same as run1 tag2, plus mailbox |
| `run2-tag4-ring-1fffd000-autoload-done.dat` | after `SETUP_TMR` + `AUTOLOAD_RLC` | ring below the aperture, both frames consumed |
| `run3-tag4-autoload-rejected.dat` | after `AUTOLOAD_RLC` was refused (`0xf037`) | `C2PMSG_81 = 0x002b4ba6` (sOS alive), `C2PMSG_67 = 0x20` |

## The three facts this data settled

1. **The board is fused to 24 CU**: `CC_GC_SHADER_ARRAY_CONFIG = 0xfff80000` cold
   (`inactive_wgp = 0xfff8` -> 3 WGP per shader array). After our unlock,
   `0xffe00000`. The 40 CU unlock overrides a real fuse, it does not restore
   latent capacity.
2. **`RLC_GPM_STAT[22]` (`RLC_EXEC_ROM_CODE`) is the RLC success criterion**: `1`
   cold (ROM code, no ucode) and `0` in the working dump (loaded microcode
   running). `RLC_RLCS_BOOTLOAD_STATUS` is `0` in *both*, so the old "wait for
   BOOTLOAD_COMPLETE" stage could never pass.
3. **The PSP is already running an sOS** when our image starts
   (`C2PMSG_81 != 0`, which is exactly `psp_v11_0_is_sos_alive`), so no SOS load
   is needed - but it only accepts work once buffers it must read are below the
   firmware's 512 MiB GART aperture.

## Not saved here

The ESP dumps are cleared before each cycle (`rm -f /boot/LLMR*.DAT`), so the
board holds only the most recent run. If a dump is worth keeping, copy it into
this directory in the same session - the raw bytes are the evidence, the prose in
`RESEARCH.md` is only a summary of them.
