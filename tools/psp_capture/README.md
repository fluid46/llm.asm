# psp_capture — amdgpu PSP command-stream capture (BC-250)

A tiny kprobe module that dumps every `psp_cmd_submit_buf` call (command id +
first payload dwords) so the working kernel's exact PSP sequence can be
compared against the bare-metal bring-up and the host simulator
(`00-engine/baremetal/tests/amd_psp_sim.asm`).

## Build

Needs the running kernel's headers (`/lib/modules/$(uname -r)/build`). This
board's kernel is clang-built, so use the LLVM toolchain:

```sh
make            # -> pspc.ko
```

## What it prints

```
pspc: cmd=0x5  payload=...          # SETUP_TMR
pspc: cmd=0x6  payload=...          # LOAD_IP_FW  (payload dword 3 = fw_type)
pspc: cmd=0x20 payload=...          # LOAD_TOC
pspc: cmd=0x21 payload=...          # AUTOLOAD_RLC
```

## Triggering — read this first

The probe must be armed **before amdgpu runs `hw_init`**.

- **Do not use a driver rebind/`modprobe -r`.** On this board every bind hangs
  the host and needs a power cycle (`bc250-community/akandr_bc250-rocm/logs/
  rebind-recovery-2026-09-15/`). Unbind alone is harmless; bind is not.
- amdgpu is an early-KMS **initramfs** module here (limine.conf boots the
  initramfs from the btrfs root). To capture a boot, put `pspc` ahead of amdgpu
  in the initramfs — add it to `MODULES` in `/etc/mkinitcpio.conf` and
  regenerate. Back up the current initramfs first; a bad initramfs is not
  recoverable over ssh.
- Loading it on a running system (as done to validate it) is safe: the probe
  arms, nothing calls `psp_cmd_submit_buf` again, and no output appears.

## Validated

`insmod pspc.ko` on the live board arms the kprobe cleanly:

```
pspc: armed on psp_cmd_submit_buf (cmd at %rdx)
```

## Why this matters

The kernel sends **no `LOAD_TOC` and no `AUTOLOAD_RLC`** on this part, because
`psp_v11_0_8` (`IP_VERSION(11,0,8)` + `AMD_APU_IS_CYAN_SKILLFISH2`) sets
`psp->autoload_supported = false` and its funcs table has no `init_microcode`
(so no SOS/TOC is loaded). The path is `SETUP_TMR` → `LOAD_IP_FW` → the gfx
driver's `rlc_start`. The captured stream should show exactly that; the host
simulator asserts it without the board.
