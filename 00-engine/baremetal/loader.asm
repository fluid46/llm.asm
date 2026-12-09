%include "efi_header.inc"
%define EFI_ERROR 0x8000000000000000
%define UC_BITS 0x18
%define WC_BITS 0x80
%define HIGH_TEST 0x0000123400000000
%define HIGH_FB 0x0000222200000000

; rax = firmware function, remaining arguments in SysV order.
efi_call:
    push rbp
    mov rbp,rsp
    and rsp,-16
    sub rsp,48
    mov [rsp+32],r8
    mov [rsp+40],r9
    mov r9,rcx
    mov r8,rdx
    mov rdx,rsi
    mov rcx,rdi
    call rax
    leave
    ret
%macro boot_call 1
    mov rax,[bs]
    mov rax,[rax+%1]
    call efi_call
%endmacro
%macro checked 0
    test rax,rax
    js fail
%endmacro
%macro say 1
    lea rdi,[rel %1]
    call puts
%endmacro
%macro field 2
    say %1
    mov rax,%2
    call hex
%endmacro
entry:
    cld
    mov [entry_stack],rsp
    mov [handle],rcx
    mov [system_table],rdx
    mov rax,[rdx+96]
    mov [bs],rax
    call serial_init
%ifdef GPU_TARGET_GFX1013
    ; One-shot AMD image, chainloaded by Limine (BLI LoaderEntryOneShot is
    ; consumed by Limine, so the next boot is the normal default entry): the
    ; firmware BootOrder is never touched. Arm the platform watchdog before the
    ; first call that can fail, because fault paths hlt and the GPU work can
    ; wedge an MMIO read with no software timeout possible.
    mov edi,60
    call amd_watchdog_arm
%endif
    say welcome
    lea rax,[entry]
    cmp [data_page],rax
    jne fail
    say k_image
    lea rax,[image]
    call hex
    call nl
    mov rdi,[handle]
    lea rsi,[loaded_guid]
    lea rdx,[protocol]
    boot_call 152
    checked
    mov rdi,[protocol]
    mov rdi,[rdi+24]
    lea rsi,[fs_guid]
    lea rdx,[protocol]
    boot_call 152
    checked
    mov rdi,[protocol]
    lea rsi,[volume]
    mov rax,[rdi+8]
    call efi_call
    checked
%ifdef QWEN35_ENGINE
%ifndef GPU_TARGET_GFX1013
    call load_qwen35_payloads
%else
    mov edi, 0xE0
    call amd_boot_marker
    call amd_stage_firmware
%endif
%else
    call find_payload_volume
    lea r12,[manifest]
    lea r13,[payloads]
    mov ebx,2
.next_file:
%ifdef FAST_DEV
    cmp ebx,2
    je .skip_file
%endif
    call load_file
.skip_file:
    ; Each manifest entry includes a variable-length UTF-16 name.
    lea r12,[r12+16]
.name_end:
    add r12,2
    cmp word [r12-2],0
    jne .name_end
    add r12,7
    and r12,-8
    add r13,16
    dec ebx
    jnz .next_file
    mov rdi,[volume]
    mov rax,[rdi+16]
    call efi_call
    checked
%endif
    lea rdi,[gop_guid]
    xor esi,esi
    lea rdx,[protocol]
    boot_call 320
    checked
    mov rax,[protocol]
    mov rax,[rax+24]
    mov rdx,[rax+24]
    mov [fb],rdx
    mov rcx,[rax+32]
    mov [fb_size],rcx
    mov rax,[rax+8]
    mov edx,[rax+4]
    mov [width],edx
    mov edx,[rax+8]
    mov [height],edx
    mov edx,[rax+12]
    cmp edx,2
    ja fail
    mov [pixel_format],edx
    movdqu xmm0,[rax+16]
    movdqu [masks],xmm0
    mov dword [foreground],0x00ffffff
    cmp dword [pixel_format],2
    jne .color
    mov edx,[masks]
    or edx,[masks+4]
    or edx,[masks+8]
    jz fail
    mov [foreground],edx
