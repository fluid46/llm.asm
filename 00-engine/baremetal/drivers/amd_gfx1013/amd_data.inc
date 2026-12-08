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
k_amd_early:       db `AMD0 early: enter`,13,10,0
k_mk_open:   db `AMD0 marker open=`,0
k_mk_write:  db `AMD0 marker write=`,0
k_amd_snp_on:      db `AMD0 snp=1 (udp debug live)`,13,10,0
k_amd_snp_off:     db `AMD0 snp=0 (no firmware NIC)`,13,10,0
k_amd_dbg_found:   db `AMD0 gpu found`,13,10,0
k_amd_dbg_nogpu:   db `AMD0 no gfx1013 present`,13,10,0
k_amd_dbg_cu:      db `AMD0 CU probe done`,13,10,0
k_amd_dbg_nopool:  db `AMD0 pool alloc failed`,13,10,0
k_amd_dbg_nofw:    db `AMD0 no AMD_FW.BIN staged`,13,10,0
k_amd_dbg_stage:   db `AMD0 bringup stage=X`,13,10,0
amd_dbg_stage_str  equ (k_amd_dbg_stage + 21)
amd_dbg_ascii:     db 0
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

; --- SNP debug channel (amd_dbg.inc) ---
align 8, db 0
amd_dbg_snp_guid:
    dd 0xA19832B9
    dw 0xAC25
    dw 0x11D3
    db 0x9A,0x2D,0x00,0x90,0x27,0x3F,0xC1,0x4D

align 8, db 0
amd_marker_name:
    dw __utf16__(`\LLMBOOT.DAT`),0

align 8, db 0
amd_oneshot_name:
    dw __utf16__(`\AMDONESHOT`),0
amd_bootorder_name:
    dw __utf16__(`BootOrder`),0
amd_global_guid:
    dd 0x8BE4DF61
    dw 0x93CA
    dw 0x11D2
    db 0xAA,0x0D,0x00,0xE0,0x98,0x03,0x2B,0x8C
amd_bootorder_data:
    dw 0x0004, 0x0003, 0x0001, 0x0000

align 8, db 0
amd_chain_name:
    dw __utf16__(`\LLMCHAIN`),0
amd_limine_name:
    dw __utf16__(`\EFI\LIMINE\LIMINE_X64.EFI`),0
amd_limine_name2:
    dw __utf16__(`\LIMINE\LIMINE_X64.EFI`),0
amd_limine_name3:
    dw __utf16__(`\limine\limine_x64.efi`),0
amd_limine_name4:
    dw __utf16__(`\EFI\BOOT\BOOTX64.EFI`),0
align 8, db 0
amd_chain_paths:
    dq amd_limine_name, amd_limine_name2, amd_limine_name3, amd_limine_name4, 0
