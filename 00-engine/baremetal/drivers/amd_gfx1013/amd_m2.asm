; ============================================================================
; drivers/amd_gfx1013/amd_m2.asm - M2 gate: dispatch one AQL kernel, read it back
;
; The gate this file exists for: run a kernel on the BC-250 from our own code
; with no OS, and prove it ran by reading its output back over the CPU bus.
;
; Opt-in only. It runs when a file named \LLMM2 exists in the ESP root, so a
; bring-up cycle that does not want this path behaves exactly as before.
;
; Split in two so the risky half is testable without a GPU:
;
;   amd_m2_prepare()  allocates the buffers and builds the GPUVM mappings, then
;                     fills the kernarg and resolves the kernel descriptor. All
;                     of that is ordinary memory work, so the host tests run it
;                     and then walk every mapped VA to prove the translation is
;                     identity. This is the phase that failed on hardware at
;                     stage 0x14, which is why it is separated out.
;   amd_m2_run()      dispatches, waits for the completion signal, reads the
;                     result back and reports the verdict.
;
; The kernel used is `k_smoke`, the smallest possible program: it takes one
; u64 out_va and writes a 64-bit magic to it. That exercises the queue, the
; descriptor, the kernarg path, the GPUVM mapping and the completion signal,
; without depending on any of the inference kernels being correct yet.
;
; Evidence: marker 0x8f9 carries the value read back from GPU memory in its
; payload, and \LLMFAIL.DAT (amd_boot_failval) carries a failure code.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%ifndef AMD_GUVM_APERTURE_SYSTEM
; PTE aperture selector: our buffers are system RAM, so the PTE carries the
; SYSTEM (and SNOOPED) bits.
%define AMD_GUVM_APERTURE_SYSTEM 1
%endif

%define AMD_M2_MAGIC_LO     0x35324342        ; "BC25"
%define AMD_M2_MAGIC_HI     0x324d4030        ; "0@M2"

; failure codes, reported through amd_boot_failval(edi = code, rsi = value)
%define M2_FAIL_IMG_ALLOC   0x01
%define M2_FAIL_KARG_ALLOC  0x02
%define M2_FAIL_RES_ALLOC   0x03
%define M2_FAIL_COMP_ALLOC  0x04
%define M2_FAIL_MAP_IMG     0x05
%define M2_FAIL_MAP_KARG    0x06
%define M2_FAIL_MAP_RES     0x07
%define M2_FAIL_MAP_COMP    0x08
%define M2_FAIL_LOOKUP      0x09
%define M2_FAIL_NOT_PREPD   0x0A
%define M2_FAIL_DISPATCH    0x0B
%define M2_FAIL_TIMEOUT     0x0C
%define M2_FAIL_MAGIC       0x0D

amd_m2_name: db "k_smoke", 0

; ----------------------------------------------------------------------------
; amd_kern_find(rdi = GFXK image, rsi = NUL-terminated ASCII name, rdx = out[3])
;   -> eax = 1 found / 0 not found
; Header written by kernels/gfx1013/pack.py:
;   0x00 'GFXK' | 0x04 version | 0x08 count | 0x0c total
;   0x10 entry[count]: name_off, desc_off, code_off, code_size
; Look up by name rather than index so a repack cannot silently dispatch the
; wrong kernel.
; ----------------------------------------------------------------------------
api amd_kern_find
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                      ; image
    mov r13, rsi                      ; wanted name
    mov r14, rdx                      ; out
    cmp dword [r12], 0x4b584647       ; 'GFXK'
    jne .bad
    cmp dword [r12+4], 1
    jne .bad
    mov r15d, [r12+8]                 ; count
    xor ebx, ebx
.entry:
    cmp ebx, r15d
    jae .bad
    mov eax, ebx
    shl eax, 4
    lea r8, [r12 + rax + 0x10]
    mov eax, [r8]
    lea r9, [r12 + rax]               ; candidate name
    mov r10, r13
.cmp:
    mov al, [r9]
    mov dl, [r10]
    cmp al, dl
    jne .next
    test al, al
    jz .found
    inc r9
    inc r10
    jmp .cmp
.next:
    inc ebx
    jmp .entry
.found:
    mov eax, [r8+4]
    mov [r14], eax                    ; desc_off (relative to the image)
    mov eax, [r8+8]
    mov [r14+4], eax                  ; code_off
    mov eax, [r8+12]
    mov [r14+8], eax                  ; code_size
    mov eax, 1
    jmp .out
