; ============================================================================
; drivers/amd_gfx1013/amd_gpuvm.asm - gfx10 GPUVM page-table builder
;
; AMD GPUVM for gfx10 (Cyan Skillfish) is a 4-level, 9-bit-per-level radix tree
; with 8-byte entries. VA shifts: 39 / 30 / 21 / 12. This builder emits 4 KiB
; leaf pages only (the block-vs-PDE encoding at the 2 MiB level is deliberately
; not used yet - see TODO.md). Page 0 of the arena is the root (PDB0).
;
; PTE/PDE bits (upstream amdgpu_vm.h, verified):
;   [0] V valid | [1] S system(RAM) | [2] SNOOPED(coherent) | [3] TMZ
;   [4] EXECUTABLE | [5] READABLE | [6] WRITEABLE
;   [11:7] FRAG(fragment) | [51] PRT | [54] PDE_PTE | [58] NOALLOC
;   [50:48] MTYPE on gfx10 (CC=2, NC=0, WC=1, UC=3)
;
; MTYPE POSITION MATTERS: amdgpu_vm.h has two encodings. AMDGPU_PTE_MTYPE_VG10
; puts it at bit 57 (gfx9 and the legacy AMDGPU_PTE_DEFAULT_ATC macro), while
; AMDGPU_PTE_MTYPE_NV10 puts it at bit 48 and is what gmc_v10_0 uses for this
; asic. Using the VG10 position here left MTYPE at NC and, because 2 << 57 sets
; bit 58, accidentally tagged every mapping AMDGPU_PTE_NOALLOC.
;   PFN = address bits [47:12].
;
; Descriptor (qwords):
;   +0  CPU base of arena (root table lives here)
;   +8  GPU base of arena (PA, page aligned)
;   +16 page capacity
;   +24 pages allocated
;   +32 aperture: 0 = VRAM, 1 = system/GTT
;   +40 reserved
;
; Exports:
;   amd_gpuvm_init(rdi = desc)                    -> eax = 1 ok / 0 bad
;   amd_gpuvm_map(rdi = desc, rsi = va, rdx = pa,
;                 ecx = leaf_shift (12 only), r8d = aperture) -> eax = 1 / 0
;   amd_gpuvm_walk(rdi = desc, rsi = va, rdx = out[3])        -> eax = 1 / 0
;                   out = {pa, aperture, leaf_bytes}
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%define AMD_PTE_VALID        (1 << 0)
%define AMD_PTE_SYSTEM       (1 << 1)
%define AMD_PTE_SNOOPED      (1 << 2)
%define AMD_PTE_EXECUTABLE   (1 << 4)
%define AMD_PTE_READABLE     (1 << 5)
%define AMD_PTE_WRITEABLE    (1 << 6)
%define AMD_MTYPE_CC         2
%define AMD_PTE_MTYPE_CC     (AMD_MTYPE_CC << 48)   ; gfx10 NV10 encoding

; The PFN field is PTE bits 12..47, so the mask is 0x0000fffffffff000
; (== 0xfffffffff000; the leading zeros are not significant). It has to go
; through a register because it does not fit a sign-extended imm32, and
; `and r64, imm32` would sign-extend - so `and rdx, 0xfffffffff000` is not
; expressible and NASM rejects it. The decimal form is used because it reads
; unambiguously at 48 bits.
%define AMD_PTE_PFN_MASK_DEC 281474976706560
;
; (An earlier version of this comment claimed NASM truncated the hex literal.
; It does not: `mov rdx, 0x0000fffffffff000` and the decimal form assemble to
; the same 8 immediate bytes, verified by disassembling both.)
%macro AMD_PFN_AND 2
    mov %2, AMD_PTE_PFN_MASK_DEC
    and %1, %2
%endmacro

%define AMD_PG_SHIFT0        39
%define AMD_PG_SHIFT1        30
%define AMD_PG_SHIFT2        21
%define AMD_PG_SHIFT3        12

; rdi = descriptor -> eax = 1 ok, 0 bad
api amd_gpuvm_init
    push rbx
    mov rbx, rdi
    mov r8, [rbx+16]                      ; page capacity
    test r8, r8
    jz .bad
    mov rdx, [rbx+8]                      ; GPU base PA
    test edx, 4095
    jnz .bad
    mov rax, r8
    shr rax, 36                           ; capacity must fit in the 40-bit PA space
    jnz .bad
    mov rdi, [rbx]
    test rdi, rdi
    jz .bad
    xor eax, eax
    mov ecx, 512
    rep stosq
    mov qword [rbx+24], 1                 ; page 0 = root
    mov eax, 1
    pop rbx
    ret
.bad:
    xor eax, eax
    pop rbx
    ret

