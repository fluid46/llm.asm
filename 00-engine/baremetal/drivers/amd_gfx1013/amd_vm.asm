; ============================================================================
; drivers/amd_gfx1013/amd_vm.asm - gfx1013 GPUVM context attach + TLB invalidate
;                                 and CP ME/PFP/CE enable
;
; Ports the register sequences from gfxhub_v2_0 / gmc_v10_0 (VM context base +
; invalidate) and gfx_v10_0_cp_gfx_enable. All registers verified from
; gc_10_1_0_offset.h (GCVM_*, base segment 0; CP_ME_CNTL/CP_STAT segment 0).
;
; The gfx10 VM context page-table base registers are per-VMID:
;   GCVM_CONTEXT<n>_PAGE_TABLE_BASE_ADDR_LO32 = 0x168b + 2n
;   GCVM_CONTEXT<n>_PAGE_TABLE_BASE_ADDR_HI32 = 0x168c + 2n
;   GCVM_CONTEXT<n>_CNTL                      = 0x1620 + n
; Invalidate engine 0 (gfx): REQ 0x1643, ACK 0x1655, address range 0x1667/0x1668.
;
; Status: register sequences are unit-tested against a synthetic BAR0. Not yet
; run on BC-250 silicon. Only invalidation engine 0 is done (single compute
; engine bring-up); multi-engine invalidation is TODO.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

%define AMD_CP_ME_CNTL             (AMD_GC_BASE_DW + 0x0f56)
%define AMD_ME_HALT                (1 << 0x1c)
%define AMD_PFP_HALT               (1 << 0x1a)
%define AMD_CE_HALT                (1 << 0x18)

; GCVM_* live at GC segment-0 offset + GC base (SOC15_REG_OFFSET(GC,0,...)),
; i.e. absolute dword 0x1260 + local offset.
%define AMD_GCVM_CONTEXT0_CNTL        (AMD_GC_BASE_DW + 0x1620)
%define AMD_GCVM_CONTEXT0_PT_LO32     (AMD_GC_BASE_DW + 0x168b)   ; _PAGE_TABLE_BASE_ADDR_LO32
%define AMD_GCVM_INVALIDATE_ENG0_REQ  (AMD_GC_BASE_DW + 0x1643)
%define AMD_GCVM_INVALIDATE_ENG0_ACK  (AMD_GC_BASE_DW + 0x1655)
; ---- MEC/HQD AQL queue (kgd_hqd_load, gfx10) ----
%define AMD_CP_MQD_BASE_ADDR        (AMD_GC_BASE_DW + 0x1fa9)
%define AMD_CP_HQD_PQ_WPTR_HI       (AMD_GC_BASE_DW + 0x1fe0)
%define AMD_CP_HQD_PQ_RPTR          (AMD_GC_BASE_DW + 0x1fb3)
%define AMD_CP_HQD_PQ_WPTR_LO       (AMD_GC_BASE_DW + 0x1fdf)
%define AMD_CP_HQD_ERROR            (AMD_GC_BASE_DW + 0x1fdc)
%define AMD_RLC_CP_SCHEDULERS       (AMD_GC_SEG1_DW + 0x4caa)
%define AMD_HQD_BLOCK_REGS          56          ; 0x1fe0 - 0x1fa9 + 1
; CP_HQD_ACTIVE sits inside that window; it is written last, not in order.
%define AMD_HQD_ACTIVE_IDX          2           ; 0x1fab - 0x1fa9
%define AMD_HQD_PQCTL_IDX           17          ; 0x1fba - 0x1fa9
%define AMD_HQD_PQWPTR_IDX          54          ; 0x1fdf - 0x1fa9
%define AMD_CP_HQD_EOP_RPTR         (AMD_GC_BASE_DW + 0x1fd1)
%define AMD_CP_PQ_WPTR_POLL_CNTL1   (AMD_GC_BASE_DW + 0x1e24)
%define AMD_CP_PQ_WPTR_POLL_CNTL    (AMD_GC_BASE_DW + 0x1e23)
%define AMD_CP_PQ_STATUS            (AMD_GC_BASE_DW + 0x1e58)
; Header offsets are 0x1dfc/0x1dfd with BASE_IDX 0; the absolute values (0x305c/
; 0x305d) already include the GC segment base, so adding AMD_GC_BASE_DW to those
; counts it twice. tests/reg_offsets.py catches exactly that.
%define AMD_CP_MEC_DOORBELL_RANGE_LOWER (AMD_GC_BASE_DW + 0x1dfc)
%define AMD_CP_MEC_DOORBELL_RANGE_UPPER (AMD_GC_BASE_DW + 0x1dfd)
%ifndef AMD_DOORBELL_OFF_BYTES
%define AMD_DOORBELL_OFF_BYTES      8      ; index 1 * 8 bytes; amd_aql.asm owns the index
%endif
%define AMD_POLL_EN                 (1 << 31)
%define AMD_POLL_ACTIVE             (1 << 30)
%define AMD_POLL_PERIOD             0x10     ; PERIOD[7:0], poll interval
%define AMD_DBE_ENABLE              0x2      ; CP_PQ_STATUS.DOORBELL_ENABLE (live = 1)
%define AMD_DBE_UPDATED_EN          0x4      ; CP_PQ_STATUS.DOORBELL_UPDATED_EN: latch updates
%define AMD_MEC_DOORBELL_RANGE_UPPER_LIVE 0x450 ; measured on the working GPU
%define AMD_FLAG_POLLER             (1 << 4) ; BC_FLAGS: \LLMPOLLER present
%define AMD_HQD_EOP_RPTR_IDX        40          ; 0x1fd1 - 0x1fa9
%define AMD_HQD_EOP_INIT_FETCHER    (1 << 31)  ; CP_HQD_EOP_RPTR.INIT_FETCHER
%define AMD_CP_HQD_PQ_DOORBELL_CONTROL (AMD_GC_BASE_DW + 0x1fb8)
%define AMD_CP_HQD_ACTIVE           (AMD_GC_BASE_DW + 0x1fab)
%define AMD_HQD_DOORBELL_EN         (1 << 0x1e)

