; ============================================================================
; baremetal/tests/amd_driver_smoke.asm - host-side unit test for the AMD gfx1013
; bare-metal driver logic (amd_mmio / amd_gpuvm / amd_hal).
;
; Builds a static Linux ELF (nasm -f elf64 + ld) and runs on the dev host. It
; backs BAR0 with a synthetic MMIO page so the exact register-offset arithmetic
; used on real hardware is exercised, then checks:
;   1. amd_popcount
;   2. amd_detect_cu_config   (40/40, and 24-enumerated/40-dispatched)
;   3. amd_gpuvm_map/_walk    (PA + aperture round-trip)
;   4. driver_query_telemetry (THM CUR_TEMP decode -> deg C)
;   5. driver_alloc           (coherent + GTT bump allocation)
;
; This validates the *logic*, not the silicon. Real-BC-250 MMIO validation is a
; separate step (see bc250/TODO.md).
;
; Build:  nasm -f elf64 -I. -o build/amd_driver_smoke.o tests/amd_driver_smoke.asm
;         ld -static -nostdlib -o build/amd_driver_smoke build/amd_driver_smoke.o
; ============================================================================

bits 64
default rel

%include "drivers/amd_gfx1013/amd_regs.inc"

%define AMD_MMIO_TRACE 1
section .text
%include "drivers/amd_gfx1013/amd_mmio.asm"
%include "drivers/amd_gfx1013/amd_gpuvm.asm"
%include "drivers/amd_gfx1013/amd_hal.asm"
%include "drivers/amd_gfx1013/amd_fw.asm"
%include "drivers/amd_gfx1013/amd_cp.asm"
%include "drivers/amd_gfx1013/amd_rlc.asm"
%include "drivers/amd_gfx1013/amd_psp.asm"
%include "drivers/amd_gfx1013/amd_vm.asm"
%include "drivers/amd_gfx1013/amd_aql.asm"
%include "drivers/amd_gfx1013/amd_m2.asm"
%include "drivers/amd_gfx1013/amd_bringup.asm"

; Host stubs for loader-only symbols the driver calls. The ESP boot marker has no
; meaning off-hardware; it exists so the driver's marker instrumentation links.
amd_boot_marker:
amd_boot_marker_val:
amd_boot_failval:
amd_reg_dump:
    ret
amd_file_exists:                     ; loader-only in the real image
    xor eax, eax
    ret
; amd_lowmem is loader-only (uses boot services); the bring-up calls it via a
; stub here so the driver logic still links on the host.
amd_alloc_low:
    mov qword [rsi], 0x10000000
    mov eax, 1
    ret
amd_alloc_low_aligned:               ; loader-only; same stub shape
    mov qword [rdx], 0x10000000
    mov eax, 1
    ret

global _start
_start:
    call test_popcount
    call test_cu_config
    call test_cu_unlock
    call test_cp_pfp
    call test_psp
    call test_rlc
    call test_cp_enable
    call test_vm_attach
    call test_hqd_load
    call test_aql
    call test_bringup
    call test_bringup_mapped
    call test_map_range
    call test_vm_invalidate_ack
    call test_kern_find
    call test_hqd_select
    call test_gpuvm_capacity
    call test_m2_prepare
    call test_sh_mem
    call test_mqd_offsets
    call test_queue_pool
    call test_pfn_mask
    call test_dispatch
    call test_kern_lookup
    call test_gpuvm
    call test_telemetry
    call test_alloc
    call test_doorbell
    call test_load_sequence
    call test_hqd_dequeue

    mov edi, [failures]                   ; exit(failures)
    mov eax, 60
    syscall
    hlt

; ---------------------------------------------------------------------------
test_popcount:
    mov edi, 0x1f
    call amd_popcount
    cmp eax, 5
    jne .fail
    mov edi, 0
    call amd_popcount
    test eax, eax
    jnz .fail
    mov edi, 0xffffffff
    call amd_popcount
    cmp eax, 32
    jne .fail
    ret
.fail:
    lea rdi, [msg_popcount]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
test_cu_config:
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    mov dword [rbx+rax*4], 0xffe00000
    mov eax, AMD_MM_GC_USER_SHADER_ARRAY_CONFIG
    mov dword [rbx+rax*4], 0x00000000
    mov eax, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    mov dword [rbx+rax*4], 0x0000001f
    mov eax, AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK
    mov dword [rbx+rax*4], 0x0000001f
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    test eax, eax
    jz .fail
    cmp dword [amd_cu_info+AMD_CU_DISPATCH_CU], 40
    jne .fail
    cmp dword [amd_cu_info+AMD_CU_ENUM_CU], 40
    jne .fail

    ; community "half unlocked" state: CC harvested (0xfff80000), SPI open.
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    mov dword [rbx+rax*4], 0xfff80000
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    cmp dword [amd_cu_info+AMD_CU_DISPATCH_CU], 40
    jne .fail
    cmp dword [amd_cu_info+AMD_CU_ENUM_CU], 24
    jne .fail
    ret
.fail:
    lea rdi, [msg_cu]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2b. 40 CU unlock register programming
; ---------------------------------------------------------------------------
test_cu_unlock:
    ; Start from the stock (harvested, gated) state and unlock it.
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    mov dword [rbx+rax*4], 0xfff80000
    mov eax, AMD_MM_GC_USER_SHADER_ARRAY_CONFIG
    mov dword [rbx+rax*4], 0x00000000
    mov eax, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    mov dword [rbx+rax*4], 0x00000007
    mov eax, AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK
    mov dword [rbx+rax*4], 0x00000007
    lea rdi, [fake_bar0]
    call amd_mmio_init
    call amd_enable_all_cus
    test eax, eax
    jz .fail

    ; CC inactive-WGP field must now be 0xffe0 (WGPs 0-4 enabled)
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CC_GC_SHADER_ARRAY_CONFIG
    mov edx, [rbx+rax*4]
    shr edx, 16
    cmp edx, 0xffe0
    jne .fail
    mov edx, [rbx+rax*4]
    mov eax, AMD_MM_SPI_PG_ENABLE_STATIC_WGP_MASK
    cmp dword [rbx+rax*4], 0x1f
    jne .fail
    mov eax, AMD_MM_RLC_PG_ALWAYS_ON_WGP_MASK
    cmp dword [rbx+rax*4], 0x1f
    jne .fail

    ; and the decode must now report 40 enumerated + 40 dispatchable
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    cmp dword [amd_cu_info+AMD_CU_ENUM_CU], 40
    jne .fail
    cmp dword [amd_cu_info+AMD_CU_DISPATCH_CU], 40
    jne .fail
    ret
.fail:
    lea rdi, [msg_cu_unlock]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2c. CP microcode load register sequence (PFP)

; ---------------------------------------------------------------------------
; PSP protocol logic: mailbox writes, frame layout, wptr advance, fence poll.
; The synthetic BAR0 cannot answer like a real PSP, so the response poll is
; expected to time out here; what is asserted is everything we emit.
test_psp:
    lea rbx, [fake_bar0]
    ; mailbox pre-set: sOS ready
    mov eax, 0x16080
    mov dword [rbx+rax*4], 0x80000000
    mov eax, 0x16083                  ; ring wptr
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init

    ; wait_ready sees 0x80000000
    mov ecx, 16
    call amd_psp_wait_ready
    cmp eax, 1
    jne .fail
    ; ... and nothing else
    mov dword [rbx+0x16080*4], 0x00000123
    mov ecx, 4
    call amd_psp_wait_ready
    test eax, eax
    jnz .fail

    ; ring create: mailbox writes are observable even though no PSP answers
    mov dword [rbx+0x16080*4], 0x80000000
    lea rdi, [amd_psp_ring_buf]
    mov esi, 0x1000
    call amd_psp_ring_create
    lea rbx, [fake_bar0]
    mov eax, 0x16085
    mov rdx, amd_psp_ring_buf
    cmp dword [rbx+rax*4], edx
    jne .fail
    mov eax, 0x16087
    cmp dword [rbx+rax*4], 0x1000
    jne .fail
    mov eax, 0x16080
    cmp dword [rbx+rax*4], 2 << 16
    jne .fail

    ; submit: frame contents + wptr advance, and a fence the model pre-sets
    mov eax, 0x16083
    mov dword [rbx+rax*4], 0          ; wptr = 0 -> frame 0
    mov dword [amd_psp_fence_buf], 7          ; "PSP" completion value
    lea rdi, [amd_psp_ring_buf]
    mov esi, 0x1000
    lea rdx, [amd_psp_cmd_buf]
    lea rcx, [amd_psp_fence_buf]
    mov r8d, 7
    call amd_psp_submit
    cmp eax, 1
    jne .fail
    lea rbx, [amd_psp_ring_buf]
    lea rax, [amd_psp_cmd_buf]
    cmp dword [rbx+0], eax            ; cmd_buf_addr_lo
    jne .fail
    lea rax, [amd_psp_fence_buf]
    cmp dword [rbx+12], eax           ; fence_addr_lo
    jne .fail
    cmp dword [rbx+20], 7             ; fence_value
    jne .fail
    lea rbx, [fake_bar0]
    mov eax, 0x16083
    cmp dword [rbx+rax*4], 16         ; wptr advanced by one frame
    jne .fail

    ; --- command-buffer byte assertions (regression guard for the fields the
    ; PSP actually reads; the missing virt_phy_addr/system_phy_addr is the exact
    ; deviation that preceded the hardware LOAD_IP_FW wedge) ---
    ; struct psp_gfx_cmd_setup_tmr at cmd+28:
    ;   lo, hi, size, bitfield(virt_phy_addr=1), system_phy_addr_lo, hi
    mov dword [amd_psp_fence_buf], 1         ; next fence_seq value
    lea rdi, [amd_psp_ring_buf]
    mov esi, 0x1000
    lea rdx, [amd_psp_cmd_buf]
    lea rcx, [amd_psp_fence_buf]
    mov r8, 0x12345678abcdef00
    mov r9d, 0x400000
    call amd_psp_setup_tmr
    cmp eax, 1
    jne .fail
    lea rbx, [amd_psp_cmd_buf]
    cmp dword [rbx+8], 5                     ; GFX_CMD_ID_SETUP_TMR
    jne .fail
    cmp dword [rbx+28], 0xabcdef00
    jne .fail
    cmp dword [rbx+32], 0x12345678
    jne .fail
    cmp dword [rbx+36], 0x400000
    jne .fail
    cmp dword [rbx+40], 2                    ; bitfield.virt_phy_addr = 1
    jne .fail
    cmp dword [rbx+44], 0xabcdef00           ; system_phy_addr_lo
    jne .fail
    cmp dword [rbx+48], 0x12345678           ; system_phy_addr_hi
    jne .fail

    ; struct psp_gfx_cmd_load_ip_fw at cmd+28: lo, hi, size, fw_type
    mov dword [amd_psp_fence_buf], 2
    lea rdi, [amd_psp_ring_buf]
    mov esi, 0x1000
    lea rdx, [amd_psp_cmd_buf]
    lea rcx, [amd_psp_fence_buf]
    mov r8, 0x0000000000100000
    mov r9d, 0x61a0
    mov r10d, 8
    call amd_psp_load_ip_fw
    cmp eax, 1
    jne .fail
    lea rbx, [amd_psp_cmd_buf]
    cmp dword [rbx+8], 6                     ; GFX_CMD_ID_LOAD_IP_FW
    jne .fail
    cmp dword [rbx+28], 0x00100000
    jne .fail
    cmp dword [rbx+32], 0
    jne .fail
    cmp dword [rbx+36], 0x61a0
    jne .fail
    cmp dword [rbx+40], 8                    ; GFX_FW_TYPE_RLC_G
    jne .fail
    ret
