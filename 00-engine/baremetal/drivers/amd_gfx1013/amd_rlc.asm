; ============================================================================
; drivers/amd_gfx1013/amd_rlc.asm - gfx1013 RLC microcode load / start / wait
;
; Faithful port of gfx_v10_0_rlc_load_microcode, gfx_v10_0_rlc_start,
; gfx_v10_0_rlc_smu_handshake_cntl, gfx_v10_0_update_spm_vmid_internal,
; gfx_v10_0_wait_for_rlc_autoload_complete and gfx_v10_0_init_csb.
; Offsets from gc_10_1_0_offset.h with the SOC15 GC segment-1 base (0xa000)
; applied where _BASE_IDX == 1.
;
; Status: register sequences unit-tested against a synthetic BAR0
; (tests/amd_driver_smoke.asm). Not yet run on BC-250 silicon. The clear-state
; buffer contents (gfx10_cs_data) are still TODO; amd_rlc_init_csb only programs
; the CSIB registers, and bring-up does not call it yet.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%define AMD_RLCG_UCODE_LOADING_START   0x00002000
%define AMD_RLC_GPM_UCODE_ADDR         (AMD_GC_SEG1_DW + 0x5b61)
%define AMD_RLC_GPM_UCODE_DATA         (AMD_GC_SEG1_DW + 0x5b62)
%define AMD_RLC_CNTL                   (AMD_GC_SEG1_DW + 0x4c00)
%define AMD_RLC_ENABLE_F32             (1 << 0)
%define AMD_RLC_RLCS_BOOTLOAD_STATUS   (AMD_GC_SEG1_DW + 0x4e8d)
%define AMD_RLC_BOOTLOAD_COMPLETE      (1 << 31)
%define AMD_RLC_GPM_STAT               (AMD_GC_SEG1_DW + 0x4e6e)
%define AMD_RLC_CSIB_ADDR_HI           (AMD_GC_SEG1_DW + 0x4ca3)
%define AMD_RLC_CSIB_ADDR_LO           (AMD_GC_SEG1_DW + 0x4ca2)
%define AMD_RLC_CSIB_LENGTH            (AMD_GC_SEG1_DW + 0x4ca4)
%define AMD_RLC_CGCG_CGLS_CTRL         (AMD_GC_SEG1_DW + 0x4c49)
%define AMD_RLC_PG_CNTL_REG            (AMD_GC_SEG1_DW + 0x4c43)
%define AMD_CP_MAX_CONTEXT             (AMD_GC_BASE_DW + 0x1e4e)
%define AMD_CP_DEVICE_ID               (AMD_GC_BASE_DW + 0x1deb)
%define AMD_RLC_SPM_MC_CNTL            (AMD_GC_SEG1_DW + 0x4c71)
%define AMD_RLC_SPM_VMID_MASK          0x0000000f
; RLC_PG_CNTL[23]: undocumented per gc_10_1_0_sh_mask.h, set by
; gfx_v10_0_rlc_smu_handshake_cntl(enable=false): the RLC then issues no
; messages to the SMU. Required here because bare metal never loads SMU
; firmware, so a gated RLC would wait on a handshake that can never ack.
%define AMD_RLC_PG_NO_SMU_HANDSHAKE    0x00800000

; ----------------------------------------------------------------------------
; amd_rlc_load(rdi = rlc ucode cpu ptr, esi = ucode_size_bytes, edx = fw_version)
;   -> eax = 1
; Mirrors gfx_v10_0_rlc_load_microcode: ADDR = 0x2000, stream size/4 dwords,
; then ADDR = fw_version.
; ESP boot markers inside the stream (the ESP write path does not touch the GPU,
; so the last marker written survives a wedged MMIO read):
;   0x8311 before RLC_GPM_UCODE_ADDR=0x2000,  0x8312 after
;   0x8320+step every 1024 dwords             0x8313 after the last dword
;   0x8314 after the version write
; ----------------------------------------------------------------------------
api amd_rlc_load
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi                     ; ucode cpu ptr
    mov r13d, esi                    ; size bytes
    mov r14d, edx                    ; fw version
    shr r13d, 2                      ; dword count
    ; guard: refuse absurd counts (prevents infinite-ish hangs on corrupt size)
    test r13d, r13d
    jz .bad
    cmp r13d, 0x10000
    ja .bad

    push rdi
    mov edi, 0x8311
    call amd_boot_marker
    pop rdi
    mov esi, AMD_RLCG_UCODE_LOADING_START
    mov edi, AMD_RLC_GPM_UCODE_ADDR
    call amd_wreg32
    push rdi
    mov edi, 0x8312
    call amd_boot_marker
    pop rdi
    mov edi, 3
    call amd_reg_dump                   ; after UCODE_ADDR=0x2000, before any dword
    xor ebx, ebx
.loop:
    cmp ebx, r13d
    jae .done
    test bx, 1023
    jnz .nochunk
    push rdi
    mov eax, ebx
    shr eax, 10
    lea edi, [rax+0x8320]
    call amd_boot_marker
    pop rdi
.nochunk:
    mov esi, [r12+rbx*4]
    mov edi, AMD_RLC_GPM_UCODE_DATA
    call amd_wreg32
    inc ebx
    jmp .loop
.done:
    push rdi
    mov edi, 0x8313
    call amd_boot_marker
    pop rdi
    mov esi, r14d
    mov edi, AMD_RLC_GPM_UCODE_ADDR
    call amd_wreg32
    push rdi
    mov edi, 0x8314
    call amd_boot_marker
    pop rdi
    mov eax, 1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_rlc_start() -> eax = 1
; RLC_PG_CNTL[23]=1 (no SMU handshake), RLC_CNTL.RLC_ENABLE_F32 = 1, then a
; short settle delay (gfx_v10_0_rlc_start + gfx_v10_0_rlc_smu_handshake_cntl).
; ----------------------------------------------------------------------------
api amd_rlc_start
    push rdi
    call amd_rlc_smu_handshake_off   ; gfx_v10_0_rlc_start does this first
    pop rdi
    ; read-modify-write RLC_CNTL bit 0
    mov edi, AMD_RLC_CNTL
    call amd_rreg32
    or eax, AMD_RLC_ENABLE_F32
    mov esi, eax
    mov edi, AMD_RLC_CNTL
    call amd_wreg32
    ; ~50 us settle (busy loop; exact timing is not critical)
    mov ecx, 2000
.settle:
    pause
    dec ecx
    jnz .settle
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; amd_rlc_wait_autoload(ecx = iterations) -> eax = 1 ok / 0 timeout
; Polls CP_STAT == 0 && RLC_RLCS_BOOTLOAD_STATUS.BOOTLOAD_COMPLETE == 1.
; ----------------------------------------------------------------------------
api amd_rlc_wait_autoload
    push rbx
    push r12
    mov r12d, ecx
.loop:
    test r12d, r12d
    jz .timeout
    mov edi, AMD_MM_CP_STAT
    call amd_rreg32
    test eax, eax
    jnz .next
    mov edi, AMD_RLC_RLCS_BOOTLOAD_STATUS
    call amd_rreg32
    test eax, AMD_RLC_BOOTLOAD_COMPLETE
    jz .next
    mov eax, 1
    jmp .out
.next:
    dec r12d
    jmp .loop
.timeout:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_rlc_init_csb(rsi = clear-state GPU VA, edx = length bytes) -> eax = 1
; Programs RLC_CSIB_ADDR_HI/LO/LENGTH (gfx_v10_0_init_csb, non-10.1.2 path).
; ----------------------------------------------------------------------------
api amd_rlc_init_csb
    push rbx
    push r12
    mov rbx, rsi                     ; clear-state GPU VA
    mov r12d, edx                    ; length bytes
    mov rax, rbx
    shr rax, 32
    mov esi, eax
    mov edi, AMD_RLC_CSIB_ADDR_HI
    call amd_wreg32
    mov esi, ebx
    and esi, 0xfffffffc
    mov edi, AMD_RLC_CSIB_ADDR_LO
    call amd_wreg32
    mov esi, r12d
    mov edi, AMD_RLC_CSIB_LENGTH
    call amd_wreg32
    mov eax, 1
    pop r12
    pop rbx
    ret
; ----------------------------------------------------------------------------
; amd_rlc_stop() -> eax = 1   (gfx_v10_0_rlc_stop: RLC_CNTL = 0)
; ----------------------------------------------------------------------------
api amd_rlc_stop
    ; gfx_v10_0_rlc_stop clears RLC_ENABLE_F32 with a read-modify-write, not a
    ; whole-register zero (the other RLC_CNTL fields keep their reset values).
    mov edi, AMD_RLC_CNTL
    call amd_rreg32
    and eax, 0xfffffffe
    mov esi, eax
    mov edi, AMD_RLC_CNTL
    call amd_wreg32
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; amd_rlc_smu_handshake_off() -> eax = 1
; RLC_PG_CNTL[23] = 1 (gfx_v10_0_rlc_smu_handshake_cntl(adev, false)).
; ----------------------------------------------------------------------------
api amd_rlc_smu_handshake_off
    mov edi, AMD_RLC_PG_CNTL_REG
    call amd_rreg32
    mov esi, eax
    or esi, AMD_RLC_PG_NO_SMU_HANDSHAKE
    mov edi, AMD_RLC_PG_CNTL_REG
    call amd_wreg32
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; amd_rlc_spm_vmid(edi = vmid) -> eax = 1
; RLC_SPM_MC_CNTL.RLC_SPM_VMID = vmid (gfx_v10_0_update_spm_vmid_internal).
; rlc_resume sets 0xf ("unmapped") so SPM traffic cannot fault on a live VMID.
; ----------------------------------------------------------------------------
api amd_rlc_spm_vmid
    push rbx
    mov ebx, edi
    and ebx, AMD_RLC_SPM_VMID_MASK
    mov edi, AMD_RLC_SPM_MC_CNTL
    call amd_rreg32
    and eax, ~AMD_RLC_SPM_VMID_MASK & 0xffffffff
    or eax, ebx
    mov esi, eax
    mov edi, AMD_RLC_SPM_MC_CNTL
    call amd_wreg32
    mov eax, 1
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_rlc_disable_cg_pg() -> eax = 1
; Disable clock gating and power gating before ucode load (rlc_resume prologue).
; ----------------------------------------------------------------------------
api amd_rlc_disable_cg_pg
    xor esi, esi
    mov edi, AMD_RLC_CGCG_CGLS_CTRL
    call amd_wreg32
    xor esi, esi
    mov edi, AMD_RLC_PG_CNTL_REG
    call amd_wreg32
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; amd_cp_set_max_context(edi = max hardware contexts) -> eax = 1
; cp_gfx_start prologue: CP_MAX_CONTEXT = n-1, CP_DEVICE_ID = 1.
; ----------------------------------------------------------------------------
api amd_cp_set_max_context
    mov eax, edi
    dec eax
    mov esi, eax
    mov edi, AMD_CP_MAX_CONTEXT
    call amd_wreg32
    mov esi, 1
    mov edi, AMD_CP_DEVICE_ID
    call amd_wreg32
    mov eax, 1
    ret
