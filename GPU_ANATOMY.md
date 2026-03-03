# GPU Kernel Compilation Pipeline — Anatomy of a gfx942 Kernel

## Overview

A hands-on exploration of the complete HIP compilation pipeline on AMD Instinct MI300X (CDNA3, gfx942). We trace a single vector addition kernel through every layer — from HIP C++ source down to hand-written GPU assembly — producing byte-identical machine code to the compiler.

**Hardware:** AMD Instinct MI300X (gfx942), 128 GB HBM3, 304 CUs, 750W TDP
**Software:** ROCm 7.1, AMD clang 20.0.0, HSA Runtime 1.18
**Host CPU:** Intel Xeon Platinum 8568Y+

The pipeline we trace:

```
HIP Source (.hip)
    │
    ▼  hipcc / clang++ --offload-arch=gfx942
LLVM IR (.ll)
    │
    ▼  LLVM AMDGPU backend
gfx942 Assembly (.s)
    │
    ▼  llvm-mc assembler
Code Object (.o)  ← ELF format
    │
    ▼  HSA runtime + AQL dispatch
GPU Execution (wavefronts on Compute Units)
```

Every layer here is fundamental knowledge — ISAs change slowly, ELF doesn't change, compilation pipelines follow the same pattern across vendors. This transfers to NVIDIA (PTX/SASS), Intel (SPIR-V/Gen), and future architectures.

---

## Prerequisites

```bash
# Verify GPU detection
rocminfo | head -40

# Verify ROCm version and GPU status
rocm-smi

# Verify HIP compiler
which hipcc && hipcc --version

# Verify LLVM tools (critical for pipeline inspection)
which /opt/rocm/llvm/bin/llvm-objdump
which /opt/rocm/llvm/bin/clang-offload-bundler

# Verify AMDGPU target support
/opt/rocm/llvm/bin/clang --print-targets 2>/dev/null | grep amdgcn
```

Expected output should show `Machine: AMD GPU` (gfx942), ROCm 7.1+, and HIP compiler availability.

---

## Project Structure

```bash
mkdir -p ~/gpu-anatomy/{phase0,phase1,phase2,phase3,phase4,phase5}
cd ~/gpu-anatomy
```

```
gpu-anatomy/
├── phase0/         # Source + compiled binary (scaffold)
│   ├── vecadd.hip  # HIP kernel source
│   └── vecadd      # compiled executable
├── phase1/         # LLVM IR output
│   ├── vecadd_O0.ll  # unoptimised IR
│   └── vecadd_O2.ll  # optimised IR
├── phase2/         # gfx942 assembly
│   └── vecadd.s
├── phase3/         # ELF code object
│   ├── vecadd.o       # bundled device object
│   └── vecadd_gpu.o   # extracted raw GPU ELF
├── phase4/         # HSA dispatch tracing
│   └── hsa_dispatch.hip
└── phase5/         # Hand-written GPU assembly
    ├── vecadd_hand.s  # hand-written gfx942 ISA
    └── vecadd_hand.o  # assembled code object
```

---

## Phase 0: Scaffold — Write and Run the Kernel

The "hello world" of GPU compute: `C[i] = A[i] + B[i]`. Simple enough to read every compilation layer clearly, complex enough to involve real memory operations and thread indexing.

### Create the source file

```bash
cd ~/gpu-anatomy
hx phase0/vecadd.hip
```