.color:
    mov edx,[rax+32]
    mov [stride],edx
    cmp edx,[width]
    jb fail
    cmp dword [width],8
    jb fail
    cmp dword [height],8
    jb fail
    mov eax,[height]
    mul rdx
    mov r8,rax
    shr r8,62
    jnz fail
    shl rax,2
    cmp rax,rcx
    ja fail
    call discover_acpi
    mov dword [m0_stage],1
    call scan_pci
    mov dword [m0_stage],2
    call read_bar_resources
%ifdef GPU_TARGET_GFX1013
    mov dword [m0_stage],13
    call amd_early_init
%endif
    call report_pci
    ; Allocate page tables before the final memory-map transaction.
    xor edi,edi
    mov esi,2
    mov edx,4096
    lea rcx,[pt_base]
    boot_call 40
    checked
    xor edi,edi
    xor esi,esi
    lea rdx,[map_key]
    lea rcx,[desc_size]
    lea r8,[desc_version]
    lea rdi,[map_len]
    boot_call 56
    mov rcx,EFI_ERROR+5
    cmp rax,rcx
    jne fail
.grow_map:
    mov rdx,[map_len]
    add rdx,16384+4095
    jc fail
    and rdx,-4096
    mov [map_capacity],rdx
    shr rdx,12
    xor edi,edi
    mov esi,2
    lea rcx,[map_ptr]
    boot_call 40
    checked
.retry:
    mov rax,[map_capacity]
    mov [map_len],rax
    lea rdi,[map_len]
    mov rsi,[map_ptr]
    lea rdx,[map_key]
    lea rcx,[desc_size]
    lea r8,[desc_version]
    boot_call 56
    mov rcx,EFI_ERROR+5
    cmp rax,rcx
    je .grow_map
    checked
    mov rdi,[handle]
    mov rsi,[map_key]
    ; Deterministically exercise OVMF's real invalid-key return once.
    cmp byte [retry_seen],0
    jne .exit
    xor rsi,1
.exit:
    mov dword [m0_stage],4
    boot_call 232
    mov rcx,EFI_ERROR+2
    cmp rax,rcx
    jne .exited
    inc byte [retry_seen]
    jz fail
    jmp .retry
.exited:
    checked
    cli
    lea rsp,[stack_top]
    mov dword [m0_stage],5
    call install_descriptors
    mov dword [m0_stage],6
    call setup_cpu
    mov dword [m0_stage],7
    call build_tables
    mov dword [m0_stage],8
    call install_pat
    say survived
    field k_retry,[retry_seen]
    call nl
    mov dword [m0_stage],9
    call report_acpi
    mov dword [m0_stage],10
    call report_gop
    mov dword [m0_stage],11
    call init_allocator
    call clear_screen
    mov byte [draw_enabled],1
    say console_ready
%ifndef QWEN35_ENGINE
    call net_stack_init
%endif
    mov dword [m0_stage],12
    call gpu_probe
    cmp byte [net_up],0
    jne .enter_shell
    call net_stack_init
.enter_shell:
    jmp shell
fail:
    push rax
    say failure
    pop rax
    call hex
    say k_stage
    mov eax,[m0_stage]
    call hex
    call nl
%ifdef GPU_TARGET_GFX1013
    ; the entry watchdog is armed: halt here and let the platform reset, which
    ; boots Linux because BootOrder was restored at entry
%endif
halt:
    cli
    hlt
    jmp halt

; Check whether current [volume] has MODEL.DAT; if not (e.g. fast 2-disk boot),
; scan all EFI SimpleFileSystem handles to find the volume carrying MODEL.DAT.
find_payload_volume:
    mov rdi,[volume]
    lea rsi,[file_handle]
    lea rdx,[manifest+16]
    mov ecx,1
    xor r8d,r8d
    mov rax,[rdi+8]
    call efi_call
    test rax,rax
    js .scan_fs
    mov rdi,[file_handle]
    mov rax,[rdi+16]
    call efi_call
    ret
.scan_fs:
    mov rdi,[volume]
    mov rax,[rdi+16]
    call efi_call
    mov edi,2                       ; ByProtocol
    lea rsi,[fs_guid]
    xor edx,edx
    lea rcx,[fs_count]
    lea r8,[fs_handles]
    boot_call 312                   ; LocateHandleBuffer
    checked
    xor ebx,ebx
