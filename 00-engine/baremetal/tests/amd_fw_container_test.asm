; ============================================================================
; baremetal/tests/amd_fw_container_test.asm - host test for AMD_FW.BIN
;
;   ./build/amd_fw_container_test /tmp/AMD_FW.BIN
;   exit 0 = all 7 entries present and each blob header parses
; ============================================================================
bits 64
default rel
section .text
global _start
%define AT_FDCWD -100

_start:
    mov rbp, rsp
    cmp qword [rbp], 2
    jl .usage
    mov rdi, [rbp+16]
    mov eax, 257
    mov edi, AT_FDCWD
    mov rsi, [rbp+16]
    xor edx, edx
    xor r10d, r10d
    syscall
    test rax, rax
    js .bad
    mov ebx, eax
    xor eax, eax
    mov edi, ebx
    lea rsi, [container]
    mov edx, 0x200000
    syscall
    mov r12, rax                      ; bytes
    mov eax, 3
    mov edi, ebx
    syscall
    cmp r12, 64
    jb .bad

    xor r13d, r13d                    ; id 0..6
.loop:
    lea rdi, [container]
    mov esi, r13d
    call amd_fw_container
    test rax, rax
    jz .bad
    mov r14, rdx                      ; blob size from the container
    ; parse the blob header (parser requires the exact length)
    mov rdi, rax
    lea rsi, [fw_out]
    mov rdx, r14
    call amd_fw_parse
    test eax, eax
    jz .bad
    ; print id and ucode_version
    lea rdi, [msg_id]
    call print
    mov esi, r13d
    call print_hex2
    lea rdi, [msg_ver]
    call print
    mov esi, [fw_out+16]
    call print_hex8
    call nl
    inc r13d
    cmp r13d, 7
    jb .loop
    xor edi, edi
    mov eax, 60
    syscall
.usage:
    mov edi, 2
    mov eax, 60
    syscall
.bad:
    lea rdi, [msg_bad]
    call print
    mov edi, 1
    mov eax, 60
    syscall

print:
    push rdi
    xor edx, edx
.sl:
    cmp byte [rdi+rdx], 0
    je .go
    inc rdx
    jmp .sl
.go:
    pop rsi
    mov eax, 1
    mov edi, 1
    syscall
    ret
nl:
    lea rdi, [msg_nl]
    jmp print
print_hex2:
    lea rdi, [h2]
    mov eax, esi
    and eax, 0xf
    mov ecx, eax
    add cl, '0'
    cmp cl, '9'
    jbe .s1
    add cl, 7
.s1:
    mov [rdi+1], cl
    mov eax, esi
    shr eax, 4
    and eax, 0xf
    mov ecx, eax
    add cl, '0'
    cmp cl, '9'
    jbe .s2
    add cl, 7
.s2:
    mov [rdi+0], cl
    jmp print
print_hex8:
    lea rdi, [h8]
    xor ecx, ecx
.l:
    mov eax, esi
    shr eax, 28
    and eax, 0xf
    add al, '0'
    cmp al, '9'
    jbe .st
    add al, 7
.st:
    mov [rdi+rcx], al
    shl esi, 4
    inc ecx
    cmp ecx, 8
    jb .l
    jmp print

section .data
msg_id:   db "id=%", 0
msg_ver:  db " ucode_version=0x", 0
msg_bad:  db "FAIL: container/blob invalid", 10, 0
msg_nl:   db 10, 0
h2:       db "00", 0
h8:       db "00000000", 0

section .bss
alignb 4096
container: resb 0x200000
fw_out:    resb 48

section .text
%include "drivers/amd_gfx1013/amd_regs.inc"
%include "drivers/amd_gfx1013/amd_fw.asm"