.fail:
    lea rdi, [msg_psp]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
test_cp_pfp:
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_PFP_IC_OP_CNTL
    mov dword [rbx+rax*4], 2               ; INVALIDATE_CACHE_COMPLETE preset
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov dword [jt_data+0], 0x11111111
    mov dword [jt_data+4], 0x22222222
    mov dword [jt_data+8], 0x33333333
    mov dword [jt_data+12], 0x44444444
    mov rdi, 0x0000abcd12345000
    lea rsi, [jt_data]
    mov edx, 0x94
    xor ecx, ecx
    mov r8d, 4
    call amd_cp_load_pfp
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_PFP_IC_BASE_LO
    cmp dword [rbx+rax*4], 0x12345000
    jne .fail
    mov eax, AMD_MM_CP_PFP_IC_BASE_HI
    cmp dword [rbx+rax*4], 0x0000abcd
    jne .fail
    mov eax, AMD_MM_CP_PFP_UCODE_ADDR
    cmp dword [rbx+rax*4], 0x94
    jne .fail
    mov eax, AMD_MM_CP_PFP_UCODE_DATA
    cmp dword [rbx+rax*4], 0x44444444
    jne .fail
    mov eax, AMD_MM_CP_PFP_IC_BASE_CNTL
    mov edx, [rbx+rax*4]
    test edx, (1<<4)
    jz .fail
    test edx, (1<<23)
    jnz .fail
    ret
.fail:
    lea rdi, [msg_cp]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2d. RLC ucode load / start / autoload-wait / CSIB sequence
; ---------------------------------------------------------------------------
test_rlc:
    lea rbx, [fake_bar0]
    ; autoload already complete, CP idle
    mov eax, AMD_MM_CP_STAT
    mov dword [rbx+rax*4], 0
    mov eax, AMD_RLC_RLCS_BOOTLOAD_STATUS
    mov dword [rbx+rax*4], 0x80000000
    lea rdi, [fake_bar0]
    call amd_mmio_init

    mov dword [jt_data+0], 0xaaaabbbb
    mov dword [jt_data+4], 0xccccdddd
    lea rdi, [jt_data]
    mov esi, 8                      ; 8 bytes = 2 dwords
    mov edx, 0x0d                   ; rlc fw version
    call amd_rlc_load
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_GPM_UCODE_ADDR
    cmp dword [rbx+rax*4], 0x0d
    jne .fail
    mov eax, AMD_RLC_GPM_UCODE_DATA
    cmp dword [rbx+rax*4], 0xccccdddd
    jne .fail

    call amd_rlc_start
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_CNTL
    test dword [rbx+rax*4], 1
    jz .fail
    ; rlc_start must clear the SMU handshake first (RLC_PG_CNTL[23]) - without an
    ; SMU firmware the RLC would spin on a handshake that can never ack.
    mov eax, AMD_RLC_PG_CNTL_REG
    test dword [rbx+rax*4], 0x00800000
    jz .fail

    ; SPM VMID must land in RLC_SPM_MC_CNTL[3:0] without touching the rest
    mov eax, AMD_RLC_SPM_MC_CNTL
    mov dword [rbx+rax*4], 0xffff0000
    mov edi, 0xf
    call amd_rlc_spm_vmid
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_SPM_MC_CNTL
    cmp dword [rbx+rax*4], 0xffff000f
    jne .fail

    mov ecx, 16
    call amd_rlc_wait_autoload
    test eax, eax
    jz .fail

    mov rsi, 0x0000beef0000c000
    mov edx, 0x1234
    call amd_rlc_init_csb
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_CSIB_ADDR_HI
    cmp dword [rbx+rax*4], 0x0000beef
    jne .fail
    mov eax, AMD_RLC_CSIB_ADDR_LO
    cmp dword [rbx+rax*4], 0x0000c000
    jne .fail
    mov eax, AMD_RLC_CSIB_LENGTH
    cmp dword [rbx+rax*4], 0x1234
    jne .fail

    ; pre-init steps: stop RLC, disable CG/PG, set max context
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_CNTL
    mov dword [rbx+rax*4], 0xffffffff  ; other RLC_CNTL bits must survive stop
    call amd_rlc_stop
    call amd_rlc_disable_cg_pg
    mov edi, 8
    call amd_cp_set_max_context
    lea rbx, [fake_bar0]
    mov eax, AMD_RLC_CNTL
    cmp dword [rbx+rax*4], 0xfffffffe
    jne .fail
    mov eax, AMD_RLC_CGCG_CGLS_CTRL
    cmp dword [rbx+rax*4], 0
    jne .fail
    mov eax, AMD_CP_MAX_CONTEXT
    cmp dword [rbx+rax*4], 7
    jne .fail
    mov eax, AMD_CP_DEVICE_ID
    cmp dword [rbx+rax*4], 1
    jne .fail
    ret
.fail:
    lea rdi, [msg_rlc]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2e. CP enable/disable and GPUVM context attach + TLB invalidate
; ---------------------------------------------------------------------------
test_cp_enable:
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_STAT
    mov dword [rbx+rax*4], 0
    mov eax, AMD_CP_ME_CNTL
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov edi, 0
    call amd_cp_enable                 ; halt
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_ME_CNTL
    mov edx, [rbx+rax*4]
    test edx, (1<<28)
    jz .fail
    mov edi, 1
    call amd_cp_enable                 ; unhalt
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_ME_CNTL
    mov edx, [rbx+rax*4]
    test edx, (1<<28)
    jnz .fail
    ret
.fail:
    lea rdi, [msg_cpen]
    call print
    inc dword [failures]
    ret

test_vm_attach:
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1           ; vmid 0 ack already set
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov rdi, 0x0000abcd00001000
    xor esi, esi                       ; vmid 0
    call amd_vm_attach
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_CONTEXT0_PT_LO32
    ; base | VALID: the working GPU reads 0x6fe00001 for context 0
    cmp dword [rbx+rax*4], 0x1001
    jne .fail
    mov eax, AMD_GCVM_CONTEXT0_PT_LO32+1
    cmp dword [rbx+rax*4], 0x0000abcd
    jne .fail
    mov eax, AMD_GCVM_CONTEXT0_CNTL
    ; exact value the working Linux GPU holds for context 0
    ; (bc250/reference/amdgpu-postinit.json)
    mov edx, 0x007ffe01
    cmp [rbx+rax*4], edx
    jne .fail
    ret
.fail:
    lea rdi, [msg_vm]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2f. MEC/HQD AQL block load (kgd_hqd_load)
; ---------------------------------------------------------------------------
test_hqd_load:
    lea rdi, [fake_bar0]
    call amd_mmio_init
    ; fill a 56-dword HQD block with a recognisable pattern
    lea rbx, [hqd_block]
    xor ecx, ecx
.fill:
    mov eax, ecx
    add eax, 0x1000
    mov [rbx+rcx*4], eax
    inc ecx
    cmp ecx, 56
    jb .fill
    lea rdi, [hqd_block]
    mov esi, 0x12345678
    mov edx, 1
    call amd_hqd_load
    test eax, eax
    jz .fail
    ; every HQD register must equal the block contents
    lea rbx, [hqd_block]
    lea r12, [fake_bar0]
    xor ecx, ecx
.chk:
    ; skip the two registers amd_hqd_load deliberately modifies: it ORs
    ; DOORBELL_EN into the doorbell control and INIT_FETCHER into eop_rptr
    mov eax, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    sub eax, AMD_CP_MQD_BASE_ADDR
    cmp ecx, eax
    je .chk_next
    cmp ecx, AMD_HQD_EOP_RPTR_IDX
    je .chk_next
    mov eax, AMD_CP_MQD_BASE_ADDR
    add eax, ecx
    mov edx, [r12+rax*4]
    mov eax, [rbx+rcx*4]
    cmp edx, eax
    jne .fail
.chk_next:
    inc ecx
    cmp ecx, 56
    jb .chk
    ; doorbell enable must be set
    mov eax, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    mov edx, [r12+rax*4]
    test edx, AMD_HQD_DOORBELL_EN
    jz .fail
    ; queue mask written to the poll control
    mov eax, (AMD_GC_BASE_DW + 0x1e24)
    cmp dword [r12+rax*4], 0x12345678
    jne .fail
    ret
.fail:
    lea rdi, [msg_hqd]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2g. AQL queue: MQD build + setup + submit
; ---------------------------------------------------------------------------
test_aql:
    ; --- MQD contents ---
    lea rdi, [mqd_buf]
    mov rsi, 0x0000000200001000   ; mqd va
    mov rdx, 0x0000000300002000   ; ring va
    mov ecx, 4096                 ; ring size (1024 dwords -> QUEUE_SIZE 9)
    xor r8d, r8d                  ; vmid 0
    mov r9, 0x0000000400003000    ; eop va
    lea r10, [rptr_report_buf]    ; rptr report va (the poller writes here)
    call amd_mqd_init
    test eax, eax
    jz .fail
    lea rbx, [mqd_buf]
    cmp dword [rbx+MQD_HEADER], 0xc0310800
    jne .fail
    cmp dword [rbx+MQD_HQD_ACTIVE], 1
    jne .fail
    cmp dword [rbx+MQD_AQL_CONTROL], 1
    jne .fail
    cmp dword [rbx+MQD_HQD_VMID], 0
    jne .fail
    ; pq base = ring va >> 8 = 0x0000000003000020 -> lo 0x03000020
    cmp dword [rbx+MQD_PQ_BASE_LO], 0x03000020
    jne .fail
    ; cp_hqd_pq_control must equal what KFD's AQL user-queue builder produces,
    ; field for field (kfd_mqd_v10.c update_mqd):
    ;   RPTR_BLOCK_SIZE = 5            (not 9 - that is the kernel-PM4 formula
    ;                                   in gfx_v10_0.c, order_base_2(page/4)-1)
    ;   QUEUE_SIZE      = ffs(ring/4)-2 = 9 for a 4 KiB ring
    ;   AQL only        = NO_UPDATE_RPTR | 2<<SLOT_BASED_WPTR | QUEUE_FULL_EN
    ; 0x08084509 is also what live silicon reported for our queue in cycle 4.
    mov eax, [rbx+MQD_PQ_CONTROL]
    cmp eax, 0x08084509
    jne .fail
    ; cp_hqd_ib_control = 3 << MIN_IB_AVAIL_SIZE(20), as KFD sets it
    cmp dword [rbx+MQD_IB_CONTROL], 0x00300000
    jne .fail
    ; cp_hqd_eop_control = min(0xA, ffs(2048/4)-2) = 8 for a 2 KiB EOP ring
    mov eax, [rbx+MQD_EOP_CONTROL]
    and eax, 0xff
    cmp eax, 8
    jne .fail
    ; no doorbell offset, and BIF_DROP is only ever set for AQL with a doorbell
    mov eax, [rbx+MQD_PQ_DOORBELL_CONTROL]
    and eax, 0x0ffffffc
    jne .fail

    ; --- setup loads the HQD window + invalidates ---
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [mqd_buf]
    mov rsi, 0x0000000200001000
    mov rdx, 0x0000000300002000
    mov ecx, 4096
    xor r8d, r8d
    mov r9, 0x0000000400003000
    lea r10, [rptr_report_buf]
    call amd_aql_setup
    test eax, eax
    jz .fail
    ; HQD window in fake BAR0 must equal mqd+MQD_HQD_BLOCK_OFF
    lea rbx, [mqd_buf + MQD_HQD_BLOCK_OFF]
    lea r12, [fake_bar0]
    xor ecx, ecx
