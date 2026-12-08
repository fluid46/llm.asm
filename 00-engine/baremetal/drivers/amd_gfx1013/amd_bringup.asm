; ============================================================================
; drivers/amd_gfx1013/amd_bringup.asm - gfx1013 bare-metal GPU bring-up
;
; Wires the verified primitives into the documented order and reports a precise
; stage code on failure (never a fabricated success):
;
;   1  enable 40 CU          amd_enable_all_cus            (if flag bit0)
;   2  RLC stop + CG/PG off  amd_rlc_stop / amd_rlc_disable_cg_pg
;   3  RLC ucode load        amd_rlc_load
;   3b SPM VMID = 0xf        amd_rlc_spm_vmid              (rlc_resume)
;   4  RLC start             amd_rlc_start  (sets RLC_PG_CNTL[23] first)
;   5  RLC bootload status   amd_rlc_wait_autoload  (diagnostic, not fatal)
;   6  CP PFP ucode          amd_cp_load_pfp
;   7  CP CE ucode           amd_cp_load_ce
;   8  CP MEC ucode          amd_cp_load_mec1 / mec2
;   9  CP max context        amd_cp_set_max_context
;  10  CP enable             amd_cp_enable(1)
;  11  GPUVM attach          amd_vm_attach
;  12  AQL queue setup       amd_aql_setup
;
; No SMU firmware exists in this environment, so RLC_PG_CNTL[23] is set before
; the RLC is enabled (no SMU handshake); stage 5 therefore only reports what the
; RLC bootload status says and does not fail the build-out — the DIRECT load
; path in amdgpu does not wait for it either.
;
; ME microcode is intentionally NOT loaded here. gfx10.1 defines no
; CP_ME_UCODE_ADDR/DATA; upstream uses the SR-IOV aliases CP_HYP_ME_UCODE_*,
; whose non-SR-IOV mapping is unconfirmed. Loading MEC covers the compute path.
; This is recorded as an open hardware item in bc250/TODO.md (P0-2).
;
; Memory model: the coherent GTT pool is identity-mapped (GPU VA == PA), so the
; firmware/ring/MQD pointers double as GPU VAs.
;
; Status: unit-tested against a synthetic BAR0 with synthetic firmware headers.
; NOT run on BC-250 silicon.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

; bring-up context (qwords unless noted)
%define BC_PFP_PTR       0
%define BC_PFP_LEN       8
%define BC_ME_PTR        16
%define BC_ME_LEN        24
%define BC_CE_PTR        32
%define BC_CE_LEN        40
%define BC_MEC_PTR       48
%define BC_MEC_LEN       56
%define BC_RLC_PTR       64
%define BC_RLC_LEN       72
%define BC_MQD_CPU       80
%define BC_MQD_VA        88
%define BC_RING_VA       96
%define BC_RING_SIZE     104   ; u32
%define BC_EOP_VA        112
%define BC_RPTR_VA       120
%define BC_PDB_VA        128
%define BC_FLAGS         136   ; u32, bit0 = enable 40 CU
%define BC_MAX_CONTEXTS  140   ; u32
%define BC_GUVM_DESC     144   ; qword ptr to amd_gpuvm_desc (0 = skip mapping)
%define BC_SIZE          152

; parsed firmware header fields (amd_fw_parse output)
%define FW_UCODE_VERSION 16
%define FW_UCODE_SIZE    20
%define FW_UCODE_OFFSET  24
%define FW_JT_OFFSET     36
%define FW_JT_SIZE       40

; rdi = ctx -> eax = 0 ok / stage number (1..12)
api amd_gpu_bringup
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                      ; ctx
    sub rsp, 64                       ; [rsp+0] fw_out[44], pad

    ; ---- 1: 40 CU ----
    push rdi
    mov edi, 0x81
    call amd_boot_marker
    pop rdi
    mov eax, [r12+BC_FLAGS]
    test eax, 1
    jz .s2
    call amd_enable_all_cus
    test eax, eax
    jz .fail1
.s2:
    ; ---- 2: RLC stop + disable CG/PG ----
    push rdi
    mov edi, 0x82
    call amd_boot_marker
    pop rdi
    call amd_rlc_stop
    call amd_rlc_disable_cg_pg

    ; ---- 3: RLC ucode load ----
    push rdi
    mov edi, 0x83
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_RLC_PTR]
    lea rsi, [rsp]
    mov rdx, [r12+BC_RLC_LEN]
    call amd_fw_parse
    test eax, eax
    jz .fail3
    push rdi
    mov edi, 0x831
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_RLC_PTR]
    add rdi, [rsp+FW_UCODE_OFFSET]
    mov esi, [rsp+FW_UCODE_SIZE]
    mov edx, [rsp+FW_UCODE_VERSION]
    call amd_rlc_load
    push rdi
    mov edi, 0x832
    call amd_boot_marker
    pop rdi

    ; ---- 3b: SPM VMID = 0xf (gfx_v10_0_update_spm_vmid_internal) ----
    push rdi
    mov edi, 0x833
    call amd_boot_marker
    pop rdi
    mov edi, 0xf
    call amd_rlc_spm_vmid

    ; ---- 4: RLC start ----
    push rdi
    mov edi, 0x84
    call amd_boot_marker
    pop rdi
    call amd_rlc_start

    ; ---- 5: RLC bootload status (diagnostic; DIRECT load does not wait) ----
    push rdi
    mov edi, 0x85
    call amd_boot_marker
    pop rdi
    mov ecx, 100000
    call amd_rlc_wait_autoload
    mov edi, 0x852
    test eax, eax
    jz .bootload_done
    mov edi, 0x851
