; ============================================================================
; baremetal/tests/amd_probe_binfmt.asm - integration compile check
;
; The AMD driver is assembled TWICE: standalone-ish (GUEST undefined, used by
; amd_driver_smoke.asm) and inside the loader (GUEST defined, -f bin). This
; harness exercises the -f bin / GUEST path with stub console + state symbols so
; a plain build catches macro clashes, duplicate `global`s and undefined
; symbols without needing the whole UEFI image (which still needs NVIDIA-shaped
; manifest/blob staging - see bc250/TODO.md P1-1).
;
;   nasm -Wall -Werror -f bin tests/amd_probe_binfmt.asm -o /tmp/amd_probe.bin
; ============================================================================

bits 64
default rel
%define GUEST 1

; --- stub console / loader symbols the driver calls ---
puts:   ret
hex:    ret
nl:     ret
%macro say 1
    ; no-op in the compile check
%endmacro

align 8, db 0
pci_list:   times 64 db 0
pci_count:  dd 1
gpu_ecam:   dq 0
gpu_pci_id: dd 0
gpu_name_ptr: dq 0
gpu_arch_ptr: dq 0
gpu_tdp_ptr:  dq 0
gpu_bar0:   dq 0
gpu_bar1:   dq 0
gpu_bar3:   dq 0

; --- AMD driver state (normally in state.inc) ---
amd_bar0:           dq 0
amd_cu_info:        times 32 db 0
amd_enable_cus:     dd 0
amd_usable_fb_size: dq 0
amd_aql_ring_base:  dq 0
amd_aql_doorbell:   dq 0
amd_aql_wptr:       dq 0

; --- common state the HAL touches ---
m1_usable_fb:   dq 0
m2_vram_base:   dq 0
m2_vram_cur:    dq 0
m2_vram_limit:  dq 0
hud_temp_c:     dd 0
hud_pstate_num: dd 0
hud_wait_busy:  dq 0
hud_wait_tot:   dq 0

; --- loader symbols the staging path references ---
volume:             dq 0
system_table:       dq 0
handle:             dq 0
file_info:          times 64 db 0
file_info_guid:     times 16 db 0
io_len:             dq 0
file_handle:        dq 0
amd_fw_payload:     dq 0
                    dq 0
amd_fw_ptr:         dq 0
amd_fw_len:         dq 0
amd_kern_ptr:       dq 0
amd_kern_len:       dq 0
amd_kern_payload:   dq 0
                    dq 0
amd_bringup_ctx:    times 192 db 0
amd_bringup_stage:  dd 0
amd_early_done:     dd 0
amd_fb_bar:         dq 0
amd_psp_fwcopy_ptr:   dq 0
amd_psp_fwcopy_gpuva: dq 0
amd_psp_fence_seq:  dd 0
amd_psp_req_ptr:    dq 0
amd_psp_req_len:    dq 0
amd_psp_req_type:   dd 0
amd_psp_req_mode:   dd 0
amd_regdump_buf:    times 332 db 0
amd_marker_payload: dq 0
amd_low_addr:       dq 0
amd_pool_pa:        dq 0
amd_chain_ptr:      dq 0
amd_img_handle:     dq 0
amd_exit_size:      dq 0
amd_exit_data:      dq 0
amd_marker_handle:  dq 0
amd_marker_size:    dq 0
amd_marker_rec:     times 16 db 0
amd_dbg_snp:        dq 0
amd_dbg_up:         dd 0
amd_dbg_handles:    dq 0
amd_dbg_handle_count: dq 0
amd_dbg_proto:      dw 0
amd_dbg_frame:      times 1600 db 0
amd_gpuvm_desc:     times 48 db 0
amd_gpuvm_fail_va:   dq 0
%macro boot_call 1
    xor eax, eax
%endmacro
efi_call:  ret
load_file: ret

; --- driver under test (GUEST form: no `global`, no bits directive) ---
%include "hal/gpu_ops.inc"
%include "drivers/amd_gfx1013/amd_mmio.asm"
%include "drivers/amd_gfx1013/amd_gpuvm.asm"
%include "drivers/amd_gfx1013/amd_hal.asm"
%include "drivers/amd_gfx1013/amd_fw.asm"
%include "drivers/amd_gfx1013/amd_vm.asm"
%include "drivers/amd_gfx1013/amd_aql.asm"
%include "drivers/amd_gfx1013/amd_dbg.inc"
%include "drivers/amd_gfx1013/amd_bringup.asm"
%include "drivers/amd_gfx1013/amd_cp.asm"
%include "drivers/amd_gfx1013/amd_rlc.asm"
%include "drivers/amd_gfx1013/amd_probe.inc"
%include "drivers/amd_gfx1013/amd_data.inc"