.cmp:
    ; skip doorbell control and eop_rptr: hqd_load deliberately ORs bits in
    mov eax, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    sub eax, AMD_CP_MQD_BASE_ADDR
    cmp ecx, eax
    je .next
    cmp ecx, AMD_HQD_EOP_RPTR_IDX
    je .next
    mov eax, AMD_CP_MQD_BASE_ADDR
    add eax, ecx
    mov edx, [r12+rax*4]
    mov eax, [rbx+rcx*4]
    cmp edx, eax
    jne .fail
.next:
    inc ecx
    cmp ecx, 56
    jb .cmp
    ; doorbell logic must be ARMED (KFD does this unconditionally), and the EOP
    ; fetcher must have been started - without it the queue never reads the ring
    mov eax, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    mov edx, [r12+rax*4]
    test edx, AMD_HQD_DOORBELL_EN
    jz .fail
    mov eax, AMD_CP_HQD_EOP_RPTR
    mov edx, [r12+rax*4]
    test edx, AMD_HQD_EOP_INIT_FETCHER
    jz .fail
    ; and the wptr poller armed for queue 0
    mov eax, AMD_CP_PQ_WPTR_POLL_CNTL1
    cmp dword [r12+rax*4], 1
    jne .fail

    ; --- submit advances the write pointer ---
    ; The argument is a dword offset; the hardware field counts 64-byte AQL
    ; packets (KFD wptr_shift = 4 for AQL), so 0x40 dwords -> 4 packets.
    mov esi, 0x40
    call amd_aql_submit
    lea r12, [fake_bar0]
    mov eax, AMD_CP_HQD_PQ_WPTR_LO_REG
    cmp dword [r12+rax*4], 4
    jne .fail
    mov eax, AMD_CP_HQD_PQ_WPTR_HI_REG
    cmp dword [r12+rax*4], 0
    jne .fail
    ret
.fail:
    lea rdi, [msg_aql]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; mk_fw(rdi = blob, esi = ucode_version) - build a valid synthetic fw header
; ---------------------------------------------------------------------------
mk_fw:
    push rdi
    xor eax, eax
    mov ecx, 0x200 / 8
    rep stosq
    pop rdi
    mov dword [rdi+0x00], 0x200
    mov dword [rdi+0x04], 44
    mov word [rdi+0x08], 1
    mov word [rdi+0x0a], 0
    mov word [rdi+0x0c], 10
    mov word [rdi+0x0e], 1
    mov [rdi+0x10], esi
    mov dword [rdi+0x14], 0x40
    mov dword [rdi+0x18], 0x100
    mov dword [rdi+0x20], 0x20
    mov dword [rdi+0x24], 0
    mov dword [rdi+0x28], 4
    ret

; ---------------------------------------------------------------------------
; 2h. full bring-up orchestration (stage walk)
; ---------------------------------------------------------------------------
test_bringup:
    lea rdi, [fw_pfp]
    mov esi, 0x94
    call mk_fw
    lea rdi, [fw_me]
    mov esi, 0x63
    call mk_fw
    lea rdi, [fw_ce]
    mov esi, 0x25
    call mk_fw
    lea rdi, [fw_mec]
    mov esi, 0x90
    call mk_fw
    lea rdi, [fw_rlc]
    mov esi, 0x0d
    call mk_fw

    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_STAT
    mov dword [rbx+rax*4], 0
    mov eax, AMD_RLC_RLCS_BOOTLOAD_STATUS
    mov dword [rbx+rax*4], 0x80000000
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    mov eax, AMD_MM_CP_PFP_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_ME_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_CE_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    lea rdi, [fake_bar0]
    call amd_mmio_init

    ; zero the context
    lea rdi, [bringup_ctx]
    xor eax, eax
    mov ecx, BC_SIZE / 8
    rep stosq
    lea rax, [bringup_ctx]
    lea rdx, [fw_pfp]
    mov [rax+BC_PFP_PTR], rdx
    mov qword [rax+BC_PFP_LEN], 0x200
    lea rdx, [fw_me]
    mov [rax+BC_ME_PTR], rdx
    mov qword [rax+BC_ME_LEN], 0x200
    lea rdx, [fw_ce]
    mov [rax+BC_CE_PTR], rdx
    mov qword [rax+BC_CE_LEN], 0x200
    lea rdx, [fw_mec]
    mov [rax+BC_MEC_PTR], rdx
    mov qword [rax+BC_MEC_LEN], 0x200
    lea rdx, [fw_rlc]
    mov [rax+BC_RLC_PTR], rdx
    mov qword [rax+BC_RLC_LEN], 0x200
    lea rdx, [mqd_buf]
    mov [rax+BC_MQD_CPU], rdx
    mov qword [rax+BC_MQD_VA], 0x2000
    mov qword [rax+BC_RING_VA], 0x4000
    mov dword [rax+BC_RING_SIZE], 4096
    mov qword [rax+BC_EOP_VA], 0x8000
    mov qword [rax+BC_RPTR_VA], 0x9000
    mov qword [rax+BC_PDB_VA], 0xa000
    mov dword [rax+BC_FLAGS], 1
    mov dword [rax+BC_MAX_CONTEXTS], 8

    mov rdi, rax
    call amd_gpu_bringup
    test eax, eax
    jz .ok
    ; report the failing stage
    lea rdi, [msg_bc]
    call print
    mov esi, eax
    call print_hex2
    lea rdi, [msg_nl2]
    call print
    inc dword [failures]
    ret
.ok:
    ; ring published, wptr reset
    mov eax, 0x4000
    cmp qword [amd_aql_ring_base], rax
    jne .bad
    cmp dword [amd_aql_wptr], 0
    jne .bad
    ; MQD live and AQL enabled
    lea rbx, [mqd_buf]
    cmp dword [rbx+MQD_AQL_CONTROL], 1
    jne .bad

    ; --- bisect switches: BC_STOP_AFTER must cut the run short and say so ---
    lea rax, [bringup_ctx]
    mov dword [rax+BC_STOP_AFTER], 11
    mov rdi, rax
    call amd_gpu_bringup
    cmp eax, 0x6B                    ; stopped after stage 11
    jne .bad
    lea rax, [bringup_ctx]
    mov dword [rax+BC_STOP_AFTER], 10
    mov rdi, rax
    call amd_gpu_bringup
    cmp eax, 0x6A                    ; stopped after stage 10
    jne .bad
    lea rax, [bringup_ctx]
    mov dword [rax+BC_STOP_AFTER], 0
    ret
.bad:
    lea rdi, [msg_bcstate]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2j1. MQD offsets must match struct v10_compute_mqd (v10_structs.h) exactly.
; Regression: every offset from compute_pipelinestat_enable onward was 4 bytes
; low, so amd_hqd_load copied the 56-register HQD window from 4 bytes early and
; the CP received every value shifted by one field. The expected values below
; are re-derived from the struct definition; keep them in sync with it.
; ---------------------------------------------------------------------------
%macro MQDCHK 2
    mov eax, %1
    cmp eax, %2
    jne .fail
%endmacro

test_mqd_offsets:
    MQDCHK MQD_HEADER,               0x000
    MQDCHK MQD_PIPELINESTAT,         0x02c
    MQDCHK MQD_STATIC_SE0,           0x05c
    MQDCHK MQD_STATIC_SE1,           0x060
    MQDCHK MQD_STATIC_SE2,           0x068
    MQDCHK MQD_STATIC_SE3,           0x06c
    MQDCHK MQD_MISC_RESERVED,        0x080
    MQDCHK MQD_BASE_ADDR_LO,         0x200
    MQDCHK MQD_BASE_ADDR_HI,         0x204
    MQDCHK MQD_HQD_ACTIVE,           0x208
    MQDCHK MQD_HQD_VMID,             0x20c
    MQDCHK MQD_PERSISTENT_STATE,     0x210
    MQDCHK MQD_QUEUE_PRIORITY,       0x218
    MQDCHK MQD_QUANTUM,              0x21c
    MQDCHK MQD_PQ_BASE_LO,           0x220
    MQDCHK MQD_PQ_BASE_HI,           0x224
    MQDCHK MQD_PQ_RPTR,              0x228
    MQDCHK MQD_PQ_RPTR_REPORT_LO,    0x22c
    MQDCHK MQD_PQ_RPTR_REPORT_HI,    0x230
    MQDCHK MQD_PQ_WPTR_POLL_LO,      0x234
    MQDCHK MQD_PQ_WPTR_POLL_HI,      0x238
    MQDCHK MQD_PQ_DOORBELL_CONTROL,  0x23c
    MQDCHK MQD_PQ_CONTROL,           0x244
    MQDCHK MQD_IB_CONTROL,           0x254
    MQDCHK MQD_IQ_TIMER,             0x258
    MQDCHK MQD_MQD_CONTROL,          0x288
    MQDCHK MQD_EOP_BASE_LO,          0x294
    MQDCHK MQD_EOP_BASE_HI,          0x298
    MQDCHK MQD_EOP_CONTROL,          0x29c
    MQDCHK MQD_AQL_CONTROL,          0x2d4
    MQDCHK MQD_PQ_WPTR_LO,           0x2d8
    MQDCHK MQD_PQ_WPTR_HI,           0x2dc
    ; the HQD register window is cp_mqd_base_addr_lo .. cp_hqd_pq_wptr_hi = 56
    MQDCHK MQD_HQD_BLOCK_OFF,        0x200
    mov eax, MQD_PQ_WPTR_HI
    sub eax, MQD_HQD_BLOCK_OFF
    shr eax, 2
    inc eax
    cmp eax, 56
    jne .fail
    ret
.fail:
    lea rdi, [msg_mqd]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2j2. Queue-structure allocations must succeed in the bring-up pool.
; Regression: the pool was 512 KiB, but driver_alloc reserves a 2 MiB-aligned
; size for GTT allocations, so MQD/ring/EOP/rptr all came back 0 on the board
; (found by this test; the pool is now 12 MiB: 256 KiB tables + 8 MiB queues).
; ---------------------------------------------------------------------------
test_queue_pool:
    mov qword [m2_vram_base], 0x10000000
    mov qword [m2_vram_cur],  0x10000000
    mov qword [m2_vram_limit], 0x10800000   ; 8 MiB, as the board now has
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    test rax, rax
    jz .fail
    ret
