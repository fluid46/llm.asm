; ============================================================================
; drivers/amd_gfx1013/amd_mmio.asm - gfx1013 BAR0 MMIO primitives + CU discovery
;
; Pure x86-64 NASM. No libc, no kernel. Assembles both standalone (nasm -f elf64
; for the libgpu.so object set) and inline via %include into the UEFI loader
; (GUEST build). All accesses are raw MMIO through the BAR0 CPU pointer in
; [amd_bar0].  IP base addresses and register offsets: see amd_regs.inc.
;
; Exports (HAL helpers, used by amd_probe.inc / amd_hal.asm):
;   amd_mmio_init(rdi = BAR0 cpu ptr)      -> eax = 1
;   amd_rreg32(edi = dword off)            -> eax
;   amd_wreg32(edi = dword off, esi = val)
;   amd_poll32(edi = off, esi = mask, edx = want, rcx = iters) -> eax = 1 ok
;   amd_select_se_sh(edi = se, esi = sa, edx = inst)          -> index one array
;   amd_broadcast_all()                                        -> all-instance write
;   amd_popcount(edi = x)                  -> eax
;   amd_detect_cu_config(rdi = &amd_cu_info)                   -> eax = 1
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%ifdef AMD_STATE_EXTERN
extern amd_bar0
%endif
; amd_cu_info layout (dwords)
%define AMD_CU_RAW_CC        0    ; CC_GC_SHADER_ARRAY_CONFIG as read
%define AMD_CU_SPI_LOCAL     4    ; SPI_PG_ENABLE_STATIC_WGP_MASK, default instance
%define AMD_CU_SPI_ALL       8    ; OR of all 4 shader arrays' SPI WGP masks
%define AMD_CU_RLC_AON       12   ; RLC_PG_ALWAYS_ON_WGP_MASK
%define AMD_CU_ENUM_CU       16   ; CUs the driver enumerates (CC + user config)
%define AMD_CU_DISPATCH_CU   20   ; CUs the SPI can dispatch to (SPI mask)
%define AMD_CU_WGP_TOTAL     24   ; popcount(SPI_all) * arrays
%define AMD_CU_ARRAYS        28   ; number of shader arrays probed
%define AMD_CU_SIZE          32

; rdi = BAR0 CPU pointer
api amd_mmio_init
    mov [amd_bar0], rdi
    mov eax, 1
    ret

%ifdef AMD_MMIO_TRACE
extern amd_trace_n
extern amd_trace_buf
%define AMD_TRACE_MAX 512
%endif

; edi = dword register offset -> eax
api amd_rreg32
    mov eax, edi
    shl eax, 2
    mov rdx, [amd_bar0]
    add rdx, rax
    mov eax, [rdx]
    ret

; edi = dword register offset, esi = value
api amd_wreg32
    mov eax, edi
    shl eax, 2
    mov rdx, [amd_bar0]
    add rdx, rax
    mov [rdx], esi
%ifdef AMD_MMIO_TRACE
    ; Host tests only: record (offset, value) so the *sequence* of writes can be
    ; checked, not just the final register contents. Every bug this driver has had
    ; in the queue path was a missing or misordered write (no EOP fetcher, poller
    ; armed after ACTIVE, ACTIVE before the base registers), and none of those is
    ; visible in a final-state assertion.
    push rbx
    push rcx
    mov ebx, [amd_trace_n]
    cmp ebx, AMD_TRACE_MAX
    jae .no_trace
    mov ecx, ebx
    shl ecx, 3
    lea rbx, [amd_trace_buf]
    add rbx, rcx
    mov [rbx], edi
    mov [rbx+4], esi
    inc dword [amd_trace_n]
.no_trace:
    pop rcx
    pop rbx
%endif
    ret

; edi = off, esi = mask, edx = want, rcx = iters -> eax = 1 if (reg & mask) == want
api amd_poll32
    push rbx
    mov ebx, ecx
.loop:
    push rbx
    push rsi
    push rdx
    call amd_rreg32
    pop rdx
    pop rsi
    pop rbx
    mov r8d, eax
    and eax, esi
    cmp eax, edx
    je .ok
    dec ebx
    jnz .loop
    xor eax, eax
    pop rbx
    ret
.ok:
    mov eax, 1
    pop rbx
    ret

; edi = SE, esi = SA (shader array), edx = instance -> point SOC15 GC index at it
api amd_select_se_sh
    mov eax, edi
    shl eax, AMD_GRBM_SE_INDEX_SHIFT
    mov ecx, esi
    shl ecx, AMD_GRBM_SA_INDEX_SHIFT
    or eax, ecx
    mov ecx, edx
    or eax, ecx
    mov esi, eax
    mov edi, AMD_MM_GRBM_GFX_INDEX
    jmp amd_wreg32

; Restore broadcast-all so later register accesses target every instance.
api amd_broadcast_all
    mov esi, AMD_GRBM_BROADCAST_ALL
    mov edi, AMD_MM_GRBM_GFX_INDEX
    jmp amd_wreg32