%define AMD_GCVM_CONTEXT_CNTL_ENABLE (1 << 0)
; GCVM_CONTEXT0_CNTL on the *working* Linux GPU reads 0x007ffe01
; (bc250/reference/amdgpu-postinit.json): ENABLE_CONTEXT=1, PAGE_TABLE_DEPTH=0,
; PAGE_TABLE_BLOCK_SIZE=0, RETRY_PERMISSION=1, RETRY_OTHER_FAULT=1, and every
; protection-fault enable (interrupt+default) set. Its page table is 4-level,
; the same shape we build, so DEPTH=0 is the correct encoding here - do not
; "fix" it to a literal 4-level encoding. Reproduce the whole value.
%define AMD_GCVM_CONTEXT_CNTL_VAL   0x007ffe01
%define AMD_GCVM_INVAL_L2_PTES      (1 << 0x13)
%define AMD_GCVM_INVAL_L2_PDE0      (1 << 0x14)
%define AMD_GCVM_INVAL_L2_PDE1      (1 << 0x15)
%define AMD_GCVM_INVAL_L2_PDE2      (1 << 0x16)
%define AMD_GCVM_INVAL_L1_PTES      (1 << 0x17)

; ----------------------------------------------------------------------------
; amd_cp_enable(edi = 1 unhalt / 0 halt) -> eax = 1 ok / 0 timeout
; CP_ME_CNTL.ME_HALT/PFP_HALT/CE_HALT, then poll CP_STAT == 0.
; ----------------------------------------------------------------------------
; amd_cp_enable(edi = 1 enable / 0 disable) -> eax = 1 ok / 0 timeout
; Upstream gfx_v10_0_cp_resume() runs kcq_resume() first, which calls
; gfx_v10_0_cp_compute_enable(true) -> CP_MEC_CNTL = 0 (both MEC pipes unhalted),
; then the gfx path clears CP_ME_CNTL's ME/PFP/CE halt bits. We poll CP_STAT
; afterwards, so the MEC must be unhalted too or CP_STAT never idles.
; amd_cp_stage1_constants() - the subset of gfx_v10_0_constants_init() that a
; bare-metal CP enable needs. GRBM_CNTL.READ_TIMEOUT = 0xff (gfx10 constants init
; programs it first): with the reset value 0 the CP's reads never time out and
; the CP stalls the bus instead of reporting - that is what wedged stage 10.
api amd_cp_stage1_constants
    mov edi, AMD_MM_GRBM_CNTL
    call amd_rreg32
    and eax, 0x00ffffff              ; READ_TIMEOUT is [31:24]
    or eax, 0xff000000
    mov esi, eax
    mov edi, AMD_MM_GRBM_CNTL
    call amd_wreg32
    mov eax, 1
    ret