.fail:
    lea rdi, [msg_qpool]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2h2. Full bring-up WITH the GPUVM descriptor, i.e. stages 10b (identity-map of
; firmware + queue memory), 11 (GPUVM attach) and 12 (AQL queue) actually run.
; The plain test_bringup leaves BC_GUVM_DESC = 0 and therefore skips 10b - which
; is precisely the stage that fails on the board (0x14), so this path had no
; host coverage at all.
; ---------------------------------------------------------------------------
test_bringup_mapped:
    lea rdi, [fw_pfp]
    mov esi, 0x94
    call mk_fw
    lea rdi, [fw_me]
    mov esi, 0x63
    call mk_fw
    lea rdi, [fw_ce]
    mov esi, 0x25
    call mk_fw
    lea rdi, [fw_mec]
    mov esi, 0x90
    call mk_fw
    lea rdi, [fw_rlc]
    mov esi, 0x0d
    call mk_fw

    ; a 9 MiB pool for the queue structures (driver_alloc reserves 2 MiB each)
    lea rax, [m2_pool]
    add rax, 0x1fffff
    and rax, -0x200000
    mov [m2_vram_base], rax
    mov [m2_vram_cur], rax
    add rax, 0x900000
    mov [m2_vram_limit], rax

    ; page-table arena
    lea rax, [m2_arena]
    mov [m2_desc+0], rax
    mov [m2_desc+8], rax
    mov qword [m2_desc+16], 16
    mov qword [m2_desc+24], 0
    lea rdi, [m2_desc]
    call amd_gpuvm_init
    test eax, eax
    jz .fail

    ; fake BAR5: IC-invalidate complete, TLB ack set, CP idle
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_STAT
    mov dword [rbx+rax*4], 0
    mov eax, AMD_RLC_RLCS_BOOTLOAD_STATUS
    mov dword [rbx+rax*4], 0x80000000
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    mov eax, AMD_MM_CP_PFP_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_ME_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    mov eax, AMD_MM_CP_CE_IC_OP_CNTL
    mov dword [rbx+rax*4], 2
    lea rdi, [fake_bar0]
    call amd_mmio_init

    ; context
    lea rdi, [bringup_ctx]
    xor eax, eax
    mov ecx, BC_SIZE / 8
    rep stosq
    lea rax, [bringup_ctx]
    lea rdx, [fw_pfp]
    mov [rax+BC_PFP_PTR], rdx
    mov qword [rax+BC_PFP_LEN], 0x200
    lea rdx, [fw_me]
    mov [rax+BC_ME_PTR], rdx
    mov qword [rax+BC_ME_LEN], 0x200
    lea rdx, [fw_ce]
    mov [rax+BC_CE_PTR], rdx
    mov qword [rax+BC_CE_LEN], 0x200
    lea rdx, [fw_mec]
    mov [rax+BC_MEC_PTR], rdx
    mov qword [rax+BC_MEC_LEN], 0x200
    lea rdx, [fw_rlc]
    mov [rax+BC_RLC_PTR], rdx
    mov qword [rax+BC_RLC_LEN], 0x200

    ; queue structures straight from the pool
    mov qword [rax+BC_GUVM_DESC], 0
    lea rdx, [m2_desc]
    mov [rax+BC_GUVM_DESC], rdx
    lea rdi, [m2_desc]
    mov qword [rdi+16], 16
    ; PDB = the arena root
    mov rcx, [m2_desc+8]
    mov [rax+BC_PDB_VA], rcx

    mov dword [rax+BC_FLAGS], 1
    mov dword [rax+BC_MAX_CONTEXTS], 8

    ; allocate the four queue buffers exactly as the loader does
    push rax
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    pop rdx
    test rax, rax
    jz .fail
    mov [rdx+BC_MQD_CPU], rax
    mov [rdx+BC_MQD_VA], rax
    mov qword [rdx+BC_EOP_VA], 0
    mov qword [rdx+BC_RPTR_VA], 0
    mov qword [rdx+BC_RING_VA], 0

    push rdx
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    pop rdx
    test rax, rax
    jz .fail
    mov [rdx+BC_RING_VA], rax
    mov dword [rdx+BC_RING_SIZE], 4096

    push rdx
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    pop rdx
    test rax, rax
    jz .fail
    mov [rdx+BC_EOP_VA], rax

    push rdx
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    pop rdx
    test rax, rax
    jz .fail
    mov [rdx+BC_RPTR_VA], rax

    mov rdi, rdx
    call amd_gpu_bringup
    test eax, eax
    jz .mapped_ok
    ; report the stage (save it first: print clobbers eax)
    mov ebx, eax
    lea rdi, [msg_bcmap]
    call print
    mov esi, ebx
    call print_hex2
    ; which mapping failed (amd_gpuvm_fail_va)
    mov ebx, [amd_gpuvm_fail_va]
    mov esi, ebx
    call print_hex2
    mov esi, ebx
    shr esi, 16
    and esi, 0xffff
    call print_hex2
    lea rdi, [msg_nl2]
    call print
    inc dword [failures]
    ret

.mapped_ok:
    ; the queue VAs must translate to themselves under our own page table
    lea rax, [bringup_ctx]
    mov r14, rax
    xor r13d, r13d
.walkq:
    cmp r13d, 4
    jae .walks_ok
    mov eax, r13d
    cmp eax, 0
    jne .not_mqd
    mov rsi, [r14+BC_MQD_VA]
    jmp .have_va
.not_mqd:
    cmp eax, 1
    jne .not_ring
    mov rsi, [r14+BC_RING_VA]
    jmp .have_va
.not_ring:
    cmp eax, 2
    jne .not_eop
    mov rsi, [r14+BC_EOP_VA]
    jmp .have_va
.not_eop:
    mov rsi, [r14+BC_RPTR_VA]
.have_va:
    lea rdi, [m2_desc]
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    mov rax, [walk_out]
    lea rcx, [bringup_ctx]
    cmp r13d, 0
    jne .w1
    cmp rax, [rcx+BC_MQD_VA]
    jne .fail
    jmp .wnext
.w1:
    cmp r13d, 1
    jne .w2
    cmp rax, [rcx+BC_RING_VA]
    jne .fail
    jmp .wnext
.w2:
    cmp r13d, 2
    jne .w3
    cmp rax, [rcx+BC_EOP_VA]
    jne .fail
    jmp .wnext
.w3:
    cmp rax, [rcx+BC_RPTR_VA]
    jne .fail
.wnext:
    inc r13d
    jmp .walkq
.walks_ok:
    ; GPUVM context 0 attached with the reference control value
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_CONTEXT0_CNTL
    mov edx, 0x007ffe01
    cmp [rbx+rax*4], edx
    jne .fail
    ; the HQD was loaded: CP_HQD_ACTIVE must be 1 (written last)
    mov eax, AMD_CP_HQD_ACTIVE
    cmp dword [rbx+rax*4], 1
    jne .fail
    ; and CP_HQD_PQ_BASE_LO must hold ring_va >> 8
    lea rcx, [bringup_ctx]
    mov rdx, [rcx+BC_RING_VA]
    shr rdx, 8
    mov eax, (AMD_GC_BASE_DW + 0x1fb1)   ; CP_HQD_PQ_BASE
    cmp dword [rbx+rax*4], edx
    jne .fail
    ret
.fail:
    lea rdi, [msg_bcmap]
    call print
    lea rdi, [msg_bcstate]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2j00. M2 prepare phase: allocate + copy + map the kernel image, kernarg,
; result and completion buffers, program SH_MEM, resolve the descriptor and
; fill the kernarg. This is the half of the M2 gate that failed on hardware at
; stage 0x14 (GPUVM mapping), so it is exercised here: every VA is walked back
; to prove the translation is identity.
; ---------------------------------------------------------------------------
test_m2_prepare:
    ; a real 9 MiB pool so the image copy and kernarg stores are valid memory
    lea rax, [m2_pool]
    add rax, 0x1fffff
    and rax, -0x200000
    mov [m2_vram_base], rax
    mov [m2_vram_cur], rax
    add rax, 0x900000
    mov [m2_vram_limit], rax

    ; page table arena
    lea rax, [m2_arena]
    mov [m2_desc+0], rax
    mov [m2_desc+8], rax
    mov qword [m2_desc+16], 16
    mov qword [m2_desc+24], 0
    lea rdi, [m2_desc]
    call amd_gpuvm_init
    test eax, eax
    jz .fail

    ; fake GFXK image holding one entry: k_smoke at desc_off 0x1500
    lea rdi, [m2_img]
    mov dword [rdi+0],  0x4b584647
    mov dword [rdi+4],  1
    mov dword [rdi+8],  1
    mov dword [rdi+0x10], 0x40        ; name_off
    mov dword [rdi+0x14], 0x1500      ; desc_off
    mov dword [rdi+0x18], 0x2b00      ; code_off
    mov dword [rdi+0x1c], 0x34        ; code_size
    lea rbx, [m2_img+0x40]
    lea rcx, [str_ksmoke]
    call strcopy

    lea rdi, [m2_desc]
    lea rsi, [m2_img]
    mov edx, 0x2000
    call amd_m2_prepare
    test eax, eax
    jz .fail

    ; kernel_object = img_va + desc_off
    mov rax, [amd_m2_img_va]
    add rax, 0x1500
    cmp [amd_m2_kernel_obj_va], rax
    jne .fail

    ; kernarg[0] = result VA
    mov rax, [amd_m2_karg_va]
    mov rcx, [amd_m2_res_va]
    cmp [rax], rcx
    jne .fail

    ; every mapped VA must translate to itself
    mov rax, [amd_m2_img_va]
    mov [m2_va_tab+0], rax
    mov rax, [amd_m2_karg_va]
    mov [m2_va_tab+8], rax
    mov rax, [amd_m2_res_va]
    mov [m2_va_tab+16], rax
    mov rax, [amd_m2_comp_va]
    mov [m2_va_tab+24], rax
    lea r15, [m2_va_tab]
    xor r14d, r14d
.walk:
    cmp r14d, 4
    jae .walks_done
    mov rsi, [r15+r14*8]
    lea rdi, [m2_desc]
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    mov rax, [r15+r14*8]
    cmp [walk_out], rax
    jne .fail
    inc r14d
    jmp .walk
.walks_done:
    ; the buffers must not collide
    mov rax, [amd_m2_img_va]
    cmp rax, [amd_m2_karg_va]
    je .fail
    cmp rax, [amd_m2_res_va]
    je .fail
    ret