```cpp
// vecadd.hip — Minimal vector addition for MI300X (gfx942)
// Purpose: scaffold to trace through compilation pipeline
// Kompilering: hipcc --offload-arch=gfx942 -o vecadd vecadd.hip

#include <hip/hip_runtime.h>
#include <cstdio>

// ─── GPU Kernel (device code / enhetskod) ───
// This is the function that runs on every thread (tråd) on the GPU.
// Each thread computes one element: C[i] = A[i] + B[i]
//
// The __global__ qualifier tells the compiler this crosses the
// host→device boundary — it will be compiled to gfx942 ISA
// and packaged as an ELF code object embedded in the host binary.
__global__ void vecadd(const float* A, const float* B, float* C, int n) {
    // blockIdx.x  — which block (workgroup) this thread belongs to
    // blockDim.x  — how many threads per block (typically 256 or 1024)
    // threadIdx.x — this thread's position within its block
    //
    // Global index = which element in the array this thread processes
    // On gfx942: a "thread" maps to one lane of a wavefront (64 lanes)
    int i = blockIdx.x * blockDim.x + threadIdx.x;

    // Bounds check — we often launch more threads than elements
    // because grid dimensions must be multiples of block size
    if (i < n) {
        C[i] = A[i] + B[i];
    }
}

int main() {
    const int N = 1024;
    const size_t bytes = N * sizeof(float);

    // ─── Host memory (värdminne) ───
    float *h_A = new float[N];
    float *h_B = new float[N];
    float *h_C = new float[N];

    for (int i = 0; i < N; i++) {
        h_A[i] = static_cast<float>(i);
        h_B[i] = static_cast<float>(i * 2);
    }

    // ─── Device memory (enhetsminne) ───
    // hipMalloc allocates in GPU HBM3 (128 GB on MI300X)
    // Returns a device pointer — NOT dereferenceable on host
    float *d_A, *d_B, *d_C;
    hipMalloc(&d_A, bytes);
    hipMalloc(&d_B, bytes);
    hipMalloc(&d_C, bytes);

    // ─── Copy host → device (H2D transfer) ───
    // Data travels over PCIe/Infinity Fabric to GPU HBM
    hipMemcpy(d_A, h_A, bytes, hipMemcpyHostToDevice);
    hipMemcpy(d_B, h_B, bytes, hipMemcpyHostToDevice);

    // ─── Launch kernel ───
    // 256 threads per block, ceil(N/256) blocks
    // This creates an AQL (Architected Queuing Language) packet
    // and submits it to the GPU's hardware queue via HSA runtime
    int blockSize = 256;
    int gridSize = (N + blockSize - 1) / blockSize;
    vecadd<<<gridSize, blockSize>>>(d_A, d_B, d_C, N);

    // ─── Copy device → host (D2H transfer) ───
    hipMemcpy(h_C, d_C, bytes, hipMemcpyDeviceToHost);

    // ─── Verify ───
    int errors = 0;
    for (int i = 0; i < N; i++) {
        float expected = static_cast<float>(i) + static_cast<float>(i * 2);
        if (h_C[i] != expected) {
            errors++;
            if (errors <= 5)
                printf("MISMATCH at %d: got %f, expected %f\n", i, h_C[i], expected);
        }
    }

    if (errors == 0)
        printf("PASS: all %d elements correct\n", N);
    else
        printf("FAIL: %d errors\n", errors);

    // ─── Cleanup ───
    hipFree(d_A);
    hipFree(d_B);
    hipFree(d_C);
    delete[] h_A;
    delete[] h_B;
    delete[] h_C;

    return 0;
}
```

### Compile and run

```bash
cd ~/gpu-anatomy/phase0
hipcc --offload-arch=gfx942 -o vecadd vecadd.hip
./vecadd
```

Expected: `PASS: all 1024 elements correct`

The `[[nodiscard]]` warnings on hipMalloc/hipMemcpy/hipFree are safe to ignore — they just mean we're not checking return codes.

---

## Phase 1: HIP → LLVM IR

Extract the intermediate representation that LLVM produces from your HIP code, before it becomes GPU assembly. The `--cuda-device-only` flag (or `--offload-device-only`) is a naming legacy from HIP's CUDA roots — it just means "extract only GPU device code, skip host x86 compilation."

### Generate IR

```bash
cd ~/gpu-anatomy
mkdir -p phase1

# Unoptimised IR — raw structure from clang frontend
hipcc --offload-arch=gfx942 \
    -emit-llvm -S \
    --cuda-device-only \
    -O0 \
    -o phase1/vecadd_O0.ll \
    phase0/vecadd.hip

# Optimised IR — after LLVM optimisation passes
hipcc --offload-arch=gfx942 \
    -emit-llvm -S \
    --cuda-device-only \
    -O2 \
    -o phase1/vecadd_O2.ll \
    phase0/vecadd.hip
```

### View in Helix

```
hx phase1/vecadd_O0.ll
:vsplit phase1/vecadd_O2.ll
Ctrl-w w                  # switch between splits
/define                    # find the kernel function
```

### Reading the IR

**Target data layout** — describes GPU memory architecture:

