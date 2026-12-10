; ============================================================================
; baremetal/tests/amd_psp_sim.asm - behavioural PSP + RLC harness for gfx1013
;
; Runs the *real* driver asm (amd_psp / amd_rlc / amd_bringup) on the host
; against a synthetic BAR5 register file with a PSP command state machine and an
; RLC model, so the bring-up sequence can be exercised with a verbose trace in
; milliseconds instead of an 80 s board cycle.
;
; It is calibrated against the working Linux kernel on this board:
;   * part is CHIP_CYAN_SKILLFISH 0x13FE => AMD_APU_IS_CYAN_SKILLFISH2
;   * psp->autoload_supported = false (IP 11.0.8), and the 11.0.8 funcs table has
;     no init_microcode => the kernel loads no SOS and never has a TOC, so it
;     sends neither LOAD_TOC nor AUTOLOAD_RLC.
;   * the working path is SETUP_TMR(default 4 MiB) -> LOAD_IP_FW(each image) ->
;     gfx rlc_start (RLC_CNTL.RLC_ENABLE_F32 = 1).
; Register/struct offsets are from gc_10_1_0_offset.h and psp_gfx_if.h.
;
; Build:
;   nasm -Wall -f elf64 -I. -o build/amd_psp_sim.o tests/amd_psp_sim.asm
;   ld -static -nostdlib -o build/amd_psp_sim build/amd_psp_sim.o
;   build/amd_psp_sim; echo $?      (0 = pass)
; ============================================================================

bits 64
default rel

%include "drivers/amd_gfx1013/amd_regs.inc"

section .text

; --- the driver, with the MMIO accessors renamed out of the way so the rest of
; --- the driver's calls bind to the instrumented ones defined below ---
%define amd_rreg32 amd_rreg32_raw
%define amd_wreg32 amd_wreg32_raw
%include "drivers/amd_gfx1013/amd_mmio.asm"
%undef amd_rreg32
%undef amd_wreg32
%include "drivers/amd_gfx1013/amd_gpuvm.asm"
%include "drivers/amd_gfx1013/amd_hal.asm"
%include "drivers/amd_gfx1013/amd_fw.asm"
%include "drivers/amd_gfx1013/amd_cp.asm"
%include "drivers/amd_gfx1013/amd_rlc.asm"
%include "drivers/amd_gfx1013/amd_psp.asm"
%include "drivers/amd_gfx1013/amd_vm.asm"
%include "drivers/amd_gfx1013/amd_aql.asm"
%include "drivers/amd_gfx1013/amd_bringup.asm"

; --- register offsets (dwords) the model keys on ---
%define SIM_C2PMSG_64  0x16080
%define SIM_C2PMSG_67  0x16083
%define SIM_C2PMSG_69  0x16085
%define SIM_C2PMSG_70  0x16086
%define SIM_C2PMSG_71  0x16087
%define SIM_RLC_CNTL   0x0ec00
%define SIM_RLC_GPM_STAT 0x0ee6e
%define SIM_RLC_GPM_UCODE_ADDR 0x0fb61
%define SIM_RLC_GPM_UCODE_DATA 0x0fb62
%define SIM_FRAME_DW   16
%define SIM_RESP_STATUS 864
%define SIM_RESP_TMR_SIZE 880

; ---------------------------------------------------------------------------
; Instrumented MMIO accessors. Signature-compatible with amd_mmio.asm; each
; preserves every register the raw accessor does not deliberately clobber.
; ---------------------------------------------------------------------------
amd_rreg32:
    push rdi
    push rsi
    call amd_rreg32_raw
    pop rsi
    pop rdi
    ret

amd_wreg32:
    push rdi
    push rsi
    call amd_wreg32_raw
    call sim_mmio_hook            ; edi = off, esi = val (both preserved)
    pop rsi
    pop rdi
    ret

; sim_mmio_hook(edi = off, esi = val): apply the PSP/RLC model, all registers
; preserved except the caller-visible return of nothing.
sim_mmio_hook:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11

    ; record the last write (evidence for assertions)
    mov [sim_last_off], edi
    mov [sim_last_val], esi

    ; --- trace curated writes ---
    cmp dword [sim_verbose], 0
    je .no_trace
    cmp edi, SIM_C2PMSG_64
    je .trace
    cmp edi, SIM_C2PMSG_67
    je .trace
    cmp edi, SIM_C2PMSG_69
    je .trace
    cmp edi, SIM_C2PMSG_71
    je .trace
    cmp edi, SIM_RLC_CNTL
    je .trace
    jmp .no_trace
