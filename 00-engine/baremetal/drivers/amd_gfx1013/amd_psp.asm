; ============================================================================
; drivers/amd_gfx1013/amd_psp.asm - PSP (MP0 SMN) mailbox, GPCOM ring, autoload
;
; The RLC ucode cannot be loaded by hand on this silicon: the direct ucode port
; never drains (bc250/RESEARCH.md). The PSP does it instead, and on this board
; the sOS is already running when we get control (MP0 C2PMSG_64 reads
; 0x80000000), so no SOS/kdb/spl load is needed - only the kernel-mode GPCOM ring
; and one GFX_CMD_ID_AUTOLOAD_RLC command.
;
; Source of truth: amdgpu psp_v11_0.c (ring_create / ring_get_wptr / set_wptr),
; amdgpu_psp.c (psp_ring_cmd_submit, psp_cmd_submit_buf), psp_gfx_if.h (structs),
; mp_11_0_offset.h (offsets). All three buffers (ring, fence, command) are
; allocated VRAM|GTT by the driver, so plain system memory is acceptable here;
; the identity-mapped bring-up pool can be handed over directly.
;
; Status: implemented, unit-tested against a synthetic BAR0 that models the
; mailbox. Not yet run on BC-250 silicon.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%define AMD_MP0_BASE_DW          0x16000
%define AMD_MP0_C2PMSG_64        (AMD_MP0_BASE_DW + 0x0080)   ; cmd / ready+response
%define AMD_MP0_C2PMSG_67        (AMD_MP0_BASE_DW + 0x0083)   ; ring wptr (dwords)
%define AMD_MP0_C2PMSG_69        (AMD_MP0_BASE_DW + 0x0085)   ; ring addr lo
%define AMD_MP0_C2PMSG_70        (AMD_MP0_BASE_DW + 0x0086)   ; ring addr hi
%define AMD_MP0_C2PMSG_71        (AMD_MP0_BASE_DW + 0x0087)   ; ring size bytes

%define AMD_PSP_RESP_FLAG        0x80000000
%define AMD_PSP_RESP_MASK        0x8000ffff
%define AMD_PSP_RING_TYPE_KM     2
%define AMD_PSP_FRAME_BYTES      64
%define AMD_PSP_FRAME_DW         16
%define AMD_PSP_CMD_BUF_SIZE     0x400         ; sizeof(struct psp_gfx_cmd_resp)
%define AMD_PSP_CMD_BUF_VERSION  1
%define AMD_PSP_RESP_STATUS_OFF  864           ; struct psp_gfx_cmd_resp.resp.status
%define AMD_PSP_CMD_SETUP_TMR    0x05           ; struct psp_gfx_cmd_setup_tmr  at +28
%define AMD_PSP_CMD_LOAD_IP_FW   0x06           ; struct psp_gfx_cmd_load_ip_fw at +28
%define AMD_PSP_CMD_LOAD_TOC     0x20
%define AMD_PSP_CMD_AUTOLOAD_RLC 0x21
%define AMD_PSP_FW_TYPE_RLC_G    8              ; psp_gfx_fw_type
%define AMD_PSP_POLL_ITERS       4000000        ; PSP commands are not instant:
                                               ; SETUP_TMR reserves megabytes of TMR
%define AMD_PSP_SETTLE_ITERS     500000        ; ~20 ms of pause at ~3 GHz

; ----------------------------------------------------------------------------
; amd_psp_probe() -> eax = 1 if the mailbox reports the sOS ready, else 0
; Read-only: safe against a running PSP.
; ----------------------------------------------------------------------------
api amd_psp_probe
    mov edi, AMD_MP0_C2PMSG_64
    call amd_rreg32
    and eax, AMD_PSP_RESP_MASK
    cmp eax, AMD_PSP_RESP_FLAG
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; ----------------------------------------------------------------------------
; amd_psp_wait_ready(ecx = iterations) -> eax = 1 ready / 0 timeout
; ----------------------------------------------------------------------------
api amd_psp_wait_ready
    push rbx
    mov ebx, ecx
.loop:
    test ebx, ebx
    jz .timeout
    mov edi, AMD_MP0_C2PMSG_64
    call amd_rreg32
    and eax, AMD_PSP_RESP_MASK
    cmp eax, AMD_PSP_RESP_FLAG
    je .ready
    pause
    dec ebx
    jmp .loop
.ready:
    mov eax, 1
    pop rbx
    ret