```
e              — little-endian
p:64:64        — default pointers are 64-bit
p1:64:64       — address space 1 (global GPU memory / HBM) = 64-bit
p3:32:32       — address space 3 (LDS / shared memory) = 32-bit
p5:32:32       — address space 5 (private / scratch) = 32-bit
A5             — alloca goes to address space 5 (scratch memory)
```

Address spaces are how LLVM represents physically separate memory systems on the GPU. `float* A` in HIP becomes `ptr addrspace(1)` — a pointer into global HBM3 memory.

**Kernel function signature:**

```llvm
define protected amdgpu_kernel void @_Z6vecaddPKfS0_Pfi(
    ptr addrspace(1) nocapture noundef readonly %0,   ← A (const float*)
    ptr addrspace(1) nocapture noundef readonly %1,   ← B (const float*)
    ptr addrspace(1) nocapture noundef writeonly %2,   ← C (float*)
    i32 noundef %3                                     ← n (int)
)
```

`amdgpu_kernel` = kernel entry point calling convention. LLVM inferred `readonly` on A/B and `writeonly` on C from the code — enabling cache optimisations.

**Thread indexing lowered to intrinsics:**

```llvm
%5  = call i32 @llvm.amdgcn.workgroup.id.x()        ← blockIdx.x
%6  = call ptr addrspace(4) @llvm.amdgcn.implicitarg.ptr()
%7  = getelementptr i8, ptr addrspace(4) %6, i64 12  ← offset 12 into implicit args
%8  = load i16, ptr addrspace(4) %7                  ← blockDim.x (loaded as i16!)
%10 = mul i32 %5, %9                                 ← blockIdx.x * blockDim.x
%11 = call i32 @llvm.amdgcn.workitem.id.x()          ← threadIdx.x
%12 = add i32 %10, %11                               ← global index i
```

Key insight: `blockDim.x` is NOT a hardware register — it's loaded from the implicit argument buffer (address space 4) at offset 12. The HSA runtime places kernel launch dimensions there. Meanwhile `workgroup.id.x()` and `workitem.id.x()` ARE hardware intrinsics — mapped to SGPRs and VGPRs respectively.

**The attributes** tell LLVM what the kernel does NOT need:

```
"amdgpu-no-flat-scratch-init"   ← no stack/scratch memory
"amdgpu-no-dispatch-ptr"        ← doesn't query dispatch packet
"amdgpu-no-workgroup-id-y/z"    ← 1D kernel, only uses X dimension
"+wavefrontsize64"              ← MI300X wavefronts are 64 threads wide
"+mai-insts"                    ← matrix AI instructions available (MFMA)
```

Every `"amdgpu-no-*"` attribute saves SGPR registers — the backend skips loading values this kernel doesn't use.

---

## Phase 2: LLVM IR → gfx942 ISA

The AMDGPU backend converts LLVM IR to actual GPU machine instructions.

### Generate assembly

```bash
mkdir -p phase2

hipcc --offload-arch=gfx942 \
    -S \
    --cuda-device-only \
    -O2 \
    -o phase2/vecadd.s \
    phase0/vecadd.hip
```

### View alongside IR

```bash
hx phase2/vecadd.s

# In Helix:
:vsplit phase1/vecadd_O2.ll
/s_load          # find first instruction in .s
```

### Annotated gfx942 assembly

The entire kernel is 14 real instructions, 140 bytes. Everything else in the file is metadata.