api amd_cp_enable
    push rbx
    push r12
    mov r12d, edi
    test r12d, r12d
    jz .halt
    call amd_cp_stage1_constants
    xor esi, esi                     ; CP_MEC_CNTL = 0: unhalt both MEC pipes
    mov edi, AMD_MM_CP_MEC_CNTL
    call amd_wreg32
    mov edi, AMD_CP_ME_CNTL
    call amd_rreg32
    mov ebx, eax
    and ebx, 0xeaffffff               ; clear ME/PFP/CE halt bits
    mov esi, ebx
    mov edi, AMD_CP_ME_CNTL
    call amd_wreg32
    jmp .poll
.halt:
    mov eax, AMD_ME_HALT | AMD_PFP_HALT | AMD_CE_HALT
    mov edi, AMD_CP_ME_CNTL
    call amd_rreg32
    or eax, AMD_ME_HALT | AMD_PFP_HALT | AMD_CE_HALT
    mov esi, eax
    mov edi, AMD_CP_ME_CNTL
    call amd_wreg32
.poll:
    mov ecx, 50000
.wait:
    mov edi, AMD_MM_CP_STAT
    call amd_rreg32
    test eax, eax
    jz .ok
    dec ecx
    jnz .wait
    xor eax, eax
    jmp .out
.ok:
    mov eax, 1
.out:
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_vm_invalidate(esi = vmid) -> eax = 1 ok / 0 timeout
; Sets the per-VMID invalidate request on engine 0 and waits for the ACK bit.
; ----------------------------------------------------------------------------
api amd_vm_invalidate
    push rbx
    push r12
    push r13
    mov r12d, esi                     ; vmid
    mov ebx, 1
    mov ecx, r12d
    shl ebx, cl                       ; per-VMID request bit
    mov r13d, ebx
    or ebx, AMD_GCVM_INVAL_L2_PTES | AMD_GCVM_INVAL_L2_PDE0 | \
            AMD_GCVM_INVAL_L2_PDE1 | AMD_GCVM_INVAL_L2_PDE2 | AMD_GCVM_INVAL_L1_PTES
    mov esi, ebx
    mov edi, AMD_GCVM_INVALIDATE_ENG0_REQ
    call amd_wreg32
    mov ecx, 50000
.poll:
    mov edi, AMD_GCVM_INVALIDATE_ENG0_ACK
    call amd_rreg32
    test eax, r13d
    jnz .ok
    dec ecx
    jnz .poll
    xor eax, eax
    jmp .out