.timeout:
    xor eax, eax
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_psp_ring_create(rdi = ring physical address, esi = ring size bytes)
;   -> eax = 1 ok / 0 failed
; psp_v11_0_ring_create(), non-SR-IOV branch.
; ----------------------------------------------------------------------------
api amd_psp_ring_create
    push rbx
    push r12
    push r13
    mov r12, rdi                     ; ring phys
    mov r13d, esi                    ; ring size

    mov ecx, AMD_PSP_POLL_ITERS
    call amd_psp_wait_ready          ; sOS ready for ring creation
    test eax, eax
    jz .fail

    mov rax, r12
    mov esi, eax
    mov edi, AMD_MP0_C2PMSG_69
    call amd_wreg32                  ; ring addr lo
    mov rax, r12
    shr rax, 32
    mov esi, eax
    mov edi, AMD_MP0_C2PMSG_70
    call amd_wreg32                  ; ring addr hi
    mov esi, r13d
    mov edi, AMD_MP0_C2PMSG_71
    call amd_wreg32                  ; ring size
    mov esi, AMD_PSP_RING_TYPE_KM << 16
    mov edi, AMD_MP0_C2PMSG_64
    call amd_wreg32                  ; "init GPCOM ring"

    mov ecx, AMD_PSP_SETTLE_ITERS
.settle:
    pause
    dec ecx
    jnz .settle

    mov ecx, AMD_PSP_POLL_ITERS
    call amd_psp_wait_ready          ; response flag
    test eax, eax
    jz .fail
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_psp_submit(rdi = ring phys, esi = ring size, rdx = cmd buf phys,
;                rcx = fence phys, r8d = fence value) -> eax = 1 ok / 0 timeout
; Fills the next 64-byte frame, advances C2PMSG_67, then polls the fence the PSP
; writes into our own memory.
; ----------------------------------------------------------------------------
api amd_psp_submit
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                     ; ring
    mov r13d, esi                    ; ring size bytes
    mov r14, rdx                     ; cmd buf
    mov r15, rcx                     ; fence
    mov ebx, r8d                     ; fence value

    push rdi
    mov edi, 0x8e1                    ; marker: about to read C2PMSG_67
    call amd_boot_marker
    pop rdi
    mov edi, AMD_MP0_C2PMSG_67
    call amd_rreg32                  ; wptr in dwords
    mov edx, eax
    mov eax, edx
    shl eax, 2                       ; byte offset of the frame
    xor ecx, ecx                     ; wrapped?
    cmp eax, r13d
    jb .inrange
    xor eax, eax                     ; wptr*4 >= ring size -> frame 0
    xor edx, edx                     ; and restart the pointer
    inc ecx
.inrange:
    lea rdi, [r12+rax]               ; frame
    ; zero the frame (64 bytes)
    push rdi
    xor eax, eax
    mov qword [rdi+0], rax
    mov qword [rdi+8], rax
    mov qword [rdi+16], rax
    mov qword [rdi+24], rax
    mov qword [rdi+32], rax
    mov qword [rdi+40], rax
    mov qword [rdi+48], rax
    mov qword [rdi+56], rax
    pop rdi
    ; cmd_buf_addr_lo/hi
    mov eax, r14d
    mov [rdi+0], eax
    mov rax, r14
    shr rax, 32
    mov [rdi+4], eax
    ; fence_addr_lo/hi
    mov eax, r15d
    mov [rdi+12], eax
    mov rax, r15
    shr rax, 32
    mov [rdi+16], eax
    ; fence_value
    mov [rdi+20], ebx
    ; vmid = 0 (offset 32), frame_type = 0 (offset 33), rest already zero

    ; wptr = (wptr + 16) % (ring_size/4)
    mov eax, edx
    add eax, AMD_PSP_FRAME_DW
    mov ecx, r13d
    shr ecx, 2
    cmp eax, ecx
    jb .store
    sub eax, ecx
.store:
    push rax
    mov edi, 0x8e3                    ; marker: about to write C2PMSG_67
    call amd_boot_marker
    pop rax
    mov esi, eax
    mov edi, AMD_MP0_C2PMSG_67
    call amd_wreg32
    push rdi
    mov edi, 0x8e4                    ; marker: wptr written
    call amd_boot_marker
    pop rdi

    ; Poll our own fence memory for the value the PSP writes. Each iteration
    ; waits a little rather than spinning purely on MMIO traffic: the PSP is
    ; firmware on its own clock and needs real time for a 4 MiB TMR.
    mov ecx, AMD_PSP_POLL_ITERS
.poll:
    test ecx, ecx
    jz .timeout
    mov eax, [r15]
    cmp eax, ebx
    je .ok
    push rcx
    mov ecx, 200
.delay:
    pause
    dec ecx
    jnz .delay
    pop rcx
    dec ecx
    jmp .poll
.ok:
    mov eax, 1
    jmp .out