.fail:
    lea rdi, [msg_m2prep]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2j0. GFXK kernel lookup by name (used by the M2 gate to find k_smoke's
; descriptor). Index-based lookup was rejected: repacking must not be able to
; silently dispatch the wrong kernel.
; ---------------------------------------------------------------------------
test_kern_find:
    lea rdi, [gfxk_img]
    mov dword [rdi+0],  0x4b584647     ; 'GFXK'
    mov dword [rdi+4],  1
    mov dword [rdi+8],  2              ; count
    ; entry 0: dummy
    mov dword [rdi+0x10], 0x40         ; name_off
    mov dword [rdi+0x14], 0x100        ; desc_off
    mov dword [rdi+0x18], 0x200
    mov dword [rdi+0x1c], 0x10
    ; entry 1: the one we look for
    mov dword [rdi+0x20], 0x46         ; name_off
    mov dword [rdi+0x24], 0x140        ; desc_off
    mov dword [rdi+0x28], 0x300
    mov dword [rdi+0x2c], 0x20
    ; names
    lea rbx, [gfxk_img+0x40]
    lea rcx, [str_dummy]
    call strcopy
    lea rbx, [gfxk_img+0x46]
    lea rcx, [str_ksmoke]
    call strcopy
    ; find k_smoke -> entry 1
    lea rdi, [gfxk_img]
    lea rsi, [str_ksmoke]
    lea rdx, [kernfind_out]
    call amd_kern_find
    test eax, eax
    jz .fail
    cmp dword [kernfind_out+0], 0x140
    jne .fail
    cmp dword [kernfind_out+4], 0x300
    jne .fail
    cmp dword [kernfind_out+8], 0x20
    jne .fail
    ; find dummy -> entry 0
    lea rdi, [gfxk_img]
    lea rsi, [str_dummy]
    lea rdx, [kernfind_out]
    call amd_kern_find
    test eax, eax
    jz .fail
    cmp dword [kernfind_out+0], 0x100
    jne .fail
    ; an absent name must not match
    lea rdi, [gfxk_img]
    lea rsi, [str_absent]
    lea rdx, [kernfind_out]
    call amd_kern_find
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_kfind]
    call print
    inc dword [failures]
    ret

; strcopy(rbx = dst, rcx = src) copies including the NUL
strcopy:
    push rax
.l:
    mov al, [rcx]
    mov [rbx], al
    inc rbx
    inc rcx
    test al, al
    jnz .l
    pop rax
    ret

; ---------------------------------------------------------------------------
; 2i3. TLB invalidate must CLEAR the sticky ACK, or the second invalidate in a
; bring-up short-circuits and the MEC keeps stale translations.
; ---------------------------------------------------------------------------
test_vm_invalidate_ack:
    lea rbx, [fake_bar0]
    ; ACK is sticky: start with every bit set to prove the code overwrites it
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 0xffffffff
    lea rdi, [fake_bar0]
    call amd_mmio_init
    xor esi, esi                       ; vmid 0
    call amd_vm_invalidate
    test eax, eax
    jz .fail
    ; The clear-write must put EXACTLY the vmid mask in ACK. A flat memory model
    ; cannot show write-1-to-clear, but it does show that the stale 0xffffffff
    ; was replaced by the mask, i.e. the clear happened with the right value.
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    cmp dword [rbx+rax*4], 1
    jne .fail
    ; the request must carry the flush-type bits and the per-VMID bit
    mov eax, AMD_GCVM_INVALIDATE_ENG0_REQ
    mov edx, [rbx+rax*4]
    test edx, AMD_GCVM_INVAL_L2_PTES
    jz .fail
    test edx, 1                        ; vmid 0
    jz .fail
    ; with ACK at 0 the poll must time out rather than claim success
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 0
    xor esi, esi
    call amd_vm_invalidate
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_tlb]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2i5. HQD selection: CP_HQD_* are a per-queue register file selected by
; GRBM_GFX_CNTL (PIPEID[1:0], MEID[3:2], VMID[7:4], QUEUEID[15:8]).
; kgd_hqd_load() selects ME (pipe_id/num_pipe_per_mec)+1 = 1 for the first MEC
; pipe before writing the block; without it every write is dropped.
; ---------------------------------------------------------------------------
test_hqd_select:
    lea rdi, [fake_bar0]
    call amd_mmio_init
    ; MEC1, pipe 0, queue 0, vmid 0 -> MEID(1)<<2 = 0x4
    mov edi, 1
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call amd_hqd_select
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_GRBM_GFX_CNTL
    cmp dword [rbx+rax*4], 0x4
    jne .fail
    ; MEC1, pipe 2, queue 5, vmid 3 -> 0x4 | 0x2 | 0x30 | 0x500 = 0x536
    mov edi, 1
    mov esi, 2
    mov edx, 5
    mov ecx, 3
    call amd_hqd_select
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_GRBM_GFX_CNTL
    cmp dword [rbx+rax*4], 0x536
    jne .fail
    ; deselect returns to ME0/pipe0/queue0/vmid0 = 0
    call amd_hqd_deselect
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_GRBM_GFX_CNTL
    cmp dword [rbx+rax*4], 0
    jne .fail
    ret
.fail:
    lea rdi, [msg_hqdsel]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2i4. GPUVM table cost is linear in the mapped span: with 4 KiB leaves the walk
; allocates root + L1 + (one L2 per 1 GiB) + (one L3 per 2 MiB of span).
; Mapping 64 MiB inside one 1 GiB region must consume exactly 35 arena pages:
;   root 1 + L1 1 + L2 1 + L3 32 = 35
; This pins the arithmetic behind the memory-budget plan: the whole 16 GiB costs
; 1 + 1 + 16 + 8192 = 8210 pages = 32.05 MiB of page tables (~2 ms per GiB to
; populate), so an arena sized from the memory map is what limits us - not the
; page-table format.
; ---------------------------------------------------------------------------
test_gpuvm_capacity:
    lea rax, [cap_arena]
    mov [m2_desc+0], rax
    mov [m2_desc+8], rax
    mov qword [m2_desc+16], 64
    mov qword [m2_desc+24], 0
    lea rdi, [m2_desc]
    call amd_gpuvm_init
    test eax, eax
    jz .fail
    ; 64 MiB identity = root + L1 + L2 + 32 L3 = 35 pages (capacity 64)
    lea rdi, [m2_desc]
    mov rsi, 0x8000000                ; 128 MiB VA start
    mov rdx, 0x8000000
    mov ecx, 0x4000000                ; 64 MiB
    mov r8d, 1
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail
    lea rax, [m2_desc]
    mov rcx, [rax+24]
    cmp rcx, 35
    jne .fail
    ; and asking for twice that must exceed a 64-page arena and fail cleanly
    lea rdi, [m2_desc]
    mov rsi, 0x8000000
    mov rdx, 0x8000000
    mov ecx, 0x8000000                ; 128 MiB in total
    mov r8d, 1
    call amd_gpuvm_map_range
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_gvcap]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2j3. Shader memory model: SH_MEM_CONFIG/BASES for the dispatch VMID.
; amdgpu programs these for every VMID before any dispatch; without them the
; shader engine keeps the reset address/prefetch mode.
; ---------------------------------------------------------------------------
test_sh_mem:
    lea rbx, [fake_bar0]
    lea rdi, [fake_bar0]
    call amd_mmio_init
    xor edi, edi                       ; vmid 0
    call amd_sh_mem_init
    test eax, eax
    jz .fail
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_GRBM_GFX_CNTL
    cmp dword [rbx+rax*4], 0           ; vmid 0 -> all-zero select
    jne .fail
    mov eax, AMD_MM_SH_MEM_CONFIG
    mov edx, 0x0000C00C
    cmp [rbx+rax*4], edx
    jne .fail
    ; SH_MEM_BASES must be LEFT ALONE: amdgpu only programs it for vmid != 0 and
    ; derives it per-VM (live: vmid 0 = 0, vmid 1 = 0x20001000).
    mov eax, AMD_MM_SH_MEM_BASES
    mov dword [rbx+rax*4], 0xdead
    xor edi, edi
    call amd_sh_mem_init
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_SH_MEM_BASES
    cmp dword [rbx+rax*4], 0xdead
    jne .fail
    ; a non-zero VMID must land in the GRBM_GFX_CNTL.VMID field (bit 4)
    mov edi, 3
    call amd_sh_mem_init
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_GRBM_GFX_CNTL
    cmp dword [rbx+rax*4], 0           ; VMID is left back at 0 afterwards
    jne .fail
    ret
.fail:
    lea rdi, [msg_shmem]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2k. GPUVM map + walk round trip at a 6.2 GiB identity VA - the address range
; the board's AllocatePages firmware blobs land in - which pins the PTE PFN
; field width (bits 12..47) end to end.
; (The header used to blame NASM for truncating the mask literal; it does not.
; The real stage-10b failures were a marker clobbering rsi/rcx and
; amd_gpuvm_map rejecting an identical remap.)
; ---------------------------------------------------------------------------
test_pfn_mask:
    lea rax, [pfn_arena]
    mov [desc2+0], rax
    mov [desc2+8], rax
    mov qword [desc2+16], 16
    mov qword [desc2+24], 0
    lea rdi, [desc2]
    call amd_gpuvm_init
    test eax, eax
    jz .fail
    lea rdi, [desc2]
    mov rsi, 0x00187a00000
    mov rdx, 0x00187a00000
    mov ecx, 12                  ; leaf shift
    xor r8d, r8d                 ; vram aperture (identity: VA == PA)
    call amd_gpuvm_map
    test eax, eax
    jz .fail
    lea rdi, [desc2]
    mov rsi, 0x00187a00000
    lea rdx, [pfn_out]
    call amd_gpuvm_walk
    push rdi
    push rsi
    mov [pfn_walkrc], eax
    test eax, eax
    jz .fail
    pop rsi
    pop rdi
    lea rax, [pfn_out]
    mov rcx, [rax]
    mov rax, 0x187a00000
    cmp rcx, rax
    jne .fail
    ; PTE layout: gfx10 keeps MTYPE at bits [50:48] (NV10 encoding), NOT at 57
    ; like gfx9. 2 << 57 would set bit 58 (NOALLOC) and leave MTYPE at NC.
    mov rax, AMD_PTE_MTYPE_CC
    mov rbx, 0x0002000000000000      ; 2 << 48
    cmp rax, rbx
    jne .fail
    mov rbx, 0x0400000000000000      ; 1 << 58 (NOALLOC) must be clear
    test rax, rbx
    jnz .fail
    ret
.fail:
    lea rdi, [msg_pfn]
    mov edi, [pfn_walkrc]
    call print_hex2
    lea rdi, [msg_nl2]
    call print
    lea rax, [pfn_out]
    mov rbx, [rax]
    mov esi, ebx
    call print_hex2
    mov esi, ebx
    shr esi, 16
    and esi, 0xffff
    call print_hex2
    mov esi, ebx
    shr esi, 32
    and esi, 0xffff
    call print_hex2
    lea rdi, [msg_nl2]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 3b. GPUVM range mapping (identity)