.ok:
    ; Clear the ACK bits, as amdgpu does after polling. They are sticky, so
    ; without this a second invalidate in the same bring-up (stage 11 then stage
    ; 12) sees the previous ACK still set and "succeeds" without the hardware
    ; ever invalidating - leaving the MEC on stale translations.
    mov esi, r13d
    mov edi, AMD_GCVM_INVALIDATE_ENG0_ACK
    call amd_wreg32
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_vm_attach(rdi = page-table base GPU VA, esi = vmid) -> eax = 1 ok / 0
; Program the VM context base + 4-level depth, then invalidate.
; ----------------------------------------------------------------------------
api amd_vm_attach
    push rbx
    push r12
    push r13
    mov rbx, rdi                      ; PDB VA
    mov r12d, esi                     ; vmid

    ; context <vmid> page table base lo32/hi32
    mov eax, r12d
    shl eax, 1
    mov r13d, eax
    add r13d, AMD_GCVM_CONTEXT0_PT_LO32
    ; The reference value for GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32 on the
    ; working GPU is 0x6fe00001: the base with bit 0 set, i.e. the PTE VALID bit
    ; (AMDGPU_PTE_VALID). Writing the bare page-aligned address leaves the
    ; context without it. Read live with umr, see bc250/emulation/.
    mov esi, ebx
    and esi, 0xfffff000               ; 4 KiB aligned
    or esi, 1                         ; VALID
    mov edi, r13d
    call amd_wreg32
    mov rax, rbx
    shr rax, 32
    mov esi, eax
    mov edi, r13d
    inc edi
    call amd_wreg32

    ; context <vmid> control: enable, 4 levels, block size 9 (0)
    mov esi, AMD_GCVM_CONTEXT_CNTL_VAL
    mov edi, r12d
    add edi, AMD_GCVM_CONTEXT0_CNTL
    call amd_wreg32

    ; invalidate
    mov esi, r12d
    call amd_vm_invalidate
    pop r13
    pop r12
    pop rbx
    ret
; ----------------------------------------------------------------------------
; amd_sh_mem_init(edi = vmid) -> eax = 1
; Program the per-VMID shader memory model before any dispatch. amdgpu does this
; in gfx_v10_0_constants_init (for every VMID) and again for KFD VMIDs; without
; it the shader engine keeps the reset config, where the address mode and the
; instruction prefetch mode are not what our kernels assume, and prefetch mode 0
; is documented to hang certain code patterns.
; GRBM_GFX_CNTL selects the VMID (VMID field at bit 4; 0 for VMID 0).
; ----------------------------------------------------------------------------
api amd_sh_mem_init
    push rbx
    mov ebx, edi
    and ebx, 0xf
    shl ebx, AMD_GRBM_GFX_CNTL_VMID_SHIFT
    mov esi, ebx
    mov edi, AMD_MM_GRBM_GFX_CNTL
    call amd_wreg32
    mov esi, AMD_SH_MEM_CONFIG_DEFAULT
    mov edi, AMD_MM_SH_MEM_CONFIG
    call amd_wreg32
    ; SH_MEM_BASES is deliberately NOT written. gfx_v10_0_constants_init only
    ; programs it for vmid != 0, deriving it from the GMC apertures
    ; (private_aperture_start >> 48), and the live reads agree: vmid 0 = 0x0,
    ; vmid 1 = 0x20001000, so a fixed 0x60006000 is simply not the reference.
    ; A fixed value also cannot be right for more than one VM.
    ; leave VMID 0 selected again so later register access is well defined
    xor esi, esi
    mov edi, AMD_MM_GRBM_GFX_CNTL
    call amd_wreg32
    mov eax, 1
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_hqd_select(edi = meid, esi = pipe, edx = queue, ecx = vmid) -> eax = 1
; The CP_HQD_* registers are a per-queue register file: which queue they address
; is chosen by GRBM_GFX_CNTL (PIPEID[1:0], MEID[3:2], VMID[7:4], QUEUEID[15:8]).
; amdgpu's kgd_hqd_load() does this first via acquire_queue() ->
; lock_srbm(mec, pipe, queue, vmid), where mec = pipe_id/num_pipe_per_mec + 1,
; i.e. ME 1 for the first MEC pipe. Without it every HQD write is discarded -
; measured on the board: the whole 56-register block read back as 0 and the M2
; gate timed out with CP_HQD_ACTIVE = 0.
; ----------------------------------------------------------------------------
api amd_hqd_select
    push rbx
    mov ebx, edi
    and ebx, 0x3
    shl ebx, 2                       ; MEID
    mov eax, esi
    and eax, 0x3
    or ebx, eax                      ; PIPEID
    mov eax, ecx
    and eax, 0xf
    shl eax, AMD_GRBM_GFX_CNTL_VMID_SHIFT
    or ebx, eax                      ; VMID
    mov eax, edx
    and eax, 0xff
    shl eax, 8
    or ebx, eax                      ; QUEUEID
    mov esi, ebx
    mov edi, AMD_MM_GRBM_GFX_CNTL
    call amd_wreg32
    mov eax, 1
    pop rbx
    ret

