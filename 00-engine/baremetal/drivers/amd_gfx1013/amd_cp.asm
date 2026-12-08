; ============================================================================
; drivers/amd_gfx1013/amd_cp.asm - gfx1013 CP microcode loader
;
; Faithful port of the first half of gfx_v10_0_cp_gfx_load_{pfp,ce,mec}_microcode
; (upstream drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c). All register offsets are
; from gc_10_1_0_offset.h with the SOC15 GC segment-1 base (0xa000) applied.
;
; Sequence per unit (upstream order):
;   1. IC_OP_CNTL.INVALIDATE_CACHE = 1, poll INVALIDATE_CACHE_COMPLETE
;   2. IC_BASE_CNTL: VMID=0, CACHE_POLICY=0, EXE_DISABLE=0, ADDRESS_CLAMP=1
;   3. IC_BASE_LO/HI = ucode GPU address (4 KiB aligned)
;   4. UCODE_ADDR = 0
;   5. write jt_size dwords of the jump table from fw_cpu + jt_offset*4
;   6. UCODE_ADDR = fw_version
;
; NOTE (honest status): the register sequence is unit-tested on the host against
; a synthetic BAR0 (tests/amd_driver_smoke.asm). It has NOT been run on BC-250
; silicon. The ME microcode register pair is not present in the gfx10.1 headers
; (upstream uses the SR-IOV `CP_HYP_ME_UCODE_*` aliases); on bare metal the MEC
; ME1/ME2 pairs are used and must be confirmed on hardware. See bc250/TODO.md.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

; CP register local offsets (gc_10_1_0_offset.h), all _BASE_IDX 1 -> segment 1
%define AMD_LOC_CP_PFP_IC_OP_CNTL      0x5843
%define AMD_LOC_CP_PFP_IC_BASE_CNTL    0x5842
%define AMD_LOC_CP_PFP_IC_BASE_LO      0x5840
%define AMD_LOC_CP_PFP_IC_BASE_HI      0x5841
%define AMD_LOC_CP_PFP_UCODE_ADDR      0x5814
%define AMD_LOC_CP_PFP_UCODE_DATA      0x5815
%define AMD_LOC_CP_CE_IC_OP_CNTL       0x584b
%define AMD_LOC_CP_CE_IC_BASE_CNTL     0x584a
%define AMD_LOC_CP_CE_IC_BASE_LO       0x5848
%define AMD_LOC_CP_CE_IC_BASE_HI       0x5849
%define AMD_LOC_CP_CE_UCODE_ADDR       0x5818
%define AMD_LOC_CP_CE_UCODE_DATA       0x5819
%define AMD_LOC_CP_MEC_ME1_UCODE_ADDR  0x581a
%define AMD_LOC_CP_MEC_ME1_UCODE_DATA  0x581b
%define AMD_LOC_CP_MEC_ME2_UCODE_ADDR  0x581c
%define AMD_LOC_CP_MEC_ME2_UCODE_DATA  0x581d
%define AMD_LOC_CP_ME_IC_OP_CNTL       0x5847
%define AMD_LOC_CP_ME_IC_BASE_CNTL     0x5846
%define AMD_LOC_CP_ME_IC_BASE_LO       0x5844
%define AMD_LOC_CP_ME_IC_BASE_HI       0x5845