```asm
; ═══ Register state at kernel entry (pre-loaded by hardware) ═══
;   s[0:1] = kernarg segment pointer (64-bit, points to arguments in HBM)
;   s2     = workgroup_id_x (blockIdx.x) — SGPR, same for all 64 threads
;   v0     = workitem_id_x  (threadIdx.x) — VGPR, unique per thread (0-63)
;
; SGPR = Scalar register — one value shared across entire wavefront (64 threads)
; VGPR = Vector register — 64 independent values, one per thread

; ─── Compute global thread index ───

s_load_dword s3, s[0:1], 0x2c      ; s3 = kernarg[0x2c] = blockDim.x (hidden_group_size_x)
s_load_dword s4, s[0:1], 0x18      ; s4 = kernarg[0x18] = n (4th argument, offset 24)
s_waitcnt lgkmcnt(0)                ; wait for scalar loads (LDS/GDS/Konstant/Meddelande)
s_and_b32 s3, s3, 0xffff           ; mask to 16-bit (blockDim.x stored as i16)
s_mul_i32 s2, s2, s3               ; s2 = blockIdx.x * blockDim.x
v_add_u32_e32 v0, s2, v0           ; v0 = blockIdx.x*blockDim.x + threadIdx.x = i

; ─── Bounds check using exec masking ───

v_cmp_gt_i32_e32 vcc, s4, v0       ; vcc = (n > i) per thread, 64-bit mask
s_and_saveexec_b64 s[2:3], vcc     ; exec &= vcc; threads where i >= n disabled
s_cbranch_execz .LBB0_2            ; if ALL 64 threads masked → skip entirely

; ─── Load pointers, compute addresses, load data ───

s_load_dwordx4 s[4:7], s[0:1], 0x0  ; s[4:5]=A ptr, s[6:7]=B ptr (16 bytes from offset 0)
s_load_dwordx2 s[2:3], s[0:1], 0x10 ; s[2:3]=C ptr (8 bytes from offset 16)
v_ashrrev_i32_e32 v1, 31, v0        ; sign-extend i to 64-bit: v[0:1] = (int64_t)i
v_lshlrev_b64 v[0:1], 2, v[0:1]     ; byte offset = i * 4 (sizeof(float))
s_waitcnt lgkmcnt(0)                 ; wait for pointer loads
v_lshl_add_u64 v[4:5], s[4:5], 0, v[0:1]  ; v[4:5] = &A[i]
v_lshl_add_u64 v[2:3], s[6:7], 0, v[0:1]  ; v[2:3] = &B[i]
global_load_dword v6, v[4:5], off    ; v6 = A[i] (from HBM)
global_load_dword v7, v[2:3], off    ; v7 = B[i] (from HBM)
v_lshl_add_u64 v[0:1], s[2:3], 0, v[0:1]  ; v[0:1] = &C[i]
s_waitcnt vmcnt(0)                   ; wait for global memory loads

; ─── THE ACTUAL COMPUTATION — one instruction ───

v_add_f32_e32 v2, v6, v7            ; v2 = A[i] + B[i]

; ─── Store and exit ───

global_store_dword v[0:1], v2, off   ; C[i] = v2
.LBB0_2:
s_endpgm                            ; end kernel
```

Key insight: `C[i] = A[i] + B[i]` is ONE instruction (`v_add_f32_e32`). Everything else is addressing and memory traffic. GPU programming is fundamentally about memory access patterns, not compute.

**Exec masking** is the GPU alternative to branching. There's no per-thread branch — the 64-bit `exec` register controls which of the 64 threads in a wavefront participate in each instruction.

### Kernel descriptor (in the .s file)

The `.amdhsa_kernel` section defines how hardware should configure the Compute Unit:

```
.amdhsa_next_free_vgpr 8          → uses v0-v7 (8 VGPRs per thread)
.amdhsa_next_free_sgpr 8          → uses s0-s7 (8 SGPRs per wavefront)
.amdhsa_user_sgpr_count 2         → s[0:1] = kernarg pointer
.amdhsa_system_sgpr_workgroup_id_x 1  → s2 = blockIdx.x
.amdhsa_system_vgpr_workitem_id 0     → v0 = threadIdx.x
Occupancy: 8                      → 8 wavefronts per CU (512 threads)
```

With 304 CUs on MI300X, that's potentially 304 × 512 = 155,648 threads simultaneously.

### Kernel argument metadata (YAML in .s, MessagePack in binary)

```yaml
.args:
  - .offset: 0,  .size: 8, .value_kind: global_buffer  # A pointer
  - .offset: 8,  .size: 8, .value_kind: global_buffer  # B pointer
  - .offset: 16, .size: 8, .value_kind: global_buffer  # C pointer
  - .offset: 24, .size: 4, .value_kind: by_value        # n
  - .offset: 44, .size: 2, .value_kind: hidden_group_size_x  # blockDim.x
  # ... more hidden args up to offset 96
.kernarg_segment_size: 288
```

The ISA loads `blockDim.x` with `s_load_dword s3, s[0:1], 0x2c` — offset 0x2c = 44 decimal, matching the metadata exactly.

---

## Phase 3: Code Object — GPU ELF

GPU binaries are ELF files — the same format you know from x86 Linux, but with `Machine: AMD GPU` and `OS/ABI: AMD HSA`.

### Generate the device object

