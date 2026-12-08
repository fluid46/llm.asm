; ============================================================================
; drivers/amd_gfx1013/amd_lowmem.asm - low physical allocation for PSP buffers
;
; The PSP reaches system memory only through the GART aperture the firmware set
; up (512 MiB, 0x0 - 0x1FFFFFFF on this board). Handing it a buffer at 6.4 GiB
; does not fail loudly: the ring is accepted, never read, and the fence is never
; written. Measured - see the tag-4 dump in bc250/RESEARCH.md.
;
; amd_alloc_low therefore requests memory with EFI_ALLOCATE_MAX_ADDRESS, which is
; exactly "at or below this address", instead of scanning the memory map for
; EfiConventionalMemory (that scan finds nothing: the low window is all
; boot-services data, loader data and reservations).
;
; Must be called while boot services are still up: amd_early_init runs before
; ExitBootServices, and the pages it returns show up as EfiLoaderData in the
; memory map that build_tables later maps.
; ============================================================================

%define AMD_PSP_APERTURE_LIMIT  0x1FFFFFFF   ; highest address inside 512 MiB GART

; ----------------------------------------------------------------------------
; amd_alloc_low(rdi = bytes wanted, rsi = qword* physical address out)
;   -> eax = 1 ok / 0 failed
; ----------------------------------------------------------------------------
api amd_alloc_low
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                     ; bytes wanted
    mov r13, rsi                     ; out pointer

    add r12, 0xfff                   ; round up to whole pages
    jc .fail
    and r12, -0x1000

    mov qword [amd_low_addr], AMD_PSP_APERTURE_LIMIT
    mov edi, 1                       ; AllocateMaxAddress
    mov esi, 2                       ; EfiLoaderData
    mov rdx, r12
    shr rdx, 12                      ; page count
    lea rcx, [amd_low_addr]          ; in: highest address, out: granted address
    boot_call 40
    test rax, rax
    js .fail
    mov rax, [amd_low_addr]
    test rax, rax
    jz .fail
    cmp rax, AMD_PSP_APERTURE_LIMIT
    ja .fail                         ; firmware ignored the bound: do not use it
    mov [r13], rax
    mov eax, 1
    jmp .out
; NOTE: callers must never declare a larger region to the PSP than they
; allocated here - the PSP writes what it is told it owns.
.fail:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_alloc_low_aligned(rdi = bytes, rsi = alignment, rdx = out)
;   -> eax = 1 ok / 0 failed
; Same as amd_alloc_low, but the returned base is rounded up to `alignment`
; (a power of two) and the request is bounded so the aligned region still ends
; below the aperture. amdgpu allocates the PSP TMR with PSP_TMR_ALIGNMENT
; (1 MiB) - the PSP prefers a naturally aligned TMR - and the old page-aligned
; buffer is a plausible cause of the LOAD_IP_FW bus wedge (a misaligned TMR is
; what the PSP would write megabytes into at the wrong base).
; ----------------------------------------------------------------------------
api amd_alloc_low_aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                     ; bytes
    mov r13, rsi                     ; alignment
    mov r14, rdx                     ; out

    add r12, 0xfff                   ; round bytes up to whole pages
    jc .fail
    and r12, -0x1000

    mov rbx, r12                     ; request bytes + alignment so the
    add rbx, r13                     ; round-up stays inside the allocation
    jc .fail

    mov rax, AMD_PSP_APERTURE_LIMIT  ; keep the aligned end below the aperture
    sub rax, r13
    mov [amd_low_addr], rax
    mov edi, 1                       ; AllocateMaxAddress
    mov esi, 2                       ; EfiLoaderData
    mov rdx, rbx
    shr rdx, 12                      ; page count
    lea rcx, [amd_low_addr]
    boot_call 40
    test rax, rax
    js .fail
    mov rax, [amd_low_addr]
    test rax, rax
    jz .fail

    lea rcx, [r13-1]                 ; round up to alignment
    add rax, rcx
    jc .fail
    not rcx
    and rax, rcx
    mov rdx, rax
    add rdx, r12                     ; aligned end
    jc .fail
    mov rcx, AMD_PSP_APERTURE_LIMIT
    inc rcx
    cmp rdx, rcx
    ja .fail                         ; firmware ignored the bound: do not use it
    mov [r14], rax
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