%define AMD_MM_CP_PFP_IC_OP_CNTL       (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_IC_OP_CNTL)
%define AMD_MM_CP_PFP_IC_BASE_CNTL     (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_IC_BASE_CNTL)
%define AMD_MM_CP_PFP_IC_BASE_LO       (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_IC_BASE_LO)
%define AMD_MM_CP_PFP_IC_BASE_HI       (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_IC_BASE_HI)
%define AMD_MM_CP_PFP_UCODE_ADDR       (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_UCODE_ADDR)
%define AMD_MM_CP_PFP_UCODE_DATA       (AMD_GC_SEG1_DW + AMD_LOC_CP_PFP_UCODE_DATA)
%define AMD_MM_CP_CE_IC_OP_CNTL        (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_IC_OP_CNTL)
%define AMD_MM_CP_CE_IC_BASE_CNTL      (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_IC_BASE_CNTL)
%define AMD_MM_CP_CE_IC_BASE_LO        (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_IC_BASE_LO)
%define AMD_MM_CP_CE_IC_BASE_HI        (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_IC_BASE_HI)
%define AMD_MM_CP_CE_UCODE_ADDR        (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_UCODE_ADDR)
%define AMD_MM_CP_CE_UCODE_DATA        (AMD_GC_SEG1_DW + AMD_LOC_CP_CE_UCODE_DATA)
%define AMD_MM_CP_MEC_ME1_UCODE_ADDR   (AMD_GC_SEG1_DW + AMD_LOC_CP_MEC_ME1_UCODE_ADDR)
%define AMD_MM_CP_MEC_ME1_UCODE_DATA   (AMD_GC_SEG1_DW + AMD_LOC_CP_MEC_ME1_UCODE_DATA)
%define AMD_MM_CP_MEC_ME2_UCODE_ADDR   (AMD_GC_SEG1_DW + AMD_LOC_CP_MEC_ME2_UCODE_ADDR)
%define AMD_MM_CP_MEC_ME2_UCODE_DATA   (AMD_GC_SEG1_DW + AMD_LOC_CP_MEC_ME2_UCODE_DATA)
%define AMD_MM_CP_ME_IC_OP_CNTL        (AMD_GC_SEG1_DW + AMD_LOC_CP_ME_IC_OP_CNTL)
%define AMD_MM_CP_ME_IC_BASE_CNTL      (AMD_GC_SEG1_DW + AMD_LOC_CP_ME_IC_BASE_CNTL)
%define AMD_MM_CP_ME_IC_BASE_LO        (AMD_GC_SEG1_DW + AMD_LOC_CP_ME_IC_BASE_LO)
%define AMD_MM_CP_ME_IC_BASE_HI        (AMD_GC_SEG1_DW + AMD_LOC_CP_ME_IC_BASE_HI)

; CP_PFP/ME/CE_IC_OP_CNTL bits
%define AMD_IC_INVALIDATE_CACHE        (1 << 0)
%define AMD_IC_INVALIDATE_COMPLETE     (1 << 1)
; CP_*_IC_BASE_CNTL bits
%define AMD_IC_ADDRESS_CLAMP           (1 << 4)
%define AMD_IC_EXE_DISABLE             (1 << 23)
%define AMD_IC_CACHE_POLICY            (1 << 24)
%define AMD_IC_VMID_MASK               0x0000000f

; ----------------------------------------------------------------------------
; amd_cp_load_ucode(rdi = ucode GPU VA, rsi = fw cpu ptr, edx = fw_version,
;                   ecx = jt_offset (dwords), r8d = jt_size (dwords),
;                   r9d = ic_op_cntl, r10d = ic_base_cntl,
;                   r11d = ic_base_lo, stack: ic_base_hi, ucode_addr, ucode_data)
; -> eax = 1 ok / 0 fail
; Generic loader shared by PFP / CE / MEC1 / MEC2.
; ----------------------------------------------------------------------------
api amd_cp_load_ucode
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    ; stack args (after 6 pushes + retaddr): +56 ic_base_hi, +64 ucode_addr, +72 ucode_data
    mov r12, rdi                     ; ucode GPU VA
    mov r13, rsi                     ; fw cpu ptr
    mov r14d, edx                    ; fw_version
    mov r15d, r8d                    ; jt_size
    mov ebp, r9d                     ; ic_op_cntl
    mov ebx, r10d                    ; ic_base_cntl
    ; data pointer = fw cpu + jt_offset*4
    mov eax, ecx
    shl rax, 2
    add rax, r13
    mov r13, rax

    ; 1. invalidate instruction cache
    mov edi, ebp
    call amd_rreg32
    or eax, AMD_IC_INVALIDATE_CACHE
    mov esi, eax
    mov edi, ebp
    call amd_wreg32
    ; 2. poll for completion
    mov edi, ebp
    mov esi, AMD_IC_INVALIDATE_COMPLETE
    mov edx, AMD_IC_INVALIDATE_COMPLETE
    mov ecx, 50000
    call amd_poll32
    test eax, eax
    jz .fail

    ; 3. IC_BASE_CNTL: clear VMID/EXE_DISABLE/CACHE_POLICY, set ADDRESS_CLAMP
    mov edi, ebx
    call amd_rreg32
    and eax, 0xfe7ffff0              ; clear VMID[3:0], EXE_DISABLE[23], CACHE_POLICY[24]
    or eax, AMD_IC_ADDRESS_CLAMP
    mov esi, eax
    mov edi, ebx
    call amd_wreg32

    ; 4. base lo/hi
    mov eax, r12d
    and eax, 0xfffff000
    mov esi, eax
    mov edi, r11d                    ; ic_base_lo
    call amd_wreg32
    mov rax, r12
    shr rax, 32
    mov esi, eax
    mov edi, [rsp+56]                ; ic_base_hi
    call amd_wreg32

    ; 5. ucode addr = 0, stream the jump table, then addr = fw_version
    xor esi, esi
    mov edi, [rsp+64]                ; ucode_addr
    call amd_wreg32
    xor ebx, ebx                     ; i