.bad:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_m2_prepare(rdi = amd_gpuvm_desc, rsi = kernels image cpu ptr, rdx = len)
;   -> eax = 1 ready / 0 failed
; Allocates image + kernarg + result + completion, maps them, programs the
; shader memory model, fills the kernarg and resolves the kernel descriptor.
; On success amd_m2_run() can dispatch.
; ----------------------------------------------------------------------------
api amd_m2_prepare
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi                      ; gpuvm desc
    mov r13, rsi                      ; image cpu ptr
    mov r14, rdx                      ; image length
    mov qword [amd_m2_kernel_obj_va], 0
    mov qword [amd_m2_result], 0

    ; --- kernel image into GPU-visible memory (identity: VA == PA) ---
    mov rdi, r14
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_img
    mov r15, rax
    mov [amd_m2_img_va], rax
    mov rdi, rax
    mov rsi, r13
    mov rcx, r14
    cld
    rep movsb

    ; --- kernarg (one u64), result, completion ---
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_karg
    mov rbp, rax
    mov [amd_m2_karg_va], rax
    mov qword [rax], 0

    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_res
    mov [amd_m2_res_va], rax
    mov qword [rax], 0                ; poisoned: the GPU must overwrite this
    mov qword [rax+8], 0

    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_comp
    mov [amd_m2_comp_va], rax
    mov qword [rax], 0                ; completion signal starts at 0

    ; --- map all four (system aperture: these are system pages) ---
    mov rdi, r12
    mov rsi, r15
    mov rdx, r15
    mov rcx, r14
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map_img

    mov rdi, r12
    mov rsi, rbp
    mov rdx, rbp
    mov ecx, 4096
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map_karg

    mov rdi, r12
    mov rsi, [amd_m2_res_va]
    mov rdx, rsi
    mov ecx, 4096
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map_res

    mov rdi, r12
    mov rsi, [amd_m2_comp_va]
    mov rdx, rsi
    mov ecx, 4096
    mov r8d, AMD_GUVM_APERTURE_SYSTEM
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail_map_comp

    ; --- shader memory model for the dispatch VMID ---
    xor edi, edi
    call amd_sh_mem_init

    ; --- resolve the kernel descriptor and fill the kernarg ---
    mov rdi, r13
    lea rsi, [amd_m2_name]
    lea rdx, [rsp]
    call amd_kern_find
    test eax, eax
    jz .fail_lookup
    mov eax, [rsp]                    ; desc_off
    add rax, r15                      ; kernel_object = img_va + desc_off
    mov [amd_m2_kernel_obj_va], rax
    mov rax, [amd_m2_res_va]
    mov qword [rbp], rax              ; kernarg[0] = result VA
    mov eax, 1
    jmp .out

.fail_img:      mov edi, M2_FAIL_IMG_ALLOC
    jmp .fail
.fail_karg:     mov edi, M2_FAIL_KARG_ALLOC
    jmp .fail
.fail_res:      mov edi, M2_FAIL_RES_ALLOC
    jmp .fail
.fail_comp:     mov edi, M2_FAIL_COMP_ALLOC
    jmp .fail
.fail_map_img:  mov edi, M2_FAIL_MAP_IMG
    jmp .fail
.fail_map_karg: mov edi, M2_FAIL_MAP_KARG
    jmp .fail
.fail_map_res:  mov edi, M2_FAIL_MAP_RES
    jmp .fail
.fail_map_comp: mov edi, M2_FAIL_MAP_COMP
    jmp .fail
.fail_lookup:   mov edi, M2_FAIL_LOOKUP
.fail:
    mov rsi, [amd_gpuvm_fail_va]      ; the VA that could not be mapped, if any
    call amd_boot_failval
    xor eax, eax
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_m2_run() -> eax = 1 gate met / 0 failed
; Dispatches the prepared kernel, waits for completion and checks the value the
; GPU wrote. Leaves it in [amd_m2_result] either way.
; ----------------------------------------------------------------------------
api amd_m2_run
    push rbx
    mov rbx, [amd_m2_kernel_obj_va]
    test rbx, rbx
    jz .fail_notprep

    mov rdi, rbx                      ; kernel_object
    mov rsi, [amd_m2_karg_va]         ; kernarg address
    mov rdx, [amd_m2_comp_va]         ; completion signal address
    mov ecx, 1                        ; grid_x
    mov r8d, 1                        ; wg_x
    call amd_kernel_dispatch
    test eax, eax
    jz .fail_dispatch

    mov rdi, [amd_m2_comp_va]
    mov esi, 1
    mov edx, 4000000                  ; bounded, ~4M polls
    call amd_m2_wait
    test eax, eax
    jz .fail_timeout

    mov rax, [amd_m2_res_va]
    mov rbx, [rax]
    mov [amd_m2_result], rbx
    mov rcx, AMD_M2_MAGIC_LO
    cmp ebx, ecx
    jne .fail_magic
    mov rcx, AMD_M2_MAGIC_HI
    shr rbx, 32
    cmp ebx, ecx
    jne .fail_magic

    ; gate met
    mov rsi, [amd_m2_result]
    mov edi, 0x8F9
    call amd_boot_marker_val
    mov eax, 1
    jmp .out

.fail_notprep:  mov edi, M2_FAIL_NOT_PREPD
    jmp .fail
.fail_dispatch: mov edi, M2_FAIL_DISPATCH
    jmp .fail
.fail_timeout:
    mov edi, M2_FAIL_TIMEOUT
    jmp .fail_dump
.fail_magic:
    mov edi, M2_FAIL_MAGIC