.try_h:
    cmp rbx,[fs_count]
    jae fail
    mov rax,[fs_handles]
    mov rdi,[rax+rbx*8]
    lea rsi,[fs_guid]
    lea rdx,[protocol]
    boot_call 152                   ; HandleProtocol
    test rax,rax
    js .next_h
    mov rdi,[protocol]
    lea rsi,[volume]
    mov rax,[rdi+8]                 ; OpenVolume
    call efi_call
    test rax,rax
    js .next_h
    mov rdi,[volume]
    lea rsi,[file_handle]
    lea rdx,[manifest+16]
    mov ecx,1
    xor r8d,r8d
    mov rax,[rdi+8]                 ; Open
    call efi_call
    test rax,rax
    js .close_vol
    mov rdi,[file_handle]
    mov rax,[rdi+16]
    call efi_call
    ret
.close_vol:
    mov rdi,[volume]
    mov rax,[rdi+16]
    call efi_call
.next_h:
    inc rbx
    jmp .try_h

load_file:
    mov rdi,[volume]
    lea rsi,[file_handle]
    lea rdx,[r12+16]
    mov ecx,1
    xor r8d,r8d
    mov rax,[rdi+8]
    call efi_call
    checked
    mov qword [io_len],512
    mov rdi,[file_handle]
    lea rsi,[file_info_guid]
    lea rdx,[io_len]
    lea rcx,[file_info]
    mov rax,[rdi+64]
    call efi_call
    checked
    mov r14,[file_info+8]
    cmp qword [r12+8],0
    je .size_ok                 ; 0 = accept any size (AMD_FW.BIN)
    cmp r14,[r12+8]
    jne .bad_size
.size_ok:
    mov [r13+8],r14
    mov rdx,r14
    add rdx,4095
    jc fail
    shr rdx,12
    xor edi,edi
    mov esi,2
    mov rcx,r13
    boot_call 40
    checked
    mov r15,[r13]
    add r14,r15
    jc fail
.read:
    mov rcx,r14
    sub rcx,r15
    jz .done
    mov eax,65536
    cmp rcx,rax
    cmova rcx,rax
    mov [io_len],rcx
    mov [requested],rcx
    mov rdi,[file_handle]
    lea rsi,[io_len]
    mov rdx,r15
    mov rax,[rdi+32]
    call efi_call
    checked
    mov rax,[io_len]
    test rax,rax
    jz .bad_read
    cmp rax,[requested]
    ja .bad_read
    add r15,rax
    jmp .read
.done:
    mov rdi,[file_handle]
    mov rax,[rdi+16]
    call efi_call
    checked
    cmp dword [r12],0
    jne .verify
    ret                              ; magic 0 = unchecked payload (AMD files)
.verify:
    mov rsi,[r13]
    mov eax,[rsi]
    cmp eax,[r12]
    jne .bad_magic
    mov rcx,[r13+8]
    call crc32
    cmp eax,[r12+4]
    jne .bad_crc
    mov rdi,[r13]
    mov rsi,[r13+8]
    cmp dword [r12],'ASML'
    jne .elf
    call check_model
    say k_model
    jmp .log
.elf:
    lea rdx,[fw_ranges]
    call fw_sections
    test eax,eax
    jz fail
    say k_firmware
.log:
    field k_bytes,[r13+8]
    say k_crc
    mov eax,[r12+4]
    call hex
    call nl
    ret

.bad_crc:
    push rax
    say k_crc_fail
    pop rax
    call hex
    say k_expected
    mov eax,[r12+4]
    call hex
    call nl
    jmp halt
.bad_size:
    say k_bad_size
    jmp halt
.bad_magic:
    say k_bad_magic
    jmp halt
.bad_read:
    say k_bad_read
    jmp halt

