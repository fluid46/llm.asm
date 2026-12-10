; ============================================================================
; drivers/amd_gfx1013/amd_data.inc - console strings for the AMD gfx1013 driver
; Included from loader.asm inside the image data region (AMD target only).
; ============================================================================

k_amd_no_gpu:      db `NO AMD CYAN SKILLFISH (1002:13FE) GPU FOUND`,0
k_amd_pci_cmd:     db `AMD PCI CMD=`,0
k_amd_bar0:        db `AMD BC-250 MMIO BAR5=`,0
k_amd_bar1:        db ` FB BAR0=`,0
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
amd_fail_name:
    dw __utf16__(`\LLMFAIL.DAT`),0

; Registers sampled by amd_reg_dump (absolute dwords, register BAR).
; Dumped as (offset, value) pairs so a hang leaves the pre-hang state on disk.
; \LLMDIAG / \LLMPSP: per-cycle mode switches read from the ESP.
amd_diag_name:      dw __utf16__(`LLMDIAG`),0
amd_psp_flag_name:  dw __utf16__(`LLMPSP`),0
; Bisect switches: present in the ESP root => stop the bring-up after that stage
; and report 0xf06a/0x6b/0x6c instead of pushing into the next risky step.
amd_m2_flag_name:   dw __utf16__(`LLMM2`),0
amd_cpucode_name:   dw __utf16__(`LLMCPUCODE`),0
amd_tco_flag_name:  dw __utf16__(`LLMTCO`),0
amd_tcohold_name:   dw __utf16__(`LLMTCOHOLD`),0
amd_probe_flag_name: dw __utf16__(`LLMPROBE`),0
amd_qos_name:       dw __utf16__(`LLMQOS`),0
amd_wptrsync_name:  dw __utf16__(`LLMWPTRSYNC`),0
amd_sched_name:     dw __utf16__(`LLMSCHED`),0
amd_dump_hqd_name:  dw __utf16__(`LLMDUMP`),0
amd_poller_name:    dw __utf16__(`LLMPOLLER`),0
amd_doorbell_name:  dw __utf16__(`LLMDOORBELL`),0
amd_dequeue_name:   dw __utf16__(`LLMDEQUEUE`),0
amd_slot_name:      dw __utf16__(`LLMSLOT`),0
amd_stop10_name:    dw __utf16__(`LLMSTOP10`),0
amd_stop11_name:    dw __utf16__(`LLMSTOP11`),0
amd_stop12_name:    dw __utf16__(`LLMSTOP12`),0

; Limine remembers the last booted entry in this variable (GUID and byte-string
; encoding copied from limine common/menu.c:34 and its set_variable call). The
; image rewrites it to the Linux entry before touching the GPU, so a wedged
; cycle cannot make the bare-metal entry the remembered default.
amd_lastboot_name:  dw __utf16__(`LimineLastBootedEntry`),0
amd_limine_guid:
    dd 0x03884334
    dw 0x1756
    dw 0x4978
    db 0x9c, 0x8c, 0x86, 0xfb, 0x89, 0x98, 0xb4, 0xea
; Point Limine at the AMDGPU-FREE entry, not the normal one. After a wedge the
; TCO resets the SoC with the GPU half-initialised, and amdgpu's probe hangs the
; kernel on that state (the same "host stops answering on bind" the akandr
; rebind-recovery logs describe) - which turns a recoverable wedge into a machine
; that needs a physical power cycle. Booting with amdgpu blacklisted always comes
; up; the operator can reboot into the normal entry afterwards.
amd_lastboot_value: db `Linux-no-amdgpu`,0
amd_lastboot_len:   equ $ - amd_lastboot_value

amd_regdump_tab:
    dd 0x02004, 0x02002, 0x0226f, 0x02270, 0x024d7, 0x0263e      ; GRBM_STATUS, GRBM_STATUS2, CC/GC shader array, SPI WGP, GB_ADDR_CONFIG
    dd 0x021a0, 0x021b6, 0x0208d, 0x030ae, 0x0304b, 0x0320b      ; CP_STAT, CP_ME_CNTL, CP_MEC_CNTL, CP_MAX_CONTEXT, CP_DEVICE_ID, CP_HQD_ACTIVE
    dd 0x02880, 0x028eb, 0x028a3, 0x028b5                         ; GCVM_CONTEXT0_CNTL/PT_LO32, INVALIDATE_ENG0_REQ/ACK
    dd 0x0c200                                                    ; GRBM_GFX_INDEX
    dd 0x0ec00, 0x0ec43, 0x0ec49, 0x0ec53, 0x0ec71               ; RLC_CNTL, RLC_PG_CNTL, CGCG_CGLS, PG_ALWAYS_ON_WGP, SPM_MC_CNTL
    dd 0x0ee6e, 0x0ee8d                                          ; RLC_GPM_STAT, RLCS_BOOTLOAD_STATUS
    dd 0x0ecaa                                                    ; RLC_CP_SCHEDULERS: the ME/pipe/queue
                                                                  ; routing kiq_setting writes (never dumped)
    dd 0x0eca2, 0x0eca3, 0x0eca4                                 ; RLC_CSIB_ADDR_LO/HI, LENGTH
    dd 0x0fb61, 0x0fb62                                          ; RLC_GPM_UCODE_ADDR/DATA
    dd 0x16600                                                    ; THM_TCON_CUR_TMP
    dd 0x16080, 0x16083, 0x16085, 0x16086, 0x16087                ; MP0 C2PMSG_64/67/69/70/71 (PSP mailbox)
    dd 0x16063, 0x16064, 0x16091                                   ; MP0 C2PMSG_35 (bootloader ready) / 36 (fw addr) / 81 (sOS sign of life)
    ; AQL queue state: did the MEC take the packet? CP_HQD_PQ_RPTR advancing is
    ; the only proof that a submit was seen; CP_HQD_PQ_WPTR_LO reading back what
    ; we wrote says whether the doorbell-less submit landed at all.
    dd 0x0320c, 0x03211, 0x03213, 0x03218, 0x0321a, 0x0323f, 0x03240
    dd 0x0322e, 0x03230                                            ; CP_HQD_VMID, PQ_BASE, PQ_RPTR, PQ_DOORBELL_CONTROL, PQ_CONTROL, PQ_WPTR_LO/HI, EOP_BASE, EOP_CONTROL
    dd 0x03083, 0x030b8                                            ; CP_PQ_WPTR_POLL_CNTL (EN/POLL_ACTIVE), CP_PQ_STATUS (DOORBELL_*)
    ; Why did the queue fail? The CP's own verdict, which we had never read:
    ; CP_HQD_ERROR (0x1fdc) reports invalid MQD / doorbell range / VMID faults,
    ; DEQUEUE_REQUEST (0x1fc1) shows a dequeue stuck, and EOP_RPTR (0x1fd1) shows
    ; whether the INIT_FETCHER strobe took. Offsets are GC-base-relative + 0x1260.
    dd 0x0323c, 0x02fc1, 0x03231                          ; CP_HQD_ERROR, DEQUEUE_REQUEST, EOP_RPTR
amd_regdump_tab_end:
amd_regdump_n:      dd (amd_regdump_tab_end - amd_regdump_tab) / 4
amd_regdump_name:   dw __utf16__(`\LLMR0.DAT`),0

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
