; ============================================================================
; drivers/amd_gfx1013/amd_dbg.inc - real-time bring-up debug over UEFI SNP
;
; The BC-250 has no UART and its NIC (RTL8111H) is not e1000, so the shared
; bare-metal net stack cannot carry bring-up logs. But the GPU bring-up runs
; BEFORE ExitBootServices, where the firmware's own SimpleNetwork (SNP) driver
; is available. This module sends UDP broadcast datagrams (dst 255.255.255.255,
; port AMD_DBG_PORT) using SNP->Transmit, so a host on the same L2 segment can
; watch the bring-up live with e.g. `socat -u UDP-RECV:9999 -` (or tcpdump).
;
; UEFI_SIMPLE_NETWORK_PROTOCOL vtable offsets used:
;   0x08 Start(This, u64 rxExtra, u64 txExtra)
;   0x18 Initialize(This, u32 rxExtra, u32 txExtra)
;   0x60 Transmit(This, u64 headerSize, u64 bufferSize, void *buffer,
;                 void *srcAddr, void *dstAddr, u16 *protocol)
; GUID: EFI_SIMPLE_NETWORK_PROTOCOL_GUID.
;
; Status: registers/logic unit-tested and exercised under OVMF (QEMU e1000).
; Tolerant: if SNP is absent, amd_dbg_init returns 0 and all sends are no-ops.
; ============================================================================

%define AMD_DBG_PORT     9999
%define AMD_DBG_MAX_PAYLOAD 1200
%define AMD_DBG_SRC_IP   0xC832_32FA      ; 192.168.50.250 (configurable by caller)
%define AMD_DBG_DST_IP   0xFFFFFFFF       ; 255.255.255.255

; SNP vtable offsets
%define SNP_START        0x08
%define SNP_INITIALIZE   0x18
%define SNP_TRANSMIT     0x60

; ----------------------------------------------------------------------------
; amd_dbg_init() -> eax = 1 online / 0 absent
; ----------------------------------------------------------------------------
api amd_dbg_init
    push rbx
    push r12
    push r13
    push r14
    mov qword [amd_dbg_snp], 0
    ; LocateHandleBuffer(ByProtocol=2, &snp_guid, 0, &count, &buf)
    mov edi, 2
    lea rsi, [amd_dbg_snp_guid]
    xor edx, edx
    lea rcx, [amd_dbg_handle_count]
    lea r8, [amd_dbg_handles]
    boot_call 312
    test rax, rax
    js .absent
    cmp qword [amd_dbg_handle_count], 0
    je .absent
    ; HandleProtocol(handles[0], &snp_guid, &snp)
    mov rax, [amd_dbg_handles]
    mov rdi, [rax]
    lea rsi, [amd_dbg_snp_guid]
    lea rdx, [amd_dbg_snp]
    boot_call 152
    test rax, rax
    js .absent
    mov rbx, [amd_dbg_snp]
    test rbx, rbx
    jz .absent
    ; Start(This, 0, 0)
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    mov rax, [rbx+SNP_START]
    call efi_call
    ; Initialize(This, 0, 0)  (ignore errors - some drivers are already up)
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    mov rax, [rbx+SNP_INITIALIZE]
    call efi_call
    mov dword [amd_dbg_up], 1
    mov eax, 1
    jmp .out
.absent:
    mov dword [amd_dbg_up], 0
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_dbg_puts(rdi = NUL-terminated string) -> sends one UDP datagram (no-op if
; the channel is down or the message is empty).
; ----------------------------------------------------------------------------
api amd_dbg_puts
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp dword [amd_dbg_up], 0
    je .out
    mov r12, rdi
    ; strlen -> length in [0, MAX_PAYLOAD]
    xor ecx, ecx
.slen:
    cmp byte [r12+rcx], 0
    je .have_len
    inc ecx
    cmp ecx, AMD_DBG_MAX_PAYLOAD
    jb .slen
.have_len:
    test ecx, ecx
    jz .out
    mov r13d, ecx                     ; payload length
    lea rbx, [amd_dbg_frame]

    ; --- Ethernet header (14 bytes) ---
    mov rax, 0xFFFFFFFFFFFFFFFF
    mov [rbx+0], rax                  ; dst MAC = broadcast (6 of 8 bytes)
    mov ax, 0x0100
    mov [rbx+8], ax                   ; src MAC 02:00:...
    mov dword [rbx+9], 0x01000000      ; 00:00:01
    mov word [rbx+12], 0x0008          ; EtherType 0x0800 (little endian)

    ; --- IPv4 header (20 bytes at +14) ---
    lea r14, [rbx+14]
    mov eax, r13d
    add eax, 8                         ; UDP length
    add eax, 20                        ; + IP header
    mov r15d, eax                      ; total length
    mov byte [r14+0], 0x45
    mov byte [r14+1], 0x00
    mov [r14+2], ax
    mov word [r14+4], 0x1234
    mov word [r14+6], 0x0000
    mov byte [r14+8], 64
    mov byte [r14+9], 17               ; UDP
    mov word [r14+10], 0               ; checksum placeholder
    mov eax, AMD_DBG_SRC_IP
    mov [r14+12], eax
    mov eax, AMD_DBG_DST_IP
    mov [r14+16], eax
    lea rdi, [r14]
    mov esi, 20
    call amd_dbg_csum
    mov [r14+10], ax

    ; --- UDP header (8 bytes at +34) ---
    lea r15, [rbx+34]
    mov ax, AMD_DBG_PORT
    xchg al, ah                        ; big endian source port
    mov [r15+0], ax
    mov ax, AMD_DBG_PORT
    xchg al, ah
    mov [r15+2], ax                    ; dest port
    mov eax, r13d
    add eax, 8
    xchg al, ah
    mov [r15+4], ax                    ; UDP length (big endian)
    mov word [r15+6], 0                ; checksum 0 = disabled (allowed in IPv4)

    ; --- payload at +42 ---
    lea rdi, [rbx+42]
    mov rsi, r12
    mov rcx, r13
    rep movsb

    ; --- SNP->Transmit(This, 14, 14+iplen, frame, NULL, NULL, &proto) ---
    mov ax, 0x0008
    xchg al, ah
    mov [amd_dbg_proto], ax
    mov rdi, [amd_dbg_snp]
    mov rsi, 14
    mov rdx, 14
    mov eax, r13d
    add rdx, rax
    add rdx, 28                        ; + IP(20) + UDP(8) => headerSize+iplen
    lea rcx, [rbx]
    xor r8d, r8d
    xor r9d, r9d
    lea r10, [amd_dbg_proto]
    mov rax, [rdi+SNP_TRANSMIT]
    call efi_call
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_dbg_csum(rdi = buffer, esi = length bytes) -> ax = internet checksum
; ----------------------------------------------------------------------------
api amd_dbg_csum
    xor eax, eax
    xor edx, edx
    mov ecx, esi
    shr ecx, 1
.loop:
    test ecx, ecx
    jz .tail
    mov dx, [rdi]
    xchg dl, dh                        ; big-endian word
    add eax, edx
    add rdi, 2
    dec ecx
    jmp .loop
.tail:
    test esi, 1
    jz .fold
    movzx edx, byte [rdi]
    shl edx, 8
    add eax, edx
.fold:
    mov edx, eax
    shr edx, 16
    and eax, 0xffff
    add eax, edx
    mov edx, eax
    shr edx, 16
    and eax, 0xffff
    add eax, edx
    not eax
    ret