; ---------------------------------------------------------------------------
test_map_range:
    lea rax, [gpu_arena2]
    mov [desc2+0], rax
    mov qword [desc2+8], 0x02000000
    mov qword [desc2+16], 16
    mov qword [desc2+24], 0
    mov qword [desc2+32], 0
    mov qword [desc2+40], 0
    lea rdi, [desc2]
    call amd_gpuvm_init
    test eax, eax
    jz .fail
    lea rdi, [desc2]
    mov rsi, 0x00300000
    mov rdx, 0x00300000
    mov ecx, 3*4096
    xor r8d, r8d
    call amd_gpuvm_map_range
    test eax, eax
    jz .fail
    lea rdi, [desc2]
    mov rsi, 0x00300000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    cmp qword [walk_out], 0x00300000
    jne .fail
    lea rdi, [desc2]
    mov rsi, 0x00302000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    cmp qword [walk_out], 0x00302000
    jne .fail
    lea rdi, [desc2]
    mov rsi, 0x00303000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_range]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2i. AQL kernel dispatch onto the ring
; ---------------------------------------------------------------------------
test_dispatch:
    ; ring buffer used as the AQL queue (identity VA == buffer address)
    lea rax, [aql_ring]
    mov [amd_aql_ring_base], rax
    mov dword [amd_aql_wptr], 0
    ; canary past the packet boundary: amd_kernel_dispatch may not write beyond 64 bytes
    mov byte [aql_ring + AMD_AQL_PACKET_SIZE], 0xaa
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov rdi, 0x0000000012340000      ; kernel object
    mov rsi, 0x00000000abcd0000      ; kernarg
    mov rdx, 0x00000000beef0000      ; completion
    mov ecx, 256                     ; grid_x = 256 TOTAL work-items (= 4 workgroups of 64)
    mov r8d, 64                      ; wg_x = 64 work-items per work-group
    call amd_kernel_dispatch
    test eax, eax
    jz .fail
    ; wptr advanced by one packet (16 dwords)
    cmp dword [amd_aql_wptr], 16
    jne .fail
    lea rbx, [aql_ring]
    ; packet header = kernel dispatch type 2 (bits[7:0]) | barrier (bit 8) => 0x0102
    movzx eax, word [rbx+0]
    cmp eax, 0x0102
    jne .fail
    ; setup = 1 dimension (1-D dispatch), not 3
    movzx eax, word [rbx+AMD_AQL_SETUP]
    cmp eax, 1
    jne .fail
    ; workgroup sizes are sizes in work-items, not size-1
    movzx eax, word [rbx+AMD_AQL_WG_X]
    cmp eax, 64
    jne .fail
    movzx eax, word [rbx+AMD_AQL_WG_Y]
    cmp eax, 1
    jne .fail
    movzx eax, word [rbx+AMD_AQL_WG_Z]
    cmp eax, 1
    jne .fail
    ; reserved0 must be 0
    movzx eax, word [rbx+AMD_AQL_RESERVED0]
    test eax, eax
    jnz .fail
    ; grid_size is TOTAL work-items: 256, not 256/64 = 4 workgroups
    cmp dword [rbx+AMD_AQL_GRID_X], 256
    jne .fail
    cmp dword [rbx+AMD_AQL_GRID_Y], 1
    jne .fail
    cmp dword [rbx+AMD_AQL_GRID_Z], 1
    jne .fail
    cmp dword [rbx+AMD_AQL_PRIVATE_SIZE], 0
    jne .fail
    cmp dword [rbx+AMD_AQL_GROUP_SIZE], 0
    jne .fail
    ; kernel object / kernarg / completion (u64: low then high)
    cmp dword [rbx+AMD_AQL_KERNEL_OBJ], 0x12340000
    jne .fail
    cmp dword [rbx+AMD_AQL_KERNEL_OBJ+4], 0
    jne .fail
    cmp dword [rbx+AMD_AQL_KERNARG], 0xabcd0000
    jne .fail
    cmp dword [rbx+AMD_AQL_KERNARG+4], 0
    jne .fail
    cmp qword [rbx+AMD_AQL_RESERVED2], 0
    jne .fail
    cmp dword [rbx+AMD_AQL_COMPLETION], 0xbeef0000
    jne .fail
    cmp dword [rbx+AMD_AQL_COMPLETION+4], 0
    jne .fail
    ; nothing written past the 64-byte packet
    cmp byte [aql_ring + AMD_AQL_PACKET_SIZE], 0xaa
    jne .fail
    ret
.fail:
    lea rdi, [msg_disp]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
; 2j. kernel pack self-describing header lookup
; ---------------------------------------------------------------------------
test_kern_lookup:
    lea rbx, [kern_img]
    mov dword [rbx+0x00], 0x4b584647
    mov dword [rbx+0x04], 1
    mov dword [rbx+0x08], 2
    mov dword [rbx+0x0c], 0x2000
    mov dword [rbx+0x10], 0
    mov dword [rbx+0x14], 0x13c0
    mov dword [rbx+0x18], 0x2500
    mov dword [rbx+0x1c], 0x94
    mov dword [rbx+0x20], 0
    mov dword [rbx+0x24], 0x1400
    mov dword [rbx+0x28], 0x2600
    mov dword [rbx+0x2c], 0xbc
    mov rdi, rbx
    xor esi, esi
    lea rdx, [walk_out]
    call amd_kern_lookup
    test eax, eax
    jz .fail
    cmp dword [walk_out+0], 0x13c0
    jne .fail
    cmp dword [walk_out+4], 0x2500
    jne .fail
    cmp dword [walk_out+8], 0x94
    jne .fail
    mov rdi, rbx
    mov esi, 1
    lea rdx, [walk_out]
    call amd_kern_lookup
    test eax, eax
    jz .fail
    cmp dword [walk_out+0], 0x1400
    jne .fail
    mov rdi, rbx
    mov esi, 2
    lea rdx, [walk_out]
    call amd_kern_lookup
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_kern]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
test_gpuvm:
    lea rax, [gpu_arena]
    mov [gpuvm_desc+0], rax
    mov qword [gpuvm_desc+8], 0x01000000
    mov qword [gpuvm_desc+16], 8
    mov qword [gpuvm_desc+24], 0
    mov qword [gpuvm_desc+32], 1
    mov qword [gpuvm_desc+40], 0
    lea rdi, [gpuvm_desc]
    call amd_gpuvm_init
    test eax, eax
    jz .fail

    lea rdi, [gpuvm_desc]
    mov rsi, 0x20000000
    mov rdx, 0x50000000
    mov ecx, 12
    mov r8d, 1
    call amd_gpuvm_map
    test eax, eax
    jz .fail

    lea rdi, [gpuvm_desc]
    mov rsi, 0x00001000
    mov rdx, 0x40000000
    mov ecx, 12
    mov r8d, 1
    call amd_gpuvm_map
    test eax, eax
    jz .fail

    ; remapping the same VA with the SAME PA is a no-op, not an error: two
    ; firmware images in one container can share a 4 KiB page, and the mapping
    ; is already correct.
    lea rdi, [gpuvm_desc]
    mov rsi, 0x00001000
    mov rdx, 0x40000000
    mov ecx, 12
    mov r8d, 1
    call amd_gpuvm_map
    test eax, eax
    jz .fail

    ; remapping the same VA with a DIFFERENT PA must fail - that is a real
    ; conflict and would silently move a live mapping
    lea rdi, [gpuvm_desc]
    mov rsi, 0x00001000
    mov rdx, 0x70000000
    mov ecx, 12
    mov r8d, 1
    call amd_gpuvm_map
    test eax, eax
    jnz .fail

    lea rdi, [gpuvm_desc]
    mov rsi, 0x20000000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    cmp qword [walk_out+0], 0x50000000
    jne .fail
    cmp dword [walk_out+8], 1
    jne .fail
    cmp qword [walk_out+16], 4096
    jne .fail

    lea rdi, [gpuvm_desc]
    mov rsi, 0x00001000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jz .fail
    cmp qword [walk_out+0], 0x40000000
    jne .fail

    ; unmapped VA must fail
    lea rdi, [gpuvm_desc]
    mov rsi, 0x00002000
    lea rdx, [walk_out]
    call amd_gpuvm_walk
    test eax, eax
    jnz .fail
    ret
.fail:
    lea rdi, [msg_gpuvm]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
test_telemetry:
    mov eax, 45
    shl eax, 3
    shl rax, 21                           ; (45 C) in THM CUR_TEMP units
    lea rbx, [fake_bar0]
    mov edx, AMD_MM_THM_TCON_CUR_TMP
    mov [rbx+rdx*4], eax
    mov eax, AMD_MM_GRBM_STATUS
    mov dword [rbx+rax*4], 0x80000000      ; GRBM_STATUS.GUI_ACTIVE
    lea rdi, [fake_bar0]
    call amd_mmio_init
    xor edi, edi
    call driver_query_telemetry
    cmp dword [hud_temp_c], 45
    jne .fail
    cmp dword [hud_pstate_num], 0
    jne .fail
    ret
.fail:
    lea rdi, [msg_tele]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
test_alloc:
    mov qword [m2_vram_base], 0x10000000
    mov qword [m2_vram_cur], 0x10000000
    mov qword [m2_vram_limit], 0x20000000
    ; page granularity for every path: a small allocation must not eat 2 MiB
    mov rdi, 4096
    xor esi, esi                          ; GTT path
    call driver_alloc
    cmp rax, 0x10000000
    jne .fail
    cmp qword [m2_vram_cur], 0x10001000
    jne .fail
    mov rdi, 8192
    mov esi, 2                            ; coherent path
    call driver_alloc
    cmp rax, 0x10001000
    jne .fail
    cmp qword [m2_vram_cur], 0x10003000
    jne .fail
    ; the queue set the bring-up really makes: MQD 2 KiB, ring 4 KiB,
    ; EOP 2 KiB, rptr 4 KiB = four pages, not four 2 MiB bumps
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    mov rdi, 2048
    xor esi, esi
    call driver_alloc
    mov rdi, 4096
    xor esi, esi
    call driver_alloc
    cmp qword [m2_vram_cur], 0x10007000
    jne .fail
    ret
.fail:
    lea rdi, [msg_alloc]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; The ORDER of the queue load, not just the values.
;
; Every bug this driver has had in the queue path was a missing or misordered
; write: no EOP fetcher strobe, the poller armed after ACTIVE, ACTIVE before the
; base registers, the doorbell logic not enabled. A final-state assertion cannot
; see any of those, so this scans the MMIO trace against kgd_hqd_load
; (kfd_gfx_v10.c:209-289), which does exactly this and nothing else.
;
; Asserted invariants, each with the line it comes from:
;   1. a contiguous 56-dword block starting at CP_MQD_BASE_ADDR   (mqd_hqd loop)
;   2. DOORBELL_EN written after that block            ("Activate doorbell logic
;                                                        before triggering WPTR
;                                                        poll")
;   3. CP_HQD_EOP_RPTR with INIT_FETCHER set            ("Start the EOP fetcher")
;   4. CP_HQD_ACTIVE last of the CP writes              ("Enable the queue")
test_load_sequence:
    mov dword [amd_trace_n], 0
    mov dword [amd_doorbell_on], 0
    mov dword [amd_hqd_poll_enable], 0
    lea rbx, [fake_bar0]
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    mov eax, AMD_CP_HQD_ACTIVE
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]   ; hqd_load takes the register window
    xor esi, esi                  ; no poller queue mask
    mov edx, 1                    ; doorbell enabled
    call amd_hqd_load

    mov r15d, [amd_trace_n]
    test r15d, r15d
    jz .fail
    lea rbx, [amd_trace_buf]

    ; --- walk the block: base+0 .. base+55, except the ACTIVE slot ---
    ; amd_hqd_load copies 55 of the 56 registers and leaves CP_HQD_ACTIVE for the
    ; end. kgd_hqd_load instead copies all 56 (writing whatever ACTIVE the MQD
    ; holds - and ours holds 1) and then forces ACTIVE again. Our way cannot
    ; activate a queue whose BASE/CONTROL are still unwritten, so it is deliberate;
    ; this test encodes that contract rather than the kernel's exact ordering.
    xor ecx, ecx
