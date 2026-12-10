; ============================================================================
; drivers/amd_gfx1013/amd_aql.asm - gfx1013 AQL compute queue (KFD path)
;
; Builds a `v10_compute_mqd` for an AQL queue and submits by advancing the
; hardware write pointer. Field offsets are from struct v10_compute_mqd
; (drivers/gpu/drm/amd/include/v10_structs.h) and the values from the
; authoritative KFD initialiser kfd_mqd_manager_v10.c (init_mqd/update_mqd).
;
; Queue model: no doorbell BAR. The MQD is built with DOORBELL_EN=0 and the
; submit path writes CP_HQD_PQ_WPTR_LO/HI directly over MMIO. This keeps the
; bare-metal driver self-contained (no doorbell aperture mapping).
;
; Status: unit-tested against a synthetic BAR0. NOT run on BC-250 silicon.
;   - AQL write-pointer semantics (SLOT_BASED_WPTR) still need hardware
;     confirmation; see bc250/TODO.md.
;   - cp_hqd_active is set in the MQD, so loading the HQD activates the queue.
; ============================================================================

%include "drivers/amd_gfx1013/amd_regs.inc"

; --- struct v10_compute_mqd offsets (dwords, from v10_structs.h) ---
%define MQD_HEADER                0x000
%define MQD_PIPELINESTAT          0x02c
%define MQD_STATIC_SE0            0x05c
%define MQD_STATIC_SE1            0x060
%define MQD_STATIC_SE2            0x068
%define MQD_STATIC_SE3            0x06c
%define MQD_MISC_RESERVED         0x080
%define MQD_BASE_ADDR_LO          0x200
%define MQD_BASE_ADDR_HI          0x204
%define MQD_HQD_ACTIVE            0x208
%define MQD_HQD_VMID              0x20c
%define MQD_PERSISTENT_STATE      0x210
%define MQD_QUEUE_PRIORITY        0x218
%define MQD_QUANTUM               0x21c
%define MQD_PQ_BASE_LO            0x220
%define MQD_PQ_BASE_HI            0x224
%define MQD_PQ_RPTR               0x228
%define MQD_PQ_RPTR_REPORT_LO     0x22c
%define MQD_PQ_RPTR_REPORT_HI     0x230
%define MQD_PQ_WPTR_POLL_LO       0x234
%define MQD_PQ_WPTR_POLL_HI       0x238
%define MQD_PQ_DOORBELL_CONTROL   0x23c
%define MQD_PQ_CONTROL            0x244
%define MQD_IB_CONTROL            0x254
%define MQD_IQ_TIMER              0x258
%define MQD_MQD_CONTROL           0x288
%define MQD_EOP_BASE_LO           0x294
%define MQD_EOP_BASE_HI           0x298
%define MQD_EOP_CONTROL           0x29c
%define MQD_AQL_CONTROL           0x2d4
%define MQD_PQ_WPTR_LO            0x2d8
%define MQD_PQ_WPTR_HI            0x2dc
%define MQD_SIZE_BYTES            2048
%define MQD_HQD_BLOCK_OFF         0x200          ; amd_hqd_load window

; --- field values (kfd_mqd_manager_v10.c) ---
%define MQD_HDR_MAGIC             0xc0310800
%define MQD_PRECOMPUTE            (1 << 0)        ; PRELOAD_REQ
%define MQD_PRELOAD_SIZE          (0x53 << 8)
; The six bits the working queue has and we lacked (measured 0x0be05301 vs our
; 0x00005301): the five *_SWITCH_QOS_EN bits plus CACHE_FULL_PACKET_EN. PQ_SWITCH_QOS_EN
; sits on the packet queue we are trying to wake, so this is a candidate for "described
; but never scheduled". Opt-in via \LLMQOS so it is one variable in a cycle.
%define MQD_QOS_BITS              ((1<<0x15)|(1<<0x16)|(1<<0x17)|(1<<0x18)|(1<<0x19)|(1<<0x1b))
%define MQD_QUANTUM_VAL           (1 | (1 << 4) | (1 << 8))
%define MQD_MQDCTL_PRIV           (1 << 8)        ; CP_MQD_CONTROL.PRIV_STATE
%define MQD_IB_MIN_AVAIL          (3 << 0x14)
%define MQD_AQL_ENABLE            (1 << 0)        ; CP_HQD_AQL_CONTROL.CONTROL0
%define PQCTL_RPTR_BLOCK_SIZE     (5 << 8)
%define PQCTL_NO_UPDATE_RPTR      (1 << 0x1b)
%define PQCTL_SLOT_BASED_WPTR     (2 << 0x12)
%define PQCTL_QUEUE_FULL_EN       (1 << 0x0e)