.trace:
    mov [sim_trace_off], edi
    mov [sim_trace_val], esi
    call sim_print_write
.no_trace:

    ; --- PSP ring-init response: any write to C2PMSG_64 gets the response bit.
    ; The driver writes ring_type<<16 there; the real PSP answers with bit 31. ---
    cmp edi, SIM_C2PMSG_64
    jne .not_ringinit
    mov eax, esi
    or eax, 0x80000000
    mov esi, eax
    mov edi, SIM_C2PMSG_64
    call amd_wreg32_raw
    mov dword [sim_rptr], 0
    jmp .done

.not_ringinit:
    ; --- a ring write-pointer write means "process the frames just queued" ---
    cmp edi, SIM_C2PMSG_67
    jne .not_wptr
    call sim_psp_engine
    jmp .done

.not_wptr:
    ; --- the PSP's own ucode port never drains on this silicon; count attempts
    ; so a regression that falls back to the direct path is caught ---
    cmp edi, SIM_RLC_GPM_UCODE_ADDR
    je .direct
    cmp edi, SIM_RLC_GPM_UCODE_DATA
    jne .not_direct
.direct:
    inc dword [sim_direct_writes]
    jmp .done
.not_direct:

    ; --- RLC model: microcode runs only if the PSP placed it, then RLC_CNTL[0]=1
    cmp edi, SIM_RLC_CNTL
    jne .done
    test esi, 1
    jz .done
    cmp dword [sim_rlc_loaded], 0
    je .done
    mov dword [sim_rlc_live], 1
    ; RLC_GPM_STAT[22] (RLC_EXEC_ROM_CODE) clears
    mov edi, SIM_RLC_GPM_STAT
    call amd_rreg32_raw
    and eax, ~0x00400000 & 0xffffffff
    mov esi, eax
    mov edi, SIM_RLC_GPM_STAT
    call amd_wreg32_raw
    cmp dword [sim_verbose], 0
    je .done
    lea rdi, [sim_str_rlcst]
    call sim_puts
    jmp .done
.done:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
; sim_psp_engine - walk the GPCOM ring frames the driver queued and answer them.
; Model of psp_ring_cmd_submit + the kernel's psp_load_fw command handling:
;   SETUP_TMR (5)   -> status 0, remember the layout fields
;   LOAD_IP_FW (6)  -> status 0; fw_type 8 (RLC_G) marks the image placed
;   LOAD_TOC (0x20) -> status 0, resp.tmr_size = 4 MiB
;   AUTOLOAD_RLC (0x21) -> status 0 (the board's PSP refuses this, so the driver
;                          must not rely on it; the counter proves it is absent)
; ---------------------------------------------------------------------------
sim_psp_engine:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    mov edi, SIM_C2PMSG_69
    call amd_rreg32_raw
    mov r12d, eax                 ; ring base (low 32 bits)
    mov edi, SIM_C2PMSG_70
    call amd_rreg32_raw
    test eax, eax
    jnz .done                     ; harness only models low-memory rings
    mov edi, SIM_C2PMSG_71
    call amd_rreg32_raw
    shr eax, 2
    mov r14d, eax                 ; ring size in dwords
    test r14d, r14d
    jz .done
    mov edi, SIM_C2PMSG_67
    call amd_rreg32_raw
    mov r15d, eax                 ; write pointer (dwords)

.floop:
    mov eax, [sim_rptr]
    cmp eax, r15d
    je .done
    shl eax, 2
    lea rbx, [r12+rax]            ; frame
    mov ebp, [rbx+0]              ; cmd buffer (low 32 bits)
    test ebp, ebp
    jz .advance
    mov r13d, [rbx+20]            ; fence value

    mov eax, [rbp+8]              ; cmd_id
    cmp eax, 5
    je .setup_tmr
    cmp eax, 6
    je .load_ip
    cmp eax, 0x20
    je .load_toc
    cmp eax, 0x21
    je .autoload
    jmp .respond

.setup_tmr:
    mov eax, [rbp+28]
    mov [sim_tmr_lo], eax
    mov eax, [rbp+36]
    mov [sim_tmr_size], eax
    mov eax, [rbp+40]
    mov [sim_tmr_flags], eax
    mov eax, [rbp+44]
    mov [sim_tmr_sys_lo], eax
    inc dword [sim_tmr_count]
    cmp dword [sim_verbose], 0
    je .respond
    lea rdi, [sim_str_setup]
    mov esi, [sim_tmr_size]
    call sim_kv
    lea rdi, [sim_str_flags]
    mov esi, [sim_tmr_flags]
    call sim_kv
    jmp .respond

