; ============================================================================
; drivers/amd_gfx1013/amd_compat.inc - compatibility shims for the AMD image
;
; The shared UEFI loader/UI still contains a few NVIDIA-specific support paths
; (GSP payload staging, the radix3 firmware-table builder, the RM temperature
; RPC client). Until P1-1 generalises them, the AMD image provides clearly
; non-functional stubs plus the two RM handle constants the shared HUD passes to
; the AMD m2_rm_control shim. These stubs return failure and never pretend to
; have done work; they exist so a bootable AMD image can be produced.
; ============================================================================

; RM handles the shared TUI/HUD passes to m2_rm_control (values from ga10x_m2.inc).
%define M2_H_CLIENT   0xc1000001
%define M2_H_SUBDEV   0xc1000003

; Not available on the AMD path: NVIDIA GSP payload staging.
api amd_compat_load_qwen35_payloads
    xor eax, eax
    ret

; Not available on the AMD path: NVIDIA radix3 firmware-table builder.
api amd_compat_radix3_build
    xor eax, eax
    ret

; Not available on the AMD path: ELF firmware section parser (GSP).
api amd_compat_fw_sections
    xor eax, eax
    ret

; Real labels (not `equ` aliases) so `-f bin` needs no relocations.
api load_qwen35_payloads
    xor eax, eax
    ret
api radix3_build
    xor eax, eax
    ret
api fw_sections
    xor eax, eax
    ret
api shared_selftest
    xor eax, eax
    ret