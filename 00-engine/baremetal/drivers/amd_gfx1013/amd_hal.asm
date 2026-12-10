; ============================================================================
; drivers/amd_gfx1013/amd_hal.asm - AMD bare-metal GPU HAL (gfx1013 / BC-250)
;
; Implements the 8-function contract from baremetal/hal/gpu_ops.inc so the UEFI
; loader, GGUF engine, and TUI/HUD talk to the BC-250 exactly as to an NVIDIA
; part. Mechanisms used are AMD-specific:
;   * MMIO through BAR0 with SOC15 GRBM_GFX_INDEX instance selection.
;   * gfx10 GPUVM 4-level page tables (amd_gpuvm.asm).
;   * HSA AQL kernel-dispatch packets (the gfx10 arithmetic queue is AQL).
;   * 64-bit completion signals in coherent (GTT) memory.
;   * Telemetry from GRBM_STATUS and THM_TCON_CUR_TMP.
;
; Bring-up status (honest): BAR0/CU discovery, GPUVM arena init, coherent bump
; allocation, DMA memcpy, AQL packet construction, and telemetry are implemented.
; PSP firmware load, RLC/MEC HQD queue init, and SDMA are NOT implemented yet;
; driver_init_hw stops at that stage and returns 0. See bc250/PROJECT_STATUS.md.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%ifdef AMD_STATE_EXTERN
extern gpu_bar0
extern m1_usable_fb
extern m2_vram_base
extern m2_vram_cur
extern m2_vram_limit
extern hud_temp_c
extern hud_pstate_num
extern hud_wait_busy
extern hud_wait_tot
extern amd_bar0
extern amd_cu_info
extern amd_gpuvm_desc
extern amd_usable_fb_size
extern amd_aql_ring_base
extern amd_aql_doorbell
extern amd_aql_wptr
extern amd_mmio_init
extern amd_rreg32
extern amd_detect_cu_config
extern amd_gpuvm_init
%endif

; --- GPU alloc flags (mirrors gpu_model.asm / nvrm.asm) ---
%define GPU_ALLOC_SYSMEM    1
%define GPU_ALLOC_CPU       2
%define GPU_ALLOC_CONTIG    4
%define GPU_ALLOC_LOW_VA    8
%define GPU_ALLOC_WC        16
%define GPU_ALLOC_CACHED    32

; --- HSA AQL kernel-dispatch packet (64 bytes) ---
%define AMD_AQL_HEADER          0     ; u16: type(2=kernel dispatch) | barrier<<8
%define AMD_AQL_SETUP           2     ; u16: bits[1:0] = number of dimensions (1, 2, or 3);
                                        ; bits[2:15] reserved, must be 0
                                        ; (hsa_kernel_dispatch_packet_setup_t, HSA SysArch 2.9.6)
%define AMD_AQL_RESERVED0       10    ; u16: reserved, must be 0
%define AMD_AQL_WG_X            4     ; u16
%define AMD_AQL_WG_Y            6     ; u16
%define AMD_AQL_WG_Z            8     ; u16
%define AMD_AQL_GRID_X          12    ; u32
%define AMD_AQL_GRID_Y          16    ; u32
%define AMD_AQL_GRID_Z          20    ; u32
%define AMD_AQL_PRIVATE_SIZE    24    ; u32
%define AMD_AQL_GROUP_SIZE      28    ; u32 (LDS bytes)
%define AMD_AQL_KERNEL_OBJ      32    ; u64
%define AMD_AQL_KERNARG         40    ; u64
%define AMD_AQL_RESERVED2       48    ; u64
%define AMD_AQL_COMPLETION      56    ; u64
%define AMD_AQL_PACKET_SIZE     64