.load_ip:
    mov eax, [rbp+40]             ; fw_type
    cmp eax, 8
    jne .load_other
    mov dword [sim_rlc_loaded], 1
.load_other:
    mov [sim_last_type], eax
    inc dword [sim_load_count]
    cmp dword [sim_verbose], 0
    je .respond
    lea rdi, [sim_str_ipfw]
    mov esi, [rbp+40]
    call sim_kv
    lea rdi, [sim_str_size]
    mov esi, [rbp+36]
    call sim_kv
    jmp .respond

.load_toc:
    mov dword [rbp+SIM_RESP_TMR_SIZE], 0x400000
    inc dword [sim_toc_count]
    cmp dword [sim_verbose], 0
    je .respond
    lea rdi, [sim_str_toc]
    call sim_puts
    jmp .respond

.autoload:
    inc dword [sim_autoload_count]
    cmp dword [sim_verbose], 0
    je .respond
    lea rdi, [sim_str_autoload]
    call sim_puts
    jmp .respond

.respond:
    xor ecx, ecx                  ; status 0
    mov [rbp+SIM_RESP_STATUS], ecx
    mov eax, [rbx+12]             ; fence address (low 32 bits)
    test eax, eax
    jz .advance
    mov [rax], r13d               ; the PSP writes the fence into our memory
.advance:
    mov eax, [sim_rptr]
    add eax, SIM_FRAME_DW
    cmp eax, r14d
    jb .store
    sub eax, r14d
.store:
    mov [sim_rptr], eax
    jmp .floop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Loader-only stubs, as in amd_driver_smoke.asm.
; amd_alloc_low / _aligned hand out the harness's low pool so PSP buffers are
; distinct, real memory the engine can read.
; ---------------------------------------------------------------------------
; The real amd_boot_marker does ESP file I/O and only preserves rbx and
; r12-r15, so every caller-saved register comes back clobbered. These stubs
; reproduce that: a call site that keeps a live value in rsi/rcx/rdx/rax/rdi
; across a marker is a bug, and it shows up here instead of on the board.
amd_boot_marker:
    mov [sim_marker], edi
    mov edi, 0xdeadbeef
    mov esi, 0xdeadbeef
    mov ecx, 0xdeadbeef
    mov edx, 0xdeadbeef
    mov eax, 0xdeadbeef
    ret
amd_boot_marker_val:
    mov [sim_marker], edi
    mov [sim_marker_val], rsi
    mov edi, 0xdeadbeef
    mov esi, 0xdeadbeef
    mov ecx, 0xdeadbeef
    mov edx, 0xdeadbeef
    mov eax, 0xdeadbeef
    ret
amd_boot_failval:
    mov [sim_marker], edi
    mov [sim_marker_val], rsi
    mov edi, 0xdeadbeef
    mov esi, 0xdeadbeef
    mov ecx, 0xdeadbeef
    mov edx, 0xdeadbeef
    mov eax, 0xdeadbeef
    ret
amd_reg_dump:
    ret
amd_file_exists:
    xor eax, eax
    ret

amd_alloc_low:
    mov rax, [sim_low_cur]
    add rax, 0xfff
    and rax, -0x1000
    mov rdx, rax
    add rax, rdi
    add rax, 0xfff
    and rax, -0x1000
    mov [sim_low_cur], rax
    mov [rsi], rdx
    mov eax, 1
    ret

amd_alloc_low_aligned:
    mov rax, [sim_low_cur]
    add rax, 0xfff
    and rax, -0x1000
    mov rcx, rsi
    dec rcx
    add rax, rcx
    jc .bad
    not rcx
    and rax, rcx
    mov r8, rax
    add rax, rdi
    add rax, 0xfff
    and rax, -0x1000
    mov [sim_low_cur], rax
    mov [rdx], r8
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Output helpers (write(2, ...)).
; ---------------------------------------------------------------------------
sim_puts:                              ; rdi = C string
    push rdi
    xor edx, edx
.strlen:
    cmp byte [rdi+rdx], 0
    je .go
    inc rdx
    jmp .strlen
