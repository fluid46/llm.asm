; ============================================================================
; 00-engine/kernels/gfx1013/kernels_gfx1013.s - native AMDGPU ISA (gfx1013)
; inference kernels for the LLM.ASM bare-metal BC-250 engine.
;
; Hand-written AMDGPU machine-code programs (no compiler intrinsics, no HIP, no
; ROCm at runtime). LLVM's AMDGPU assembler is the AMDGPU analogue of the
; NASM/SASS toolchain: it turns this ISA text into an amdhsa code object whose
; .rodata kernel descriptors + .text are packed into a flat load image
; (pack.py). The bare-metal AMD HAL copies that image into GPU-visible memory
; and dispatches each kernel through an HSA AQL packet whose kernel_object
; points at <kernel>.kd (drivers/amd_gfx1013/amd_hal.asm).
;
; gfx1013 (gfx10 / RDNA1) syntax notes used here:
;   * VOPC compares and VOP2 v_cndmask take an IMPLICIT vcc_lo (no `vcc`
;     destination operand, unlike gfx9).
;   * VOPC src1 must be a VGPR or inline constant, so SGPR loop bounds are
;     copied into a VGPR before comparing.
;   * global_load/store take a 64-bit SGPR base and a 32-bit VGPR byte offset.
;   * Loops are made uniform (scalar trip count + SCC branch) so divergent
;     strided scans stay correct; out-of-range reads are clamped and masked.
;
; ABI: s[0:1] kernarg ptr, s2 workgroup_id_x, v0 workitem_id_x, wave64.
;       Each .amdhsa_kernarg_size below matches that kernel's argument list
;       (it was 0, which is wrong metadata: the code reads up to 0x1C/0x20
;       through s[0:1] even though dispatch is driven by the AQL packet's
;       kernarg_address).
; ============================================================================

	.amdgcn_target "amdgcn-amd-amdhsa--gfx1013"

	.text

; ----------------------------------------------------------------------------
; k_swiglu(gate_va u64, up_va u64, out_va u64, n u32)
;   out[i] = SiLU(gate[i]) * up[i],  SiLU(x) = x / (1 + exp(-x))
; grid = ceil(n/256), block = 256.
; ----------------------------------------------------------------------------
	.globl	k_swiglu
	.p2align 8
	.type	k_swiglu,@function
k_swiglu:
	s_load_dwordx2	s[4:5], s[0:1], 0x00
	s_load_dwordx2	s[6:7], s[0:1], 0x08
	s_load_dwordx2	s[8:9], s[0:1], 0x10
	s_load_dword	s10,    s[0:1], 0x18
	s_waitcnt	lgkmcnt(0)

	v_mov_b32	v7, s10                  ; n into a VGPR for VOPC
	v_lshlrev_b32	v1, 8, s2                ; wg * 256
	v_add_nc_u32	v1, v1, v0               ; + tid
	v_cmp_lt_u32	v1, v7
	s_and_saveexec_b64 s[12:13], vcc
	s_cbranch_execz	.Lsw_done

	v_lshlrev_b32	v2, 2, v1                ; byte offset
	global_load_dword v3, v2, s[4:5]         ; gate
	global_load_dword v4, v2, s[6:7]         ; up
	s_waitcnt	vmcnt(0)

	s_mov_b32	s14, 0xbf800000            ; -1.0f
	v_mul_f32	v5, v3, s14
	v_exp_f32	v5, v5                   ; exp(-g)
	s_mov_b32	s15, 0x3f800000            ; +1.0f
	v_add_f32	v5, v5, s15
	v_rcp_f32	v5, v5                   ; 1/(1+exp(-g))
	v_mul_f32	v5, v3, v5               ; SiLU(g)
	v_mul_f32	v5, v5, v4               ; * up
	global_store_dword v2, v5, s[8:9]
	s_waitcnt	vmcnt(0)
.Lsw_done:
	s_mov_b64	exec, s[12:13]
	s_endpgm
	.size	k_swiglu, .-k_swiglu