; ASML v2: bound ordered, aligned major sections and the entire layer span.
check_model:
    cmp rsi,128
    jb fail
    cmp dword [rdi+4],2
    jne fail
    cmp [rdi+104],rsi
    jne fail
    test byte [rdi+60],4
    jz fail
    mov rcx,[rdi+64]
    cmp rcx,128
    jb fail
    mov rax,[rdi+72]
    cmp rax,rcx
    jbe fail
    or rcx,rax
    mov rdx,[rdi+80]
    cmp rdx,rax
    jbe fail
    or rcx,rdx
    or rcx,[rdi+88]
    or rcx,[rdi+96]
    test ecx,63
    jnz fail
    mov eax,[rdi+16]
    test eax,eax
    jz fail
    mul qword [rdi+88]
    test rdx,rdx
    jnz fail
    add rax,[rdi+80]
    jc fail
    cmp rax,[rdi+96]
    ja fail
    mov eax,[rdi+8]
    shl rax,2
    add rax,[rdi+96]
    jc fail
    cmp rax,rsi
    ja fail
    ret

%include "crc32.inc"

%include "discovery.inc"
%include "runtime.inc"
%include "console.inc"
%define GUEST 1
%include "hal/gpu_ops.inc"
%include "hal/net_ops.inc"
%ifdef QWEN35_ENGINE
%include "hal/llm_ops.inc"
%include "os/theme.inc"
%endif
%include "drivers/net_e1000/e1000.inc"
%include "drivers/net_rtl8168h/rtl8168h.inc"
%include "net/eth_arp.inc"
%include "net/ipv4_icmp.inc"
%include "net/udp_dhcp.inc"
%include "net/tcp.inc"
%include "net/http_openai.inc"
%ifndef GPU_TARGET_GFX1013
%include "drivers/nvidia_ga10x/r610_rpc.asm"
%include "drivers/nvidia_ga10x/radix3.asm"
%include "drivers/nvidia_ga10x/vbios_fwsec.asm"
%include "drivers/nvidia_ga10x/gmmu_v2.asm"
%include "drivers/nvidia_ga10x/ga10x_probe.inc"
%include "drivers/nvidia_ga10x/ga10x_m1.inc"
%include "drivers/nvidia_ga10x/ga10x_m2.inc"
%else
%include "drivers/amd_gfx1013/amd_mmio.asm"
%include "drivers/amd_gfx1013/amd_gpuvm.asm"
%include "drivers/amd_gfx1013/amd_hal.asm"
%include "drivers/amd_gfx1013/amd_fw.asm"
%include "drivers/amd_gfx1013/amd_cp.asm"
%include "drivers/amd_gfx1013/amd_rlc.asm"
%include "drivers/amd_gfx1013/amd_psp.asm"
%include "drivers/amd_gfx1013/amd_lowmem.asm"
%include "drivers/amd_gfx1013/amd_vm.asm"
%include "drivers/amd_gfx1013/amd_aql.asm"
%include "drivers/amd_gfx1013/amd_m2.asm"
%include "drivers/amd_gfx1013/amd_bringup.asm"
%include "drivers/amd_gfx1013/amd_dbg.inc"
%include "drivers/amd_gfx1013/amd_probe.inc"
%include "drivers/amd_gfx1013/amd_compat.inc"
%endif
%ifdef QWEN35_ENGINE
%include "ui/tui_hud.inc"
%include "os/chat_families.inc"
%include "os/tiny_c.inc"
%include "os/app_fs.inc"
%include "os/wm_split.inc"
%include "os/agent_harness.inc"
%ifndef GPU_TARGET_GFX1013
%include "drivers/nvidia_ga10x/ga10x_qwen35.inc"
%endif
%else
%ifndef GPU_TARGET_GFX1013
%include "drivers/nvidia_ga10x/ga10x_m3.inc"
%endif
%endif
%ifndef GPU_TARGET_GFX1013
%include "tests/shared.inc"
%endif
align 4096, db 0
reloc_page:
    dd data_page,12
    dw 0xa000,0
align 4096, db 0
data_page:
    dq PREFERRED_BASE+entry
align 8,db 0
manifest:
%include "build/manifest.inc"
%include "data.inc"
%ifdef GPU_TARGET_GFX1013
%include "drivers/amd_gfx1013/amd_data.inc"
%endif
%include "build/ga102_blobs.inc"
align 512, db 0
data_end:
absolute data_end
%imacro reserve_align 1
    resb (-($-image)) & (%1-1)
%endmacro
reserve_align 4096
%include "state.inc"
reserve_align 4096
virtual_end:
