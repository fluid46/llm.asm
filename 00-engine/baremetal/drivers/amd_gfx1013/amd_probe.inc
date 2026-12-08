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
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