.bootload_done:
    call amd_boot_marker

    ; ---- 6: PFP ----
    push rdi
    mov edi, 0x86
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_PFP_PTR]
    lea rsi, [rsp]
    mov rdx, [r12+BC_PFP_LEN]
    call amd_fw_parse
    test eax, eax
    jz .fail6
    mov rdi, [r12+BC_PFP_PTR]
    add rdi, [rsp+FW_UCODE_OFFSET]
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_pfp
    test eax, eax
    jz .fail6

    ; ---- 7: CE ----
    push rdi
    mov edi, 0x87
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_CE_PTR]
    lea rsi, [rsp]
    mov rdx, [r12+BC_CE_LEN]
    call amd_fw_parse
    test eax, eax
    jz .fail7
    mov rdi, [r12+BC_CE_PTR]
    add rdi, [rsp+FW_UCODE_OFFSET]
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_ce
    test eax, eax
    jz .fail7

    ; ---- 8: MEC (both pipes) ----
    push rdi
    mov edi, 0x88
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_MEC_PTR]
    lea rsi, [rsp]
    mov rdx, [r12+BC_MEC_LEN]
    call amd_fw_parse
    test eax, eax
    jz .fail8
    mov rdi, [r12+BC_MEC_PTR]
    add rdi, [rsp+FW_UCODE_OFFSET]
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_mec1
    test eax, eax
    jz .fail8
    mov rdi, [r12+BC_MEC_PTR]
    add rdi, [rsp+FW_UCODE_OFFSET]
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_mec2
    test eax, eax
    jz .fail8

    ; ---- 9: CP max context ----
    push rdi
    mov edi, 0x89
    call amd_boot_marker
    pop rdi
    mov edi, [r12+BC_MAX_CONTEXTS]
    test edi, edi
    jnz .mc
    mov edi, 8
.mc:
    call amd_cp_set_max_context

    ; ---- 10: CP enable ----
    mov edi, 1
    push rdi
    mov edi, 0x8A
    call amd_boot_marker
    pop rdi
    call amd_cp_enable
    test eax, eax
    jz .fail10

    ; ---- 10b: identity-map firmware + queue memory (if a desc was supplied) ----
    mov rdi, [r12+BC_GUVM_DESC]
    test rdi, rdi
    jz .nomap
    ; firmware blobs: map identity (VA == PA == blob pointer)
    mov r13d, 0
.fwmap:
    cmp r13d, 5
    jae .qmap
    mov eax, r13d
    shl eax, 4                        ; ptr at id*16, len at id*16+8
    mov rsi, [r12+rax]
    mov rcx, [r12+rax+8]
    test rcx, rcx
    jz .fwnext
    mov rdi, [r12+BC_GUVM_DESC]
    mov rdx, rsi
    xor r8d, r8d
    call amd_gpuvm_map_range          ; firmware lives in system memory
    test eax, eax
    jz .fail10
.fwnext:
    inc r13d
    jmp .fwmap
.qmap:
    ; MQD + ring + EOP + rptr report (identity, system aperture)
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_MQD_CPU]
    mov rdx, rsi
    mov ecx, 2048
    mov r8d, 0
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail10
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_RING_VA]
    mov rdx, rsi
    mov ecx, [r12+BC_RING_SIZE]
    mov r8d, 0
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail10
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_EOP_VA]
    mov rdx, rsi
    mov ecx, 2048
    mov r8d, 0
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail10
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_RPTR_VA]
    mov rdx, rsi
    mov ecx, 4096
    mov r8d, 0
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail10
.nomap:
    ; ---- 11: GPUVM attach (vmid 0) ----
    push rdi
    mov edi, 0x8B
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_PDB_VA]
    xor esi, esi
    call amd_vm_attach
    test eax, eax
    jz .fail11

    ; ---- 12: AQL queue ----
    push rdi
    mov edi, 0x8C
    call amd_boot_marker
    pop rdi
    mov rdi, [r12+BC_MQD_CPU]
    mov rsi, [r12+BC_MQD_VA]
    mov rdx, [r12+BC_RING_VA]
    mov ecx, [r12+BC_RING_SIZE]
    xor r8d, r8d
    mov r9, [r12+BC_EOP_VA]
    mov r10, [r12+BC_RPTR_VA]
    call amd_aql_setup
    test eax, eax
    jz .fail12
    mov rax, [r12+BC_RING_VA]
    mov [amd_aql_ring_base], rax
    mov dword [amd_aql_wptr], 0
    xor eax, eax
    jmp .out
.fail1:  mov eax, 1
    jmp .out
.fail3:  mov eax, 3
    jmp .out
.fail6:  mov eax, 6
    jmp .out
.fail7:  mov eax, 7
    jmp .out
.fail8:  mov eax, 8
    jmp .out
.fail10: mov eax, 10
    jmp .out
.fail11: mov eax, 11
    jmp .out
.fail12: mov eax, 12
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret