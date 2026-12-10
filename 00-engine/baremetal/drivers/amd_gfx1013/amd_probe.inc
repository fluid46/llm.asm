; ============================================================================
; drivers/amd_gfx1013/amd_probe.inc - live BC-250 BAR0 / CU / telemetry probe
;
; Counterpart to nvidia_ga10x/ga10x_probe.inc. Called from loader.asm as
; `call gpu_probe`. Locates the GPU in the EFI-discovered pci_list via the HAL
; gpu_match_pci_id, publishes gpu_bar0/1/3 + name/arch/tdp pointers, enables PCI
; memory space and bus mastering, then reads the gfx1013 shader-array config.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"
%include "drivers/amd_gfx1013/pci_ids.inc"

; --- Queue slot: which ME/pipe/queue/vmid our AQL queue is loaded onto -----
; GRBM_GFX_CNTL fields: MEID[3:2] PIPEID[1:0] VMID[7:4] QUEUEID[15:8].
; Default slot: ME1/pipe0/queue0/vmid0 - exactly the slot amdgpu's KFD compute
; queues were last programmed on under Linux (bc250/reference/community-research-2026-12-10.md,
; fact M40), so a warm boot finds MEC fetch state there
; (bc250/reference/mec-dequeue.md, amdgpu-wddm M44/M58). `\LLMSLOT` on the ESP
; switches to the alternate slot below (ME1/pipe0/queue1/vmid0 - same pipe/ME,
; a queue a cold Linux boot did not program). Kept here, the one place the slot
; is interpreted, so the values stay explicit and greppable. The chosen slot is
; packed into the final boot-marker payload so a cycle reports which slot it used.
%define AMD_HQD_SLOT_DEFAULT_MEID             1
%define AMD_HQD_SLOT_DEFAULT_PIPE             0
%define AMD_HQD_SLOT_DEFAULT_QUEUE            0
%define AMD_HQD_SLOT_DEFAULT_VMID             0
%define AMD_HQD_SLOT_ALT_MEID                 1
%define AMD_HQD_SLOT_ALT_PIPE                 0
%define AMD_HQD_SLOT_ALT_QUEUE                1
%define AMD_HQD_SLOT_ALT_VMID                 0

; rdi = label, rsi = value -> print "label0xVALUE"
amd_field_reg:
    push rsi
    call puts
    pop rax
    jmp hex

%macro amd_show32 2
    mov esi,%2
    lea rdi,[%1]
    call amd_field_reg
%endmacro

%macro amd_show64 2
    mov rsi,%2
    lea rdi,[%1]
    call amd_field_reg
%endmacro


; ----------------------------------------------------------------------------
; amd_stage_firmware() -> eax = 1 staged / 0 absent
; Loads AMD_FW.BIN from the ESP into a pool buffer using the loader's load_file
; (with the "any size" entry). Tolerant: absence does not abort the boot.
; ----------------------------------------------------------------------------
; amd_stage_one(rdi = pseudo manifest entry, rsi = payload slot) -> eax = 1/0
; Tolerant: a missing file returns 0 instead of aborting the boot.
api amd_stage_one
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    ; probe existence
    mov rdi,[volume]
    lea rsi,[file_handle]
    lea rdx,[r12+16]
    mov ecx,1
    xor r8d,r8d
    mov rax,[rdi+8]
    call efi_call
    test rax,rax
    js .absent
    mov rdi,[file_handle]
    mov rax,[rdi+16]
    call efi_call
    ; load it
    call load_file
    mov eax,1
    jmp .out
.absent:
    mov qword [r13],0
    mov qword [r13+8],0
    xor eax,eax
.out:
    pop r13
    pop r12
    ret

api amd_stage_firmware
    lea rdi,[amd_fw_entry]
    lea rsi,[amd_fw_payload]
    call amd_stage_one
    mov rcx, rax                      ; fw staged?
    mov rax,[amd_fw_payload]
    mov [amd_fw_ptr],rax
    mov rax,[amd_fw_payload+8]
    mov [amd_fw_len],rax
    ; stage the kernel pack too
    lea rdi,[amd_kern_entry]
    lea rsi,[amd_kern_payload]
    call amd_stage_one
    mov rax,[amd_kern_payload]
    mov [amd_kern_ptr],rax
    mov rax,[amd_kern_payload+8]
    mov [amd_kern_len],rax
    ; NB: keep the volume open - later AMD markers (LLMBOOT.DAT) still need it
    mov eax, ecx
    ret

; ----------------------------------------------------------------------------
; amd_build_ctx(rdi = container ptr, rsi = ctx) -> eax = 1
; Fill the firmware pointers from AMD_FW.BIN. Queue/PDB fields are filled by the
; caller (they come from the allocator).
; ----------------------------------------------------------------------------
api amd_build_ctx
    push rbx
    push r12
    push r13
    mov r12, rdi                     ; container
    mov r13, rsi                     ; ctx
    xor ebx, ebx                     ; id 0..6 -> pfp,me,ce,mec,rlc,sdma,sdma1
.ids:
    cmp ebx, 7
    jae .done
    mov rdi, r12
    mov esi, ebx
    push rbx
    call amd_fw_container
    pop rbx
    test rax, rax
    jz .bad
    ; ctx field = id*16 ; len = id*16+8
    mov ecx, ebx
    shl ecx, 4
    mov [r13+rcx], rax
    mov [r13+rcx+8], rdx
    push rax
    push rdx
    mov edi, 0x70
    add edi, ebx
    call amd_boot_marker
    pop rdx
    pop rax
    inc ebx
    jmp .ids
.done:
    mov eax, 1
    jmp .out
.bad:
    mov edi, 0xBB
    call amd_boot_marker
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret


; ----------------------------------------------------------------------------
; amd_early_init() -> eax = 1 ok / 0
; Runs BEFORE ExitBootServices (so UEFI SNP + file services are still live):
;   find the GPU, enable PCI, detect CUs, carve a bring-up pool, run the
;   bring-up, and stream progress over the SNP UDP channel.
; ----------------------------------------------------------------------------

; ----------------------------------------------------------------------------
; amd_boot_marker(edi = stage) - write \LLMBOOT.DAT on the ESP (pre-exit only).
; Definitive "did the image run?" evidence, independent of display/network.
; ----------------------------------------------------------------------------
api amd_boot_marker
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov rax, 0x8000000000000003       ; EFI_FILE_MODE_CREATE|READ|WRITE
    mov rdi, [volume]
    lea rsi, [amd_marker_handle]
    lea rdx, [amd_marker_name]
    mov rcx, rax
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    push rax
    say k_mk_open
    pop rax
    push rax
    call hex
    call nl
    pop rax
    test rax, rax
    js .out
    ; SetPosition(0)
    mov rdi, [amd_marker_handle]
    xor esi, esi
    mov rax, [rdi+0x38]
    call efi_call
    ; record
    mov dword [amd_marker_rec+0], 0x3154424d    ; 'MBT1'
    mov [amd_marker_rec+4], r12d
    mov rax, [amd_fw_ptr]
    test rax, rax
    jz .nomagic2
    mov ecx, [rax+0x10]
    mov [amd_marker_rec+8], ecx
    mov ecx, [rax+0x14]
    mov [amd_marker_rec+12], ecx
    jmp .magicdone2
.nomagic2:
    mov dword [amd_marker_rec+8], 0
    mov dword [amd_marker_rec+12], 0
.magicdone2:
    mov qword [amd_marker_size], 16
    mov rdi, [amd_marker_handle]
    lea rsi, [amd_marker_size]
    lea rdx, [amd_marker_rec]
    mov rax, [rdi+0x28]                          ; Write
    call efi_call
    push rax
    say k_mk_write
    pop rax
    call hex
    call nl
    ; Close
    mov rdi, [amd_marker_handle]
    mov rax, [rdi+0x10]
    call efi_call
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; ----------------------------------------------------------------------------
; ----------------------------------------------------------------------------
; amd_watchdog_arm(edi = seconds) -> eax = 1 armed / 0 failed
; The platform SetWatchdogTimer is a NO-OP on this board (a wedged MMIO read
; stayed wedged for minutes), so the recovery watchdog is the FCH TCO, which is
; Southbridge-side and independent of the stalled GPU bus.
; Verified on the board: 1022:780b rev 0x16 => SB800 TCO layout, MMIO base
; 0xfed80b00 (read from PM index 0x48; also ACPI-MMIO 0xfed80000 + 0xb00).
;   PM index/data 0xCD6/0xCD7, WDT_CONTROL = base+0x00, WDT_COUNT = base+0x04
;   START_STOP=bit0, TRIGGER=bit7, DISABLED=bit3
;   bit2 is the timeout action: 0 = reset (Linux default action=0 and
;   efibootguard both CLEAR it), 1 = power off. We clear it so a wedge resets.
; edi=0 disarms (clear START_STOP).
; ----------------------------------------------------------------------------
%define AMD_TCOHOLD_SECONDS 180          ; long enough for Linux to boot and the guard to clear it
%define AMD_TCO_BASE      0xfed80b00
%define AMD_TCO_PM_INDEX  0x0cd6
%define AMD_TCO_PM_DATA   0x0cd7

api amd_watchdog_arm
    push rbx
    push r12
    mov r12d, edi                    ; seconds (0 = disarm)

    ; platform watchdog first (harmless no-op here)
    mov rax, [bs]
    mov rax, [rax+0x100]
    test rax, rax
    jz .tco
    xor esi, esi                     ; WatchdogCode
    xor edx, edx                     ; DataSize
    xor ecx, ecx                     ; WatchdogData
    call efi_call

.tco:
    test r12d, r12d
    jz .disarm

    ; PM 0x4C |= 0x3 : 1-second timeout resolution
    mov al, 0x4c
    mov dx, AMD_TCO_PM_INDEX
    out dx, al
    mov dx, AMD_TCO_PM_DATA
    in al, dx
    or al, 0x03
    out dx, al

    ; PM 0x48 = (v & ~0x2) | 0x1 : clear watchdog-disable, enable TCO decode
    mov al, 0x48
    mov dx, AMD_TCO_PM_INDEX
    out dx, al
    mov dx, AMD_TCO_PM_DATA
    in al, dx
    and al, 0xfd
    or al, 0x01
    out dx, al

    mov rdx, AMD_TCO_BASE
    mov eax, [rdx]
    and eax, 0xfffffffb              ; action = reset (clear bit 2)
    mov [rdx], eax
    mov eax, r12d
    mov [rdx+4], eax                 ; count = seconds
    mov eax, [rdx]
    or eax, 0x01                     ; START_STOP
    mov [rdx], eax
    or eax, 0x80                     ; TRIGGER (must be a distinct write)
    mov [rdx], eax
    mov eax, 1
    jmp .out

.disarm:
    mov rdx, AMD_TCO_BASE
    mov eax, [rdx]
    and eax, 0xfffffffe              ; clear START_STOP
    mov [rdx], eax
    mov eax, 1
    jmp .out
.out:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_remember_linux_entry() - point Limine's "last booted entry" at Linux.
; Called at entry, before any GPU access, so that a wedged bring-up followed by a
; power cycle still boots Linux. A bad value degrades harmlessly: Limine finds no
; entry for it and uses default_entry instead.
; ----------------------------------------------------------------------------
api amd_remember_linux_entry
    mov rax, [system_table]
    test rax, rax
    jz .ret
    mov rax, [rax+0x58]                 ; RuntimeServices
    test rax, rax
    jz .ret
    mov rax, [rax+0x58]                 ; SetVariable
    test rax, rax
    jz .ret
    lea rdi, [amd_lastboot_name]
    lea rsi, [amd_limine_guid]
    mov edx, 7                          ; NV | BOOTSERVICE | RUNTIME
    mov ecx, amd_lastboot_len
    lea r8, [amd_lastboot_value]
    call efi_call
.ret:
    ret

; ----------------------------------------------------------------------------
; amd_reg_dump(edi = tag) - sample the registers into \LLMR<tag>.DAT
;   'MRG1' | tag | count | count * (dword offset, dword value)
; The ESP write path never touches the GPU, so a dump taken just before a wedged
; MMIO write survives the wedge. This is the only reliable way to see register
; state on this board: /dev/mem is denied and sysfs resource reads return EIO.
; ----------------------------------------------------------------------------
api amd_reg_dump
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    lea rbx, [amd_regdump_buf]
    mov dword [rbx], 0x3147524d         ; 'MRG1'
    mov [rbx+4], r12d
    lea r13, [amd_regdump_tab]
    mov r14d, [amd_regdump_n]
    mov eax, r14d
    add eax, [amd_dbg_n]
    mov [rbx+8], eax                    ; count = registers + synthetic facts
    xor r15d, r15d
.fill:
    cmp r15d, r14d
    jb .reg
    ; Synthetic entries: values the driver knows but that are not registers
    ; (the doorbell BAR, whether the doorbell write was seen, the rptr word the
    ; CP writes into our memory). They are tagged 0xF0000+n so they cannot be
    ; mistaken for a hardware offset, and they share the dump's record format so
    ; no new file or parser is needed.
    mov eax, r15d
    sub eax, r14d
    cmp eax, [amd_dbg_n]
    jae .write
    mov ecx, 0xF0000
    add ecx, eax
    mov [rbx+12+r15*8], ecx
    lea rdx, [amd_dbg_words]
    mov ecx, [rdx+rax*4]
    mov [rbx+16+r15*8], ecx
    inc r15d
    jmp .fill
.reg:
    mov eax, [r13+r15*4]
    mov [rbx+12+r15*8], eax
    mov edi, eax
    call amd_rreg32
    mov [rbx+16+r15*8], eax
    inc r15d
    jmp .fill
.write:
    ; amd_regdump_name is "LLMR0.DAT" (__utf16__ eats the leading backslash):
    ; the tag digit is UTF-16 index 4 = byte 8, not byte 10.
    lea rax, [amd_regdump_name]
    mov ecx, r12d
    and ecx, 0xf
    add ecx, '0'
    mov [rax+8], cx

    mov rax, 0x8000000000000003         ; EFI_FILE_MODE_CREATE|READ|WRITE
    mov rdi, [volume]
    lea rsi, [amd_marker_handle]
    lea rdx, [amd_regdump_name]
    mov rcx, rax
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .out
    mov rdi, [amd_marker_handle]
    xor esi, esi
    mov rax, [rdi+0x38]                 ; SetPosition(0)
    call efi_call
    mov eax, r14d
    add eax, [amd_dbg_n]
    shl rax, 3
    add rax, 12
    mov [amd_marker_size], rax
    mov rdi, [amd_marker_handle]
    lea rsi, [amd_marker_size]
    lea rdx, [amd_regdump_buf]
    mov rax, [rdi+0x28]                 ; Write
    call efi_call
    mov rdi, [amd_marker_handle]
    mov rax, [rdi+0x10]                 ; Close
    call efi_call
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_boot_marker_val(edi = stage, rsi = value) - marker with a 64-bit payload
;   bytes 8..15 hold the value instead of the firmware header words.
; ----------------------------------------------------------------------------
api amd_boot_marker_val
    push rax
    lea rax, [amd_marker_payload]
    mov [rax], rsi
    pop rax
    jmp amd_boot_marker_payload_full

; ----------------------------------------------------------------------------
; amd_boot_failval(edi = tag, rsi = value) - write a 16-byte record to
; \LLMFAIL.DAT: 'MBF1' | tag | value_lo | value_hi. A separate file from
; \LLMBOOT.DAT because the bring-up's final stage marker always overwrites the
; marker file, which erased the first attempt at reporting the failing map VA.
; ----------------------------------------------------------------------------
api amd_boot_failval
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13, rsi
    mov dword [amd_marker_rec+0], 0x3146424d    ; 'MBF1'
    mov [amd_marker_rec+4], r12d
    mov [amd_marker_rec+8], r13d
    shr r13, 32
    mov [amd_marker_rec+12], r13d
    mov rax, 0x8000000000000003
    mov rdi, [volume]
    lea rsi, [amd_marker_handle]
    lea rdx, [amd_fail_name]
    mov rcx, rax
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .out
    mov rdi, [amd_marker_handle]
    xor esi, esi
    mov rax, [rdi+0x38]
    call efi_call
    mov qword [amd_marker_size], 16
    mov rdi, [amd_marker_handle]
    lea rsi, [amd_marker_size]
    lea rdx, [amd_marker_rec]
    mov rax, [rdi+0x28]
    call efi_call
    mov rdi, [amd_marker_handle]
    mov rax, [rdi+0x10]
    call efi_call
.out:
    pop r13
    pop r12
    pop rbx
    ret

; marker write with the recorded payload rather than the fw-header snapshot
api amd_boot_marker_payload_full
    push rbx
    push r12
    mov r12d, edi
    mov rax, 0x8000000000000003
    mov rdi, [volume]
    lea rsi, [amd_marker_handle]
    lea rdx, [amd_marker_name]
    mov rcx, rax
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .out
    mov rdi, [amd_marker_handle]
    xor esi, esi
    mov rax, [rdi+0x38]
    call efi_call
    mov dword [amd_marker_rec+0], 0x3154424d
    mov [amd_marker_rec+4], r12d
    mov rax, [amd_marker_payload]
    mov [amd_marker_rec+8], rax
    mov qword [amd_marker_size], 16
    mov rdi, [amd_marker_handle]
    lea rsi, [amd_marker_size]
    lea rdx, [amd_marker_rec]
    mov rax, [rdi+0x28]
    call efi_call
    mov rdi, [amd_marker_handle]
    mov rax, [rdi+0x10]
    call efi_call
.out:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_file_exists(rdi = UTF-16 name) -> eax = 1 exists / 0 not
; ----------------------------------------------------------------------------
api amd_file_exists
    push r12
    mov r12, rdi
    mov rdi, [volume]
    lea rsi, [file_handle]
    mov rdx, r12
    mov ecx, 1
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .no
    mov rdi, [file_handle]
    mov rax, [rdi+16]
    call efi_call
    mov eax, 1
    pop r12
    ret
.no:
    xor eax, eax
    pop r12
    ret

; Try each candidate path in turn; returns after the first successful start.
api amd_chainload
    push rbx
    push r12
    xor ebx, ebx
.try:
    mov r12, [amd_chain_paths+rbx*8]
    test r12, r12
    jz .fail
    call amd_chainload1
    ; amd_chainload1 only returns on failure
    inc ebx
    jmp .try
.fail:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_file_delete(rdi = UTF-16 name) -> eax = 1 ok
; ----------------------------------------------------------------------------
api amd_file_delete
    push r12
    push r13
    mov r12, rdi
    mov rdi, [volume]
    lea rsi, [file_handle]
    mov rdx, r12
    mov ecx, 3                         ; READ|WRITE
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .no
    mov rdi, [file_handle]
    mov rax, [rdi+0x18]                ; Delete
    call efi_call
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop r13
    pop r12
    ret

; ----------------------------------------------------------------------------
; amd_chainload(rdi = UTF-16 path) - read the EFI app and start it.
; Returns only on failure.
; ----------------------------------------------------------------------------
api amd_chainload1
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi

    ; Open(path, READ)
    mov rdi, [volume]
    lea rsi, [file_handle]
    mov rdx, r12
    mov ecx, 1
    xor r8d, r8d
    mov rax, [rdi+8]
    call efi_call
    test rax, rax
    js .fail

    ; GetInfo -> size at [file_info+8]
    mov qword [io_len], 512
    mov rdi, [file_handle]
    lea rsi, [file_info_guid]
    lea rdx, [io_len]
    lea rcx, [file_info]
    mov rax, [rdi+0x40]                ; GetInfo
    call efi_call
    test rax, rax
    js .fail
    mov r14, [file_info+8]             ; file size
    test r14, r14
    jz .fail

    ; AllocatePool(EfiLoaderData, size, &ptr)
    mov edi, 2
    mov rsi, r14
    lea rdx, [amd_chain_ptr]
    boot_call 64                       ; AllocatePool
    test rax, rax
    js .fail
    mov r13, [amd_chain_ptr]
    test r13, r13
    jz .fail

    ; SetPosition(0); Read(&size, ptr); Close
    mov rdi, [file_handle]
    xor esi, esi
    mov rax, [rdi+0x38]
    call efi_call
    mov [io_len], r14
    mov rdi, [file_handle]
    lea rsi, [io_len]
    mov rdx, r13
    mov rax, [rdi+0x20]                ; Read
    call efi_call
    mov rdi, [file_handle]
    mov rax, [rdi+0x10]
    call efi_call

    ; LoadImage(FALSE, parent, NULL, buffer, size, &image)
    xor edi, edi
    mov rsi, [handle]
    xor edx, edx
    mov rcx, r13
    mov r8, r14
    lea r9, [amd_img_handle]
    boot_call 200                      ; LoadImage
    test rax, rax
    js .fail
    ; StartImage(image, &exitSize, &exitData)
    mov rdi, [amd_img_handle]
    lea rsi, [amd_exit_size]
    lea rdx, [amd_exit_data]
    boot_call 208                      ; StartImage
    ; if we get here the image exited
.fail:
    mov rax, [system_table]
    mov rax, [rax+0x58]
    test rax, rax
    jz .ret
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov rax, [rax+0x68]
    call efi_call
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

api amd_early_init
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; 0. marker + debug channel
    mov edi, 0xE1
    call amd_boot_marker
    call amd_remember_linux_entry       ; fallback first, before anything risky
    ; Cycle mode (\LLMCHAIN) only changes what happens on the way out: .out
    ; chainloads Limine so the machine returns to Linux. It must NOT skip the
    ; normal path - jumping straight to the bring-up left amd_bar0 at 0, so every
    ; register write went to low physical memory (and the ucode stream wrote over
    ; the loader itself, which looked exactly like an RLC hang).
    call amd_dbg_init
    test eax, eax
    jz .snpoff
    say k_amd_snp_on
    jmp .snpe
.snpoff:
    say k_amd_snp_off
.snpe:
    lea rdi, [k_amd_early]
    call amd_dbg_puts
    say k_amd_early

.do_bringup:
    ; 1. locate the GPU in the pre-exit pci_list
    lea r12, [pci_list]
    mov r13d, [pci_count]
    xor ebx, ebx
.find:
    cmp ebx, r13d
    jae .nogpu
    mov eax, [r12+4]
    call gpu_match_pci_id
    test rax, rax
    jnz .found
    add r12, 64
    inc ebx
    jmp .find
.nogpu:
    lea rdi, [k_amd_dbg_nogpu]
    call amd_dbg_puts
    say k_amd_dbg_nogpu
    xor eax, eax
    jmp .out
.found:
    mov ecx, [r12+4]
    mov [gpu_pci_id], ecx
    lea rsi, [gpu_pci_id_table]
    mov edx, [rax+GPU_PCI_NAME_OFF]
    add rdx, rsi
    mov [gpu_name_ptr], rdx
    mov edx, [rax+GPU_PCI_ARCH_OFF]
    add rdx, rsi
    mov [gpu_arch_ptr], rdx
    mov edx, [rax+GPU_PCI_TDP_OFF]
    add rdx, rsi
    mov [gpu_tdp_ptr], rdx
    ; The GC/RLC/CP register window is BAR5, not BAR0: amdgpu_device.c maps
    ; rmmio from pci_resource_start(pdev, 5) for every asic >= CHIP_BONAIRE.
    ; BAR0 on this board is the 256 MiB framebuffer aperture (the firmware's
    ; BOOTFB lives at its start) - register traffic there goes to VRAM and is
    ; silently dropped.
    mov rax, [r12+8+AMD_MMIO_BAR*8]
    mov [gpu_bar0], rax
    mov rax, [r12+16]
    mov [gpu_bar1], rax
    ; BAR2 is the doorbell page. amdgpu maps it for every queue that submits
    ; through a doorbell, and gfx_v10_0_ring_set_wptr_compute has no other way to
    ; move a MEC write pointer: with use_doorbell false it prints "requires
    ; doorbell!" and writes nothing. Recorded here (never dereferenced unless a
    ; doorbell is actually armed) so the plumbing exists before it is needed.
    mov rax, [r12+8+2*8]
    mov [gpu_bar2], rax
    mov rax, [r12+32]
    mov [gpu_bar3], rax
    mov rax, [r12+8]
    mov [amd_fb_bar], rax
    lea rdi, [k_amd_dbg_found]
    call amd_dbg_puts
    say k_amd_dbg_found
    mov edi, 0xE2
    call amd_boot_marker

    ; 2. enable PCI memory + bus master
    mov r15, [gpu_ecam]
    test r15, r15
    jz .bar
    mov ax, [r15+4]
    or ax, 0x0006
    mov [r15+4], ax
.bar:
    mov r14, [gpu_bar0]
    mov rdi, r14
    call amd_mmio_init
    mov edi, 1
    call amd_reg_dump                   ; cold state: nothing written yet
    mov edi, 0xE3
    call amd_boot_marker

    ; 3. CU/WGP configuration
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    lea rdi, [k_amd_dbg_cu]
    call amd_dbg_puts
    say k_amd_dbg_cu
    mov edi, 0xE4
    call amd_boot_marker

    ; 4. bring-up pool. 12 MiB: 256 KiB of GPUVM page tables plus 8 MiB of
    ; queue structures. driver_alloc reserves a 2 MiB-aligned *size* for GTT
    ; allocations, so a 512 KiB pool made every queue allocation fail (it
    ; returned 0 for MQD/ring/EOP/rptr - found by tests/amd_driver_smoke).
    xor edi, edi
    mov esi, 2
    mov edx, 3072                     ; 12 MiB
    lea rcx, [amd_pool_pa]
    boot_call 40
    test rax, rax
    js .nopool
    ; GPUVM arena = first 256 KiB
    mov rax, [amd_pool_pa]
    mov [amd_gpuvm_desc+0], rax
    mov [amd_gpuvm_desc+8], rax
    mov qword [amd_gpuvm_desc+16], 64
    mov qword [amd_gpuvm_desc+24], 0
    mov qword [amd_gpuvm_desc+32], 0
    mov qword [amd_gpuvm_desc+40], 0
    lea rdi, [amd_gpuvm_desc]
    call amd_gpuvm_init
    ; queue pool = the 8 MiB after the page tables
    mov rax, [amd_pool_pa]
    add rax, 0x40000
    mov [m2_vram_base], rax
    mov [m2_vram_cur], rax
    add rax, 0x800000                 ; 8 MiB of queue structures
    mov [m2_vram_limit], rax
    jmp .bringup
.nopool:
    lea rdi, [k_amd_dbg_nopool]
    call amd_dbg_puts
    say k_amd_dbg_nopool
    xor eax, eax
    jmp .out

.bringup:
    mov edi, 0xE5
    call amd_boot_marker
    mov rax, [amd_fw_ptr]
    test rax, rax
    jz .nofw
    mov edi, 0xE6
    call amd_boot_marker
    ; re-stage firmware AFTER marker I/O (file writes can clobber the buffer)
    lea rdi, [amd_fw_entry]
    lea rsi, [amd_fw_payload]
    call amd_stage_one
    mov rax, [amd_fw_payload]
    mov [amd_fw_ptr], rax
    mov rax, [amd_fw_payload+8]
    mov [amd_fw_len], rax
    mov rax, [amd_fw_ptr]
    mov rdi, rax
    lea rsi, [amd_bringup_ctx]
    call amd_build_ctx
    test eax, eax
    jz .nofw
    mov edi, 0xE7
    call amd_boot_marker
    ; queue structures (identity => VA == PA)
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_MQD_CPU], rax
    mov [amd_bringup_ctx+BC_MQD_VA], rax
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_RING_VA], rax
    mov dword [amd_bringup_ctx+BC_RING_SIZE], 4096
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_EOP_VA], rax
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_RPTR_VA], rax
    lea rdi, [amd_gpuvm_desc]
    mov [amd_bringup_ctx+BC_GUVM_DESC], rdi
    mov dword [amd_bringup_ctx+BC_FLAGS], 1
    ; \LLMDIAG on the ESP = diagnostic-only cycle (stop after the dumps)
    lea rdi, [amd_diag_name]
    call amd_file_exists
    test eax, eax
    jz .nodiag
    or dword [amd_bringup_ctx+BC_FLAGS], 2
.nodiag:
    ; \LLMPSP = load the RLC through the PSP instead of the dead direct path
    lea rdi, [amd_psp_flag_name]
    call amd_file_exists
    test eax, eax
    jz .nopsp
    or dword [amd_bringup_ctx+BC_FLAGS], 4
.nopsp:
    ; \LLMPOLLER = additionally set CP_PQ_WPTR_POLL_CNTL.EN when loading a queue.
    ; Off by default: amdgpu never sets that bit, so it is our invention. Keep it
    ; separable so one cycle can tell the poller from everything else.
    lea rdi, [amd_poller_name]
    call amd_file_exists
    test eax, eax
    jz .nopoller
    mov dword [amd_hqd_poll_enable], 1
.nopoller:
    ; \LLMDOORBELL = submit through BAR2 instead of the CP write-pointer poller.
    ; This is what every KFD user queue actually does (set_wptr_compute writes a
    ; doorbell or nothing at all), so it is the precedent-backed path - see
    ; reference/submit-path.md. Off by default only because BAR2 has never been
    ; touched on this board.
    lea rdi, [amd_doorbell_name]
    call amd_file_exists
    test eax, eax
    jz .nodoorbell
    mov dword [amd_doorbell_on], 1
    ; The discovery table leaves BAR2 at 0 (measured), and amd_aql_submit's null guard
    ; then skipped the doorbell write in every cycle - so the doorbell has never
    ; actually been invoked. Fall back to the PCI-config value. Minimal and
    ; register-safe: rax/rdx only, no callee-saved clobbers (a previous attempt used
    ; r15 and caused a 0xf014 regression).
    mov rax, [gpu_bar2]
    test rax, rax
    jnz .db_ptr_set
    mov rdx, [gpu_ecam]
    test rdx, rdx
    jz .db_ptr_set
    mov eax, [rdx+0x18]              ; BAR2 low dword from ECAM (0x0c = type bits)
    and eax, 0xfffffff0
.db_ptr_set:
    mov [amd_doorbell_ptr], rax
    mov [amd_dbg_words+0], eax       ; dump the pointer we will actually use
    ; evidence for the dump: did the probe even find a doorbell BAR?
    mov dword [amd_dbg_n], 5
    mov [amd_dbg_words+0], eax
    shr rax, 32
    mov [amd_dbg_words+4], eax
.nodoorbell:
    ; \LLMDEQUEUE = dequeue the selected queue from the MEC before amd_hqd_load
    ; (CP_HQD_DEQUEUE_REQUEST = 1, then poll CP_HQD_ACTIVE bit 0 with a bound,
    ;  restoring the request register afterwards). The MEC keeps a queue's fetch
    ; state outside CP_HQD_* across a halt, so a warm boot finds our slot still
    ; programmed from Linux's KFD queues (amdgpu-wddm M44/M58); dequeuing while
    ; the MEC still runs clears it. Source: bc250/reference/mec-dequeue.md.
    ; Off by default: cold boots have no stale state to clear, and this is the
    ; one variable a cycle toggles.
    lea rdi, [amd_dequeue_name]
    call amd_file_exists
    test eax, eax
    jz .nodequeue
    mov dword [amd_dequeue_on], 1
.nodequeue:
    ; \LLMSLOT = which ME/pipe/queue/vmid our queue is loaded onto.
    ; Absent: the default slot MEC1/pipe0/queue0/vmid0 - the one amdgpu's KFD
    ; queues last programmed, hence the one most likely to hold stale MEC state.
    ; Present: the alternate MEC1/pipe0/queue1/vmid0 - same pipe/ME, a queue a
    ; cold Linux boot did not program. Values are explicit constants
    ; (AMD_HQD_SLOT_DEFAULT_*/AMD_HQD_SLOT_ALT_*) defined at the top of this
    ; file, the one place the slot is interpreted. The chosen slot is packed
    ; into the final boot-marker payload so a cycle reports it.
    lea rdi, [amd_slot_name]
    call amd_file_exists
    test eax, eax
    jz .noslot
    mov dword [amd_hqd_sel_meid], AMD_HQD_SLOT_ALT_MEID
    mov dword [amd_hqd_sel_pipe], AMD_HQD_SLOT_ALT_PIPE
    mov dword [amd_hqd_sel_queue], AMD_HQD_SLOT_ALT_QUEUE
    mov dword [amd_hqd_sel_vmid], AMD_HQD_SLOT_ALT_VMID
    movzx eax, byte [amd_hqd_sel_meid]
    movzx edx, byte [amd_hqd_sel_pipe]
    shl edx, 8
    or eax, edx
    movzx edx, byte [amd_hqd_sel_queue]
    shl edx, 16
    or eax, edx
    movzx edx, byte [amd_hqd_sel_vmid]
    shl edx, 24
    or eax, edx
    mov [amd_hqd_slot_packed], eax
    jmp .slot_done
.noslot:
    mov dword [amd_hqd_sel_meid], AMD_HQD_SLOT_DEFAULT_MEID
    mov dword [amd_hqd_sel_pipe], AMD_HQD_SLOT_DEFAULT_PIPE
    mov dword [amd_hqd_sel_queue], AMD_HQD_SLOT_DEFAULT_QUEUE
    mov dword [amd_hqd_sel_vmid], AMD_HQD_SLOT_DEFAULT_VMID
    mov dword [amd_hqd_slot_packed], 0
.slot_done:
    ; \LLMWPTRSYNC = reconcile CP_HQD_PQ_WPTR with the queue's current RPTR.
    ; Is gpu_bar2 even the runtime address? Read BAR2 low dword straight from PCI
    ; config (ECAM + 0x18) and record it, then test decode at THAT address rather
    ; than at the discovery-table value. If the two disagree, the table was stale
    ; and every doorbell write went to the wrong place.
    push r15                        ; MUST preserve: the bring-up keeps state in r15
    mov r15, [gpu_ecam]
    test r15, r15
    jz .no_ecam_test_pop
    mov eax, [r15+0x18]
    mov [amd_dbg_words+32], eax        ; fact 0xF0008: ECAM BAR2 low
    and eax, 0xfffffff0
    test eax, eax
    jz .no_ecam_test_pop
    push rbx
    mov rbx, rax
    add rbx, 0x400
    mov eax, 0xa5a5a5a5
    mov [rbx], eax
    mov eax, [rbx]
    mov [amd_dbg_words+36], eax        ; fact 0xF0009: readback at ECAM addr
    pop rbx
    cmp dword [amd_dbg_n], 10
    jae .no_ecam_test_pop
    mov dword [amd_dbg_n], 10
.no_ecam_test_pop:
    pop r15
.no_ecam_test:
    ; BAR2 decode test. Cycle 7 wrote the doorbell and read back 0xffffffff - the
    ; all-ones pattern of an undecoded PCI window rather than storage - and
    ; CP_PQ_STATUS read 0 instead of the value we wrote. Before building a PM4/KIQ
    ; subsystem that assumes a doorbell can wake the queue, prove whether this
    ; window answers at all: write two different patterns to a high offset (not a
    ; live doorbell slot) and record both readbacks. Facts 0xF0006 / 0xF0007.
    mov rax, [gpu_bar2]
    test rax, rax
    jz .no_bar2_test
    push rbx
    mov rbx, rax
    add rbx, 0x400
    mov eax, 0xa5a5a5a5
    mov [rbx], eax
    mov eax, [rbx]
    mov [amd_dbg_words+24], eax
    mov eax, 0x5a5a5a5a
    mov [rbx], eax
    mov eax, [rbx]
    mov [amd_dbg_words+28], eax
    pop rbx
    cmp dword [amd_dbg_n], 8
    jae .no_bar2_test
    mov dword [amd_dbg_n], 8
.no_bar2_test:
    ; \LLMDUMP = allow the per-queue HQD dump after an M2 failure. It wedges this
    ; board, so it is opt-in.
    lea rdi, [amd_dump_hqd_name]
    call amd_file_exists
    test eax, eax
    jz .nodumphqd
    mov dword [amd_dump_hqd_on], 1
.nodumphqd:
    ; \LLMSCHED = enable the RLC scheduler slot for our queue.
    lea rdi, [amd_sched_name]
    call amd_file_exists
    test eax, eax
    jz .nosched
    mov dword [amd_sched_on], 1
.nosched:
    lea rdi, [amd_wptrsync_name]
    call amd_file_exists
    test eax, eax
    jz .nowptrsync
    mov dword [amd_wptrsync_on], 1
.nowptrsync:
    ; \LLMQOS = add the six QOS/switch bits the working queue has and we lacked.
    lea rdi, [amd_qos_name]
    call amd_file_exists
    test eax, eax
    jz .noqos
    mov dword [amd_qos_on], 1
.noqos:
    ; \LLMCPUCODE = also stream the CP/MEC microcode into the instruction RAMs
    ; ourselves (stages 6-8). Off by default: in PSP mode the kernel deliberately
    ; does not do this, because LOAD_IP_FW already placed the images. Turn it on
    ; to find out which of the two actually makes the MEC answer.
    lea rdi, [amd_cpucode_name]
    call amd_file_exists
    test eax, eax
    jz .nocpucode
    or dword [amd_bringup_ctx+BC_FLAGS], 8
.nocpucode:
    ; \LLMSTOP10/11/12 = bisect: run up to that stage, then report and return.
    lea rdi, [amd_stop10_name]
    call amd_file_exists
    test eax, eax
    jz .ns10
    mov dword [amd_bringup_ctx+BC_STOP_AFTER], 10
    jmp .stops_done
.ns10:
    lea rdi, [amd_stop11_name]
    call amd_file_exists
    test eax, eax
    jz .ns11
    mov dword [amd_bringup_ctx+BC_STOP_AFTER], 11
    jmp .stops_done
.ns11:
    lea rdi, [amd_stop12_name]
    call amd_file_exists
    test eax, eax
    jz .stops_done
    mov dword [amd_bringup_ctx+BC_STOP_AFTER], 12
.stops_done:
    mov dword [amd_bringup_ctx+BC_MAX_CONTEXTS], 8

    ; ---- optional: verify OUR TCO arming without touching the GPU ----
    ; \LLMTCO only. Arm the watchdog for 60 s, read both TCO registers back,
    ; record them, disarm. No spin, so this cannot wedge the board, and no GPU
    ; access, so it cannot be the thing that wedges it either.
    ;
    ; The Linux-side test (bc250-tco-test.sh) proves the FCH timer actually
    ; resets the SoC. It cannot prove that *our* enable sequence - PM index
    ; 0x48/0x4C plus the WDT_CONTROL/COUNT writes - is the one that arms it.
    ; This does, at zero risk, which is the only kind of evidence worth having on
    ; a board with no power cycles left.
    ; \LLMPROBE = diagnostic-only cycle: snapshot the GPU as the firmware left it
    ; and exit. No bring-up, no CP/MEC writes, no queue load - nothing here can
    ; wedge, which matters because the TCO cannot protect a boot (measured).
    ; Writes LLMR8.DAT in the usual record format so report.py decodes it and two
    ; runs can be diffed mechanically.
    ; NOTE this deliberately reads only GLOBAL registers. Per-queue CP_HQD_* reads
    ; with ME1 selected hung the bus once, so they are not part of the probe.
    lea rdi, [amd_probe_flag_name]
    call amd_file_exists
    test eax, eax
    jz .noprobe
    mov edi, 8
    call amd_reg_dump
    mov edi, 0xE0E                    ; marker: probe snapshot written
    call amd_boot_marker
    mov dword [amd_early_done], 1
    mov eax, 1
    jmp .out
.noprobe:

    ; \LLMTCOHOLD = arm the FCH TCO and DO NOT disarm, then hand back to Limine.
    ; Nothing GPU-side runs, so the cycle cannot be what wedges. The point is the
    ; *next* boot: a Linux boot whose amdgpu probe hangs on a half-initialised GPU
    ; then resets itself instead of costing a power cycle (the community logs
    ; document exactly that hang). The guard clears the timer on a good boot.
    lea rdi, [amd_tcohold_name]
    call amd_file_exists
    test eax, eax
    jz .notcohold
    mov edi, AMD_TCOHOLD_SECONDS
    call amd_watchdog_arm
    mov dword [amd_tco_hold], eax     ; 1 = leave it armed on the way out
    ; MEASURED 2026-12-10: the armed timer does NOT survive the reboot. Marker 0xE0D
    ; was written, the deadline passed, and the board never reset - the firmware
    ; reinitialises the FCH TCO during POST. So this cannot protect a Linux boot
    ; whose amdgpu probe hangs, which was its whole purpose. The marker now carries
    ; arm-success | 0x100 so a future run can tell "failed to arm" from "armed, and
    ; did not survive".
    mov esi, eax
    test eax, eax
    jz .hold_failed
    or esi, 0x100
.hold_failed:
    mov edi, 0xE0D
    call amd_boot_marker_val
    mov dword [amd_early_done], 1
    mov eax, 1
    jmp .out
.notcohold:
    lea rdi, [amd_tco_flag_name]
    call amd_file_exists
    test eax, eax
    jz .notco
    mov edi, 60
    call amd_watchdog_arm
    mov rdx, AMD_TCO_BASE
    mov esi, [rdx]                   ; WDT_CONTROL after arming
    mov edi, 0xE0B
    call amd_boot_marker_val
    mov rdx, AMD_TCO_BASE
    mov esi, [rdx+4]                 ; WDT_COUNT after arming
    mov edi, 0xE0C
    call amd_boot_marker_val
    xor edi, edi
    call amd_watchdog_arm
    mov dword [amd_early_done], 1
    mov eax, 1
    jmp .out
.notco:

    mov edi, 0xE8
    call amd_boot_marker
    mov edi, 90
    call amd_watchdog_arm
    test eax, eax
    jz .nowd
    mov edi, 0xEA               ; watchdog armed
    call amd_boot_marker
.nowd:
    lea rdi, [amd_bringup_ctx]
    call amd_gpu_bringup
    mov [amd_bringup_stage], eax ; stage lives in memory: every call below
                                 ; (watchdog, marker) clobbers eax
    xor edi, edi
    call amd_watchdog_arm       ; disarm as soon as the risky part returns
    mov edi, 0xE9
    call amd_boot_marker
    mov dword [amd_early_done], 1
    ; final stage code into the ESP marker as 0xF00n (0xF000 = success), so a
    ; remote cycle reports the real failure stage and not just "reached 0xE9".
    ; The slot our queue was loaded on rides in the marker payload (0 = default
    ; MEC1/pipe0/queue0/vmid0, non-zero = \LLMSLOT alternate
    ; MEC1/pipe0/queue1/vmid0), so a cycle reports both the result and which
    ; ME/pipe/queue/vmid it used. Nothing after this writes \LLMBOOT.DAT, so
    ; the payload survives the cycle.
    mov edi, [amd_bringup_stage]
    or edi, 0xF000
    mov esi, [amd_hqd_slot_packed]
    call amd_boot_marker_val

    ; ---- M2 gate (opt-in, \LLMM2): one AQL kernel + CPU readback ----
    ; Runs only after a clean bring-up (stage 0). amd_m2_smoke leaves its own
    ; evidence: marker 0x8f9 carries the value read back from GPU memory, and
    ; \LLMFAIL.DAT carries a failure code if it did not get that far. It is
    ; deliberately last so its markers are the ones left on the ESP.
    cmp dword [amd_bringup_stage], 0
    jne .no_m2
    lea rdi, [amd_m2_flag_name]
    call amd_file_exists
    test eax, eax
    jz .no_m2
    mov rax, [amd_kern_ptr]
    test rax, rax
    jz .no_m2
    ; The watchdog was disarmed above, before this block - which is why an M2
    ; hang cost a power cycle instead of a reset. Re-arm it around the gate.
    mov edi, 90
    call amd_watchdog_arm
    lea rdi, [amd_gpuvm_desc]
    mov rsi, [amd_kern_ptr]
    mov rdx, [amd_kern_len]
    call amd_m2_smoke
    xor edi, edi
    call amd_watchdog_arm
