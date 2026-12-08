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
    inc ebx
    jmp .ids
.done:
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
    mov qword [amd_marker_rec+8], 0x2026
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

api amd_early_init
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; 0. marker + debug channel
    mov edi, 0xE1
    call amd_boot_marker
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

    ; 3. CU/WGP configuration
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    lea rdi, [k_amd_dbg_cu]
    call amd_dbg_puts
    say k_amd_dbg_cu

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
    mov rax, [amd_fw_ptr]
    test rax, rax
    jz .nofw
    mov rdi, rax
    lea rsi, [amd_bringup_ctx]
    call amd_build_ctx
    test eax, eax
    jz .nofw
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
    lea rdi, [amd_bringup_ctx]
    call amd_gpu_bringup
    mov [amd_bringup_stage], eax
    mov dword [amd_early_done], 1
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