.go:
    pop rsi
    mov eax, 1
    mov edi, 2
    syscall
    ret

sim_putc:                              ; dil = char
    mov [sim_charbuf], dil
    lea rdi, [sim_charbuf]
    jmp sim_puts

sim_hex8:                              ; edi = value -> 8 lowercase hex digits
    lea rsi, [sim_hexbuf]
    mov ecx, 8
.loop:
    rol edi, 4
    mov eax, edi
    and eax, 0xf
    cmp al, 10
    jb .num
    add al, 'a'-10
    jmp .store
.num:
    add al, '0'
.store:
    mov [rsi], al
    inc rsi
    dec ecx
    jnz .loop
    mov byte [rsi], 0
    lea rdi, [sim_hexbuf]
    jmp sim_puts

sim_print_write:
    push rdi
    push rsi
    lea rdi, [sim_str_w]
    call sim_puts
    mov edi, [sim_trace_off]
    call sim_hex8
    lea rdi, [sim_str_eq]
    call sim_puts
    mov edi, [sim_trace_val]
    call sim_hex8
    lea rdi, [sim_str_nl]
    call sim_puts
    pop rsi
    pop rdi
    ret

; sim_kv(rdi = tag, esi = value) -> "<tag><hex8>\n"
sim_kv:
    push rbx
    mov ebx, esi
    call sim_puts
    mov edi, ebx
    call sim_hex8
    lea rdi, [sim_str_nl]
    call sim_puts
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Synthetic firmware header (same shape as the smoke test's mk_fw).
; ---------------------------------------------------------------------------
sim_mk_fw:                             ; rdi = blob, esi = ucode_version
    push rdi
    xor eax, eax
    mov ecx, 0x200 / 8
    rep stosq
    pop rdi
    mov dword [rdi+0x00], 0x200
    mov dword [rdi+0x04], 44
    mov word [rdi+0x08], 1
    mov word [rdi+0x0a], 0
    mov word [rdi+0x0c], 10
    mov word [rdi+0x0e], 1
    mov [rdi+0x10], esi
    mov dword [rdi+0x14], 0x40
    mov dword [rdi+0x18], 0x100
    mov dword [rdi+0x1c], 0x76a26100    ; non-zero crc: a 64-bit read of the
                                             ; dword at +24 must not pick it up
    mov dword [rdi+0x20], 0x20
    mov dword [rdi+0x24], 0
    mov dword [rdi+0x28], 4
    ret

; ---------------------------------------------------------------------------
global _start
_start:
    mov dword [sim_verbose], 1
    ; zero the register file
    lea rdi, [sim_bar5]
    xor eax, eax
    mov ecx, 0x60000 / 8
    rep stosq

    ; power-on / firmware-left state
    lea rbx, [sim_bar5]
    mov eax, SIM_C2PMSG_64
    mov dword [rbx+rax*4], 0x80000000       ; sOS ready
    mov eax, SIM_RLC_GPM_STAT
    mov dword [rbx+rax*4], 0x00f40016       ; RLC_EXEC_ROM_CODE = 1 (cold)
    mov eax, AMD_MM_CP_STAT
    mov dword [rbx+rax*4], 0
    mov eax, AMD_RLC_RLCS_BOOTLOAD_STATUS
    mov dword [rbx+rax*4], 0
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    mov eax, AMD_MM_CP_PFP_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_ME_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_CE_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    lea rdi, [sim_bar5]
    call amd_mmio_init

    ; low pool
    lea rax, [sim_low_pool]
    mov [sim_low_cur], rax
    ; amd_fb_bar is only used as (amd_fb_bar + 16M), so offset it to land the
    ; simulated VRAM firmware buffer on a real host buffer.
    lea rax, [sim_vram]
    sub rax, 0x01000000
    mov [amd_fb_bar], rax

    ; firmware blobs
    lea rdi, [sim_fw_pfp]
    mov esi, 0x94
    call sim_mk_fw
    lea rdi, [sim_fw_me]
    mov esi, 0x63
    call sim_mk_fw
    lea rdi, [sim_fw_ce]
    mov esi, 0x25
    call sim_mk_fw
    lea rdi, [sim_fw_mec]
    mov esi, 0x90
    call sim_mk_fw
    lea rdi, [sim_fw_rlc]
    mov esi, 0x0d
    call sim_mk_fw
    lea rdi, [sim_fw_sdma0]
    mov esi, 0x34
    call sim_mk_fw
    lea rdi, [sim_fw_sdma1]
    mov esi, 0x34
    call sim_mk_fw

    ; context: PSP mode (bit2) + 40 CU (bit0)
    lea rdi, [bringup_ctx]
    xor eax, eax
    mov ecx, BC_SIZE / 8
    rep stosq
    lea rax, [bringup_ctx]
    lea rdx, [sim_fw_pfp]
    mov [rax+BC_PFP_PTR], rdx
    mov qword [rax+BC_PFP_LEN], 0x200
    lea rdx, [sim_fw_me]
    mov [rax+BC_ME_PTR], rdx
    mov qword [rax+BC_ME_LEN], 0x200
    lea rdx, [sim_fw_ce]
    mov [rax+BC_CE_PTR], rdx
    mov qword [rax+BC_CE_LEN], 0x200
    lea rdx, [sim_fw_mec]
    mov [rax+BC_MEC_PTR], rdx
    mov qword [rax+BC_MEC_LEN], 0x200
    lea rdx, [sim_fw_rlc]
    mov [rax+BC_RLC_PTR], rdx
    mov qword [rax+BC_RLC_LEN], 0x200
    lea rdx, [sim_fw_sdma0]
    mov [rax+BC_SDMA0_PTR], rdx
    mov qword [rax+BC_SDMA0_LEN], 0x200
    lea rdx, [sim_fw_sdma1]
    mov [rax+BC_SDMA1_PTR], rdx
    mov qword [rax+BC_SDMA1_LEN], 0x200
    lea rdx, [sim_mqd]
    mov [rax+BC_MQD_CPU], rdx
    mov qword [rax+BC_MQD_VA], 0x2000
    mov qword [rax+BC_RING_VA], 0x4000
    mov dword [rax+BC_RING_SIZE], 4096
    mov qword [rax+BC_EOP_VA], 0x8000
    mov qword [rax+BC_RPTR_VA], 0x9000
    mov qword [rax+BC_PDB_VA], 0xa000
    mov dword [rax+BC_FLAGS], 1 | 4
    mov dword [rax+BC_MAX_CONTEXTS], 8

    lea rdi, [sim_str_hdr]
    call sim_puts

    lea rdi, [bringup_ctx]
    call amd_gpu_bringup
    mov [sim_stage], eax

    ; verbose summary
    lea rdi, [sim_str_stage]
    call sim_puts
    mov edi, [sim_stage]
    call sim_hex8
    lea rdi, [sim_str_nl]
    call sim_puts

    ; --- assertions ---
    mov ecx, 0
    cmp dword [sim_stage], 0
    jne .bad
    cmp dword [sim_tmr_count], 1
    jne .bad
    cmp dword [sim_tmr_flags], 2            ; virt_phy_addr = 1
    jne .bad
    cmp dword [sim_tmr_size], 0x400000
    jne .bad
    cmp dword [sim_load_count], 0
    je .bad
    cmp dword [sim_load_count], 5           ; CP chain + RLC_G, like the kernel
    jb .bad
    cmp dword [sim_last_type], 8            ; RLC_G is loaded last
    jne .bad
    cmp dword [sim_rlc_loaded], 1
    jne .bad
    cmp dword [sim_autoload_count], 0       ; must NOT send AUTOLOAD_RLC
    jne .bad
    cmp dword [sim_rlc_live], 1
    jne .bad
    cmp dword [sim_direct_writes], 0        ; must NOT touch the GPM port
    jne .bad
    ; RLC_CNTL[0] == 1, RLC_GPM_STAT[22] == 0
    lea rbx, [sim_bar5]
    mov eax, SIM_RLC_CNTL
    test dword [rbx+rax*4], 1
    jz .bad
    mov eax, SIM_RLC_GPM_STAT
    test dword [rbx+rax*4], 0x00400000
    jnz .bad
    jmp .ok
.bad:
    lea rdi, [sim_str_fail]
    call sim_puts
    mov ecx, 1
.ok:
    mov edi, ecx
    mov eax, 60
    syscall
    hlt

section .data
sim_str_hdr:   db "== gfx1013 PSP simulator (kernel-reference model) ==", 10, 0
sim_str_stage: db "bringup stage = ", 0
sim_str_fail:  db "SIM FAIL", 10, 0
sim_str_w:     db "W ", 0
sim_str_eq:    db "=", 0
sim_str_nl:    db 10, 0
sim_str_setup: db "PSP SETUP_TMR size=", 0
sim_str_flags: db "           flags=", 0
sim_str_ipfw:  db "PSP LOAD_IP_FW type=", 0
sim_str_size:  db "           size=", 0
sim_str_toc:   db "PSP LOAD_TOC", 10, 0
sim_str_autoload: db "PSP AUTOLOAD_RLC", 10, 0
sim_str_rlcst: db "RLC start -> RLC_CNTL[0]=1, GPM_STAT[22]=0", 10, 0

section .bss
sim_verbose:      resd 1
sim_last_off:     resd 1
sim_last_val:     resd 1
sim_trace_off:    resd 1
sim_trace_val:    resd 1
sim_stage:        resd 1
sim_marker:       resd 1
sim_marker_val:   resq 1
sim_rptr:         resd 1
sim_tmr_count:    resd 1
sim_tmr_lo:       resd 1
sim_tmr_size:     resd 1
sim_tmr_flags:    resd 1
sim_tmr_sys_lo:   resd 1
sim_load_count:   resd 1
sim_last_type:    resd 1
sim_toc_count:    resd 1
sim_autoload_count: resd 1
sim_rlc_loaded:   resd 1
sim_rlc_live:     resd 1
sim_direct_writes: resd 1
sim_low_cur:      resq 1
sim_hexbuf:       resb 9
sim_charbuf:      resb 2
failures:         resd 1
sim_bar5:         resb 0x60000
sim_low_pool:     resb 0x1000000
sim_mqd:          resb 2048
sim_vram:         resb 0x100000
sim_fw_pfp:       resb 0x200
sim_fw_me:        resb 0x200
sim_fw_ce:        resb 0x200
sim_fw_mec:       resb 0x200
sim_fw_rlc:       resb 0x200
sim_fw_sdma0:     resb 0x200
sim_fw_sdma1:     resb 0x200
bringup_ctx:      resb 192
; driver state normally from state.inc / amd_psp state
amd_bar0:         resq 1
amd_cu_info:      resb 32
amd_enable_cus:   resd 1
amd_usable_fb_size: resq 1
amd_aql_ring_base: resq 1
amd_aql_doorbell: resq 1
amd_aql_wptr:     resq 1
amd_aql_wptr_poll:  resq 1
amd_hqd_poll_cntl:  resd 1
amd_hqd_poll_enable: resd 1
amd_dbg_words:      resd 16   ; facts 0..15; keep >= (max index+1)
amd_dbg_n:          resd 1
amd_hqd_sel_meid:   resd 1
amd_hqd_sel_pipe:   resd 1
amd_hqd_sel_queue:  resd 1
amd_hqd_sel_vmid:   resd 1
amd_dequeue_on:     resd 1
amd_qos_on:         resd 1
amd_wptrsync_on:    resd 1
amd_sched_on:       resd 1
amd_dump_hqd_on:    resd 1
amd_hqd_live_rptr:  resd 1
amd_tco_hold:       resd 1
amd_doorbell_on:    resd 1
amd_doorbell_ptr:   resq 1
gpu_bar0:         resq 1
amd_fb_bar:       resq 1
m1_usable_fb:     resq 1
m2_vram_base:     resq 1
m2_vram_cur:      resq 1
m2_vram_limit:    resq 1
hud_temp_c:       resd 1
hud_pstate_num:   resd 1
hud_wait_busy:    resq 1
hud_wait_tot:     resq 1
amd_gpuvm_desc:   resq 6
amd_gpuvm_fail_va: resq 1
amd_m2_result:      resq 1
amd_m2_img_va:      resq 1
amd_m2_karg_va:     resq 1
amd_m2_kernel_obj_va: resq 1
amd_m2_res_va:      resq 1
amd_m2_comp_va:     resq 1
; PSP driver state (the names amd_psp.asm / amd_bringup.asm reference)
amd_psp_fence_seq:    resd 1
amd_psp_low_base:     resq 1
amd_psp_ring_ptr:     resq 1
amd_psp_cmd_ptr:      resq 1
amd_psp_fence_ptr:    resq 1
amd_psp_fw_type_tmp:  resd 1
amd_psp_req_ptr:      resq 1
amd_psp_req_len:      resq 1
amd_psp_req_type:     resd 1
amd_psp_req_mode:     resd 1
amd_psp_tmr_ptr:      resq 1
amd_psp_fwcopy_ptr:   resq 1
amd_psp_fwcopy_gpuva: resq 1
