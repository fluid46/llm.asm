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

; PSP trusted memory region. The kernel reserves 4 MiB
; (`reserve 0x400000 from 0xf41f800000 for PSP TMR`).
%define AMD_PSP_TMR_SIZE 0x400000

; GPUVM aperture selector for amd_gpuvm_map/_range: every buffer the bring-up
; maps lives in UEFI-allocated system RAM, so the PTE must carry the SYSTEM bit
; (and SNOOPED for coherency). amdgpu does the same for GTT/system BOs and only
; omits it for genuine VRAM, where gmc_v10_0_get_vm_pde converts the address with
; vram_mc2pa() instead. Mapping system RAM as VRAM is a coherency bug.
%define AMD_GUVM_APERTURE_SYSTEM 1

; psp_gfx_fw_type values for GFX_CMD_ID_LOAD_IP_FW (psp_gfx_if.h)
%define AMD_PSP_FW_ME      1
%define AMD_PSP_FW_PFP     2
%define AMD_PSP_FW_CE      3
%define AMD_PSP_FW_MEC     4
%define AMD_PSP_FW_MEC_ME1 5
%define AMD_PSP_FW_SDMA0   9
%define AMD_PSP_FW_SDMA1   10

; Load one IP image into the PSP TMR (GFX_CMD_ID_LOAD_IP_FW). amd_psp_load_cur
; selects the section from the image's firmware header.
;   %1 = BC blob pointer field, %2 = BC blob length field
;   %3 = psp_gfx_fw_type,        %4 = 0 whole ucode, 1 ucode minus JT, 2 JT
%macro PSP_LOAD 4
    push rdi
    mov edi, 0x8d0
    add edi, %3                       ; per-image marker: 0x8d0 + fw_type
    call amd_boot_marker
    pop rdi
    mov rax, [r12+%1]
    mov [amd_psp_req_ptr], rax
    mov rax, [r12+%2]
    mov [amd_psp_req_len], rax
    mov dword [amd_psp_req_type], %3
    mov dword [amd_psp_req_mode], %4
    mov rdi, [amd_psp_ring_ptr]
    mov esi, 0x1000
    mov rdx, [amd_psp_cmd_ptr]
    mov rcx, [amd_psp_fence_ptr]
    call amd_psp_load_cur
    test eax, eax
    jz .fail_ipfw
%endmacro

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
%define BC_SDMA0_PTR     80
%define BC_SDMA0_LEN     88
%define BC_SDMA1_PTR     96
%define BC_SDMA1_LEN     104
%define BC_MQD_CPU       112
%define BC_MQD_VA        120
%define BC_RING_VA       128
%define BC_RING_SIZE     136   ; u32
%define BC_EOP_VA        144
%define BC_RPTR_VA       152
%define BC_PDB_VA        160
%define BC_FLAGS         168   ; u32, bit0 = enable 40 CU
%define BC_MAX_CONTEXTS  172   ; u32
%define BC_GUVM_DESC     176   ; qword ptr to amd_gpuvm_desc (0 = skip mapping)
%define BC_STOP_AFTER    184   ; u32: stop after this stage and report success
                               ; (\\LLMSTOP10/11/12 on the ESP). Lets a cycle
                               ; bisect instead of wedging at the next step.
%define BC_SIZE          192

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

    ; ---- 0: PSP mailbox probe (read-only) ----
    ; The RLC cannot be loaded by hand on this silicon, so the PSP is the path.
    ; This only reads C2PMSG_64 and reports whether the sOS already answers:
    ; marker 0x8a1 = ready, 0x8a2 = no response. Raw values land in the register
    ; dump (MP0_SMN_C2PMSG_64/67).
    call amd_psp_probe
    mov edi, 0x8a2
    test eax, eax
    jz .psp_reported
    mov edi, 0x8a1