; rdi = desc, rsi = va, rdx = pa, ecx = leaf_shift, r8d = aperture
api amd_gpuvm_map
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                          ; desc
    mov r12, rsi                          ; va
    mov r13, rdx                          ; pa
    mov r14d, ecx                         ; leaf shift
    mov r15d, r8d                         ; aperture

    mov rax, r12
    shr rax, 48
    jnz .bad                              ; 48-bit VA only supported
    cmp r14d, 12
    jne .bad
    cmp r15d, 1
    ja .bad

    ; natural alignment for a 4 KiB leaf
    mov r10, r12
    or r10, r13
    test r10, 0xfff
    jnz .bad

    ; leaf value
    mov r10, r13
    AMD_PFN_AND r10, rdx
    mov rax, AMD_PTE_VALID | AMD_PTE_EXECUTABLE | AMD_PTE_READABLE | \
              AMD_PTE_WRITEABLE | AMD_PTE_MTYPE_CC
    test r15d, r15d
    jz .vram
    or rax, AMD_PTE_SYSTEM | AMD_PTE_SNOOPED
.vram:
    or r10, rax                           ; final leaf entry

    mov r11, [rbx]                        ; current table CPU ptr
    mov ecx, AMD_PG_SHIFT0
.level:
    mov rax, r12
    shr rax, cl
    and eax, 511
    lea rbp, [r11+rax*8]
    cmp ecx, AMD_PG_SHIFT3
    je .leaf
    ; interior: ensure the child table exists
    mov rax, [rbp]
    test al, 1
    jnz .child
    mov rdx, [rbx+24]                     ; candidate page index
    cmp rdx, [rbx+16]
    jae .bad
    inc qword [rbx+24]
    ; publish the child pointer in the PDE (keep page index in rdx)
    mov rax, rdx
    shl rax, 12
    add rax, [rbx+8]                      ; child GPU PA
    AMD_PFN_AND rax, r9
    or rax, AMD_PTE_VALID
    mov [rbp], rax
    ; zero the new child table; CPU pointer from the page index
    mov r11, rdx
    shl r11, 12
    add r11, [rbx]
    push rdi
    push rcx
    push r11
    mov rdi, r11
    xor eax, eax
    mov ecx, 512
    rep stosq
    pop r11
    pop rcx
    pop rdi
    jmp .descend
.child:
    AMD_PFN_AND rax, r9
    sub rax, [rbx+8]
    add rax, [rbx]                        ; child CPU ptr
    mov r11, rax
.descend:
    sub ecx, 9
    jmp .level
.leaf:
    ; Idempotent mapping. Two firmware images in one container can share a 4 KiB
    ; page (our page-granular map covers ceil(len/4096) pages from the aligned
    ; VA), and the second call used to fail the whole bring-up on a leaf that was
    ; already correct. Accept an identical entry as a no-op; reject only a
    ; conflicting one, which is a real bug worth failing on.
    mov rax, [rbp]
    test rax, rax
    jz .store
    cmp rax, r10
    jne .bad
    mov eax, 1
    jmp .out
.store:
    mov [rbp], r10
    mov eax, 1
    jmp .out
.bad:
    mov [amd_gpuvm_fail_va], r12
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = desc, rsi = va, rdx = out[3]
api amd_gpuvm_walk
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, r12
    shr rax, 48
    jnz .bad
    mov r11, [rbx]
    mov ecx, AMD_PG_SHIFT0
.dir:
    mov rax, r12
    shr rax, cl
    and eax, 511
    mov rax, [r11+rax*8]
    test al, 1
    jz .bad
    cmp ecx, AMD_PG_SHIFT3
    je .leaf
    AMD_PFN_AND rax, rdx
    sub rax, [rbx+8]
    add rax, [rbx]
    mov r11, rax
    sub ecx, 9
    jmp .dir
.leaf:
    xor r9d, r9d
    test rax, AMD_PTE_SYSTEM
    jz .vram
    mov r9d, 1
.vram:
    mov [r13+8], r9d
    AMD_PFN_AND rax, rdx
    mov [r13], rax
    mov qword [r13+16], 4096
    mov eax, 1
    jmp .out
.bad:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_gpuvm_map_range(rdi = desc, rsi = va, rdx = pa, rcx = bytes,
;                     r8d = aperture) -> eax = 1 ok / 0 bad
; Maps [va, va+bytes) to [pa, pa+bytes) with 4 KiB leaves. va/pa must be page
; aligned; bytes is rounded up to 4 KiB.
; ----------------------------------------------------------------------------
api amd_gpuvm_map_range
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                      ; desc
    mov r12, rsi                      ; va
    mov r13, rdx                      ; pa
    mov r14, rcx                      ; bytes
    mov r15d, r8d                     ; aperture
    ; page-align down va/pa, round bytes up
    and r12, -4096
    and r13, -4096
    add r14, 4095
    jc .bad
    and r14, -4096
.loop:
    test r14, r14
    jz .ok
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, 12
    mov r8d, r15d
    call amd_gpuvm_map
    test eax, eax
    jz .bad
    add r12, 4096
    add r13, 4096
    sub r14, 4096
    jmp .loop
.ok:
    mov eax, 1
    jmp .out
.bad:
    mov [amd_gpuvm_fail_va], r12        ; record why/where the mapping failed
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