; amd_hqd_deselect() -> eax = 1   (back to ME0/pipe0/queue0/vmid0)
api amd_hqd_deselect
    xor esi, esi
    mov edi, AMD_MM_GRBM_GFX_CNTL
    call amd_wreg32
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; Bounded poll for the dequeue handshake: one register read per iteration,
; so a queue whose MEC never answers cannot hang the cycle. Mirrors the
; amdgpu-wddm handshake, which bounds by adev->usec_timeout at 1 us per iteration.
%define AMD_DEQUEUE_POLL_ITERS                50000

; amd_hqd_dequeue() -> eax = 1 dequeued / 0 timeout (MEC never answered)
;
; Take the selected queue back from the MEC while it still runs, before
; amd_hqd_load reprograms it. Call with the queue selected - amd_hqd_select()
; with the same ME/pipe/queue/vmid the load will use - because CP_HQD_* are a
; per-queue register file: under any other selection the dequeue write lands on
; another queue and ours keeps fetching.
;
; Handshake, upstream's own (kgd_hqd_destroy, amdgpu_amdkfd_gfx_v10.c:606-619;
; gfx_v10_0_kiq_init_register()'s active branch, gfx_v10_0.c:7031-7041), taken
; into the WDDM driver as bc250_kiq_dequeue() (driver/shim/bc250_gfx.c) and
; called there between the client-queue unmap and the MEC halt, while the
; engine can still answer:
;
;   1. CP_HQD_DEQUEUE_REQUEST = 1   (DRAIN_PIPE, bit 0)
;   2. poll CP_HQD_ACTIVE bit 0 until the MEC clears it - BOUNDED, so a queue
;      whose MEC never answers cannot hang the cycle
;   3. CP_HQD_DEQUEUE_REQUEST = 0   (restore; a left-over request would sit
;      pending at the next activation)
;
; Why: amdgpu-wddm M44/M58 - the MEC keeps a queue's fetch state outside the
; CP_HQD_* registers across a halt. Writing CP_HQD_ACTIVE = 0 under halt does
; not take the queue down; on un-halt the engine resumes fetching the old ring
; (measured: a UTCL2 VMID 0 fault at the first bring-up's ring address after a
; second bring-up at a new address). Only the dequeue request, served by a
; running MEC, clears that copy. Our slot (ME1/pipe0/queue0 by default) is
; exactly the slot amdgpu's KFD queues last used, so on a warm boot the queue
; must be dequeued before it is loaded. Gated by \LLMDEQUEUE and called from
; amd_aql_setup immediately before amd_hqd_load. (bc250/reference/mec-dequeue.md)
; ----------------------------------------------------------------------------
api amd_hqd_dequeue
    mov edi, 0x8E6                   ; marker: about to dequeue the selected queue
    call amd_boot_marker
    ; Already inactive? Nothing dequeued - success, write nothing.
    mov edi, AMD_CP_HQD_ACTIVE
    call amd_rreg32
    test eax, 1
    jz .ret_ok            ; never active: nothing to dequeue, write nothing
    ; Drain the pipe: request the dequeue, then wait for the MEC to clear ACTIVE.
    mov esi, 1
    mov edi, AMD_MM_CP_HQD_DEQUEUE_REQUEST
    call amd_wreg32
    mov ecx, AMD_DEQUEUE_POLL_ITERS
.poll:
    mov edi, AMD_CP_HQD_ACTIVE
    call amd_rreg32
    test eax, 1
    jz .done              ; MEC cleared ACTIVE: dequeue accepted
    pause
    dec ecx
    jnz .poll
    ; Timeout: restore the request register and report failure. The caller
    ; still runs amd_hqd_load afterwards; the timeout is recorded, not fatal.
    xor esi, esi
    mov edi, AMD_MM_CP_HQD_DEQUEUE_REQUEST
    call amd_wreg32
    xor eax, eax
    ret