.blk_scan:
    cmp ecx, r15d
    jae .fail
    mov eax, ecx
    shl eax, 3
    lea rdx, [rbx+rax]
    cmp dword [rdx], AMD_CP_MQD_BASE_ADDR
    je .blk_found
    inc ecx
    jmp .blk_scan
.blk_found:
    mov r14d, ecx                    ; index of the first block write
    xor r9d, r9d                     ; k = register index within the block
    mov r11d, ecx                    ; p = trace index
.blk_cont:
    cmp r9d, AMD_HQD_BLOCK_REGS
    jae .blk_done
    cmp r9d, AMD_HQD_ACTIVE_IDX      ; left for the end: consumes no trace entry
    jne .blk_check
    inc r9d
    jmp .blk_cont
.blk_check:
    cmp r11d, r15d
    jae .fail
    mov eax, r11d
    shl eax, 3
    lea rdx, [rbx+rax]
    mov eax, [rdx]
    mov r10d, AMD_CP_MQD_BASE_ADDR
    add r10d, r9d
    cmp eax, r10d
    jne .fail
    inc r11d
    inc r9d
    jmp .blk_cont

.blk_done:
    ; --- 2,3,4: scan forward from the block for the ordered writes ---
    mov ecx, r11d                    ; first index after the block
    xor r8d, r8d                     ; bit0 dbe, bit1 eop, bit2 active
.order_scan:
    cmp ecx, r15d
    jae .order_done
    mov eax, ecx
    shl eax, 3
    lea rdx, [rbx+rax]
    mov eax, [rdx]                   ; offset
    mov r10d, [rdx+4]                ; value

    ; ACTIVE must be the LAST CP write: nothing later may be a CP/HQD register
    cmp eax, AMD_CP_HQD_ACTIVE
    jne .not_active
    test r8d, 4
    jnz .fail                        ; ACTIVE written twice
    or r8d, 4
    jmp .order_next
.not_active:
    ; before ACTIVE: doorbell enable, then the EOP fetcher
    test r8d, 4
    jz .pre_active
    ; After ACTIVE only two things may appear: CP_PQ_STATUS.DOORBELL_ENABLE,
    ; which gfx_v10_0.c sets after activation for a doorbell ring, and the queue
    ; deselect (GRBM_GFX_CNTL - what amd_hqd_select/deselect write, not
    ; GRBM_GFX_INDEX).
    cmp eax, AMD_CP_PQ_STATUS
    je .order_next
    cmp eax, AMD_MM_GRBM_GFX_CNTL
    jne .fail
    jmp .order_next
.pre_active:
    cmp eax, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    jne .not_dbe
    test r10d, AMD_HQD_DOORBELL_EN
    jz .fail                         ; must carry DOORBELL_EN
    or r8d, 1
    jmp .order_next
.not_dbe:
    cmp eax, AMD_CP_HQD_EOP_RPTR
    jne .order_next
    test r10d, AMD_HQD_EOP_INIT_FETCHER
    jz .fail                         ; must carry INIT_FETCHER
    test r8d, 1
    jz .fail                         ; doorbell logic must be enabled first
    or r8d, 2
.order_next:
    inc ecx
    jmp .order_scan

.order_done:
    ; all three must have happened, in that order (the bits prove the order)
    cmp r8d, 7
    jne .fail
    ret
.fail:
    lea rdi, [msg_seq]
    call print
    inc dword [failures]
    ret

; ---------------------------------------------------------------------------
; 2m. MEC dequeue-before-load (amdgpu-wddm M44/M58). amd_hqd_dequeue writes
; CP_HQD_DEQUEUE_REQUEST = 1 under the same GRBM selection amd_hqd_load uses,
; then polls CP_HQD_ACTIVE bit 0 with a bounded count:
;
;   (i)  the dequeue write precedes the HQD block write (MMIO trace order)
;   (ii) ACTIVE is polled: a queue whose ACTIVE never clears returns 0 and
;        does not hang - the poll is bounded, and the request register is
;        restored afterwards
;   (iii) a queue already inactive returns 1 without writing anything
; ---------------------------------------------------------------------------
test_hqd_dequeue:
    ; --- case 1: ACTIVE stuck at 1 - the MEC never answers -----------------
    mov dword [amd_trace_n], 0
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_ACTIVE
    mov dword [rbx+rax*4], 1          ; ACTIVE stuck at 1
    mov eax, AMD_MM_CP_HQD_DEQUEUE_REQUEST
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov edi, 1
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call amd_hqd_select               ; same selection amd_hqd_load uses
    call amd_hqd_dequeue
    test eax, eax
    jnz .fail                         ; must time out, never hang
    lea rbx, [fake_bar0]
    mov eax, AMD_MM_CP_HQD_DEQUEUE_REQUEST
    cmp dword [rbx+rax*4], 0          ; request restored after the poll
    jne .fail
    mov eax, AMD_CP_HQD_ACTIVE
    cmp dword [rbx+rax*4], 1          ; still active - the poll observed it
    jne .fail

    ; (i) the dequeue write precedes the HQD block write amd_hqd_load emits
    mov r15d, [amd_trace_n]           ; trace length right after the dequeue
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]
    xor esi, esi
    mov edx, 1
    call amd_hqd_load                 ; appends the 56-dword block writes
    mov r12d, [amd_trace_n]
    lea rbx, [amd_trace_buf]
    xor ecx, ecx                      ; scan for the dequeue request write
.find_req:
    cmp ecx, r15d
    je .fail                          ; no dequeue write before the load
    mov eax, ecx
    shl eax, 3
    lea rdx, [rbx+rax]
    cmp dword [rdx], AMD_MM_CP_HQD_DEQUEUE_REQUEST
    jne .next_req
    cmp dword [rdx+4], 1              ; CP_HQD_DEQUEUE_REQUEST = 1 (DRAIN_PIPE)
    jne .next_req
    mov r14d, ecx                     ; dequeue write index
    jmp .req_found
.next_req:
    inc ecx
    jmp .find_req
.req_found:
    mov ecx, r15d                     ; first HQD block write is at/after the load
.find_block:
    cmp ecx, r12d
    je .fail
    mov eax, ecx
    shl eax, 3
    lea rdx, [rbx+rax]
    cmp dword [rdx], AMD_CP_MQD_BASE_ADDR
    je .block_found
    inc ecx
    jmp .find_block
.block_found:
    cmp r14d, ecx                     ; dequeue before block write (r14d < ecx)
    jge .fail

    ; --- case 2: ACTIVE already clear - success, and nothing is written -----
    mov dword [amd_trace_n], 0
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_ACTIVE
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    call amd_hqd_dequeue              ; reads ACTIVE first, writes nothing
    test eax, eax
    jz .fail
    cmp dword [amd_trace_n], 0
    jne .fail
    ret
.fail:
    lea rdi, [msg_dequeue]
    call print
    inc dword [failures]
    ret

print_hex4:
    push rsi
    shr esi, 16
    call print_hex2
    pop rsi
    jmp print_hex2

; ---------------------------------------------------------------------------
; Doorbell path: byte offsets and range values, from kfd_mqd_v10.c and
; gfx_v10_0.c. The MEC range is in BYTES (index*8) and DOORBELL_OFFSET is masked
; to 0x0ffffffc, so both derive from the same index and must agree.
test_doorbell:
    ; --- MQD carries DOORBELL_OFFSET | BIF_DROP when a doorbell is armed ---
    mov dword [amd_doorbell_on], 1
    lea rdi, [mqd_buf]
    mov rsi, 0x0000000200001000   ; mqd va
    mov rdx, 0x0000000300002000   ; ring va
    mov ecx, 4096                 ; ring bytes
    xor r8d, r8d                  ; vmid 0
    mov r9, 0x0000000400003000    ; eop va
    lea r10, [rptr_report_buf]
    call amd_mqd_init
    lea rbx, [mqd_buf]
    mov eax, [rbx+MQD_PQ_DOORBELL_CONTROL]
    cmp eax, 0x0a                 ; index 1 -> 8 bytes, plus AQL BIF_DROP
    jne .fail

    ; --- hqd_load programs the MEC range in BYTES: 8 and 16 ---
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_MEC_DOORBELL_RANGE_LOWER
    mov dword [rbx+rax*4], 0
    mov eax, AMD_CP_MEC_DOORBELL_RANGE_UPPER
    mov dword [rbx+rax*4], 0
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]   ; hqd_load takes the register window
    xor esi, esi                  ; no poller queue mask
    mov edx, 1                    ; doorbell enabled
    call amd_hqd_load
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_MEC_DOORBELL_RANGE_LOWER
    mov ecx, [rbx+rax*4]
    cmp ecx, 8
    jne .fail
    mov eax, AMD_CP_MEC_DOORBELL_RANGE_UPPER
    mov ecx, [rbx+rax*4]
    cmp ecx, 16
    jne .fail

    ; --- CP_HQD_ERROR must be captured BEFORE the block copy stamps it ---
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_ERROR
    mov dword [rbx+rax*4], 0xdeadbeef
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov dword [amd_dbg_n], 0
    mov dword [amd_wptrsync_on], 1
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]
    xor esi, esi
    xor edx, edx
    call amd_hqd_load
    cmp dword [amd_dbg_words+20], 0xdeadbeef
    jne .fail
    cmp dword [amd_dbg_n], 6
    jb .fail

    ; --- \LLMWPTRSYNC: reconcile WPTR with the queue's LIVE rptr, before the block
    ; copy overwrites it. Queue 4 KiB -> QUEUE_SIZE 9 -> queue_size 1024; plant
    ; rptr=0x300 so kfd's formula must produce the next queue boundary, not 0.
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_PQ_RPTR
    mov dword [rbx+rax*4], 0x300
    mov eax, AMD_GCVM_INVALIDATE_ENG0_ACK
    mov dword [rbx+rax*4], 1
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov dword [amd_wptrsync_on], 1
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]
    xor esi, esi
    xor edx, edx
    call amd_hqd_load
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_PQ_WPTR_LO
    cmp dword [rbx+rax*4], 0x700     ; (0x300) + 1024, per kgd_hqd_load
    jne .fail
    ; flag off: WPTR stays as the MQD left it (0)
    mov dword [amd_wptrsync_on], 0
    mov eax, AMD_CP_HQD_PQ_WPTR_LO
    mov dword [rbx+rax*4], 0
    mov eax, AMD_CP_HQD_PQ_RPTR
    mov dword [rbx+rax*4], 0x300
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]
    xor esi, esi
    xor edx, edx
    call amd_hqd_load
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_HQD_PQ_WPTR_LO
    cmp dword [rbx+rax*4], 0
    jne .fail

    ; --- \LLMQOS: PERSISTENT_STATE must equal the live working value ---
    mov dword [amd_qos_on], 1
    lea rdi, [mqd_buf]
    mov rsi, 0x0000000200001000
    mov rdx, 0x0000000300002000
    mov ecx, 4096
    xor r8d, r8d
    mov r9, 0x0000000400003000
    lea r10, [rptr_report_buf]
    call amd_mqd_init
    lea rbx, [mqd_buf]
    mov eax, [rbx+MQD_PERSISTENT_STATE]
    cmp eax, 0x0be05301            ; the value measured on the working queue
    jne .fail
    ; and off by default, so a cycle can compare the two
    mov dword [amd_qos_on], 0
    lea rdi, [mqd_buf]
    mov rsi, 0x0000000200001000
    mov rdx, 0x0000000300002000
    mov ecx, 4096
    xor r8d, r8d
    mov r9, 0x0000000400003000
    lea r10, [rptr_report_buf]
    call amd_mqd_init
    lea rbx, [mqd_buf]
    mov eax, [rbx+MQD_PERSISTENT_STATE]
    cmp eax, 0x00005301
    jne .fail

    ; --- DOORBELL_ENABLE must be set for a doorbell ring (the live GPU has it) ---
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_PQ_STATUS
    mov dword [rbx+rax*4], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    lea rdi, [mqd_buf + MQD_HQD_BLOCK_OFF]
    xor esi, esi
    mov edx, 1
    call amd_hqd_load
    lea rbx, [fake_bar0]
    mov eax, AMD_CP_PQ_STATUS
    mov ecx, [rbx+rax*4]
    test ecx, AMD_DBE_ENABLE
    jz .fail

    ; --- the doorbell write must be readable back (proves the BAR is writable) ---
    mov dword [amd_doorbell_on], 1        ; the previous check left it off
    lea rax, [fake_bar2]
    mov [amd_doorbell_ptr], rax
    mov dword [amd_dbg_words+8], 0
    mov dword [amd_dbg_words+12], 0
    mov esi, 0x10
    call amd_aql_submit
    mov eax, [amd_dbg_words+8]
    cmp eax, 1                    ; the value we rang with
    jne .fail
    mov eax, [amd_dbg_words+12]   ; CP_PQ_STATUS as seen right after the ring
    test eax, eax
    jz .fail

    ; --- submit rings the doorbell at BAR2 + 8 with the packet count ---
    lea rax, [fake_bar2]
    mov [amd_doorbell_ptr], rax
    lea rax, [aql_ring]
    mov [amd_aql_ring_base], rax
    mov dword [amd_aql_wptr], 0
    lea rdi, [fake_bar0]
    call amd_mmio_init
    mov esi, 0x10                 ; 16 dwords = one 64-byte AQL packet
    call amd_aql_submit
    test eax, eax
    jz .fail
    cmp dword [fake_bar2+8], 1    ; wptr counts 64-byte packets
    jne .fail
    cmp dword [fake_bar2+12], 0   ; upper half stays 0
    jne .fail
    ; and with the doorbell off nothing may be written there
    mov dword [amd_doorbell_on], 0
    mov dword [fake_bar2+8], 0xdead
    mov esi, 0x20
    call amd_aql_submit
    cmp dword [fake_bar2+8], 0xdead
    jne .fail
    ret
