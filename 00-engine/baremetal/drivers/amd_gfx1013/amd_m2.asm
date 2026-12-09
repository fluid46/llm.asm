; ============================================================================
; drivers/amd_gfx1013/amd_m2.asm - M2 gate: dispatch one AQL kernel, read it back
;
; The gate this file exists for: run a kernel on the BC-250 from our own code
; with no OS, and prove it ran by reading its output back over the CPU bus.
;
; Opt-in only. It runs when a file named \LLMM2 exists in the ESP root, so a
; bring-up cycle that does not want this path behaves exactly as before.
;
; What it does, in the order amdgpu's compute path does it:
;   1. put the packed kernel image in GPU-visible memory (KERNELS.BIN)
;   2. allocate the kernarg segment and the result/completion buffers
;   3. map all four in the GPUVM page table (SYSTEM aperture - system RAM!)
;   4. program SH_MEM_CONFIG / SH_MEM_BASES for the dispatch VMID
;   5. build the AQL packet with kernel_object = img_va + <kernel>.desc_off
;   6. submit, wait for the completion signal, read the result back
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
; SYSTEM (and SNOOPED) bits. Defined in amd_gpuvm.asm for the rest of the driver.
%define AMD_GUVM_APERTURE_SYSTEM 1
%endif

%define AMD_M2_MAGIC_LO     0x35324342        ; "BC25"
%define AMD_M2_MAGIC_HI     0x324d4030        ; "0@M2"
%define AMD_M2_KERNEL_NAME  `k_smoke`

; stage 13 failure codes, reported through amd_boot_failval
%define M2_FAIL_IMG_ALLOC   0x01
%define M2_FAIL_KARG_ALLOC  0x02
%define M2_FAIL_RES_ALLOC   0x03
%define M2_FAIL_COMP_ALLOC  0x04
%define M2_FAIL_MAP_IMG    0x05
%define M2_FAIL_MAP_KARG    0x06
%define M2_FAIL_MAP_RES     0x07
%define M2_FAIL_MAP_COMP    0x08
%define M2_FAIL_LOOKUP      0x09
%define M2_FAIL_DISPATCH    0x0A
%define M2_FAIL_TIMEOUT     0x0B
%define M2_FAIL_MAGIC       0x0C

amd_m2_name: db "k_smoke", 0

; ----------------------------------------------------------------------------
; amd_kern_find(rdi = GFXK image, rsi = NUL-terminated ASCII name, rdx = out[3])
;   -> eax = 1 found / 0 not found
; Same header pack.py writes (see kernels/gfx1013/pack.py):
;   0x00 'GFXK' | 0x04 version | 0x08 count | 0x0c total
;   0x10 entry[count]: name_off, desc_off, code_off, code_size
; Searching by name rather than index so repacking cannot silently
; dispatch the wrong kernel.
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
    ; entry = image + 0x10 + i*16
    mov eax, ebx
    shl eax, 4
    lea r8, [r12 + rax + 0x10]
    ; candidate name = image + name_off
    mov eax, [r8]
    lea r9, [r12 + rax]
    ; compare ASCII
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
; amd_m2_smoke(rdi = amd_gpuvm_desc, rsi = kernels image cpu ptr, rdx = len)
;   -> eax = 1 gate met / 0 failed
; Leaves the 64-bit value read back from GPU memory in [amd_m2_result].
; ----------------------------------------------------------------------------
api amd_m2_smoke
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
    mov qword [amd_m2_result], 0

    ; --- 1: kernel image into GPU-visible memory (identity: VA == PA) ---
    mov rdi, r14
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_img
    mov r15, rax                      ; image VA
    mov rbx, rax
    ; copy the image
    mov rdi, rbx
    mov rsi, r13
    mov rcx, r14
    cld
    rep movsb

    ; --- 2: kernarg (8 bytes, page granule) + result + completion ---
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail_karg
    mov rbp, rax                      ; kernarg VA/PA
    mov qword [rbp], 0                ; filled in after the result VA is known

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

    ; --- 3: map image, kernarg, result, completion (system aperture) ---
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

    ; --- 4: shader memory model for the dispatch VMID ---
    xor edi, edi
    call amd_sh_mem_init

    ; --- 5: find the kernel descriptor in the image ---
    mov rdi, r13
    lea rsi, [amd_m2_name]
    lea rdx, [rsp]
    call amd_kern_find
    test eax, eax
    jz .fail_lookup
    ; kernarg[0] = result VA (identity, so the same value is its GPU VA)
    mov rax, [amd_m2_res_va]
    mov qword [rbp], rax

    ; --- 6: build + submit the AQL packet ---
    mov rax, r15
    mov ecx, [rsp]                    ; desc_off
    add rax, rcx                      ; kernel_object = img_va + desc_off
    mov rdi, rax
    mov rsi, rbp                      ; kernarg address
    mov rdx, [amd_m2_comp_va]         ; completion signal address
    mov ecx, 1                        ; grid_x
    mov r8d, 1                        ; wg_x
    call amd_kernel_dispatch
    test eax, eax
    jz .fail_dispatch

    ; --- 7: wait for the completion signal, then read the result ---
    mov rdi, [amd_m2_comp_va]
    mov esi, 1
    mov edx, 4000000                  ; bounded: ~4M polls, then give up
    call amd_m2_wait
    test eax, eax
    jz .fail_timeout

    mov rax, [amd_m2_res_va]
    mov rbx, [rax]
    mov [amd_m2_result], rbx
    ; compare against the magic the kernel was told to write
    mov rcx, AMD_M2_MAGIC_LO
    cmp ebx, ecx
    jne .fail_magic
    mov rcx, AMD_M2_MAGIC_HI
    shr rbx, 32
    cmp ebx, ecx
    jne .fail_magic

    ; gate met: publish the value and the completion signal
    push rdi
    mov rsi, [amd_m2_result]
    mov edi, 0x8F9
    call amd_boot_marker_val
    pop rdi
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
    jmp .fail
.fail_dispatch: mov edi, M2_FAIL_DISPATCH
    jmp .fail
.fail_timeout:  mov edi, M2_FAIL_TIMEOUT
    jmp .fail
.fail_magic:    mov edi, M2_FAIL_MAGIC
.fail:
    ; \LLMFAIL.DAT gets the failure code; the marker gets the value we read
    ; back from GPU memory (0 if the kernel never wrote it).
    push rdi
    mov rsi, [amd_m2_result]
    call amd_boot_failval
    mov rsi, [amd_m2_result]
    mov edi, 0x8F9
    call amd_boot_marker_val
    pop rdi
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

; amd_m2_wait(rdi = completion cpu ptr, rsi = target, rdx = iterations)
;   -> eax = 1 signalled / 0 timeout. Driven here rather than by
;   driver_wait_u64, which has no timeout and also samples the HUD.
amd_m2_wait:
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
