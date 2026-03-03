// Minimal vectr addition for MI300X (gfx942)
// Purpose: scaffold to trace through compilation pipeline
// Compiling: hipcc --offload-arch=gfx942 -o vecadd vecadd.hip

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