%define AMD_AQL_TYPE_KERNEL       2
%define AMD_AQL_BARRIER_SHIFT     8
; ----------------------------------------------------------------------------
; amd_aql_dispatch(rdi = pkt, rsi = kernel_obj_va, rdx = kernarg_va,
;                  ecx = grid_x, r8d = grid_y, r9d = wg_x, r10d = wg_y,
;                  r11 = completion_signal_cpu_ptr ; stack: lds_bytes, private)
; Builds a ready-to-submit AQL kernel-dispatch packet.
; (Completed by driver_fill_launch below, which is the HAL-facing entry.)
; ----------------------------------------------------------------------------
api amd_aql_dispatch
    push rbx
    mov rbx, rdi
    ; header: kernel dispatch + barrier bit
    mov eax, AMD_AQL_TYPE_KERNEL | (1 << AMD_AQL_BARRIER_SHIFT)
    mov [rbx+AMD_AQL_HEADER], ax
    mov ax, 1                       ; setup = 1 dimension (1-D dispatch); bits[2:15] reserved 0
    mov [rbx+AMD_AQL_SETUP], ax
    mov [rbx+AMD_AQL_WG_X], r9w
    mov [rbx+AMD_AQL_WG_Y], r10w
    mov word [rbx+AMD_AQL_WG_Z], 1
    mov word [rbx+AMD_AQL_RESERVED0], 0   ; reserved, must be 0
    mov [rbx+AMD_AQL_GRID_X], ecx
    mov [rbx+AMD_AQL_GRID_Y], r8d
    mov dword [rbx+AMD_AQL_GRID_Z], 1
    mov dword [rbx+AMD_AQL_PRIVATE_SIZE], 0
    mov dword [rbx+AMD_AQL_GROUP_SIZE], 0
    mov [rbx+AMD_AQL_KERNEL_OBJ], rsi
    mov [rbx+AMD_AQL_KERNARG], rdx
    mov qword [rbx+AMD_AQL_RESERVED2], 0
    mov [rbx+AMD_AQL_COMPLETION], r11
    mov eax, 1
    pop rbx
    ret

; ----------------------------------------------------------------------------
; driver_init_hw() -> eax = 1 ok / 0 fail
; ----------------------------------------------------------------------------
api driver_init_hw
    push rbx

    ; Stage 1: bind the MMIO layer to BAR0 (mapped by gpu_probe).
    mov rdi, [gpu_bar0]
    test rdi, rdi
    jz .fail
    call amd_mmio_init

    ; Stage 2: probe the shader-array configuration (CC / SPI / RLC WGP masks).
    lea rdi, [amd_cu_info]
    call amd_detect_cu_config
    test eax, eax
    jz .fail

    ; Stage 2b: optionally expose all 40 CUs before any queue is programmed.
    ; Gated on amd_enable_cus because a fused-off CU can be defective.
    mov eax, [amd_enable_cus]
    test eax, eax
    jz .no_cu_unlock
    call amd_enable_all_cus
.no_cu_unlock:

    ; Stage 3: publish the usable pool. The BC-250 has no dedicated local VRAM;
    ; the model pool is the shared GTT window the loader discovered.
    mov rax, [m1_usable_fb]
    test rax, rax
    jz .fail
    mov [m2_vram_base], rax
    add rax, 0x02000000                 ; reserve 32 MiB for firmware/rings
    mov [m2_vram_cur], rax
    mov rdx, [amd_usable_fb_size]
    test rdx, rdx
    jnz .have_size
    mov rdx, 0x100000000                ; 4 GiB default aperture if loader silent
.have_size:
    mov rcx, [m2_vram_base]
    add rcx, rdx
    mov [m2_vram_limit], rcx

    ; Stage 4: initialise the GPUVM arena (loader fills amd_gpuvm_desc+16/8).
    lea rdi, [amd_gpuvm_desc]
    cmp qword [rdi+16], 0
    je .stage5
    call amd_gpuvm_init
    test eax, eax
    jz .fail

.stage5:
    ; Stage 5 (NOT IMPLEMENTED): PSP firmware load (cyan_skillfish2_{rlc,mec2,mec,
    ; sdma}.bin), RLC + MEC HQD queue programming, and AQL queue enable.
    xor eax, eax
    jmp .out
.fail:
    xor eax, eax
.out:
    pop rbx
    ret

; ----------------------------------------------------------------------------
; driver_alloc(rdi = bytes, rsi = flags) -> rax = GPU VA (0 on fail)
; flags bit 1 (2) = coherent CPU+GPU sysmem, identity-mapped (PA == GPU VA).
; ----------------------------------------------------------------------------
api driver_alloc
    ; Page granularity, for every path. This used to round the *size* up to
    ; 2 MiB for the GTT path, so a 2 KiB MQD consumed 2 MiB and the four queue
    ; structures (MQD, ring, EOP, rptr = 10 KiB total) ate an entire 8 MiB pool,
    ; leaving nothing for the M2 buffers - measured on the board as M2 failure
    ; code 0x01 (image allocation failed) with a clean bring-up behind it.
    ;
    ; Nothing needs 2 MiB alignment yet: the MQD wants 4-byte, the ring 256-byte,
    ; the EOP ring 256-byte and the rptr report 4-byte, and 4 KiB satisfies all
    ; of them. 2 MiB alignment returns with the 2 MiB *block* mapping path, where
    ; it belongs to the tensor allocation, not to every bump.
    mov rax, rdi
    add rax, 4095
    jc .fail
    and rax, -4096
    mov rdx, [m2_vram_cur]
    mov rcx, rdx
    add rdx, rax
    jc .fail
    cmp rdx, [m2_vram_limit]
    ja .fail
    mov [m2_vram_cur], rdx
    mov rax, rcx
    ret