.fail:
    mov dword [amd_doorbell_on], 0
    lea rdi, [msg_doorbell]
    call print
    inc dword [failures]
    ret


; ---------------------------------------------------------------------------
print:
    push rdi
    xor edx, edx
.strlen:
    cmp byte [rdi+rdx], 0
    je .go
    inc rdx
    jmp .strlen
.go:
    pop rsi
    mov eax, 1
    mov edi, 2
    syscall
    ret

print_hex2:
    lea rdi, [hx2]
    mov eax, esi
    shr eax, 4
    and eax, 0xf
    add al, '0'
    cmp al, '9'
    jbe .a
    add al, 7
.a:
    mov [rdi], al
    mov eax, esi
    and eax, 0xf
    add al, '0'
    cmp al, '9'
    jbe .b
    add al, 7
.b:
    mov [rdi+1], al
    jmp print

section .data
failures:     dd 0
hx2:          db "00", 0
msg_nl2:      db 10, 0
msg_nl:              db 10, 0
msg_seq:            db "FAIL: hqd_load write sequence", 10, 0
msg_dequeue:        db "FAIL: amd_hqd_dequeue (MEC dequeue-before-load)", 10, 0
msg_doorbell:        db "FAIL: doorbell encoding", 10, 0
msg_popcount: db "FAIL: amd_popcount", 10, 0
msg_cu:       db "FAIL: amd_detect_cu_config", 10, 0
msg_cu_unlock: db "FAIL: amd_enable_all_cus", 10, 0
msg_cp:       db "FAIL: amd_cp_load_pfp", 10, 0
msg_rlc:      db "FAIL: amd_rlc_*", 10, 0
msg_psp:      db "FAIL: amd_psp_*", 10, 0
msg_cpen:     db "FAIL: amd_cp_enable", 10, 0
msg_vm:       db "FAIL: amd_vm_attach", 10, 0
msg_hqd:      db "FAIL: amd_hqd_load", 10, 0
msg_aql:      db "FAIL: amd_aql_*", 10, 0
msg_bc:       db "FAIL: bringup stage=", 10, 0
msg_bcstate:  db "FAIL: bringup state", 10, 0
msg_bcmap:    db "FAIL: bringup(mapped) stage=", 0
msg_range:    db "FAIL: amd_gpuvm_map_range", 10, 0
msg_pfn:      db "FAIL: PTE PFN mask / map+walk round-trip", 10, 0
msg_qpool:    db "FAIL: queue allocations failed in the bring-up pool", 10, 0
msg_shmem:    db "FAIL: amd_sh_mem_init", 10, 0
msg_tlb:      db "FAIL: amd_vm_invalidate ACK/REQ", 10, 0
msg_gvcap:    db "FAIL: amd_gpuvm capacity arithmetic", 10, 0
msg_hqdsel:   db "FAIL: amd_hqd_select layout", 10, 0
msg_kfind:    db "FAIL: amd_kern_find", 10, 0
msg_m2prep:   db "FAIL: amd_m2_prepare", 10, 0
str_dummy:    db "dummy", 0
str_ksmoke:   db "k_smoke", 0
str_absent:   db "nope", 0
msg_mqd:      db "FAIL: MQD offsets drifted from v10_structs.h", 10, 0
msg_pfnw:     db "FAIL: PTE PFN mask / walk returned 0", 10, 0
msg_mapfail:   db "FAIL: amd_gpuvm_map returned 0", 10, 0
msg_disp:     db "FAIL: amd_kernel_dispatch", 10, 0
msg_kern:     db "FAIL: amd_kern_lookup", 10, 0
msg_gpuvm:    db "FAIL: amd_gpuvm map/walk", 10, 0
msg_tele:     db "FAIL: driver_query_telemetry", 10, 0
msg_alloc:    db "FAIL: driver_alloc", 10, 0

section .bss
; --- driver state (normally in state.inc for the GUEST build) ---
amd_bar0:           resq 1
amd_cu_info:        resb 32
amd_enable_cus:     resd 1
amd_usable_fb_size: resq 1
amd_aql_ring_base:  resq 1
amd_aql_doorbell:   resq 1
amd_aql_wptr:       resq 1
amd_aql_wptr_poll:  resq 1
amd_hqd_poll_cntl:  resd 1
amd_hqd_poll_enable: resd 1
amd_dbg_words:      resd 16   ; facts 0..15; keep >= (max index+1)
amd_dbg_n:          resd 1
amd_tco_hold:       resd 1
amd_doorbell_on:    resd 1
amd_doorbell_ptr:   resq 1
amd_hqd_sel_meid:   resd 1
amd_hqd_sel_pipe:   resd 1
amd_hqd_sel_queue:  resd 1
amd_hqd_sel_vmid:   resd 1
amd_hqd_slot_packed:resd 1
amd_dequeue_on:     resd 1
amd_qos_on:         resd 1
amd_wptrsync_on:    resd 1
amd_sched_on:       resd 1
amd_dump_hqd_on:    resd 1
amd_hqd_live_rptr:  resd 1
gpu_bar0:           resq 1
amd_fb_bar:         resq 1
m1_usable_fb:       resq 1
m2_vram_base:       resq 1
m2_vram_cur:        resq 1
m2_vram_limit:      resq 1
hud_temp_c:         resd 1
hud_pstate_num:     resd 1
hud_wait_busy:      resq 1
hud_wait_tot:       resq 1
amd_gpuvm_desc:     resq 6
amd_gpuvm_fail_va: resq 1
amd_m2_result:      resq 1
amd_m2_img_va:      resq 1
amd_m2_karg_va:     resq 1
amd_m2_kernel_obj_va: resq 1
amd_m2_res_va:      resq 1
amd_m2_comp_va:     resq 1

alignb 4096
fake_bar0:          resb 0x60000
amd_psp_ring_buf:   resb 0x1000
amd_psp_cmd_buf:    resb 0x400
amd_psp_fence_buf:  resd 1
amd_psp_fence_seq:  resd 1
amd_psp_low_base:   resq 1
amd_psp_ring_ptr:   resq 1
amd_psp_cmd_ptr:    resq 1
amd_psp_fence_ptr:  resq 1
amd_psp_fw_type_tmp: resd 1
amd_psp_req_ptr:    resq 1
amd_psp_req_len:    resq 1
amd_psp_req_type:   resd 1
amd_psp_req_mode:   resd 1
amd_psp_tmr_ptr:    resq 1
amd_psp_fwcopy_ptr: resq 1
amd_psp_fwcopy_gpuva: resq 1
gpu_arena:          resb 8*4096
gpuvm_desc:         resq 6
walk_out:           resq 3
pfn_fail:           resd 2
pfn_walkrc:         resd 2
alignb 4096
pfn_arena:          resb 16*4096
pfn_out:            resq 3
pfn_step:           resd 2
jt_data:            resd 4
hqd_block:          resd 56
gfxk_img:           resb 0x100
rptr_report_buf:    resd 4
m2_va_tab:          resq 4
m2_desc:            resq 6
alignb 4096
m2_arena:           resb 16*4096
m2_img:             resb 0x2000
m2_pool:            resb 0x900000
alignb 4096
cap_arena:          resb 512*1024
kernfind_out:       resd 3
mqd_buf:            resb 2048
bringup_ctx:        resb 192
fw_pfp:             resb 0x200
fw_me:              resb 0x200
fw_ce:              resb 0x200
fw_mec:             resb 0x200
fw_rlc:             resb 0x200
desc2:              resq 6
gpu_arena2:         resb 16*4096
aql_ring:           resb 4096
amd_trace_n:        resd 1
amd_trace_buf:      resb 8*512
fake_bar2:          resb 256
kern_img:           resb 0x2000