.done:
    xor esi, esi
    mov edi, AMD_MM_CP_HQD_DEQUEUE_REQUEST
    call amd_wreg32
    mov eax, 1
    ret
.ret_ok:
    mov eax, 1
    ret

; ----------------------------------------------------------------------------
; amd_hqd_load(rdi = HQD block cpu ptr, rsi = queue mask, edx = doorbell_en) -> eax = 1
; Port of kgd_hqd_load (amdgpu_amdkfd_gfx_v10.c): copy the 56-register HQD block
; (CP_MQD_BASE_ADDR .. CP_HQD_PQ_WPTR_HI) from the MQD, then enable the doorbell
; logic. CP_HQD_ACTIVE is written LAST, after the base/PQ/EOP registers, because
; that is the order amdgpu uses ("Enable the queue" is the final WREG32 in
; kgd_hqd_load); activating a queue whose base and control registers are still
; unwritten is asking the CP to fetch from a half-programmed descriptor.
; `queue mask` is written to CP_PQ_WPTR_POLL_CNTL1 for the wptr poller.
; ----------------------------------------------------------------------------
api amd_hqd_load
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                     ; HQD block cpu ptr
    mov r13d, esi                    ; queue mask
    mov r14d, edx                    ; doorbell_en
    ; select the HQD this block belongs to: the configured slot
    ; (ME/pipe/queue/vmid - default MEC1/pipe0/queue0/vmid0; \LLMSLOT selects
    ; MEC1/pipe0/queue1/vmid0). The dequeue handshake ahead of the load uses
    ; the same selection - see amd_hqd_dequeue.
    mov edi, [amd_hqd_sel_meid]
    mov esi, [amd_hqd_sel_pipe]
    mov edx, [amd_hqd_sel_queue]
    mov ecx, [amd_hqd_sel_vmid]
    call amd_hqd_select
    ; CP_HQD_PQ_RPTR lives INSIDE the 56-register block (0x1fb3 - 0x1fa9 = index 10),
    ; so the block copy overwrites the queue's live read pointer with the MQD's zero.
    ; \LLMWPTRSYNC needs the live value, so it must be read before the copy.
    ; \LLMSCHED. Measured: our RLC_CP_SCHEDULERS reads 0x58504840, the working GPU reads
    ; 0x5850c0c8 - the same me/pipe map with the enable bits (0x80) clear. The RLC knows
    ; which queues exist and is never told to schedule them. Mirrors kiq_setting: keep
    ; the other bytes, put our me/pipe/queue in slot 0, OR 0x80.
    cmp dword [amd_sched_on], 0
    je .no_sched
    mov edi, AMD_RLC_CP_SCHEDULERS
    call amd_rreg32
    and eax, 0xffffff00
    mov ecx, [amd_hqd_sel_meid]
    and ecx, 3
    shl ecx, 5
    mov edx, [amd_hqd_sel_pipe]
    and edx, 3
    shl edx, 3
    or ecx, edx
    mov edx, [amd_hqd_sel_queue]
    and edx, 7
    or ecx, edx
    or ecx, 0x80
    or eax, ecx
    mov esi, eax
    mov edi, AMD_RLC_CP_SCHEDULERS
    call amd_wreg32
.no_sched:
    ; UNCONDITIONAL: this is instrumentation, not behaviour. Gating it behind
    ; \LLMWPTRSYNC meant a cycle without that flag reported nothing at all - measured
    ; 2026-12-10, cycle 1 came back with no 0xF000x facts for exactly that reason.
    mov edi, AMD_CP_HQD_PQ_RPTR
    call amd_rreg32
    mov [amd_hqd_live_rptr], eax
    ; CP_HQD_ERROR is index 51 of the same window, so the block copy stamps the MQD's
    ; zero over it. Capture the CP's own verdict here, before that happens - otherwise
    ; every "CP_HQD_ERROR=0, no fault" reading is our own value (see
    ; reference/hqd-window-audit.md).
    mov edi, AMD_CP_HQD_ERROR
    call amd_rreg32
    mov [amd_dbg_words+20], eax
    cmp dword [amd_dbg_n], 6
    jae .rptr_done
    mov dword [amd_dbg_n], 6