.fail:
    xor eax, eax
    ret

; ----------------------------------------------------------------------------
; driver_dma_copy(rdi = dst_va, rsi = src_va, rdx = bytes) -> eax = 1 ok
; GTT memory is CPU-coherent on the BC-250, so a copy inside the coherent
; window is a plain memcpy. SDMA copy engine: TODO.
; ----------------------------------------------------------------------------
api driver_dma_copy
    mov rcx, rdx
    test rcx, rcx
    jz .ok
    rep movsb
.ok:
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; driver_submit_compute(rdi = aql_packet_va, rsi = num_dwords)
; Requires an initialized MEC/HQD AQL queue (stage 5). Rings the queue doorbell
; when amd_aql_doorbell is set.
; ----------------------------------------------------------------------------
api driver_submit_compute
    ; rdi = AQL packet VA (coherent, already visible), rsi = num_dwords
    mov rax, [amd_aql_ring_base]
    test rax, rax
    jz .no_queue
    test rsi, rsi
    jz .no_queue
    mov eax, [amd_aql_wptr]
    add eax, esi
    mov [amd_aql_wptr], eax
    mov esi, eax
    call amd_aql_submit
.no_queue:
    ret

; ----------------------------------------------------------------------------
; driver_wait_u64(rdi = completion_signal cpu ptr, rsi = target) -> eax = 1 ok
; Spins until the GPU writes >= target, sampling GRBM_STATUS for the HUD.
; ----------------------------------------------------------------------------
api driver_wait_u64
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    xor r14d, r14d
.loop:
    mov rax, [rbx]
    cmp rax, r12
    jae .done
    mov edi, AMD_MM_GRBM_STATUS
    call amd_rreg32
    test eax, AMD_GRBM_GUI_ACTIVE
    jz .nosample
    inc r13d
.nosample:
    inc r14d
    mov [hud_wait_busy], r13
    mov [hud_wait_tot], r14
    jmp .loop
.done:
    mov eax, 1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; driver_fill_launch(rdi = pkt, rsi = kernel_obj_va, rdx = kernarg_va,
;                    ecx = grid_x, r8d = grid_y, r9d = wg_packed, r10 = completion_ptr)
; HAL-facing wrapper. AMD maps the NVIDIA QMD fields as:
;   rsi = AQL kernel_object, rdx = AQL kernarg_address, r9d = (wg_y<<16)|wg_x.
; ----------------------------------------------------------------------------
api driver_fill_launch
    mov r11, r10                        ; completion signal cpu ptr
    mov r10d, r9d
    shr r10d, 16                        ; wg_y
    movzx r9d, r9w                      ; wg_x
    jmp amd_aql_dispatch

; ----------------------------------------------------------------------------
; driver_query_telemetry(rdi = flags)
; Updates hud_temp_c (die temperature, deg C), hud_pstate_num, and VRAM counters.
; Verified sources: THM_TCON_CUR_TMP.CUR_TEMP (11 bits @21, units of 1/8 C) and
; GRBM_STATUS.GUI_ACTIVE.
; ----------------------------------------------------------------------------
api driver_query_telemetry
    push rbx
    mov edi, AMD_MM_THM_TCON_CUR_TMP
    call amd_rreg32
    shr eax, 21
    and eax, 0x7ff
    shr eax, 3                          ; 1/8 C -> whole C
    mov [hud_temp_c], eax

    mov edi, AMD_MM_GRBM_STATUS
    call amd_rreg32
    test eax, AMD_GRBM_GUI_ACTIVE
    jz .idle
    mov dword [hud_pstate_num], 0        ; P0 (busy)
    jmp .done
.idle:
    mov dword [hud_pstate_num], 8        ; P8 (idle)
.done:
    pop rbx
    ret

; ----------------------------------------------------------------------------
; NVIDIA-RM compatibility shims: the shared TUI/HUD (ui/tui_hud.inc) calls
; m2_zero/m2_rm_control to poll temperature and P-state. On AMD those effects are
; provided by driver_query_telemetry; the shims keep the HUD assembling and
; report "no RM telemetry" so the HUD falls back to its defaults.
; ----------------------------------------------------------------------------
api m2_zero
    push rdi
    xor eax, eax
    rep stosb
    pop rdi
    ret

api m2_rm_control
    xor eax, eax
    ret
