; ============================================================================
; baremetal/tests/amd_fw_parse_test.asm - host test for amd_fw_parse against the
; real BC-250 firmware blobs.
;
;   build: nasm -f elf64 -I. -o build/amd_fw_parse_test.o tests/amd_fw_parse_test.asm
;          ld -static -nostdlib -o build/amd_fw_parse_test build/amd_fw_parse_test.o
;   run:   ./build/amd_fw_parse_test <firmware.bin>
;          exit 0 = header valid and self-consistent
;
; It reads the file, calls amd_fw_parse, and checks the invariants that the
; bare-metal loader relies on: size_bytes == file length, ucode_offset+size and
; the jump-table window lie inside the blob, and (for gfx v1_0) the extension is
; within bounds. It also prints the parsed fields for the record.
; ============================================================================

bits 64
default rel

section .text
global _start

%define AT_FDCWD   -100
%define O_RDONLY   0

_start:
    mov rbp, rsp
    mov rax, [rbp]                 ; argc
    cmp rax, 2
    jl .usage
    mov rdi, [rbp+16]              ; argv[1]
    call run_one
    mov edi, eax
    mov eax, 60
    syscall
    hlt
.usage:
    lea rdi, [msg_usage]
    call print
    mov edi, 2
    mov eax, 60
    syscall
    hlt

; rdi = path -> eax = 0 ok / 1 fail
run_one:
    push rbx
    push r12
    mov r12, rdi

    ; openat(AT_FDCWD, path, O_RDONLY, 0)
    mov eax, 257
    mov edi, AT_FDCWD
    mov rsi, r12
    xor edx, edx
    xor r10d, r10d
    syscall
    test rax, rax
    js .open_fail
    mov ebx, eax                   ; fd

    ; read(fd, buf, sizeof(buf))
    xor eax, eax
    mov edi, ebx
    lea rsi, [fw_buf]
    mov edx, 600000
    syscall
    test rax, rax
    js .read_fail
    mov r12, rax                   ; bytes read

    ; close(fd)
    mov eax, 3
    mov edi, ebx
    syscall

    ; amd_fw_parse(blob, out, len)
    lea rdi, [fw_buf]
    lea rsi, [fw_out]
    mov rdx, r12
    call amd_fw_parse
    test eax, eax
    jz .parse_fail

    ; size_bytes == bytes read (redundant with the parser, kept explicit)
    mov eax, [fw_out+0]
    cmp rax, r12
    jne .parse_fail

    ; print summary: ucode_version, ucode_size, ucode_offset, jt_offset, jt_size
    lea rdi, [msg_ver]
    call print
    mov esi, [fw_out+16]
    call print_hex
    lea rdi, [msg_usz]
    call print
    mov esi, [fw_out+20]
    call print_hex
    lea rdi, [msg_uoff]
    call print
    mov esi, [fw_out+24]
    call print_hex
    lea rdi, [msg_jto]
    call print
    mov esi, [fw_out+36]
    call print_hex
    lea rdi, [msg_jts]
    call print
    mov esi, [fw_out+40]
    call print_hex
    lea rdi, [msg_nl]
    call print

    xor eax, eax
    pop r12
    pop rbx
    ret

.open_fail:
    lea rdi, [msg_open]
    call print
    mov eax, 1
    pop r12
    pop rbx
    ret
.read_fail:
    lea rdi, [msg_read]
    call print
    mov eax, 1
    pop r12
    pop rbx
    ret
.parse_fail:
    lea rdi, [msg_bad]
    call print
    mov eax, 1
    pop r12
    pop rbx
    ret

; rdi = NUL-terminated string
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

; esi = 32-bit value -> "0x........"
print_hex:
    lea rdi, [hexbuf]
    mov byte [rdi], '0'
    mov byte [rdi+1], 'x'
    mov ecx, 8
.loop:
    mov eax, esi
    and eax, 0xf
    shr esi, 4
    cmp al, 10
    jb .digit
    add al, 'a' - 10
    jmp .store
.digit:
    add al, '0'
.store:
    mov [rdi+rcx+1], al
    dec ecx
    jnz .loop
    lea rdi, [hexbuf]
    call print
    ret

section .data
msg_usage: db "usage: amd_fw_parse_test <firmware.bin>", 10, 0
msg_open:  db "FAIL: open", 10, 0
msg_read:  db "FAIL: read", 10, 0
msg_bad:   db "FAIL: amd_fw_parse rejected header", 10, 0
msg_ver:   db " ucode_version=", 0
msg_usz:   db " ucode_size=", 0
msg_uoff:  db " ucode_offset=", 0
msg_jto:   db " jt_offset=", 0
msg_jts:   db " jt_size=", 0
msg_nl:    db 10, 0
hexbuf:    db 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0

section .bss
alignb 4096
fw_buf:  resb 600000
fw_out:  resb 48

section .text
%include "drivers/amd_gfx1013/amd_regs.inc"
%include "drivers/amd_gfx1013/amd_fw.asm"