.jt_loop:
    cmp ebx, r15d
    jae .jt_done
    mov eax, [r13+rbx*4]
    mov esi, eax
    mov edi, [rsp+72]                ; ucode_data
    call amd_wreg32
    inc ebx
    jmp .jt_loop
.jt_done:
    mov esi, r14d
    mov edi, [rsp+64]                ; ucode_addr = fw_version
    call amd_wreg32

    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------------------------
; Thin per-unit wrappers: (rdi = ucode GPU VA, rsi = fw cpu ptr,
;                          edx = fw_version, ecx = jt_offset, r8d = jt_size)
; ----------------------------------------------------------------------------
%macro AMD_CP_CALL 6      ; op_cntl, base_cntl, base_lo, base_hi, uc_addr, uc_data
    sub rsp, 24
    mov dword [rsp+0], %4
    mov dword [rsp+8], %5
    mov dword [rsp+16], %6
    mov r9d, %1
    mov r10d, %2
    mov r11d, %3
    call amd_cp_load_ucode
    add rsp, 24
    ret
%endmacro

api amd_cp_load_pfp
    AMD_CP_CALL AMD_MM_CP_PFP_IC_OP_CNTL, AMD_MM_CP_PFP_IC_BASE_CNTL, \
                AMD_MM_CP_PFP_IC_BASE_LO, AMD_MM_CP_PFP_IC_BASE_HI, \
                AMD_MM_CP_PFP_UCODE_ADDR, AMD_MM_CP_PFP_UCODE_DATA

api amd_cp_load_ce
    AMD_CP_CALL AMD_MM_CP_CE_IC_OP_CNTL, AMD_MM_CP_CE_IC_BASE_CNTL, \
                AMD_MM_CP_CE_IC_BASE_LO, AMD_MM_CP_CE_IC_BASE_HI, \
                AMD_MM_CP_CE_UCODE_ADDR, AMD_MM_CP_CE_UCODE_DATA

api amd_cp_load_mec1
    AMD_CP_CALL AMD_MM_CP_ME_IC_OP_CNTL, AMD_MM_CP_ME_IC_BASE_CNTL, \
                AMD_MM_CP_ME_IC_BASE_LO, AMD_MM_CP_ME_IC_BASE_HI, \
                AMD_MM_CP_MEC_ME1_UCODE_ADDR, AMD_MM_CP_MEC_ME1_UCODE_DATA

api amd_cp_load_mec2
    AMD_CP_CALL AMD_MM_CP_ME_IC_OP_CNTL, AMD_MM_CP_ME_IC_BASE_CNTL, \
                AMD_MM_CP_ME_IC_BASE_LO, AMD_MM_CP_ME_IC_BASE_HI, \
                AMD_MM_CP_MEC_ME2_UCODE_ADDR, AMD_MM_CP_MEC_ME2_UCODE_DATA