.psp_reported:
    call amd_boot_marker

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
    ; The PSP autoload branch of amdgpu never stops the RLC, so in PSP mode
    ; (BC_FLAGS bit2) this whole stage is skipped.
    mov eax, [r12+BC_FLAGS]
    test eax, 4
    jnz .s3
    push rdi
    mov edi, 0x82
    call amd_boot_marker
    pop rdi
    call amd_rlc_stop
    call amd_rlc_disable_cg_pg
    mov edi, 2
    call amd_reg_dump                   ; after stop + CG/PG off

    ; ---- 2b: diagnostic stop (BC_FLAGS bit1) ----
    ; Lets a cycle collect stage-0/1/2 state and return, instead of wedging on a
    ; ucode load we already know cannot drain. Costs no power cycle.
    mov eax, [r12+BC_FLAGS]
    test eax, 2
    jz .s3
    mov eax, 13
    jmp .out
.s3:
    mov eax, [r12+BC_FLAGS]
    test eax, 4
    jz .s3_direct

    ; ---- 3 (PSP): GPCOM ring + AUTOLOAD_RLC ----
    ; The RLC ucode port never drains for us (bc250/RESEARCH.md), but the PSP
    ; does the load. Markers: 0x8b0 ring create, 0x8b1 autoload accepted,
    ; 0x8b2 RLC out of ROM code, 0x8b3 state dumped.
    push rdi
    mov edi, 0x8b0
    call amd_boot_marker
    pop rdi
    ; The PSP reaches memory only through the firmware's 512 MiB GART aperture,
    ; so the ring/command/fence buffers must live below it - a buffer at 6.4 GiB
    ; is accepted and then never read (the fence is never written either).
    cmp qword [amd_psp_low_base], 0
    jne .have_low
    mov edi, 0x3000                  ; ring + cmd + fence, page aligned
    lea rsi, [amd_psp_low_base]
    call amd_alloc_low
    test eax, eax
    jz .fail_lowmem
    mov rax, [amd_psp_low_base]
    mov [amd_psp_ring_ptr], rax
    add rax, 0x1000
    mov [amd_psp_cmd_ptr], rax
    add rax, 0x1000
    mov [amd_psp_fence_ptr], rax