.timeout:
    mov eax, 2                       ; fence never written by the PSP
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_psp_clear_cmd(rdi = cmd buf)
; ----------------------------------------------------------------------------
api amd_psp_clear_cmd
    push rdi
    xor eax, eax
    mov ecx, AMD_PSP_CMD_BUF_SIZE / 8
    cld
    rep stosq
    pop rdi
    ret

; ----------------------------------------------------------------------------
; amd_psp_submit_cmd(rdi = ring, esi = ring size, rdx = cmd buf, rcx = fence,
;                    r8d = cmd id) -> eax = 1 ok / 2 fence timeout / 3 bad status
; The caller has already zeroed the command buffer and written the command
; specific payload at +28; this fills the three header dwords and submits.
; ----------------------------------------------------------------------------
api amd_psp_submit_cmd
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    mov r15, rcx
    mov ebx, r8d

    mov dword [r14+0], AMD_PSP_CMD_BUF_SIZE
    mov dword [r14+4], AMD_PSP_CMD_BUF_VERSION
    mov dword [r14+8], ebx

    ; Monotonic fence index: a stale value already in the buffer cannot be
    ; mistaken for completion of this command.
    mov r8d, [amd_psp_fence_seq]
    inc r8d
    mov [amd_psp_fence_seq], r8d

    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    call amd_psp_submit
    cmp eax, 1
    jne .out                         ; 2 = fence timeout, keep the code
    mov eax, [r14+AMD_PSP_RESP_STATUS_OFF]
    test eax, eax
    jz .ok
    mov eax, 3
    jmp .out
.ok:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_psp_autoload_rlc(rdi = ring, esi = ring size, rdx = cmd buf, rcx = fence)
;   -> eax = 1 accepted / 2 fence timeout / 3 status / 0 other
; ----------------------------------------------------------------------------
api amd_psp_autoload_rlc
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    mov r15, rcx
    mov rdi, r14
    call amd_psp_clear_cmd
    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    mov r8d, AMD_PSP_CMD_AUTOLOAD_RLC
    call amd_psp_submit_cmd
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; ----------------------------------------------------------------------------
; amd_psp_setup_tmr(rdi = ring, esi = ring size, rdx = cmd buf, rcx = fence,
;                   r8 = tmr address, r9d = tmr size)
;   -> eax = 1 ok / 2 fence timeout / 3 status
; struct psp_gfx_cmd_setup_tmr at +28:
;   lo, hi, size, bitfield, system_phy_addr_lo, system_phy_addr_hi.
; ----------------------------------------------------------------------------
api amd_psp_setup_tmr
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov ebp, r9d

    mov rdi, r14
    call amd_psp_clear_cmd
    mov eax, ebx
    mov [r14+28], eax
    mov rax, rbx
    shr rax, 32
    mov [r14+32], eax
    mov [r14+36], ebp
    ; amdgpu sets bitfield.virt_phy_addr = 1 and passes the system physical
    ; address too (psp_prep_tmr_cmd_buf). Without these the PSP gets tmr_flags=0
    ; and system_phy_addr=0 - the shape that preceded the LOAD_IP_FW bus wedge.
    mov dword [r14+40], 2            ; bitfield.virt_phy_addr = 1
    mov eax, ebx
    mov [r14+44], eax                ; system_phy_addr_lo (= buf addr here)
    mov rax, rbx
    shr rax, 32
    mov [r14+48], eax                ; system_phy_addr_hi

    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    mov r8d, AMD_PSP_CMD_SETUP_TMR
    call amd_psp_submit_cmd
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ----------------------------------------------------------------------------
; amd_psp_load_ip_fw(rdi = ring, esi = ring size, rdx = cmd buf, rcx = fence,
;                    r8 = fw address, r9d = fw size, r10d = psp_gfx_fw_type)
;   -> eax = 1 ok / 2 fence timeout / 3 status
; struct psp_gfx_cmd_load_ip_fw at +28: addr_lo, addr_hi, size, fw_type.
; ----------------------------------------------------------------------------
api amd_psp_load_ip_fw
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov ebp, r9d
    mov [amd_psp_fw_type_tmp], r10d

    mov rdi, r14
    call amd_psp_clear_cmd
    mov eax, ebx
    mov [r14+28], eax
    mov rax, rbx
    shr rax, 32
    mov [r14+32], eax
    mov [r14+36], ebp
    mov eax, [amd_psp_fw_type_tmp]
    mov [r14+40], eax

    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    mov r8d, AMD_PSP_CMD_LOAD_IP_FW
    call amd_psp_submit_cmd
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ----------------------------------------------------------------------------
; amd_psp_load_cur(rdi = ring, esi = ring size, rdx = cmd buf, rcx = fence)
;   -> eax = 1 ok / 2 fence timeout / 3 status / 0 parse failure
; Loads the image named by the amd_psp_req_* globals (set by the caller):
;   req_ptr  = blob pointer in AMD_FW.BIN
;   req_len  = blob length
;   req_type = psp_gfx_fw_type (1 ME, 2 PFP, 3 CE, 4 MEC, 5 MEC_ME1, 8 RLC_G)
;   req_mode = 0 whole ucode, 1 ucode minus jump table, 2 jump table only
; The image is copied into the low firmware buffer and submitted as
; GFX_CMD_ID_LOAD_IP_FW. The kernel loads the CP images first and RLC_G last
; (see bc250/reference/pspc-live-state-2026-12-08.txt).
; ----------------------------------------------------------------------------
amd_psp_load_cur:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14, rdx
    mov r15, rcx
    sub rsp, 64
    mov edi, 0x8eb                    ; marker: entered amd_psp_load_cur
    call amd_boot_marker

    mov rdi, [amd_psp_req_ptr]
    lea rsi, [rsp]
    mov rdx, [amd_psp_req_len]
    call amd_fw_parse
    test eax, eax
    jz .bad
    push rdi
    mov edi, 0x8ec                    ; marker: firmware header parsed
    call amd_boot_marker
    pop rdi

    ; source = blob + ucode_offset (+ jt_offset*4 for the jump table)
    ; ucode_offset is a DWORD at +24; +28 is ucode_crc, so it must be read 32-bit.
    ; A 64-bit add pulls the CRC into the high half and the source pointer goes
    ; far out of range (this faulted the first LOAD_IP_FW).
    mov rsi, [amd_psp_req_ptr]
    mov ecx, [rsp+AMD_FW_UCODE_OFFSET]
    add rsi, rcx
    mov eax, [amd_psp_req_mode]
    cmp eax, 2
    jne .src0
    mov ecx, [rsp+AMD_FW_JT_OFFSET]
    shl rcx, 2
    add rsi, rcx