; Doorbell encoding, from kfd_mqd_v10.c and gfx_v10_0.c. The index is ours to
; choose: any value the MEC doorbell range accepts (see amd_vm.asm). 1 keeps
; clear of index 0, which the KIQ owns.
%define AMD_DOORBELL_INDEX        1
%define DOORBELL_OFF_BYTES        (AMD_DOORBELL_INDEX * 8)
%define DOORBELL_CTL_OFFSET       (DOORBELL_OFF_BYTES & 0x0ffffffc)
%define DOORBELL_CTL_BIF_DROP     0x2      ; AQL only (kfd_mqd_v10.c:210)

; --- HQD registers used for submit (absolute dword offsets) ---
%define AMD_CP_HQD_PQ_WPTR_LO_REG   (AMD_GC_BASE_DW + 0x1fdf)
%define AMD_CP_HQD_PQ_WPTR_HI_REG   (AMD_GC_BASE_DW + 0x1fe0)

; ----------------------------------------------------------------------------
; amd_mqd_init(rdi = mqd cpu ptr, rsi = mqd gpu va, rdx = ring gpu va,
;              ecx = ring size bytes, r8d = vmid, r9 = eop gpu va,
;              r10 = rptr report gpu va) -> eax = 1
; ----------------------------------------------------------------------------
api amd_mqd_init
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                     ; mqd cpu ptr
    mov r12, rsi                     ; mqd gpu va
    mov r13, rdx                     ; ring gpu va
    mov r14d, ecx                    ; ring size bytes
    mov r15d, r8d                    ; vmid
    mov rbp, r9                      ; eop gpu va
    ; r10 = rptr report gpu va (saved on stack)
    push r10

    ; zero the MQD
    mov rdi, rbx
    xor eax, eax
    mov ecx, MQD_SIZE_BYTES / 8
    rep stosq

    ; header + per-SE thread mgmt + misc
    mov dword [rbx+MQD_HEADER], MQD_HDR_MAGIC
    mov dword [rbx+MQD_PIPELINESTAT], 1
    mov dword [rbx+MQD_STATIC_SE0], 0xffffffff
    mov dword [rbx+MQD_STATIC_SE1], 0xffffffff
    mov dword [rbx+MQD_STATIC_SE2], 0xffffffff
    mov dword [rbx+MQD_STATIC_SE3], 0xffffffff
    mov dword [rbx+MQD_MISC_RESERVED], 3

    ; MQD self pointer
    mov rax, r12
    mov [rbx+MQD_BASE_ADDR_LO], eax
    shr rax, 32
    mov [rbx+MQD_BASE_ADDR_HI], eax
    mov dword [rbx+MQD_HQD_ACTIVE], 1
    mov [rbx+MQD_HQD_VMID], r15d
    mov dword [rbx+MQD_MQD_CONTROL], MQD_MQDCTL_PRIV

    ; persistent state + quantum
    mov eax, MQD_PRECOMPUTE | MQD_PRELOAD_SIZE
    cmp dword [amd_qos_on], 0
    je .no_qos
    or eax, MQD_QOS_BITS
