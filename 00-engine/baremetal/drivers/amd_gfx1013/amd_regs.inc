; ============================================================================
; drivers/amd_gfx1013/amd_regs.inc - gfx1013 (Cyan Skillfish, GC 10.1.3) regmap
;
; PROVENANCE (all numbers verified, not guessed):
;   * IP block base addresses are read from the live AMD BC-250 IP_DISCOVERY
;     table   (umr --dump-discovery-table, board 1002:13fe, GC major.min.rev 10.1.3):
;         GC=0x1260  THM=0x16600  HDP=0x0f20  MMHUB=0x1a000
;         OSSSYS=0x10a0  SMUIO=0x16800  SDMA0/1=0x1260 (seg1 0xa000, seg2 0x2402c00)
;   * Local register offsets are from the upstream kernel header
;     include/asic_reg/gc/gc_10_1_0_offset.h (gfx10.1 register set; 10.1.3 reuses it).
;   * Absolute MMIO dword offset = base + local.  e.g. CC_GC_SHADER_ARRAY_CONFIG
;     = 0x1260 + 0x100f = 0x226f, which matches the community tooling's "0x0226f".
;   * Byte offset from BAR0 = dword offset * 4.
;
; All values below are MMIO *dword* offsets (amdgpu's RREG32 index space).
; ============================================================================

%ifndef AMD_GFX1013_REGS_INC
%define AMD_GFX1013_REGS_INC

; Standalone assembly (nasm -f elf64 for libgpu.so) needs 64-bit mode and a
; `global` declaration for each exported entry. In the GUEST (UEFI loader)
; build the loader already set bits 64 and the symbols are plain labels, so
; mirror the NVIDIA r610_structs.inc `api` macro exactly.
%ifndef GUEST
bits 64
default rel
%endif
%ifnmacro api
%macro api 1
%ifndef GUEST
    global %1
%endif
%1:
%endmacro
%endif

; --- IP block bases (dwords), from live IP_DISCOVERY ---
; PCI BAR that holds the register window (not a register). amdgpu_device.c maps
; rmmio from pci_resource_start(pdev, 5) for every asic >= CHIP_BONAIRE; BAR0 is
; the framebuffer aperture and BAR2 the doorbell/other window.
%define AMD_MMIO_BAR          5

%define AMD_GC_BASE_DW        0x1260   ; GC base_address[0] (segment 0)
%define AMD_GC_SEG1_DW        0xa000   ; GC base_address[1] (segment 1)
%define AMD_GC_SEG2_DW        0x2402c00 ; GC base_address[2] (segment 2)
%define AMD_THM_BASE_DW       0x16600
%define AMD_HDP_BASE_DW       0x0f20
%define AMD_MMHUB_BASE_DW     0x1a000
%define AMD_OSSSYS_BASE_DW    0x10a0
%define AMD_SMUIO_BASE_DW     0x16800

; --- GC local offsets (gc_10_1_0_offset.h) ---
%define AMD_LOC_CC_GC_SHADER_ARRAY_CONFIG     0x100f
%define AMD_LOC_CC_GC_SHADER_ARRAY_CONFIG_GEN0 0x100b
%define AMD_LOC_GC_USER_SHADER_ARRAY_CONFIG   0x1010
%define AMD_LOC_SPI_PG_ENABLE_STATIC_WGP_MASK 0x1277
%define AMD_LOC_RLC_PG_ALWAYS_ON_WGP_MASK     0x4c53
%define AMD_LOC_GRBM_STATUS                   0x0da4
%define AMD_LOC_GRBM_STATUS2                  0x0da2
; GRBM_CNTL: READ_TIMEOUT is bits [31:24]; gfx_v10_0_constants_init() sets 0xff.
; With the reset value 0 the CP's reads never time out, so a CP fault stalls
; the bus instead of reporting - it must be programmed before CP enable.
%define AMD_LOC_GRBM_CNTL                     0x0da0
%define AMD_LOC_GRBM_GFX_INDEX                0x2200
%define AMD_LOC_RLC_CNTL                      0x4c00
%define AMD_LOC_RLC_PG_CNTL                   0x4c43
%define AMD_LOC_RLC_GPM_STAT                  0x4e6e
; Shader memory model (gfx_v10_0_constants_init / init_interrupt for KFD VMIDs).
; SH_MEM_CONFIG = 0xC00C: ADDRESS_MODE_64(0), ALIGNMENT_MODE_UNALIGNED(3<<2),
; RETRY_MODE_ALL(0<<12), INITIAL_INST_PREFETCH(3<<14). Prefetch mode 0 is not
; supported and can hang certain code patterns (amd-gfx 2019-07 patch).
; SH_MEM_BASES = DEFAULT_SH_MEM_BASES 0x6000 in both halves.
%define AMD_LOC_SH_MEM_BASES                  0x10aa
%define AMD_LOC_SH_MEM_CONFIG                 0x10ad
%define AMD_LOC_GRBM_GFX_CNTL                 0x0dc2
%define AMD_LOC_GB_ADDR_CONFIG                0x13de
%define AMD_LOC_CP_MEC_CNTL                   0x0e2d
%define AMD_LOC_CP_STAT                        0x0f40
; CP_HQD_ACTIVE is in the HQD block at GC local 0x1fab (absolute 0x320b). This
; define used to read 0x0e77, which is not any gfx10.1 register; it was dead (the
; HQD code uses its own AMD_CP_HQD_ACTIVE in amd_vm.asm), so it never hurt, and
; tests/reg_offsets.py only caught it once it checked local offsets too.
%define AMD_LOC_CP_HQD_ACTIVE                 0x1fab
; CP_HQD_DEQUEUE_REQUEST is also in the HQD block (GC local 0x1fc1, index 24
; of the 56-dword window): bit 0 = DEQUEUE_REQ (DRAIN_PIPE), bit 4 = IQ_REQ_PEND
; (read-only, request pending). gfx10.1 local offset from gc_10_1_0_offset.h;
; verified by tests/reg_offsets.py against the live IP discovery table.
%define AMD_LOC_CP_HQD_DEQUEUE_REQUEST        0x1fc1
%define AMD_MM_CP_HQD_DEQUEUE_REQUEST         (AMD_GC_BASE_DW + AMD_LOC_CP_HQD_DEQUEUE_REQUEST)

; --- GC absolute (dwords) ---
%define AMD_MM_CC_GC_SHADER_ARRAY_CONFIG      (AMD_GC_BASE_DW + AMD_LOC_CC_GC_SHADER_ARRAY_CONFIG)
%define AMD_MM_CC_GC_SHADER_ARRAY_CONFIG_GEN0 (AMD_GC_BASE_DW + AMD_LOC_CC_GC_SHADER_ARRAY_CONFIG_GEN0)
%define AMD_MM_GC_USER_SHADER_ARRAY_CONFIG    (AMD_GC_BASE_DW + AMD_LOC_GC_USER_SHADER_ARRAY_CONFIG)
%define AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK  (AMD_GC_BASE_DW + AMD_LOC_SPI_PG_ENABLE_STATIC_WGP_MASK)
%define AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK      (AMD_GC_SEG1_DW + AMD_LOC_RLC_PG_ALWAYS_ON_WGP_MASK)
%define AMD_MM_GRBM_STATUS                    (AMD_GC_BASE_DW + AMD_LOC_GRBM_STATUS)
%define AMD_MM_GRBM_STATUS2                   (AMD_GC_BASE_DW + AMD_LOC_GRBM_STATUS2)
%define AMD_MM_GRBM_CNTL                      (AMD_GC_BASE_DW + AMD_LOC_GRBM_CNTL)
%define AMD_MM_GRBM_GFX_INDEX                 (AMD_GC_SEG1_DW + AMD_LOC_GRBM_GFX_INDEX)
%define AMD_MM_RLC_CNTL                       (AMD_GC_SEG1_DW + AMD_LOC_RLC_CNTL)
%define AMD_MM_RLC_PG_CNTL                    (AMD_GC_SEG1_DW + AMD_LOC_RLC_PG_CNTL)
%define AMD_MM_RLC_GPM_STAT                   (AMD_GC_SEG1_DW + AMD_LOC_RLC_GPM_STAT)
%define AMD_MM_SH_MEM_BASES                   (AMD_GC_BASE_DW + AMD_LOC_SH_MEM_BASES)
%define AMD_MM_SH_MEM_CONFIG                  (AMD_GC_BASE_DW + AMD_LOC_SH_MEM_CONFIG)
%define AMD_MM_GRBM_GFX_CNTL                  (AMD_GC_BASE_DW + AMD_LOC_GRBM_GFX_CNTL)
%define AMD_MM_GB_ADDR_CONFIG                 (AMD_GC_BASE_DW + AMD_LOC_GB_ADDR_CONFIG)

; Values from gfx_v10_0.c (DEFAULT_SH_MEM_CONFIG / DEFAULT_SH_MEM_BASES)
%define AMD_SH_MEM_CONFIG_DEFAULT             0x0000C00C
%define AMD_SH_MEM_BASES_DEFAULT              0x60006000
%define AMD_GRBM_GFX_CNTL_VMID_SHIFT          4
%define AMD_MM_CP_MEC_CNTL                    (AMD_GC_BASE_DW + AMD_LOC_CP_MEC_CNTL)
%define AMD_MM_CP_STAT                         (AMD_GC_BASE_DW + AMD_LOC_CP_STAT)

; --- THM (thermal), base 0x16600; THM_TCON_CUR_TMP is THM offset 0 ---
%define AMD_MM_THM_TCON_CUR_TMP               (AMD_THM_BASE_DW + 0x0000)

; --- Bitfield layouts (gc_10_1_0_sh_mask.h) ---
; GRBM_GFX_INDEX: instance/SA/SE index + broadcast-write strobes
%define AMD_GRBM_INSTANCE_INDEX_SHIFT         0x0
%define AMD_GRBM_SA_INDEX_SHIFT               0x8
%define AMD_GRBM_SE_INDEX_SHIFT               0x10
%define AMD_GRBM_SA_BROADCAST_SHIFT           0x1d
%define AMD_GRBM_INSTANCE_BROADCAST_SHIFT     0x1e
%define AMD_GRBM_SE_BROADCAST_SHIFT           0x1f
%define AMD_GRBM_BROADCAST_ALL                0xe0000000   ; SA|INSTANCE|SE broadcast

; CC_GC_SHADER_ARRAY_CONFIG / GC_USER_SHADER_ARRAY_CONFIG
%define AMD_INACTIVE_WGPS_SHIFT               0x10
%define AMD_INACTIVE_WGPS_MASK                0xffff0000
%define AMD_GC_USER_INACTIVE_WGPS_SHIFT       0x10
%define AMD_GC_USER_INACTIVE_WGPS_MASK        0xffff0000

; SPI_PG_ENABLE_STATIC_WGP_MASK: WGP_MASK [4:0] (one bit per WGP in a shader array)
%define AMD_SPI_WGP_MASK_SHIFT                0x0
%define AMD_SPI_WGP_MASK                      0x0000001f

; GRBM_STATUS
%define AMD_GRBM_GUI_ACTIVE                   (1 << 31)
%define AMD_GRBM_CP_BUSY                      (1 << 29)

; Geometry constants for Cyan Skillfish (gfx1013)
%define AMD_MAX_SHADER_ENGINES                2     ; SE
%define AMD_MAX_SH_PER_SE                     2     ; shader arrays per SE
%define AMD_MAX_CU_PER_SH                     10    ; max CU per shader array
%define AMD_CU_PER_WGP                        2

%endif ; AMD_GFX1013_REGS_INC