.rptr_done:
    mov r15d, AMD_CP_MQD_BASE_ADDR
    xor ebx, ebx
.copy:
    cmp ebx, AMD_HQD_BLOCK_REGS
    jae .doorbell
    cmp ebx, AMD_HQD_ACTIVE_IDX      ; left until the end, like amdgpu
    je .skip_active
    mov esi, [r12+rbx*4]
    mov edi, r15d
    add edi, ebx
    call amd_wreg32
.skip_active:
    inc ebx
    jmp .copy

    ; The rest of the sequence is kgd_hqd_load()'s, in its order. Getting this
    ; wrong is why the queue sat ACTIVE with RPTR stuck at 0: measured on the
    ; board, CP_HQD_ACTIVE=1, CP_HQD_PQ_WPTR_LO=1 (our submit landed) and
    ; CP_HQD_PQ_RPTR=0 - nothing ever fetched the ring, because the queue's
    ; fetcher was never started.
.doorbell:
    ; "Activate doorbell logic before triggering WPTR poll." Unconditional in
    ; amdgpu; the live reference queue also has DOORBELL_EN set.
    push rdi
    mov edi, 0x8E7                   ; marker: about to enable doorbell logic
    call amd_boot_marker
    pop rdi
    mov edi, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    call amd_rreg32
    or eax, AMD_HQD_DOORBELL_EN
    mov esi, eax
    mov edi, AMD_CP_HQD_PQ_DOORBELL_CONTROL
    call amd_wreg32
.pollcntl:
    ; Arm the CP's write-pointer poller for this queue. The poll address itself
    ; rides along in the MQD block copy.
    test r13d, r13d
    jz .eopfetch
    push rdi
    mov edi, 0x8E8                   ; marker: about to arm the wptr poller
    call amd_boot_marker
    pop rdi
    ; CP_PQ_WPTR_POLL_CNTL.EN is NOT written by amdgpu anywhere - the only
    ; access in the whole GFX driver is hqd_destroy clearing it to 0
    ; (gfx_v10_0.c:7053), while KFD arms CNTL1/POLL_ADDR and relies on the
    ; poller already being on. So either the field resets enabled on this part or
    ; the CP firmware turns it on; the driver never says. Setting it ourselves is
    ; therefore an invention, and an invented write to a CP control register is
    ; the last thing to do blind on a board with no power cycles left.
    ; Opt-in via \LLMPOLLER so the doorbell path (what every KFD user queue
    ; actually uses) stays the primary, precedent-backed route.
    cmp dword [amd_hqd_poll_enable], 0
    je .no_poll_en
    mov esi, AMD_POLL_EN | AMD_POLL_PERIOD
    mov edi, AMD_CP_PQ_WPTR_POLL_CNTL
    call amd_wreg32
.no_poll_en:
    mov esi, r13d
    mov edi, AMD_CP_PQ_WPTR_POLL_CNTL1
    call amd_wreg32
    ; POLL_ACTIVE (bit 30) reads back whether the poller took: free evidence.
    mov edi, AMD_CP_PQ_WPTR_POLL_CNTL
    call amd_rreg32
    mov [amd_hqd_poll_cntl], eax
.eopfetch:
    ; Doorbell range for the MEC. Values are BYTES: gfx_v10_0.c:7125 writes
    ; (kiq*2)<<2 and (userqueue_end*2)<<2, i.e. index*8. Ours is a single queue,
    ; so the range spans just its own index.
    cmp dword [amd_doorbell_on], 0
    je .no_db_range
    mov esi, AMD_DOORBELL_OFF_BYTES
    mov edi, AMD_CP_MEC_DOORBELL_RANGE_LOWER
    call amd_wreg32
    mov esi, AMD_DOORBELL_OFF_BYTES + 8
    mov edi, AMD_CP_MEC_DOORBELL_RANGE_UPPER
    call amd_wreg32
.no_db_range:
    ; \LLMWPTRSYNC: reconcile the write pointer with the read pointer the queue
    ; currently reports, exactly as kgd_hqd_load does - "WPTR==RPTR before starting
    ; the poll so the CP starts fetching new commands from the right place". We copy
    ; the MQD's WPTR (=0) unconditionally, so a queue a previous Linux session left at
    ; a non-zero RPTR ends up with WPTR < RPTR, which describes an EMPTY ring - and an
    ; empty ring is precisely what "never fetches" looks like.
    cmp dword [amd_wptrsync_on], 0
    je .no_wptrsync
    ; ebx = queue_size, r15d = queue_size-1. amd_rreg32 clobbers rdx/rcx, so neither
    ; live value can stay in those.
    mov eax, [r12 + AMD_HQD_PQCTL_IDX*4]
    and eax, 0x3f
    mov ecx, eax
    mov ebx, 2
    shl ebx, cl
    lea r15d, [rbx-1]
    mov eax, [amd_hqd_live_rptr]     ; captured before the block copy
    test eax, eax
    jz .no_wptrsync                  ; rptr 0: nothing stale, leave the MQD's WPTR
    and eax, r15d                    ; guessed = rptr & (queue_size-1)
    mov edx, eax
    mov eax, [r12 + AMD_HQD_PQWPTR_IDX*4]
    and eax, r15d
    cmp eax, edx
    jae .no_wrap
    add edx, ebx                     ; wrapped: advance one whole queue
.no_wrap:
    mov eax, [r12 + AMD_HQD_PQWPTR_IDX*4]
    not r15d
    and eax, r15d
    add edx, eax                     ; += wptr_lo & ~(queue_size-1)
    mov esi, edx
    mov edi, AMD_CP_HQD_PQ_WPTR_LO
    call amd_wreg32
    mov esi, [r12 + AMD_HQD_PQWPTR_IDX*4 + 4]
    mov edi, AMD_CP_HQD_PQ_WPTR_HI
    call amd_wreg32
.no_wptrsync:
    ; "Start the EOP fetcher" - the queue does not read the ring until this is
    ; strobed. CP_HQD_EOP_RPTR.INIT_FETCHER is bit 31.
    ; Set the bit in the MQD's own eop_rptr rather than clobbering it:
    ; REG_SET_FIELD(m->cp_hqd_eop_rptr, CP_HQD_EOP_RPTR, INIT_FETCHER, 1).
    push rdi
    mov edi, 0x8E9                   ; marker: about to start the EOP fetcher
    call amd_boot_marker
    pop rdi
    mov esi, [r12 + AMD_HQD_EOP_RPTR_IDX*4]
    or esi, AMD_HQD_EOP_INIT_FETCHER
    mov edi, AMD_CP_HQD_EOP_RPTR
    call amd_wreg32
.activate:
    ; "Enable the queue" - last, as in amdgpu
    push rdi
    mov edi, 0x8EA                   ; marker: about to enable the queue
    call amd_boot_marker
    pop rdi
    mov esi, [r12 + AMD_HQD_ACTIVE_IDX*4]
    mov edi, AMD_CP_HQD_ACTIVE
    call amd_wreg32
    ; The working GPU has CP_PQ_STATUS.DOORBELL_ENABLE = 1, and we are about to
    ; submit through a doorbell for the first time, so enable it. gfx_v10_0.c does
    ; the same, after activation, for any ring that uses a doorbell.
    cmp dword [amd_doorbell_on], 0
    je .no_db_enable
    ; DOORBELL_UPDATED (bit 0) only latches when DOORBELL_UPDATED_EN (bit 2) is
    ; set. The working GPU leaves that off, which is why its CP_PQ_STATUS reads
    ; 0x2 and ours did too - the bit said nothing. Enabling it turns "did the
    ; doorbell reach the CP" into a measurement instead of an inference.
    mov esi, AMD_DBE_ENABLE | AMD_DBE_UPDATED_EN
    mov edi, AMD_CP_PQ_STATUS
    call amd_wreg32
.no_db_enable:
.ok:
    call amd_hqd_deselect
    mov eax, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