.have_low:
    mov edi, 0x8c0                   ; marker: ring physical address
    mov rsi, [amd_psp_ring_ptr]
    call amd_boot_marker_val
    ; TMR + a low copy of the firmware images: the PSP reads the images from
    ; system RAM (through its GART) and writes them into the TMR; the RLC then
    ; fetches them from the TMR.
    ;
    ; What the kernel actually does on this board is the reference:
    ;   psp_v11_0_8 => psp->autoload_supported = false (upstream psp_early_init,
    ;   IP 11.0.8 + AMD_APU_IS_CYAN_SKILLFISH2) and the 11.0.8 funcs table has
    ;   no init_microcode, so the kernel loads no SOS and therefore has no TOC
    ;   (psp->toc.start_addr stays NULL => psp_load_toc is never called).
    ;   Its flow is SETUP_TMR(4 MiB) -> LOAD_IP_FW(each image) -> gfx rlc_start
    ;   (RLC_CNTL.RLC_ENABLE_F32 = 1). It never sends LOAD_TOC and never sends
    ;   AUTOLOAD_RLC. Mirror that.
    ;
    ; The TMR lives in VRAM: the kernel's is at 0xf41f800000 (Oracle), and the
    ; PSP writes the images there and the RLC reads them back through the MC, so
    ; a system-RAM TMR - what the earlier attempts used - is not equivalent.
    ; Use the kernel's exact top-of-VRAM address; 0xf408000000 (mid-VRAM) still
    ; wedged the first LOAD_IP_FW, so the PSP/fabric evidently wants the TMR in
    ; the region the platform reserved.
    mov rax, 0xf41f800000
    mov [amd_psp_tmr_ptr], rax
    ; Firmware copy buffer in system RAM again: the VRAM copy (0xf401000000) still
    ; wedged before even reaching the submit's first MMIO, so suspect the copy
    ; itself rather than the PSP. Keep the fine markers to see whether the stall
    ; is in the parse/copy or inside amd_psp_submit.
    mov edi, 0x80000
    lea rsi, [amd_psp_fwcopy_ptr]
    call amd_alloc_low
    test eax, eax
    jz .fail_lowmem
    mov rax, [amd_psp_fwcopy_ptr]
    mov [amd_psp_fwcopy_gpuva], rax   ; identity: system RAM is the GPU VA here
    mov rdi, [amd_psp_tmr_ptr]       ; marker: TMR physical address
    mov rsi, rdi
    mov edi, 0x8c1
    call amd_boot_marker_val
    mov rdi, [amd_psp_ring_ptr]
    mov esi, 0x1000
    call amd_psp_ring_create
    test eax, eax
    jz .fail_ring
    mov edi, 0x8b1
    call amd_boot_marker

    ; --- a: reserve the TMR (4 MiB, virt_phy_addr=1, system_phy_addr set) ---
    mov rdi, [amd_psp_ring_ptr]
    mov esi, 0x1000
    mov rdx, [amd_psp_cmd_ptr]
    mov rcx, [amd_psp_fence_ptr]
    mov r8, [amd_psp_tmr_ptr]
    mov r9d, AMD_PSP_TMR_SIZE
    call amd_psp_setup_tmr
    mov ebx, eax
    call .tmr_marker
    cmp ebx, 1
    jne .fail_tmr

    ; --- b: LOAD_IP_FW the CP images then RLC_G, in the kernel's order ---
    ; The Oracle (live kernel) loads, in enum order: SDMA0/1, CP_CE, CP_PFP,
    ; CP_ME, CP_MEC1, CP_MEC1_JT, CP_MEC2, CP_MEC2_JT, RLC_G. This board's
    ; AMD_FW.BIN has no SDMA entry in the context and no mec2, so the CP chain
    ; plus RLC_G is what we send (SDMA is not needed for the RLC).
    ; Marker 0x8c9 (not 0x8b8, which the TMR result marker also uses) so a
    ; wedge here is not confused with a TMR fence timeout. Dump tag 5 captures
    ; the mailbox state after SETUP_TMR, before the first image.
    mov edi, 0x8c9                   ; marker: about to issue LOAD_IP_FW
    call amd_boot_marker
    mov edi, 5
    call amd_reg_dump
    PSP_LOAD BC_SDMA0_PTR, BC_SDMA0_LEN, AMD_PSP_FW_SDMA0, 0
    PSP_LOAD BC_SDMA1_PTR, BC_SDMA1_LEN, AMD_PSP_FW_SDMA1, 0
    PSP_LOAD BC_CE_PTR,  BC_CE_LEN,  AMD_PSP_FW_CE,      0
    PSP_LOAD BC_PFP_PTR, BC_PFP_LEN, AMD_PSP_FW_PFP,     0
    PSP_LOAD BC_ME_PTR,  BC_ME_LEN,  AMD_PSP_FW_ME,      0
    PSP_LOAD BC_MEC_PTR, BC_MEC_LEN, AMD_PSP_FW_MEC,     1
    PSP_LOAD BC_MEC_PTR, BC_MEC_LEN, AMD_PSP_FW_MEC_ME1, 2
    PSP_LOAD BC_RLC_PTR, BC_RLC_LEN, AMD_PSP_FW_TYPE_RLC_G, 0
    mov edi, 0x8b5                   ; marker: all LOAD_IP_FW returned
    call amd_boot_marker

    ; --- c: stop the RLC, disable CG/PG, unmapped SPM VMID, then start it ---
    ; Mirror gfx_v10_0_rlc_resume's non-autoload branch: stop -> CG/PG off ->
    ; update_spm_vmid(0xf) -> start. init_csb is skipped: there is no valid
    ; clear-state buffer yet, and a cold RLC (CSIB=0) started by the direct path
    ; did not fault. The RLC then fetches the TMR image.
    call amd_rlc_stop
    call amd_rlc_disable_cg_pg
    mov edi, 0xf
    call amd_rlc_spm_vmid
    push rdi
    mov edi, 0x8b2                   ; marker: about to start the RLC
    call amd_boot_marker
    pop rdi
    call amd_rlc_start

    ; RLC_GPM_STAT[22] (RLC_EXEC_ROM_CODE): 1 = ROM, 0 = loaded ucode running.
    mov ebx, 2000000
