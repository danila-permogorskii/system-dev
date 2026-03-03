// vecadd_hand.s — Hand-written gfx942 kernel
// Handskriven GPU-assembler för MI300X
//
// This is the SAME kernel as vecadd.hip, but written directly in ISA.
// We write the kernel descriptor + instructions manually.

	.amdgcn_target "amdgcn-amd-amdhsa--gfx942"
	.amdhsa_code_object_version 6
	.text
	.globl vecadd_hand
	.p2align 8
	.type vecadd_hand,@function

vecadd_hand:
	// ─── At entry, hardware provides: ───
	// s[0:1] = kernarg segment pointer (base address of arguments)
	// s2     = workgroup_id_x (which block we are)
	// v0     = workitem_id_x  (which thread within the block, 0-63)

	// ─── Step 1: Load blockDim.x and n from kernarg ───
	// kernarg layout (from metadata):
	//   +0x00: A pointer (8 bytes)
	//   +0x08: B pointer (8 bytes)
	//   +0x10: C pointer (8 bytes)
	//   +0x18: n (4 bytes)
	//   +0x2C: hidden_group_size_x = blockDim.x (2 bytes, stored as part of dword)

	s_load_dword s3, s[0:1], 0x2c       // s3 = blockDim.x (as dword, upper 16 bits are junk)
	s_load_dword s4, s[0:1], 0x18       // s4 = n

	s_waitcnt lgkmcnt(0)                // wait for scalar loads

	// ─── Step 2: Compute global thread index ───
	s_and_b32 s3, s3, 0xffff            // mask to lower 16 bits (blockDim.x is i16)
	s_mul_i32 s2, s2, s3                // s2 = workgroup_id * blockDim.x
	v_add_u32_e32 v0, s2, v0            // v0 = s2 + threadIdx.x = global index i
	                                    // (each of 64 threads gets unique i)

	// ─── Step 3: Bounds check ───
	v_cmp_gt_i32_e32 vcc, s4, v0        // vcc = (n > i) ? 1 : 0, per thread
	s_and_saveexec_b64 s[2:3], vcc      // disable threads where i >= n
	s_cbranch_execz .Lexit              // if all 64 threads are masked, skip

	// ─── Step 4: Load pointers from kernarg ───
	s_load_dwordx4 s[4:7], s[0:1], 0x0  // s[4:5] = A, s[6:7] = B (two 64-bit pointers)
	s_load_dwordx2 s[2:3], s[0:1], 0x10 // s[2:3] = C (one 64-bit pointer)

	// ─── Step 5: Compute byte offset = i * 4 ───
	v_ashrrev_i32_e32 v1, 31, v0        // v1 = sign extension of v0 (i → i64)
	v_lshlrev_b64 v[0:1], 2, v[0:1]     // v[0:1] = i * 4 (shift left by 2 = multiply by sizeof(float))

	s_waitcnt lgkmcnt(0)                // wait for pointer loads

	// ─── Step 6: Calculate addresses and load data ───
	v_lshl_add_u64 v[4:5], s[4:5], 0, v[0:1]   // v[4:5] = &A[i]
	v_lshl_add_u64 v[2:3], s[6:7], 0, v[0:1]   // v[2:3] = &B[i]

	global_load_dword v6, v[4:5], off   // v6 = A[i] (from HBM)
	global_load_dword v7, v[2:3], off   // v7 = B[i] (from HBM)

	v_lshl_add_u64 v[0:1], s[2:3], 0, v[0:1]   // v[0:1] = &C[i]

	s_waitcnt vmcnt(0)                  // wait for global memory loads

	// ─── Step 7: The actual computation ───
	v_add_f32_e32 v2, v6, v7            // v2 = A[i] + B[i]

	// ─── Step 8: Store result ───
	global_store_dword v[0:1], v2, off  // C[i] = v2

.Lexit:
	s_endpgm                            // done (klar)

// ─── Kernel Descriptor ───
// This structure tells the GPU how to run the kernel.
// HSA runtime reads this before launching wavefronts.

	.section .rodata,"a",@progbits
	.p2align 6, 0x0
	.amdhsa_kernel vecadd_hand
		.amdhsa_group_segment_fixed_size 0       // no LDS
		.amdhsa_private_segment_fixed_size 0     // no scratch/stack
		.amdhsa_kernarg_size 288                 // 3 pointers + int + hidden args
		.amdhsa_user_sgpr_count 2                // s[0:1] = kernarg pointer
		.amdhsa_user_sgpr_kernarg_segment_ptr 1  // enable kernarg pointer preload
		.amdhsa_system_sgpr_workgroup_id_x 1     // s2 = blockIdx.x
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_vgpr_workitem_id 0        // v0 = threadIdx.x only
		.amdhsa_next_free_vgpr 8                 // we use v0-v7
		.amdhsa_next_free_sgpr 8                 // we use s0-s7
		.amdhsa_accum_offset 8
		.amdhsa_reserve_vcc 1                    // we use vcc for comparison
		.amdhsa_float_denorm_mode_32 3           // preserve denormals
		.amdhsa_float_denorm_mode_16_64 3
		.amdhsa_ieee_mode 1
		.amdhsa_dx10_clamp 1
		.amdhsa_enable_private_segment 0
		.amdhsa_uses_dynamic_stack 0
		.amdhsa_user_sgpr_dispatch_ptr 0
		.amdhsa_user_sgpr_queue_ptr 0
		.amdhsa_user_sgpr_dispatch_id 0
		.amdhsa_user_sgpr_kernarg_preload_length 0
		.amdhsa_user_sgpr_kernarg_preload_offset 0
		.amdhsa_user_sgpr_private_segment_size 0
		.amdhsa_system_sgpr_workgroup_info 0
		.amdhsa_float_round_mode_32 0
		.amdhsa_float_round_mode_16_64 0
		.amdhsa_fp16_overflow 0
		.amdhsa_tg_split 0
		.amdhsa_exception_fp_ieee_invalid_op 0
		.amdhsa_exception_fp_denorm_src 0
		.amdhsa_exception_fp_ieee_div_zero 0
		.amdhsa_exception_fp_ieee_overflow 0
		.amdhsa_exception_fp_ieee_underflow 0
		.amdhsa_exception_fp_ieee_inexact 0
		.amdhsa_exception_int_div_zero 0
	.end_amdhsa_kernel

// ─── AMDGPU Metadata ───
// HSA runtime reads this to understand kernel arguments
	.amdgpu_metadata
---
amdhsa.kernels:
  - .agpr_count:     0
    .args:
      - .address_space:  global
        .offset:         0
        .size:           8
        .value_kind:     global_buffer
      - .address_space:  global
        .offset:         8
        .size:           8
        .value_kind:     global_buffer
      - .address_space:  global
        .offset:         16
        .size:           8
        .value_kind:     global_buffer
      - .offset:         24
        .size:           4
        .value_kind:     by_value
      - .offset:         32
        .size:           4
        .value_kind:     hidden_block_count_x
      - .offset:         36
        .size:           4
        .value_kind:     hidden_block_count_y
      - .offset:         40
        .size:           4
        .value_kind:     hidden_block_count_z
      - .offset:         44
        .size:           2
        .value_kind:     hidden_group_size_x
      - .offset:         46
        .size:           2
        .value_kind:     hidden_group_size_y
      - .offset:         48
        .size:           2
        .value_kind:     hidden_group_size_z
      - .offset:         50
        .size:           2
        .value_kind:     hidden_remainder_x
      - .offset:         52
        .size:           2
        .value_kind:     hidden_remainder_y
      - .offset:         54
        .size:           2
        .value_kind:     hidden_remainder_z
      - .offset:         72
        .size:           8
        .value_kind:     hidden_global_offset_x
      - .offset:         80
        .size:           8
        .value_kind:     hidden_global_offset_y
      - .offset:         88
        .size:           8
        .value_kind:     hidden_global_offset_z
      - .offset:         96
        .size:           2
        .value_kind:     hidden_grid_dims
    .group_segment_fixed_size: 0
    .kernarg_segment_align: 8
    .kernarg_segment_size: 288
    .max_flat_workgroup_size: 1024
    .name:           vecadd_hand
    .private_segment_fixed_size: 0
    .sgpr_count:     14
    .sgpr_spill_count: 0
    .symbol:         vecadd_hand.kd
    .uniform_work_group_size: 1
    .uses_dynamic_stack: false
    .vgpr_count:     8
    .vgpr_spill_count: 0
    .wavefront_size: 64
amdhsa.target:   amdgcn-amd-amdhsa--gfx942
amdhsa.version:
  - 1
  - 2
...
	.end_amdgpu_metadata