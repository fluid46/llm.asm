; ============================================================================
; drivers/amd_gfx1013/amd_rlc.asm - gfx1013 RLC microcode load / start / wait
;
; Faithful port of gfx_v10_0_rlc_load_microcode, gfx_v10_0_rlc_start,
; gfx_v10_0_wait_for_rlc_autoload_complete and gfx_v10_0_init_csb.
; Offsets from gc_10_1_0_offset.h with the SOC15 GC segment-1 base (0xa000)
; applied where _BASE_IDX == 1.
;
; Status: register sequences unit-tested against a synthetic BAR0. Not yet run on
; BC-250 silicon. The clear-state buffer contents (gfx10_cs_data) are still TODO;
; amd_rlc_init_csb only programs the CSIB registers.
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
%define AMD_CP_STAT                    0x0f40          ; GC segment 0
%define AMD_RLC_CGCG_CGLS_CTRL         (AMD_GC_SEG1_DW + 0x4c49)
%define AMD_RLC_PG_CNTL_REG            (AMD_GC_SEG1_DW + 0x4c43)
%define AMD_CP_MAX_CONTEXT             (AMD_GC_BASE_DW + 0x1e4e)
%define AMD_CP_DEVICE_ID               (AMD_GC_BASE_DW + 0x1deb)

; ----------------------------------------------------------------------------
; amd_rlc_load(rdi = rlc ucode cpu ptr, esi = ucode_size_bytes, edx = fw_version)
;   -> eax = 1
; Mirrors gfx_v10_0_rlc_load_microcode: ADDR = 0x2000, stream size/4 dwords,
; then ADDR = fw_version.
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

    mov esi, AMD_RLCG_UCODE_LOADING_START
    mov edi, AMD_RLC_GPM_UCODE_ADDR
    call amd_wreg32
    xor ebx, ebx
.loop:
    cmp ebx, r13d
    jae .done
    mov esi, [r12+rbx*4]
    mov edi, AMD_RLC_GPM_UCODE_DATA
    call amd_wreg32
    inc ebx
    jmp .loop
.done:
    mov esi, r14d
    mov edi, AMD_RLC_GPM_UCODE_ADDR
    call amd_wreg32
    mov eax, 1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_rlc_start() -> eax = 1
; RLC_CNTL.RLC_ENABLE_F32 = 1, then a short settle delay (gfx_v10_0_rlc_start).
; ----------------------------------------------------------------------------
api amd_rlc_start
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
    mov edi, AMD_CP_STAT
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
    xor esi, esi
    mov edi, AMD_RLC_CNTL
    call amd_wreg32
    mov eax, 1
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