```bash
cd ~/gpu-anatomy
mkdir -p phase3

hipcc --offload-arch=gfx942 \
    -c \
    --offload-device-only \
    -O2 \
    -o phase3/vecadd.o \
    phase0/vecadd.hip
```

### Extract the raw GPU ELF

`hipcc -c --offload-device-only` wraps output in a clang offload bundle, not a raw ELF. Extract with:

```bash
cd phase3

# Verify it's a bundle, not raw ELF
file vecadd.o

# Extract the GPU code object
/opt/rocm/llvm/bin/clang-offload-bundler \
    --type=o \
    --input=vecadd.o \
    --output=vecadd_gpu.o \
    --unbundle \
    --targets=hipv4-amdgcn-amd-amdhsa--gfx942
```

### Inspect the ELF

```bash
# ELF header
readelf -h vecadd_gpu.o

# Section headers
readelf -S vecadd_gpu.o

# Symbol table
readelf -s vecadd_gpu.o

# AMDGPU metadata (MessagePack in .note section)
readelf -n vecadd_gpu.o

# Disassembly with encoded bytes
/opt/rocm/llvm/bin/llvm-objdump -d --mcpu=gfx942 vecadd_gpu.o
```

### ELF comparison: CPU vs GPU

```
                        x86-64 ELF              GPU ELF
                        ──────────              ───────
Class:                  ELF64                   ELF64           (same)
Endianness:             little                  little          (same)
OS/ABI:                 Linux                   AMD HSA         (different runtime)
Type:                   EXEC or DYN             DYN             (shared object)
Machine:                x86-64                  AMD GPU         (different ISA)
Entry point:            0x401000 (typical)      0x0             (no entry — kernels found by symbol)
```

No entry point because kernels aren't "executed" like CPU programs — HSA runtime finds them by symbol name via metadata.

### Key sections

```
.note    → AMDGPU metadata (MessagePack-encoded kernel descriptors)
.rodata  → Kernel Descriptor (.kd) — 64 bytes, hardware configuration
.text    → Kernel instructions + NOP alignment padding
.dynsym  → Dynamic symbols (for HSA runtime lookup)
```

### Key symbols

```
_Z6vecaddPKfS0_Pfi      FUNC   @ .text    size=140  ← the code
_Z6vecaddPKfS0_Pfi.kd   OBJECT @ .rodata  size=64   ← kernel descriptor
```

The `.kd` suffix = Kernel Descriptor. This 64-byte structure is the contract between compiled code and hardware.

---

## Phase 4: HSA Dispatch — How Kernels Reach Hardware

### Kernel descriptor (raw bytes)

```bash
# Dump the 64-byte kernel descriptor from .rodata
xxd -s 0x880 -l 64 phase3/vecadd_gpu.o
```

#### Reading the kernel descriptor

```
Offset  Bytes               Field                        Value
──────────────────────────────────────────────────────────────────
+0x00   00 00 00 00         group_segment_fixed_size     0 (no LDS)
+0x04   00 00 00 00         private_segment_fixed_size   0 (no scratch)
+0x08   20 01 00 00         kernarg_size                 0x120 = 288 bytes
+0x10   80 10 00 00         kernel_code_entry_offset     0x1080
        00 00 00 00         (64-bit, signed)
+0x30   40 00 af 00         COMPUTE_PGM_RSRC1            (VGPRs, SGPRs, float mode)
+0x34   84 00 00 00         COMPUTE_PGM_RSRC2            (USER_SGPR=2, TGID_X_EN=1)
+0x38   08 00               KERNEL_CODE_PROPERTIES       (enable kernarg ptr)
```

The `kernel_code_entry_offset = 0x1080` is relative: descriptor at 0x880 + offset 0x1080 = 0x1900, which is exactly where `.text` starts. The GPU reads the descriptor, adds this offset, and jumps to the first instruction.

### Trace the HSA dispatch

Create a test program:

```bash
mkdir -p ~/gpu-anatomy/phase4
cd ~/gpu-anatomy
hx phase4/hsa_dispatch.hip
```