; ----------------------------------------------------------------------------
; k_argmax_p1(x_va u64, out_val_va u64, out_idx_va u64, n u32)
;   Uniform strided scan: thread t visits i = t, t+256, ... while i < n,
;   carrying (max, index). Writes 256 partials. grid=1, block=256.
; ----------------------------------------------------------------------------
	.globl	k_argmax_p1
	.p2align 8
	.type	k_argmax_p1,@function
k_argmax_p1:
	s_load_dwordx2	s[4:5], s[0:1], 0x00
	s_load_dwordx2	s[6:7], s[0:1], 0x08
	s_load_dwordx2	s[8:9], s[0:1], 0x10
	s_load_dword	s10,    s[0:1], 0x18
	s_waitcnt	lgkmcnt(0)

	s_add_u32	s11, s10, 255
	s_lshr_b32	s11, s11, 8              ; iterations K = ceil(n/256)
	s_mov_b32	s16, 0
	v_mov_b32	v7, s10                   ; n
	v_mov_b32	v1, v0                    ; i = tid
	s_mov_b32	s14, 0xff800000           ; -inf
	v_mov_b32	v2, s14                   ; max
	v_mov_b32	v3, 0                     ; arg
.Lam_loop:
	s_cmp_lt_u32	s16, s11
	s_cbranch_scc0	.Lam_end
	v_sub_nc_u32	v8, v7, 1
	v_min_u32	v9, v1, v8                ; clamped read index
	v_lshlrev_b32	v4, 2, v9
	global_load_dword v5, v4, s[4:5]
	s_waitcnt	vmcnt(0)
	v_cmp_ge_u32	v1, v7                    ; vcc = i >= n
	v_mov_b32	v11, 0xff800000
	v_cndmask_b32_e32 v5, v5, v11         ; masked tail -> -inf
	v_cmp_gt_f32	v5, v2
	v_cndmask_b32_e32 v2, v2, v5
	v_cndmask_b32_e32 v3, v3, v1
	v_add_nc_u32	v1, v1, 256
	s_add_u32	s16, s16, 1
	s_branch	.Lam_loop
.Lam_end:
	v_lshlrev_b32	v4, 2, v0
	global_store_dword v4, v2, s[6:7]
	global_store_dword v4, v3, s[8:9]
	s_waitcnt	vmcnt(0)
	s_endpgm
	.size	k_argmax_p1, .-k_argmax_p1

; ----------------------------------------------------------------------------
; k_argmax_p2(val_va u64, idx_va u64, out_idx_va u64, count u32)
;   One workgroup, one thread: reduce the partials to a single index.
; ----------------------------------------------------------------------------
	.globl	k_argmax_p2
	.p2align 8
	.type	k_argmax_p2,@function
k_argmax_p2:
	s_load_dwordx2	s[4:5], s[0:1], 0x00
	s_load_dwordx2	s[6:7], s[0:1], 0x08
	s_load_dwordx2	s[8:9], s[0:1], 0x10
	s_load_dword	s10,    s[0:1], 0x18
	s_waitcnt	lgkmcnt(0)

	s_mov_b32	s16, 0
	v_mov_b32	v1, 0
	s_mov_b32	s14, 0xff800000
	v_mov_b32	v2, s14
	v_mov_b32	v3, 0
.Lap_loop:
	s_cmp_lt_u32	s16, s10
	s_cbranch_scc0	.Lap_end
	v_lshlrev_b32	v4, 2, v1
	global_load_dword v5, v4, s[4:5]
	global_load_dword v6, v4, s[6:7]
	s_waitcnt	vmcnt(0)
	v_cmp_gt_f32	v5, v2
	v_cndmask_b32_e32 v2, v2, v5
	v_cndmask_b32_e32 v3, v3, v6
	v_add_nc_u32	v1, v1, 1
	s_add_u32	s16, s16, 1
	s_branch	.Lap_loop
.Lap_end:
	v_mov_b32	v4, 0
	global_store_dword v4, v3, s[8:9]
	s_waitcnt	vmcnt(0)
	s_endpgm
	.size	k_argmax_p2, .-k_argmax_p2

