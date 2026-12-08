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
    xor ebx, ebx                     ; id = 0..4 -> pfp,me,ce,mec,rlc
.ids:
    cmp ebx, 5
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
    call hex
    call nl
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
    pop r13
    pop r12
    pop rbx
    ret


; ----------------------------------------------------------------------------
; amd_watchdog_arm(edi = seconds) -> eax = 1 armed / 0 unsupported
; EFI SetWatchdogTimer (BootServices +0x100). A wedged MMIO read stalls the CPU
; with no software timeout possible, so the platform watchdog is the only way an
; unattended bring-up cycle recovers by itself. 0 disarms.
; ----------------------------------------------------------------------------
api amd_watchdog_arm
    mov rax, [bs]
    mov rax, [rax+0x100]
    test rax, rax
    jz .unsup
    xor esi, esi                 ; WatchdogCode 0 = reset via reset system
    xor edx, edx                 ; DataSize
    xor ecx, ecx                 ; WatchdogData
    call efi_call
    test rax, rax
    js .unsup
    mov eax, 1
    ret
.unsup:
    xor eax, eax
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

; ----------------------------------------------------------------------------
; amd_oneshot_exit() - if \AMDONESHOT exists: mark that we should reset on the
; way out. The firmware BootOrder is never touched: the one-shot selection lives
; in Limine (BLI LoaderEntryOneShot), which erases it when it consumes it.
; ----------------------------------------------------------------------------
api amd_oneshot_armed
    lea rdi, [amd_oneshot_name]
    jmp amd_file_exists

; Restore BootOrder to Linux-first immediately (so a hang/power-cycle still
; lands on Linux), and mark that we should reset on the way out.
; Restore BootOrder to Linux-first. No volume needed, so it can run at image
; entry - before anything that can fail and wedge the machine.
api amd_oneshot_disarm
    call amd_oneshot_armed
    test eax, eax
    jz .ret
    mov dword [amd_oneshot_pending], 1
.ret:
    ret

api amd_oneshot_reset
    cmp dword [amd_oneshot_pending], 0
    je .ret
    ; Reset back to the firmware boot manager. BootOrder is left alone (Linux
    ; first), so the next boot lands on Limine -> Linux by itself.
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
    call amd_oneshot_disarm
    ; chainload debug mode: only if \LLMCHAIN exists on the ESP
    lea rdi, [amd_chain_name]
    call amd_file_exists
    test eax, eax
    jnz .chainmode
    jmp .normalmode
.chainmode:
    lea rdi, [amd_oneshot_name]
    call amd_file_exists
    test eax, eax
    jz .chain_now
    lea rdi, [amd_oneshot_name]
    call amd_file_delete
    call amd_dbg_init
    jmp .do_bringup
.chain_now:
    lea rdi, [amd_limine_name]
    call amd_chainload
    xor eax, eax
    jmp .out
.normalmode:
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
    mov rax, [r12+8]
    mov [gpu_bar0], rax
    mov rax, [r12+16]
    mov [gpu_bar1], rax
    mov rax, [r12+32]
    mov [gpu_bar3], rax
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

    ; 4. bring-up pool: 512 KiB from boot services
    xor edi, edi
    mov esi, 2
    mov edx, 128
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
    ; queue pool = second 256 KiB
    mov rax, [amd_pool_pa]
    add rax, 0x40000
    mov [m2_vram_base], rax
    mov [m2_vram_cur], rax
    add rax, 0x40000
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
    mov dword [amd_bringup_ctx+BC_MAX_CONTEXTS], 8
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
    xor edi, edi
    call amd_watchdog_arm       ; disarm as soon as the risky part returns
    mov edi, 0xE9
    call amd_boot_marker
    mov [amd_bringup_stage], eax
    mov dword [amd_early_done], 1
    ; final stage code into the ESP marker as 0xF00n (0xF000 = success), so a
    ; remote cycle reports the real failure stage and not just "reached 0xE9"
    mov edi, eax
    or edi, 0xF000
    call amd_boot_marker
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
    xor edi, edi
    call amd_watchdog_arm       ; never leave a watchdog armed for the TUI path
    lea rdi, [amd_chain_name]
    call amd_file_exists
    test eax, eax
    jz .nochain
    lea rdi, [amd_limine_name]
    call amd_chainload
.nochain:
    call amd_oneshot_reset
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
    mov rax,[r12+8]                     ; BAR0
    mov [gpu_bar0],rax
    mov rax,[r12+16]                    ; BAR1
    mov [gpu_bar1],rax
    mov rax,[r12+32]                    ; BAR3
    mov [gpu_bar3],rax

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
    amd_show64 k_amd_bar1,[gpu_bar1]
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