```cpp
// hsa_dispatch.hip — Trace what happens under <<<>>>

#include <hip/hip_runtime.h>
#include <cstdio>

__global__ void vecadd(const float* A, const float* B, float* C, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) C[i] = A[i] + B[i];
}

int main() {
    const int N = 1024;
    const size_t bytes = N * sizeof(float);

    float *h_A = new float[N];
    float *h_B = new float[N];
    float *h_C = new float[N];
    for (int i = 0; i < N; i++) {
        h_A[i] = 1.0f;
        h_B[i] = 2.0f;
    }

    float *d_A, *d_B, *d_C;
    hipMalloc(&d_A, bytes);
    hipMalloc(&d_B, bytes);
    hipMalloc(&d_C, bytes);
    hipMemcpy(d_A, h_A, bytes, hipMemcpyHostToDevice);
    hipMemcpy(d_B, h_B, bytes, hipMemcpyHostToDevice);

    int blockSize = 256;
    int gridSize = (N + blockSize - 1) / blockSize;
    vecadd<<<gridSize, blockSize>>>(d_A, d_B, d_C, N);
    hipDeviceSynchronize();

    hipMemcpy(h_C, d_C, bytes, hipMemcpyDeviceToHost);
    printf("C[0] = %f (expected 3.0)\n", h_C[0]);
    printf("C[1023] = %f (expected 3.0)\n", h_C[1023]);

    hipFree(d_A); hipFree(d_B); hipFree(d_C);
    delete[] h_A; delete[] h_B; delete[] h_C;
    return 0;
}
```

### Compile and run with HSA tracing

```bash
cd ~/gpu-anatomy/phase4
hipcc --offload-arch=gfx942 -o hsa_dispatch hsa_dispatch.hip
AMD_LOG_LEVEL=4 ./hsa_dispatch 2>&1 | grep -iE "aql|dispatch|packet|kernel|signal" | head -40
```

### Reading the AQL trace

The trace shows multiple dispatches. The `hipMemcpy` calls are implemented as kernel dispatches on MI300X. Your kernel is identified by matching the grid/workgroup dimensions:

```
Dispatch Header = 0xb02 (type=2, barrier=1, acquire=1, release=1)
setup      = 3                  ← dimensions (x,y,z — even though y,z are 1)
grid       = [1024, 1, 1]      ← total threads = gridSize * blockSize = 4 * 256
workgroup  = [256, 1, 1]       ← blockSize = 256 threads per workgroup
private_seg_size = 0           ← no scratch memory
group_seg_size   = 0           ← no LDS (shared memory)
kernel_obj = 0x...             ← address of kernel descriptor (.kd) in GPU memory
kernarg_address = 0x...        ← where A,B,C,n + hidden args live (288 bytes)
completion_signal = 0x0        ← no signal (async launch)
```

After the kernel dispatch, `hipDeviceSynchronize()` inserts a BarrierAND packet (type=3) with a `completion_signal` that the host waits on.

### The complete dispatch sequence

```
hipLaunchKernel( vecadd<<<4, 256>>>(A, B, C, n) )
    │
    ▼
Finds "_Z6vecaddPKfS0_Pfi" symbol in code object ELF
    │
    ▼
Reads .kd (kernel descriptor, 64 bytes in .rodata)
  → 8 VGPRs, 16 SGPRs, 288-byte kernarg, no LDS, no scratch
    │
    ▼
Allocates 288 bytes kernarg memory, fills in:
  +0x00: A pointer     +0x08: B pointer     +0x10: C pointer
  +0x18: n = 1024      +0x2C: blockDim.x = 256 (hidden, 2 bytes)
    │
    ▼
Builds 64-byte AQL Dispatch Packet:
  type=KERNEL_DISPATCH, grid=[1024,1,1], workgroup=[256,1,1]
  kernel_obj → kernel descriptor, kernarg_address → 288-byte buffer
    │
    ▼
Writes packet to hardware queue, rings doorbell
    │
    ▼
GPU Command Processor:
  → reads kernel descriptor
  → configures CU: 8 VGPRs, 16 SGPRs per wavefront
  → pre-loads s[0:1] = kernarg_address, s2 = workgroup_id_x
  → pre-loads v0 = workitem_id_x (0-63 per wavefront)
  → launches 1024/64 = 16 wavefronts across CUs
    │
    ▼
Each wavefront executes 14 instructions → s_endpgm
```

---

## Phase 5: Hand-Written gfx942 Assembly

Write the same kernel directly in GPU ISA, with kernel descriptor and metadata — producing byte-identical machine code to the compiler.

### Create the assembly file

```bash
cd ~/gpu-anatomy
mkdir -p phase5
hx phase5/vecadd_hand.s
```