.no_m2:

    ; log the resulting stage code
    movzx eax, byte [amd_dbg_ascii+0]
    mov al, [amd_bringup_stage]
    add al, '0'
    cmp al, '9'
    jbe .oneDigit
    mov al, '?'
.oneDigit:
    mov [amd_dbg_stage_str+0], al
    lea rdi, [k_amd_dbg_stage]
    call amd_dbg_puts
    say k_amd_dbg_stage
    mov eax, 1
    jmp .out
.nofw:
    lea rdi, [k_amd_dbg_nofw]
    call amd_dbg_puts
    say k_amd_dbg_nofw
    mov dword [amd_early_done], 1
    xor eax, eax
.out:
    cmp dword [amd_tco_hold], 0
    jne .no_disarm              ; \LLMTCOHOLD: the timer must survive the chainload
    xor edi, edi
    call amd_watchdog_arm       ; never leave a watchdog armed for the TUI path
.no_disarm:
    lea rdi, [amd_chain_name]
    call amd_file_exists
    test eax, eax
    jz .nochain
    lea rdi, [amd_limine_name]
    call amd_chainload
.nochain:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

gpu_probe:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    ; Find the AMD BC-250 GPU in pci_list via the HAL matcher
    lea r12,[pci_list]
    mov r13d,[pci_count]
    xor ebx,ebx
.find_gpu:
    cmp ebx,r13d
    jae .no_gpu
    mov eax,[r12+4]
    call gpu_match_pci_id
    test rax,rax
    jnz .found_gpu
    add r12,64
    inc ebx
    jmp .find_gpu
.no_gpu:
    say k_amd_no_gpu
    jmp .done

.found_gpu:
    mov ecx,[r12+4]
    mov [gpu_pci_id],ecx
    lea rsi,[gpu_pci_id_table]
    mov edx,[rax+GPU_PCI_NAME_OFF]
    add rdx,rsi
    mov [gpu_name_ptr],rdx
    mov edx,[rax+GPU_PCI_ARCH_OFF]
    add rdx,rsi
    mov [gpu_arch_ptr],rdx
    mov edx,[rax+GPU_PCI_TDP_OFF]
    add rdx,rsi
    mov [gpu_tdp_ptr],rdx
    mov rax,[r12+8+AMD_MMIO_BAR*8]      ; BAR5 = register window (see above)
    mov [gpu_bar0],rax
    mov rax,[r12+16]                    ; BAR1
    mov [gpu_bar1],rax
    mov rax,[r12+32]                    ; BAR3
    mov [gpu_bar3],rax
    mov rax,[r12+8]                     ; BAR0 = framebuffer aperture
    mov [amd_fb_bar],rax

    ; Enable PCI Memory Space (bit 1) + Bus Master (bit 2) via ECAM
    mov r15,[gpu_ecam]
    test r15,r15
    jz .bar0_regs
    mov ax,[r15+4]
    or ax,0x0006
    mov [r15+4],ax
    movzx esi,word [r15+4]
    lea rdi,[k_amd_pci_cmd]
    call amd_field_reg
    call nl

.bar0_regs:
    mov r14,[gpu_bar0]
    amd_show64 k_amd_bar0,r14
    amd_show64 k_amd_bar1,[amd_fb_bar]
    amd_show64 k_amd_bar3,[gpu_bar3]
    call nl

    ; Bind the MMIO layer and probe the shader-array (CU/WGP) configuration.
    mov rdi,r14
    call amd_mmio_init
    lea rdi,[amd_cu_info]
    call amd_detect_cu_config

    amd_show32 k_amd_cc,[amd_cu_info+AMD_CU_RAW_CC]
    amd_show32 k_amd_spi,[amd_cu_info+AMD_CU_SPI_ALL]
    amd_show32 k_amd_rlc,[amd_cu_info+AMD_CU_RLC_AON]
    call nl
    amd_show32 k_amd_cu_enum,[amd_cu_info+AMD_CU_ENUM_CU]
    amd_show32 k_amd_cu_disp,[amd_cu_info+AMD_CU_DISPATCH_CU]
    call nl

    ; Telemetry: die temperature + GRBM status
    call driver_query_telemetry
    amd_show32 k_amd_temp,[hud_temp_c]
    mov edi,AMD_MM_GRBM_STATUS
    call amd_rreg32
    mov esi,eax
    lea rdi,[k_amd_grbm]
    call amd_field_reg
    call nl

    ; Advise the operator when the driver is not enumerating all 40 CUs.
    mov eax,[amd_cu_info+AMD_CU_DISPATCH_CU]
    cmp eax,40
    jne .done
    mov eax,[amd_cu_info+AMD_CU_ENUM_CU]
    cmp eax,40
    je .full40
    say k_amd_cu_mismatch
    jmp .done
.full40:
    say k_amd_cu_full

    ; ---- GPU bring-up (only if AMD_FW.BIN was staged) ----
    cmp dword [amd_early_done],0
    jne .done
    mov rax,[amd_fw_ptr]
    test rax,rax
    jz .done
    mov rdi,rax
    lea rsi,[amd_bringup_ctx]
    call amd_build_ctx
    test eax,eax
    jz .done
    ; allocate the queue structures (identity-mapped => VA == CPU ptr)
    mov rdi,2048
    xor esi,esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_MQD_CPU],rax
    mov [amd_bringup_ctx+BC_MQD_VA],rax
    mov rdi,4096
    xor esi,esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_RING_VA],rax
    mov dword [amd_bringup_ctx+BC_RING_SIZE],4096
    mov rdi,2048
    xor esi,esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_EOP_VA],rax
    mov rdi,4096
    xor esi,esi
    call driver_alloc
    mov [amd_bringup_ctx+BC_RPTR_VA],rax
    mov rdi,[amd_gpuvm_desc]
    mov [amd_bringup_ctx+BC_PDB_VA],rdi
    lea rdi,[amd_gpuvm_desc]
    mov [amd_bringup_ctx+BC_GUVM_DESC],rdi
    mov dword [amd_bringup_ctx+BC_FLAGS],1
    mov dword [amd_bringup_ctx+BC_MAX_CONTEXTS],8
    lea rdi,[amd_bringup_ctx]
    call amd_gpu_bringup
    mov [amd_bringup_stage],eax
    mov esi,eax
    lea rdi,[k_amd_bringup]
    call amd_field_reg
    call nl
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