.no_qos:
    mov [rbx+MQD_PERSISTENT_STATE], eax
    mov dword [rbx+MQD_QUANTUM], MQD_QUANTUM_VAL
    mov dword [rbx+MQD_QUEUE_PRIORITY], 0

    ; PQ base = ring VA >> 8
    mov rax, r13
    shr rax, 8
    mov [rbx+MQD_PQ_BASE_LO], eax
    shr rax, 32
    mov [rbx+MQD_PQ_BASE_HI], eax

    ; PQ control: size (dwords log2 - 1), rptr block size, AQL bits
    mov eax, r14d
    shr eax, 2                       ; dwords
    bsr eax, eax                     ; k = log2(dwords)
    dec eax                          ; QUEUE_SIZE = k - 1
    mov ecx, PQCTL_RPTR_BLOCK_SIZE | PQCTL_NO_UPDATE_RPTR | \
             PQCTL_SLOT_BASED_WPTR | PQCTL_QUEUE_FULL_EN
    or eax, ecx
    mov [rbx+MQD_PQ_CONTROL], eax

    mov dword [rbx+MQD_PQ_RPTR], 0
    mov dword [rbx+MQD_PQ_WPTR_LO], 0
    mov dword [rbx+MQD_PQ_WPTR_HI], 0
    ; DOORBELL_OFFSET is in BYTES (mask 0x0ffffffc); kfd_mqd_v10.c:179 always
    ; sets it from q->doorbell_off, and the AQL branch adds BIF_DROP. With no
    ; doorbell we leave 0, which points at index 0 - inert, but not what the
    ; reference does.
    mov eax, DOORBELL_CTL_OFFSET | DOORBELL_CTL_BIF_DROP
    cmp dword [amd_doorbell_on], 0
    jne .db_set
    xor eax, eax
.db_set:
    mov [rbx+MQD_PQ_DOORBELL_CONTROL], eax
    mov dword [rbx+MQD_PQ_WPTR_POLL_LO], 0
    mov dword [rbx+MQD_PQ_WPTR_POLL_HI], 0
    mov dword [rbx+MQD_IB_CONTROL], MQD_IB_MIN_AVAIL
    mov dword [rbx+MQD_IQ_TIMER], 0

    ; rptr report address (GPU VA, low/high as-is per KFD)
    pop r10
    mov [rbx+MQD_PQ_RPTR_REPORT_LO], r10d
    mov rax, r10
    shr rax, 32
    mov [rbx+MQD_PQ_RPTR_REPORT_HI], eax

    ; The CP's write-pointer poller reads the wptr from GPU memory (KFD points
    ; this at the user's wptr). Use the 4 bytes after the rptr report slot: same
    ; mapped page, and the bring-up already guarantees it is GPU-visible.
    lea rax, [r10+4]
    mov [rbx+MQD_PQ_WPTR_POLL_LO], eax
    shr rax, 32
    mov [rbx+MQD_PQ_WPTR_POLL_HI], eax

    ; EOP ring: base = eop VA >> 8, control EOP_SIZE = log2(eop_dwords) - 2 (<=0xA)
    mov rax, rbp
    shr rax, 8
    mov [rbx+MQD_EOP_BASE_LO], eax
    shr rax, 32
    mov [rbx+MQD_EOP_BASE_HI], eax
    mov eax, 2048                     ; GFX10_MEC_HPD_SIZE
    shr eax, 2                        ; dwords (512)
    bsr eax, eax                      ; 9
    dec eax                           ; ffs-2 == bsr-1 == 8 for 512 dwords
    cmp eax, 0xa
    jbe .eop_ok
    mov eax, 0xa