.poll_rlc:
    mov edi, AMD_MM_RLC_GPM_STAT
    call amd_rreg32
    test eax, 0x00400000
    jz .rlc_live
    pause
    dec ebx
    jnz .poll_rlc
    jmp .fail_rom
.rlc_live:
    push rdi
    mov edi, 0x8b3                   ; marker: RLC out of ROM
    call amd_boot_marker
    pop rdi
    mov edi, 3
    call amd_reg_dump                ; state after the PSP load + RLC start
    mov eax, [r12+BC_FLAGS]
    test eax, 2
    jz .s6                            ; NOT .s9: the MEC needs its microcode
    mov eax, 13
    jmp .out
.s3_direct:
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
    ; ucode_offset is a DWORD at +24 and ucode_crc is at +28, so a 64-bit read
    ; here pulls the CRC into the pointer's high half - the same bug fixed in
    ; amd_psp_load_cur. It was latent because PSP mode skipped stages 6-8; the
    ; simulator caught it the moment they started running, before it could
    ; stream garbage into the CP ucode port on hardware.
    mov eax, [rsp+FW_UCODE_OFFSET]
    add rdi, rax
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

    ; Definition of done for RLC bring-up, measured on this board: in the
    ; working amdgpu state RLC_GPM_STAT[22] (RLC_EXEC_ROM_CODE) is 0, i.e. the
    ; loaded microcode runs; cold/without ucode it is 1 (ROM code). Marker 0x841
    ; = microcode running, 0x842 = still in ROM.
    mov edi, AMD_MM_RLC_GPM_STAT
    call amd_rreg32
    mov edi, 0x842
    test eax, 0x00400000
    jnz .rlc_rom
    mov edi, 0x841
.rlc_rom:
    call amd_boot_marker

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

.s6:
    ; Stages 6-8 stream the CP/MEC microcode into the instruction RAMs from the
    ; EFI image. Opt-in via \LLMCPUCODE, because the reference does NOT do this
    ; in PSP mode: amdgpu skips its CP ucode load precisely because LOAD_IP_FW
    ; already placed the images. Our earlier reading - "the MEC was dead, so
    ; stages 6-8 must be what revived it" - is unsupported: two things changed in
    ; that cycle (these stages AND the GPUVM page-table VALID bit), and a VA the
    ; CP uses for its own instruction fetch does not resolve until GPUVM is
    ; valid. The flag exists so one cycle settles it instead of an argument.
    test dword [r12+BC_FLAGS], 8      ; \LLMCPUCODE present?
    jz .s9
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
    mov eax, [rsp+FW_UCODE_OFFSET]
    add rdi, rax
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
    mov eax, [rsp+FW_UCODE_OFFSET]
    add rdi, rax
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
    mov eax, [rsp+FW_UCODE_OFFSET]
    add rdi, rax
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_mec1
    test eax, eax
    jz .fail8
    mov rdi, [r12+BC_MEC_PTR]
    mov eax, [rsp+FW_UCODE_OFFSET]
    add rdi, rax
    mov rsi, rdi
    mov edx, [rsp+FW_UCODE_VERSION]
    mov ecx, [rsp+FW_JT_OFFSET]
    mov r8d, [rsp+FW_JT_SIZE]
    call amd_cp_load_mec2
    test eax, eax
    jz .fail8

    ; Evidence for the one-shot: with the CP/MEC microcode now written by us, is
    ; the MEC block alive? This dump is safe (ME0/global registers, no ME1
    ; selection). \LLMR7.DAT is the pre-M2 state.
    mov edi, 7
    call amd_reg_dump

.s9:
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

    ; optional bisect stop: LLMSTOP10 means "everything through CP enable"
    cmp dword [r12+BC_STOP_AFTER], 10
    jne .no_stop10
    mov eax, 0x6A                    ; 6a = stopped after stage 10 by request
    jmp .out
.no_stop10:

    ; ---- 10b: identity-map firmware + queue memory (if a desc was supplied) ----
    ; Distinct failure code (0x14) and per-step markers: these were previously
    ; indistinguishable from a CP-enable failure, which is how a stage-10 report
    ; hid a GPUVM mapping failure for two cycles.
    mov rdi, [r12+BC_GUVM_DESC]
    test rdi, rdi
    jz .nomap
    ; firmware blobs: map identity (VA == PA == blob pointer)
    mov r13d, 0
.fwmap:
    cmp r13d, 7                        ; the container carries 7 blobs now
    jae .qmap
    mov eax, r13d
    shl eax, 4                        ; ptr at id*16, len at id*16+8
    mov rsi, [r12+rax]
    mov rcx, [r12+rax+8]
    test rcx, rcx
    jz .fwnext
    ; amd_boot_marker clobbers the caller-saved registers, so the VA (rsi) and
    ; the length (rcx) for map_range must be preserved across it.
    push rdi
    push rsi
    push rcx
    mov edi, 0x8c1                   ; marker: mapping firmware id %1
    add edi, r13d
    call amd_boot_marker
    pop rcx
    pop rsi
    pop rdi
    mov rdi, [r12+BC_GUVM_DESC]
    mov rdx, rsi
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range          ; firmware lives in system memory
    test eax, eax
    jz .fail_map
.fwnext:
    inc r13d
    jmp .fwmap
.qmap:
    ; MQD + ring + EOP + rptr report (identity, system aperture)
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_MQD_CPU]
    mov rdx, rsi
    mov ecx, 2048
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_RING_VA]
    mov rdx, rsi
    mov ecx, [r12+BC_RING_SIZE]
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_EOP_VA]
    mov rdx, rsi
    mov ecx, 2048
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map
    mov rdi, [r12+BC_GUVM_DESC]
    mov rsi, [r12+BC_RPTR_VA]
    mov rdx, rsi
    mov ecx, 4096
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map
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

    ; optional bisect stop: LLMSTOP11 means "everything through GPUVM attach"
    cmp dword [r12+BC_STOP_AFTER], 11
    jne .no_stop11
    mov eax, 0x6B                    ; 6b = stopped after stage 11 by request
    jmp .out
.no_stop11:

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
    cmp dword [r12+BC_STOP_AFTER], 12
    jne .all_done
    mov eax, 0x6C                    ; 6c = stopped after stage 12 by request
    jmp .out
.all_done:
    xor eax, eax
    jmp .out
.fail1:  mov eax, 1
    jmp .out
.fail_ring:     mov eax, 0x33
    jmp .out
.fail_autoload: mov eax, 0x34
    jmp .out
    ; marker helper: ebx = result code of the last PSP command.
    ; Lives here so it can only be reached by a call, never by fall-through:
    ; a bare ret before the epilogue would leave rsp 64 bytes + 6 registers off.
.tmr_marker:
    push rdi
    lea edi, [rbx+0x8b6]             ; 0x8b7 ok / 0x8b8 fence timeout / 0x8b9 status
    call amd_boot_marker
    pop rdi
    ret
.fail_tmr:      mov eax, 0x39                   ; TMR fence timeout
    cmp ebx, 3
    jne .out
    mov eax, 0x3b                   ; TMR rejected (non-zero PSP status)
    jmp .out
.fail_ipfw:     mov eax, 0x3a
    jmp .out
.fail_lowmem:   mov eax, 0x38
    jmp .out
.fail_fence:    mov eax, 0x36
    jmp .out
.fail_status:
    ; Record the PSP's own status word (cmd buf +864) as a marker payload, so the
    ; rejection reason is readable from the ESP instead of guessed.
    mov rsi, [amd_psp_cmd_ptr]
    mov esi, [rsi+864]
    mov edi, 0x8c2
    push rax
    call amd_boot_marker_val
    pop rax
    mov eax, 0x37
    jmp .out
.fail_rom:      mov eax, 0x35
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
.fail_map:
    ; Report the exact failing VA to \LLMFAIL.DAT (a dedicated file: the final
    ; stage marker overwrites \LLMBOOT.DAT, which erased the first attempt).
    push rax
    mov rsi, [amd_gpuvm_fail_va]
    mov edi, 0xf014
    call amd_boot_failval
    pop rax
    mov eax, 0x14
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