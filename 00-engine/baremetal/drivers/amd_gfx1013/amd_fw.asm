; ============================================================================
; drivers/amd_gfx1013/amd_fw.asm - amdgpu firmware header (v1_0 / common) parser
;
; The BC-250 firmware blobs use the standard amdgpu container:
;   common_firmware_header (32 bytes):
;     +0x00 size_bytes            (== whole file length)
;     +0x04 header_size_bytes
;     +0x08 header_version_major  (u16)
;     +0x0a header_version_minor  (u16)
;     +0x0c ip_version_major      (u16)
;     +0x0e ip_version_minor      (u16)
;     +0x10 ucode_version
;     +0x14 ucode_size_bytes
;     +0x18 ucode_offset_bytes    (microcode starts here, 0x100 on this board)
;     +0x1c ucode_crc32
;   gfx_firmware_header_v1_0 extension (header_size_bytes == 44, ip 10.x):
;     +0x20 ucode_feature_version
;     +0x24 jt_offset             (dwords, relative to ucode start)
;     +0x28 jt_size               (dwords)
;
; Layout verified against the live BC-250 blobs:
;   pfp: ver 0x94 jt_off 0x10000 jt_size 128 | me: 0x63 / 0x10000 / 128
;   ce : ver 0x25 jt_off 0x10000 jt_size  96 | mec: 0x90 / 0x1052c / 224
;   rlc: v2.0 ver 0x0d (no jt)               | sdma: ip 5.0 ver 0x34
; (bc250/RESEARCH.md records the same values.)
;
; Exports:
;   amd_fw_parse(rdi = blob, rsi = out, rdx = blob_len) -> eax = 1 ok / 0 bad
;     out (dwords): 0 size_bytes, 4 header_size, 8 hdr_version, 12 ip_version,
;                   16 ucode_version, 20 ucode_size, 24 ucode_offset,
;                   28 ucode_crc, 32 ucode_feature_version, 36 jt_offset,
;                   40 jt_size
; ============================================================================

%define AMD_FW_SIZE            0
%define AMD_FW_HDR_SIZE        4
%define AMD_FW_HDR_VERSION     8
%define AMD_FW_IP_VERSION      12
%define AMD_FW_UCODE_VERSION   16
%define AMD_FW_UCODE_SIZE      20
%define AMD_FW_UCODE_OFFSET    24
%define AMD_FW_UCODE_CRC       28
%define AMD_FW_UCODE_FEATURE   32
%define AMD_FW_JT_OFFSET       36
%define AMD_FW_JT_SIZE         40
%define AMD_FW_OUT_SIZE        44

api amd_fw_parse
    push rbx
    push r12
    push r13
    mov rbx, rdi                          ; blob
    mov r12, rsi                          ; out
    mov r13, rdx                          ; blob_len

    ; zero the output
    push rdi
    mov rdi, r12
    xor eax, eax
    mov ecx, AMD_FW_OUT_SIZE / 4
    cld
    rep stosd
    pop rdi

    cmp r13, 32
    jb .bad

    mov eax, [rbx+0x00]
    mov [r12+AMD_FW_SIZE], eax
    cmp rax, r13
    jne .bad                              ; size_bytes must equal the file length
    mov eax, [rbx+0x04]
    mov [r12+AMD_FW_HDR_SIZE], eax
    cmp eax, 32
    jb .bad
    cmp rax, r13
    ja .bad

    movzx eax, word [rbx+0x08]
    shl eax, 16
    movzx edx, word [rbx+0x0a]
    or eax, edx
    mov [r12+AMD_FW_HDR_VERSION], eax
    movzx eax, word [rbx+0x0c]
    shl eax, 16
    movzx edx, word [rbx+0x0e]
    or eax, edx
    mov [r12+AMD_FW_IP_VERSION], eax

    mov eax, [rbx+0x10]
    mov [r12+AMD_FW_UCODE_VERSION], eax
    mov eax, [rbx+0x14]
    mov [r12+AMD_FW_UCODE_SIZE], eax
    mov ecx, [rbx+0x18]
    mov [r12+AMD_FW_UCODE_OFFSET], ecx
    mov eax, [rbx+0x1c]
    mov [r12+AMD_FW_UCODE_CRC], eax

    ; ucode_offset + ucode_size must lie inside the blob
    mov eax, [r12+AMD_FW_UCODE_SIZE]
    add rax, rcx
    jc .bad
    cmp rax, r13
    ja .bad

    ; gfx_firmware_header_v1_0 extension: header 44 bytes, version 1.0, ip 10.x
    cmp dword [r12+AMD_FW_HDR_SIZE], 44
    jb .ok
    cmp dword [r12+AMD_FW_HDR_VERSION], 0x00010000
    jne .ok
    mov eax, [r12+AMD_FW_IP_VERSION]
    shr eax, 16
    cmp eax, 10
    jne .ok
    mov eax, [rbx+0x20]
    mov [r12+AMD_FW_UCODE_FEATURE], eax
    mov eax, [rbx+0x24]
    mov [r12+AMD_FW_JT_OFFSET], eax
    mov eax, [rbx+0x28]
    mov [r12+AMD_FW_JT_SIZE], eax
    ; ucode_offset + jt_offset*4 + jt_size*4 must lie inside the blob
    mov eax, [r12+AMD_FW_JT_OFFSET]
    shl rax, 2
    mov edx, [r12+AMD_FW_JT_SIZE]
    shl rdx, 2
    add rax, rdx
    add rax, rcx                          ; + ucode_offset
    jc .bad
    cmp rax, r13
    ja .bad
.ok:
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
; amd_fw_container(rdi = container, esi = id) -> rax = blob ptr, rdx = blob size
;   rax = 0 on invalid container / out-of-range id.
; Container format: magic 'AMDF', version, count, total_size, then {off,size}.
; id order: 0 pfp, 1 me, 2 ce, 3 mec, 4 rlc, 5 sdma, 6 sdma1.
; ----------------------------------------------------------------------------
%define AMD_FW_MAGIC 0x46444d41

api amd_fw_container
    cmp dword [rdi], AMD_FW_MAGIC
    jne .bad
    cmp dword [rdi+4], 1
    jne .bad
    mov eax, [rdi+8]                  ; count
    cmp esi, eax
    jae .bad
    mov eax, [rdi+0x0c]               ; total size
    mov r8d, eax
    ; entry = rdi + 0x10 + id*8
    mov eax, esi
    shl eax, 3
    lea r9, [rdi + rax + 0x10]
    mov eax, [r9]                     ; offset
    mov edx, [r9+4]                   ; size
    test edx, edx
    jz .bad
    cmp eax, r8d
    jae .bad
    mov ecx, eax
    add ecx, edx
    jc .bad
    cmp ecx, r8d
    ja .bad
    add rdi, rax
    mov rax, rdi
    ret
.bad:
    xor eax, eax
    xor edx, edx
    ret