.eop_ok:
    mov [rbx+MQD_EOP_CONTROL], eax

    ; AQL enable
    mov dword [rbx+MQD_AQL_CONTROL], MQD_AQL_ENABLE

    mov eax, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_aql_setup(rdi = mqd cpu ptr, rsi = mqd gpu va, rdx = ring gpu va,
;               ecx = ring size bytes, r8d = vmid, r9 = eop gpu va,
;               r10 = rptr report gpu va) -> eax = 1
; Build the MQD, load it into the HQD window, invalidate the VMID.
; ----------------------------------------------------------------------------
api amd_aql_setup
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, r8d
    mov r13, r10
    call amd_mqd_init
    test eax, eax
    jz .fail
    ; Load the HQD window and arm the write-pointer poller. First select the
    ; configured slot (default MEC1/pipe0/queue0/vmid0; \LLMSLOT selects
    ; MEC1/pipe0/queue1/vmid0) - CP_HQD_* are a per-queue register file, so the
    ; selection must match what amd_hqd_load uses internally, and what
    ; amd_hqd_dequeue used just before it.
    call amd_hqd_select
    cmp dword [amd_dequeue_on], 0
    je .no_dequeue
    ; Dequeue-before-load (\LLMDEQUEUE): the MEC keeps a queue's fetch state
    ; outside CP_HQD_* across a halt (amdgpu-wddm M44/M58), so a warm boot
    ; finds our slot still programmed from Linux's KFD queues. Dequeue it while
    ; the MEC still runs, then load on top. Non-fatal: the load runs either way
    ; so one cycle can compare with and without the flag.
    call amd_hqd_dequeue
.no_dequeue:
    lea rax, [r13+4]                  ; r13 = rptr report VA
    mov [amd_aql_wptr_poll], rax
    lea rdi, [rbx + MQD_HQD_BLOCK_OFF]
    mov esi, 1
    mov cl, [amd_hqd_sel_queue]
    shl esi, cl                       ; queue mask: pipe*num_queue_per_pipe + queue
    mov edx, 1                        ; doorbell_en
    call amd_hqd_load
    test eax, eax
    jz .fail                          ; previously ignored: a failed HQD load
                                      ; was masked by the invalidate's return
    ; flush the queue's VMID translations
    mov esi, r12d
    call amd_vm_invalidate
    test eax, eax
    jz .fail
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_aql_submit(esi = write pointer in dwords) -> eax = 1
; Advance CP_HQD_PQ_WPTR_LO/HI so the CP fetches new AQL packets.
;
; UNITS: for an AQL queue the hardware write pointer counts 64-byte packets, not
; dwords - KFD's load_mqd passes wptr_shift = 4 for KFD_QUEUE_FORMAT_AQL and 0
; for PM4 ("AQL write pointer counts in 64B packets, PM4/CP counts in dwords").
; Our ring offset is a dword offset, so shift right by 4 before writing it.
; Getting this wrong tells the CP the queue is many packets ahead of where it
; really is, so it never sees the dispatched packet.
; ----------------------------------------------------------------------------
api amd_aql_submit
    push r12
    mov r12d, esi
    shr r12d, 4                      ; dwords -> 64-byte AQL packets
    ; CP_HQD_PQ_WPTR_* are per-queue registers: select the configured slot
    ; first or the write is discarded, the same way the HQD block write was.
    mov edi, [amd_hqd_sel_meid]
    mov esi, [amd_hqd_sel_pipe]
    mov edx, [amd_hqd_sel_queue]
    mov ecx, [amd_hqd_sel_vmid]
    call amd_hqd_select
    mov esi, r12d
    mov edi, AMD_CP_HQD_PQ_WPTR_LO_REG
    call amd_wreg32
    xor esi, esi
    mov edi, AMD_CP_HQD_PQ_WPTR_HI_REG
    call amd_wreg32
    ; Also publish it where the CP's poller reads (identity map, so the GPU VA is
    ; this same CPU address). KFD's submit path rings a doorbell instead; the
    ; poller is the doorbell-less equivalent and is what hqd_load arms here.
    mov rax, [amd_aql_wptr_poll]
    test rax, rax
    jz .no_poll
    mov [rax], r12d