; ----------------------------------------------------------------------------
; amd_enable_all_cus() -> eax = 1
; Program the gfx1013 registers that expose all 40 CUs on the BC-250. Enabling
; all 40 requires BOTH the enumeration mask and the dispatch gate (duggasco;
; bc250/RESEARCH.md evidence #1):
;   * CC_GC_SHADER_ARRAY_CONFIG     - enumeration; inactive-WGP field is [31:16]
;   * GC_USER_SHADER_ARRAY_CONFIG   - driver/VBIOS inactive-WGP field [31:16]
;   * SPI_PG_ENABLE_STATIC_WGP_MASK - dispatch gate, one bit per WGP, per array
;   * RLC_PG_ALWAYS_ON_WGP_MASK     - keep every WGP powered
; 0xffe00000 in the CC inactive field enables WGPs 0-4, and is exactly the dword
; observed at offset 0x226f on the live unlocked BC-250.
; NOTE: fused-off CUs can be defective; callers gate this on an opt-in flag
; (amd_enable_cus) instead of assuming every board tolerates it.
; ----------------------------------------------------------------------------
api amd_enable_all_cus
    push rbx
    mov edi, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    call amd_rreg32
    and eax, 0x0000ffff
    or eax, 0xffe00000
    mov esi, eax
    mov edi, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    call amd_wreg32
    mov edi, AMD_MM_GC_USER_SHADER_ARRAY_CONFIG
    call amd_rreg32
    and eax, 0x0000ffff
    mov esi, eax
    mov edi, AMD_MM_GC_USER_SHADER_ARRAY_CONFIG
    call amd_wreg32
    xor ebx, ebx
.arrays:
    mov edi, ebx
    shr edi, 1                            ; SE
    mov esi, ebx
    and esi, 1                            ; SA
    xor edx, edx
    call amd_select_se_sh
    mov esi, AMD_SPI_WGP_MASK
    mov edi, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    call amd_wreg32
    mov esi, AMD_SPI_WGP_MASK
    mov edi, AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK
    call amd_wreg32
    inc ebx
    cmp ebx, AMD_MAX_SHADER_ENGINES * AMD_MAX_SH_PER_SE
    jb .arrays
    call amd_broadcast_all
    mov eax, 1
    pop rbx
    ret

; edi = value -> eax = population count
api amd_popcount
    xor eax, eax
    mov ecx, edi
    test ecx, ecx
    jz .done
.pl:
    mov edx, ecx
    and edx, 1
    add eax, edx
    shr ecx, 1
    jnz .pl
.done:
    ret

; rdi = &amd_cu_info -> probes CC/SPI/RLC and derives enumerated + dispatchable CU counts.
; Mirror of gfx_v10_0_get_wgp_active_bitmap_per_sh + get_cu_info:
;   disabled = ~bitmask(max_cu_per_sh>>1) | ((CC & 0xffff0000) >> 16) | ((USER & 0xffff0000) >> 16)
;   wgp_active = ~disabled
api amd_detect_cu_config
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi

    mov edi, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    call amd_rreg32
    mov [r12+AMD_CU_RAW_CC], eax

    mov edi, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    call amd_rreg32
    mov [r12+AMD_CU_SPI_LOCAL], eax

    mov edi, AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK
    call amd_rreg32
    mov [r12+AMD_CU_RLC_AON], eax

    ; OR the SPI WGP mask across every shader array (for reporting), and SUM the
    ; per-array WGP counts (each WGP = 2 CU) to get the dispatchable CU total.
    xor r13d, r13d                       ; combined OR
    xor ebx, ebx                         ; total WGPs across arrays
    xor r14d, r14d                       ; array index
    mov r15d, AMD_MAX_SHADER_ENGINES * AMD_MAX_SH_PER_SE
.arrays:
    mov edi, r14d
    shr edi, 1                           ; SE
    mov esi, r14d
    and esi, 1                           ; SA
    xor edx, edx                         ; instance 0
    call amd_select_se_sh
    mov edi, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    call amd_rreg32
    or r13d, eax
    mov edi, eax
    call amd_popcount
    add ebx, eax
    inc r14d
    cmp r14d, r15d
    jb .arrays
    call amd_broadcast_all
    mov [r12+AMD_CU_SPI_ALL], r13d
    mov [r12+AMD_CU_ARRAYS], r15d
    mov [r12+AMD_CU_WGP_TOTAL], ebx

    mov eax, ebx
    imul eax, eax, AMD_CU_PER_WGP
    mov [r12+AMD_CU_DISPATCH_CU], eax

    ; enumerated CUs from CC + GC_USER + driver disable mask
    mov eax, [r12+AMD_CU_RAW_CC]
    shr eax, AMD_INACTIVE_WGPS_SHIFT
    and eax, 0x0000ffff                  ; efuse inactive WGP bitmap
    mov ebx, eax

    mov edi, AMD_MM_GC_USER_SHADER_ARRAY_CONFIG
    call amd_rreg32
    shr eax, AMD_GC_USER_INACTIVE_WGPS_SHIFT
    and eax, 0x0000ffff
    or ebx, eax                          ; efuse | vbios inactive

    ; driver disable mask: ~bitmask(max_cu_per_sh >> 1)   [bitmask(n) = (1<<n)-1]
    mov ecx, AMD_MAX_CU_PER_SH >> 1
    mov eax, 1
    shl eax, cl
    dec eax                              ; bitmask(max_wgp_per_sh)
    not eax                              ; ~bitmask
    or ebx, eax
    not ebx                              ; wgp_active = ~disabled
    and ebx, AMD_SPI_WGP_MASK            ; only [4:0] are real WGPs per array

    mov edi, ebx
    call amd_popcount
    imul eax, eax, AMD_CU_PER_WGP
    imul eax, eax, AMD_MAX_SHADER_ENGINES * AMD_MAX_SH_PER_SE
    mov [r12+AMD_CU_ENUM_CU], eax

    mov eax, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