; ----------------------------------------------------------------------------
; k_gemv_q8_0(w_va u64, x_va u64, out_va u64, M u32, K u32)
;   y[m] = sum_k W[m,k] * x[k], W in GGML Q8_0 (blocks of 32: fp16 scale + 32 i8).
;   One workgroup (64 threads) per output row; strided K scan with a 64-way LDS
;   tree reduction. Row stride = (K>>5)*34 bytes. Reads past K are clamped and
;   masked so a partial tail block is safe. grid = M, block = 64, LDS = 256 B.
; ----------------------------------------------------------------------------
	.globl	k_gemv_q8_0
	.p2align 8
	.type	k_gemv_q8_0,@function
k_gemv_q8_0:
	s_load_dwordx2	s[4:5], s[0:1], 0x00
	s_load_dwordx2	s[6:7], s[0:1], 0x08
	s_load_dwordx2	s[8:9], s[0:1], 0x10
	s_load_dword	s10,    s[0:1], 0x18        ; M
	s_load_dword	s11,    s[0:1], 0x1c        ; K
	s_waitcnt	lgkmcnt(0)

	s_cmp_lt_u32	s2, s10                     ; workgroup_id_x < M ?
	s_cbranch_scc0	.Lgemv_end

	; row = w_va + wgid * ((K>>5)*34)
	s_lshr_b32	s12, s11, 5
	s_mul_i32	s12, s12, 34
	s_mul_i32	s13, s2, s12
	s_add_u32	s14, s4, s13
	s_addc_u32	s15, s5, 0

	s_add_u32	s16, s11, 63
	s_lshr_b32	s16, s16, 6                  ; iterations = ceil(K/64)
	s_mov_b32	s17, 0
	v_mov_b32	v1, v0                     ; k = tid
	v_mov_b32	v2, 0                      ; accumulator
	v_mov_b32	v16, s11                   ; K
	v_sub_nc_u32	v11, v16, 1              ; K-1
.Lgemv_loop:
	s_cmp_lt_u32	s17, s16
	s_cbranch_scc0	.Lgemv_red
	v_cmp_lt_u32	v1, v16                   ; vcc = (k < K)
	v_min_u32	v11, v1, v11               ; clamped index for a safe load
	v_lshrrev_b32	v3, 5, v11               ; block = idx>>5
	v_and_b32	v4, 31, v11                 ; within = idx&31
	v_mul_lo_u32	v5, v3, 34                ; block byte offset
	v_add_nc_u32	v6, v5, 2
	v_add_nc_u32	v6, v6, v4               ; &q[idx] within the row
	global_load_ushort v7, v5, s[14:15]      ; fp16 scale
	global_load_sbyte v8, v6, s[14:15]       ; int8 weight
	v_lshlrev_b32	v9, 2, v11
	global_load_dword v10, v9, s[6:7]        ; x[idx]
	s_waitcnt	vmcnt(0)
	v_cvt_f32_i32	v8, v8
	v_cvt_f32_f16	v7, v7
	v_mul_f32	v8, v8, v7
	v_mul_f32	v8, v8, v10
	v_cndmask_b32_e32 v8, 0, v8              ; tail -> 0 (vcc from k<K)
	v_add_f32	v2, v2, v8
	v_add_nc_u32	v1, v1, 64
	s_add_u32	s17, s17, 1
	s_branch	.Lgemv_loop

.Lgemv_red:
	v_lshlrev_b32	v12, 2, v0               ; lds offset = tid*4
	ds_write_b32	v12, v2
	s_waitcnt	lgkmcnt(0)
	s_barrier
	s_mov_b32	s18, 32
.Lgemv_red_loop:
	s_cmp_gt_u32	s18, 0
	s_cbranch_scc0	.Lgemv_red_done
	v_mov_b32	v13, s18
	v_cmp_lt_u32	v0, v13
	s_and_saveexec_b64 s[20:21], vcc
	s_cbranch_execz	.Lgemv_red_skip
	v_lshlrev_b32	v14, 2, v0
	v_lshlrev_b32	v17, 2, v13
	v_add_nc_u32	v15, v14, v17
	ds_read_b32	v18, v15
	ds_read_b32	v19, v14
	s_waitcnt	lgkmcnt(0)
	v_add_f32	v19, v19, v18
	ds_write_b32	v14, v19