```asm
// vecadd_hand.s — Hand-written gfx942 kernel
// Handskriven GPU-assembler för MI300X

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
	s_load_dword s3, s[0:1], 0x2c       // s3 = blockDim.x (as dword, upper 16 bits junk)
	s_load_dword s4, s[0:1], 0x18       // s4 = n

	s_waitcnt lgkmcnt(0)                // wait for scalar loads

	// ─── Step 2: Compute global thread index ───
	s_and_b32 s3, s3, 0xffff            // mask to lower 16 bits
	s_mul_i32 s2, s2, s3                // s2 = workgroup_id * blockDim.x
	v_add_u32_e32 v0, s2, v0            // v0 = global index i

	// ─── Step 3: Bounds check ───
	v_cmp_gt_i32_e32 vcc, s4, v0        // vcc = (n > i) per thread
	s_and_saveexec_b64 s[2:3], vcc      // disable threads where i >= n
	s_cbranch_execz .Lexit              // skip if all 64 threads masked

	// ─── Step 4: Load pointers from kernarg ───
	s_load_dwordx4 s[4:7], s[0:1], 0x0  // s[4:5] = A, s[6:7] = B
	s_load_dwordx2 s[2:3], s[0:1], 0x10 // s[2:3] = C

	// ─── Step 5: Compute byte offset = i * 4 ───
	v_ashrrev_i32_e32 v1, 31, v0        // sign-extend i to 64-bit
	v_lshlrev_b64 v[0:1], 2, v[0:1]     // byte offset = i * sizeof(float)

	s_waitcnt lgkmcnt(0)                // wait for pointer loads

	// ─── Step 6: Calculate addresses and load data ───
	v_lshl_add_u64 v[4:5], s[4:5], 0, v[0:1]   // v[4:5] = &A[i]
	v_lshl_add_u64 v[2:3], s[6:7], 0, v[0:1]   // v[2:3] = &B[i]

	global_load_dword v6, v[4:5], off   // v6 = A[i]
	global_load_dword v7, v[2:3], off   // v7 = B[i]

	v_lshl_add_u64 v[0:1], s[2:3], 0, v[0:1]   // v[0:1] = &C[i]

	s_waitcnt vmcnt(0)                  // wait for global memory loads

	// ─── Step 7: The actual computation ───
	v_add_f32_e32 v2, v6, v7            // v2 = A[i] + B[i]

	// ─── Step 8: Store result ───
	global_store_dword v[0:1], v2, off  // C[i] = v2

.Lexit:
	s_endpgm

// ─── Kernel Descriptor ───
	.section .rodata,"a",@progbits
	.p2align 6, 0x0
	.amdhsa_kernel vecadd_hand
		.amdhsa_group_segment_fixed_size 0
		.amdhsa_private_segment_fixed_size 0
		.amdhsa_kernarg_size 288
		.amdhsa_user_sgpr_count 2
		.amdhsa_user_sgpr_kernarg_segment_ptr 1
		.amdhsa_system_sgpr_workgroup_id_x 1
		.amdhsa_system_sgpr_workgroup_id_y 0
		.amdhsa_system_sgpr_workgroup_id_z 0
		.amdhsa_system_vgpr_workitem_id 0
		.amdhsa_next_free_vgpr 8
		.amdhsa_next_free_sgpr 8
		.amdhsa_accum_offset 8
		.amdhsa_reserve_vcc 1
		.amdhsa_float_denorm_mode_32 3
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
```

### Assemble and verify

```bash
cd ~/gpu-anatomy/phase5

/opt/rocm/llvm/bin/clang -x assembler \
    -target amdgcn-amd-amdhsa \
    -mcpu=gfx942 \
    -o vecadd_hand.o \
    vecadd_hand.s

# Disassemble to verify
/opt/rocm/llvm/bin/llvm-objdump -d --mcpu=gfx942 vecadd_hand.o
```

### Verification: byte-identical output

Compare the instruction encodings between compiler output (phase3) and hand-written (phase5):

```
Compiler (phase3):                     Hand-written (phase5):
C00200C0 0000002C                      C00200C0 0000002C      ✓ s_load_dword
C0020100 00000018                      C0020100 00000018      ✓ s_load_dword
BF8CC07F                               BF8CC07F               ✓ s_waitcnt
8603FF03 0000FFFF                      8603FF03 0000FFFF      ✓ s_and_b32
92020302                               92020302               ✓ s_mul_i32
68000002                               68000002               ✓ v_add_u32
7D880004                               7D880004               ✓ v_cmp_gt_i32
BE82206A                               BE82206A               ✓ s_and_saveexec
BF880016                               BF880016               ✓ s_cbranch_execz
C00A0100 00000000                      C00A0100 00000000      ✓ s_load_dwordx4
C0060080 00000010                      C0060080 00000010      ✓ s_load_dwordx2
2202009F                               2202009F               ✓ v_ashrrev_i32
D28F0000 00020082                      D28F0000 00020082      ✓ v_lshlrev_b64
BF8CC07F                               BF8CC07F               ✓ s_waitcnt
D2080004 04010004                      D2080004 04010004      ✓ v_lshl_add_u64
D2080002 04010006                      D2080002 04010006      ✓ v_lshl_add_u64
DC508000 067F0004                      DC508000 067F0004      ✓ global_load_dword
DC508000 077F0002                      DC508000 077F0002      ✓ global_load_dword
D2080000 04010002                      D2080000 04010002      ✓ v_lshl_add_u64
BF8C0F70                               BF8C0F70               ✓ s_waitcnt
02040F06                               02040F06               ✓ v_add_f32
DC708000 007F0200                      DC708000 007F0200      ✓ global_store_dword
BF810000                               BF810000               ✓ s_endpgm
```

Every byte matches. The only difference is base address (linker placement), not instruction encoding.

---

## Key Concepts Summary

### GPU Memory Hierarchy (MI300X)

```
Register File (VGPRs/SGPRs)     ← fastest, per-CU
    ↓
LDS (Local Data Share)           ← 64 KB per CU, shared within workgroup
    ↓
L1 Cache                        ← per-CU
    ↓
L2 Cache                        ← shared across CUs
    ↓
HBM3 (Global Memory)            ← 128 GB, highest bandwidth, highest latency
```

### LLVM IR Address Spaces → Hardware Memory

```
addrspace(0) — generic (flat)    → resolved at runtime
addrspace(1) — global            → HBM3 (global_load/global_store)
addrspace(3) — local             → LDS  (ds_read/ds_write)
addrspace(4) — constant          → scalar unit cache path (s_load)
addrspace(5) — private           → scratch memory (buffer_load_dword)
```

### Register Types

```
SGPR (Scalar)  — one value shared by all 64 threads in wavefront
                 used for: pointers, constants, control flow, workgroup ID
VGPR (Vector)  — 64 independent values, one per thread
                 used for: per-thread data, addresses, computation results
VCC            — 64-bit vector condition code, one bit per thread
EXEC           — 64-bit execution mask, controls which threads are active
```

### Instruction Prefixes

```
s_  → scalar instruction  (operates on SGPRs, one operation per wavefront)
v_  → vector instruction  (operates on VGPRs, 64 operations per wavefront)
ds_ → data share          (LDS access)
global_ → global memory   (HBM access via VGPRs for address)
```

### Wait Counters

```
s_waitcnt lgkmcnt(N)  — wait for scalar loads (LDS/GDS/Konstant/Message)
s_waitcnt vmcnt(N)    — wait for vector memory (global/buffer loads)
s_waitcnt expcnt(N)   — wait for exports (LDS writes, GDS)
```

GPU loads are asynchronous. You must explicitly wait before using results.

---

## Helix Editor Tips for This Workflow

```
:vsplit <file>          open file in vertical split
Ctrl-w w                switch between splits
Ctrl-w h / Ctrl-w l     move to left / right split
/pattern                search forward
n / N                   next / previous match
:set line-numbers relative   relative line numbers (useful for assembly)
gg                      go to top of file
ge                      go to end of file
%                       jump to matching bracket
```

---

## Next Steps

Natural extensions building on this foundation:

- **LDS (shared memory):** Write a kernel using `__shared__` / `ds_read` / `ds_write`, introducing `group_segment_fixed_size` in the descriptor
- **MFMA (matrix instructions):** Use MI300X matrix cores (`v_mfma_f32_*`) for ML-relevant computation
- **Occupancy tuning:** Vary VGPR/SGPR usage and observe occupancy changes
- **Memory coalescing:** Compare coalesced vs strided access patterns in the ISA