.no_poll:
    call amd_hqd_deselect
    ; Ring the doorbell if one is armed: write the same value to the memory word
    ; (done above) and to BAR2 + index*8, exactly as set_wptr_compute does with
    ; atomic64_set() then WDOORBELL64(). 8 bytes wide.
    cmp dword [amd_doorbell_on], 0
    je .no_db
    mov rdx, [amd_doorbell_ptr]
    test rdx, rdx
    jz .no_db
    add rdx, DOORBELL_OFF_BYTES
    ; A write to an aperture that does not decode is riskier than the read test that
    ; returned 0xffffffff: it can stall the bus. Marker before and after, so a wedge
    ; here is attributable instead of costing the cycle's data.
    push rdi
    push rsi
    push rdx
    mov edi, 0x8F4                   ; marker: about to write the doorbell
    call amd_boot_marker
    pop rdx
    pop rsi
    pop rdi
    mov eax, r12d
    mov [rdx], eax
    mov dword [rdx+4], 0
    ; Read it back: proves the BAR2 window is writable from the EFI app. A value
    ; that does not stick means the write never reached the doorbell aperture,
    ; which is the failure mode this whole path cannot otherwise distinguish.
    mov eax, [rdx]
    mov [amd_dbg_words+8], eax
    push rdi
    push rsi
    push rdx
    mov edi, 0x8F5                   ; marker: doorbell write returned
    call amd_boot_marker
    pop rdx
    pop rsi
    pop rdi
    push rdi
    push rsi
    push rdx
    mov edi, AMD_CP_PQ_STATUS
    call amd_rreg32
    mov [amd_dbg_words+12], eax
    pop rdx
    pop rsi
    pop rdi
.no_db:
    mov eax, 1
    pop r12
    ret
; ----------------------------------------------------------------------------
; amd_kernel_dispatch(rdi = kernel_object VA (the .kd descriptor), rsi = kernarg
;                     VA, rdx = completion signal VA, ecx = grid_x,
;                     r8d = workgroup_x) -> eax = 1 submitted / 0 not ready
; Places a 64-byte AQL kernel-dispatch packet at the current ring write pointer,
; then advances the write pointer by 16 dwords (one packet).
; ----------------------------------------------------------------------------
api amd_kernel_dispatch
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                     ; kernel object
    mov r13, rsi                     ; kernarg
    mov r14, rdx                     ; completion
    mov r15d, ecx                    ; grid_x
    mov ebx, r8d                     ; wg_x

    mov rax, [amd_aql_ring_base]
    test rax, rax
    jz .fail
    mov ecx, [amd_aql_wptr]
    shl ecx, 2                       ; wptr (dwords) -> bytes
    add rax, rcx
    mov rdi, rax                     ; packet address
    mov rsi, r12
    mov rdx, r13
    mov ecx, r15d
    mov r8d, 1
    mov r9d, ebx
    mov r10d, 1
    mov r11, r14
    call amd_aql_dispatch
    test eax, eax
    jz .fail
    ; submit one packet (16 dwords); driver_submit_compute advances the wptr
    mov rdi, rax
    mov esi, 16
    call driver_submit_compute
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------------------------------
; amd_kern_lookup(rdi = kernel image (packed .img), esi = index,
;                 rdx = out[3] = {desc_off, code_off, code_size}) -> eax = 1/0
; Parses the self-describing 'GFXK' header emitted by kernels/gfx1013/pack.py.
; ----------------------------------------------------------------------------
api amd_kern_lookup
    cmp dword [rdi], 0x4b584647       ; 'GFXK'
    jne .bad
    cmp dword [rdi+4], 1
    jne .bad
    mov eax, [rdi+8]                  ; count
    cmp esi, eax
    jae .bad
    mov eax, esi
    shl eax, 4
    lea r8, [rdi + rax + 0x10]
    mov eax, [r8+4]
    mov [rdx], eax                    ; desc_off
    mov eax, [r8+8]
    mov [rdx+4], eax                  ; code_off
    mov eax, [r8+12]
    mov [rdx+8], eax                  ; code_size
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret
