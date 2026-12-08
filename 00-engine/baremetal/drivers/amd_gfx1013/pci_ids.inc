; ============================================================================
; drivers/amd_gfx1013/pci_ids.inc - Supported AMD Cyan Skillfish (gfx1013) SKUs
;
; Follows the 24-byte PIC-safe entry layout in baremetal/hal/gpu_ops.inc.
; flags: bit 0 = requires GSP (NVIDIA only), bit 1 = datacenter/no-display.
; ============================================================================

%macro AMD_SKU 5
    dd ((%2 << 16) | %1)
    dd %3
    dd (%4 - gpu_pci_id_table)
    dd (k_arch_gfx1013 - gpu_pci_id_table)
    dd (%5 - gpu_pci_id_table)
    dd 0
%endmacro

align 8, db 0
gpu_pci_id_table:
    ; host bridge 1022:13FE, GPU function 1002:13FE (AMD BC-250 blade, Cyan Skillfish)
    AMD_SKU 0x1002, 0x13fe, 2, k_sku_bc250, k_tdp_bc250
    dd 0, 0, 0, 0, 0, 0

k_sku_bc250:   db ` GPU 0 :: AMD BC-250 Cyan Skillfish `,0
k_arch_gfx1013: db `ARCH : RDNA1 gfx1013 | 40CU/8C unlocked`,0
k_tdp_bc250:   db `(SHARED 16 GB GDDR6 | ~350 GB/s)`,0