.fail_dump:
    ; Record the verdict FIRST: the HQD dump below reads a per-queue register
    ; file that does not answer when the MEC has no microcode, and a hang there
    ; would otherwise erase the only evidence.
    push rdi
    mov rsi, [amd_m2_result]
    call amd_boot_failval
    mov rsi, [amd_m2_result]
    mov edi, 0x8F9
    call amd_boot_marker_val
    ; The CP writes the read pointer into OUR memory at rptr_report, so that page
    ; is the only CP-authored evidence obtainable without another engine. If it is
    ; 0 too, the CP never touched the ring; if it moved while CP_HQD_PQ_RPTR reads
    ; 0, the queue is working and the register read is what lies.
    ; amd_aql_wptr_poll holds rptr_report + 4 (the poller's wptr word).
    mov rax, [amd_aql_wptr_poll]
    test rax, rax
    jz .no_rptr
    mov eax, [rax-4]
    mov [amd_dbg_words+16], eax      ; rptr word written by the CP, not by us
    mov esi, eax
    mov edi, 0x8FB
    call amd_boot_marker_val
.no_rptr:
    pop rdi
    ; Marker before the dump: reading CP_HQD_* with ME1 selected hangs the bus
    ; when the MEC has no microcode, so if the board wedges here the last marker
    ; is 0x8fa and we know the prior failval is the real verdict.
    mov edi, 0x8FA
    call amd_boot_marker
    ; The per-queue HQD dump is what wedges this board. Measured twice: cycle 3 on
    ; 2026-12-09 and cycle 3 again on 2026-12-10 both reached marker 0x8fa (this dump)
    ; and then hung the bus hard enough to need a power cycle, losing the cycle's whole
    ; result. Everything it was meant to show is already captured safely: the pre-copy
    ; facts (0xF0004 rptr word, 0xF0005 CP error), and LLMR6.DAT taken right after the
    ; load. So it is now opt-in via \LLMDUMP for someone investigating with a power
    ; switch to hand.
    ; Globals-only dump: reads the static table (no queue selection), which is what
    ; wedges, plus the synthetic facts captured before the block copy. This is the data
    ; every cycle needs, and it is safe.
    mov edi, 6
    call amd_reg_dump
    ; The per-queue HQD dump reads CP_HQD_* with ME1 selected and hangs the bus
    ; (measured twice). Opt-in only.
    cmp dword [amd_dump_hqd_on], 0
    je .skip_hqd_dump
    call amd_m2_dump_hqd
.skip_hqd_dump:
    xor eax, eax
    jmp .out
.fail:
    push rdi
    mov rsi, [amd_m2_result]
    call amd_boot_failval
    mov rsi, [amd_m2_result]
    mov edi, 0x8F9
    call amd_boot_marker_val
    pop rdi
    xor eax, eax
.out:
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_m2_smoke(rdi = desc, rsi = image, rdx = len) -> eax = 1 gate met
; Convenience: prepare then run. The board path calls these separately so a
; failure names its phase.
; ----------------------------------------------------------------------------
api amd_m2_smoke
    push rdi
    push rsi
    push rdx
    call amd_m2_prepare
    test eax, eax
    jz .out
    call amd_m2_run
.out:
    pop rdx
    pop rsi
    pop rdi
    ret

; ----------------------------------------------------------------------------
; amd_m2_dump_hqd() - dump the queue registers for the queue we programmed.
; CP_HQD_* is a per-queue register file selected by GRBM_GFX_CNTL, so dumping
; after amd_hqd_deselect() reads ME0/pipe0/queue0 instead - which is exactly the
; mistake that made the first M2 timeout look like "the writes were dropped".
; ----------------------------------------------------------------------------
amd_m2_dump_hqd:
    push rdi
    push rsi
    push rdx
    push rcx
    ; Dump the slot the queue was actually loaded on (default MEC1/pipe0/queue0/
    ; vmid0; \LLMSLOT selects MEC1/pipe0/queue1/vmid0). Dumping with the wrong
    ; selection read ME0/pipe0/queue0 - the mistake that made the first M2
    ; timeout look like "the writes were dropped".
    mov edi, [amd_hqd_sel_meid]
    mov esi, [amd_hqd_sel_pipe]
    mov edx, [amd_hqd_sel_queue]
    mov ecx, [amd_hqd_sel_vmid]
    call amd_hqd_select
    mov edi, 6
    call amd_reg_dump
    call amd_hqd_deselect
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    ret

; ----------------------------------------------------------------------------
; amd_m2_wait(rdi = completion cpu ptr, rsi = target, rdx = iterations)
;   -> eax = 1 signalled / 0 timeout
; Own loop rather than driver_wait_u64, which has no timeout and samples the HUD.
; ----------------------------------------------------------------------------
api amd_m2_wait
    xor eax, eax
.loop:
    test rdx, rdx
    jz .out
    mov rcx, [rdi]
    cmp rcx, rsi
    jae .ok
    pause
    dec rdx
    jmp .loop
.ok:
    mov eax, 1
.out:
    ret