.src0:
    ; dword count = bytes / 4 (recompute the byte size after the copy)
    mov ecx, [rsp+AMD_FW_UCODE_SIZE]
    mov eax, [amd_psp_req_mode]
    cmp eax, 1
    jne .sz0
    mov edx, [rsp+AMD_FW_JT_SIZE]
    shl edx, 2
    sub ecx, edx
.sz0:
    cmp eax, 2
    jne .sz1
    mov ecx, [rsp+AMD_FW_JT_SIZE]
    shl ecx, 2
.sz1:
    mov rdi, [amd_psp_fwcopy_ptr]
    add ecx, 3
    shr ecx, 2
    push rsi
    push rdi
    push rcx
    mov rsi, rdi
    mov edi, 0x8f1                   ; marker: destination pointer (payload)
    call amd_boot_marker_val
    pop rcx
    pop rdi
    pop rsi
    ; every marker call must preserve rdi/rcx: the PSP submit path and this copy
    ; both keep live values in them (this is what wedged the last two cycles:
    ; amd_boot_marker* returns with rdi = the marker id, and rep movsd from
    ; rdi=0x8f2 faults).
    push rdi
    push rcx
    push rsi
    mov edi, 0x8f2                   ; marker: source pointer (payload)
    call amd_boot_marker_val
    pop rsi
    pop rcx
    pop rdi
    cld                              ; EFI calls may leave DF set: rep movsd must
    rep movsd                        ; run forward or it faults off both ends
    push rdi
    push rsi
    push rcx
    mov edi, 0x8f3                   ; marker: image copy completed
    call amd_boot_marker
    pop rcx
    pop rsi
    pop rdi
    push rdi
    push rsi
    push rcx
    mov edi, 0x8ed                   ; marker: image copied to the fw buffer
    call amd_boot_marker
    pop rcx
    pop rsi
    pop rdi

    ; r9d = exact byte size for the command
    mov r9d, [rsp+AMD_FW_UCODE_SIZE]
    mov eax, [amd_psp_req_mode]
    cmp eax, 1
    jne .b0
    mov edx, [rsp+AMD_FW_JT_SIZE]
    shl edx, 2
    sub r9d, edx
.b0:
    cmp eax, 2
    jne .b1
    mov r9d, [rsp+AMD_FW_JT_SIZE]
    shl r9d, 2
.b1:
    push rdi
    mov edi, 0x8ee                    ; marker: about to call amd_psp_load_ip_fw
    call amd_boot_marker
    pop rdi
    mov rdi, r12
    mov esi, r13d
    mov rdx, r14
    mov rcx, r15
    mov r8, [amd_psp_fwcopy_gpuva]
    mov r10d, [amd_psp_req_type]
    call amd_psp_load_ip_fw
    jmp .out
.bad:
    xor eax, eax
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
