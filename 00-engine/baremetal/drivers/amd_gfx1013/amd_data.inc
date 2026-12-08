; ============================================================================
; drivers/amd_gfx1013/amd_data.inc - console strings for the AMD gfx1013 driver
; Included from loader.asm inside the image data region (AMD target only).
; ============================================================================

k_amd_no_gpu:      db `NO AMD CYAN SKILLFISH (1002:13FE) GPU FOUND`,0
k_amd_pci_cmd:     db `AMD PCI CMD=`,0
k_amd_bar0:        db `AMD BC-250 BAR0=`,0
k_amd_bar1:        db ` BAR1=`,0
k_amd_bar3:        db ` BAR3=`,0
k_amd_cc:          db `CC_GC_SHADER_ARRAY_CONFIG=`,0
k_amd_spi:         db ` SPI_WGP_MASK=`,0
k_amd_rlc:         db ` RLC_AON_WGP_MASK=`,0
k_amd_cu_enum:     db `ENUM_CU=`,0
k_amd_cu_disp:     db ` DISPATCH_CU=`,0
k_amd_temp:        db `TEMP_C=`,0
k_amd_grbm:        db ` GRBM_STATUS=`,0
k_amd_cu_full:     db `*** 40 CU ACTIVE (enumeration + SPI dispatch) ***`,0
k_amd_bringup:     db `GPU BRINGUP STAGE (0=ok)=`,0
k_amd_cu_mismatch: db `WARN: 40 CU dispatchable but driver enumerates fewer; set amdgpu.bc250_cc_write_mode=3`,0

; --- pseudo manifest entry consumed by loader load_file (size 0 = any) ---
align 8, db 0
amd_fw_entry:
    dd 0
    dd 0
    dq 0
    dw __utf16__(`AMD_FW.BIN`),0
    align 8, db 0
amd_kern_entry:
    dd 0
    dd 0
    dq 0
    dw __utf16__(`KERNELS.BIN`),0
    align 8, db 0