.Lgemv_red_skip:
	s_mov_b64	exec, s[20:21]
	s_waitcnt	lgkmcnt(0)
	s_barrier
	s_lshr_b32	s18, s18, 1
	s_branch	.Lgemv_red_loop
.Lgemv_red_done:
	v_mov_b32	v13, 0
	v_cmp_eq_u32	v0, v13
	s_and_saveexec_b64 s[20:21], vcc
	s_cbranch_execz	.Lgemv_end
	ds_read_b32	v18, v13
	s_waitcnt	lgkmcnt(0)
	v_lshlrev_b32	v19, 2, s2
	global_store_dword v19, v18, s[8:9]
	s_waitcnt	vmcnt(0)
	s_mov_b64	exec, s[20:21]
.Lgemv_end:
	s_endpgm
	.size	k_gemv_q8_0, .-k_gemv_q8_0

; ----------------------------------------------------------------------------
; k_smoke(out_va u64)
;   The M2 gate kernel: write a 64-bit magic to *out_va and stop. One argument,
;   no LDS, no scratch, no loop - the smallest program that proves the queue,
;   the GPUVM mapping, the kernarg path and the completion signal all work.
;   Magic "BC250@M2" laid out little-endian = 0x324D403035324342.
; grid = 1, block = 1.
; ----------------------------------------------------------------------------
	.globl	k_smoke
	.p2align 8
	.type	k_smoke,@function
k_smoke:
	s_load_dwordx2	s[4:5], s[0:1], 0x00      ; out_va
	s_waitcnt	lgkmcnt(0)
	s_mov_b32	s6, 0x35324342              ; magic low  ("BC25")
	s_mov_b32	s7, 0x324d4030              ; magic high ("0@M2")
	v_mov_b32	v0, 0                       ; byte offset
	v_mov_b32	v1, s6
	v_mov_b32	v2, s7
	global_store_dwordx2	v0, v[1:2], s[4:5]
	s_endpgm
	.size	k_smoke, .-k_smoke

; ----------------------------------------------------------------------------
; Kernel descriptors (.rodata). LLVM fills compute_pgm_rsrc{1,2,3} and the
; entry-byte-offset; pack.py validates entry == code - desc.
; ----------------------------------------------------------------------------
	.section .rodata,#alloc
	.p2align 6
	.amdhsa_kernel k_swiglu
		.amdhsa_group_segment_fixed_size 0
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 0x1C
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_private_segment_buffer 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_flat_scratch_init 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_system_vgpr_workitem_id 1
		.amdhsa_next_free_vgpr 12
		.amdhsa_next_free_sgpr 24
	.end_amdhsa_kernel

	.amdhsa_kernel k_argmax_p1
		.amdhsa_group_segment_fixed_size 0
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 0x1C
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_private_segment_buffer 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_flat_scratch_init 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_system_vgpr_workitem_id 1
		.amdhsa_next_free_vgpr 12
		.amdhsa_next_free_sgpr 24
	.end_amdhsa_kernel

	.amdhsa_kernel k_gemv_q8_0
		.amdhsa_group_segment_fixed_size 256
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 0x20
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_private_segment_buffer 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_flat_scratch_init 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_system_vgpr_workitem_id 1
		.amdhsa_next_free_vgpr 24
		.amdhsa_next_free_sgpr 24
	.end_amdhsa_kernel

	.amdhsa_kernel k_argmax_p2
		.amdhsa_group_segment_fixed_size 0
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 0x1C
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_private_segment_buffer 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_flat_scratch_init 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_system_vgpr_workitem_id 1
		.amdhsa_next_free_vgpr 8
		.amdhsa_next_free_sgpr 24
	.end_amdhsa_kernel

	.amdhsa_kernel k_smoke
		.amdhsa_group_segment_fixed_size 0
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 0x08
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_private_segment_buffer 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_flat_scratch_init 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_system_vgpr_workitem_id 1
		.amdhsa_next_free_vgpr 3
		.amdhsa_next_free_sgpr 12
	.end_amdhsa_kernel
