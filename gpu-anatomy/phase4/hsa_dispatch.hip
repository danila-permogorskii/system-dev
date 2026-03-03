// hsa_dispatch.hip — Peek at what happens under <<<>>>
// This doesn't use HSA API directly, but we can trace what HIP does.
// Syfte: förstå vad som händer under huven (under the hood)

#include <hip/hip_runtime.h>
#include <cstdio>

// Same kernel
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

    // ─── The interesting part: trace the dispatch ───
    // Set environment variable to see HSA activity:
    //   AMD_LOG_LEVEL=4 ./hsa_dispatch 2>&1 | grep -i "aql\|dispatch\|kernel"
    //
    // What <<<gridSize, blockSize>>> actually does:
    //   1. Finds kernel symbol "_Z6vecaddPKfS0_Pfi" in the code object ELF
    //   2. Reads the .kd (kernel descriptor) at symbol.kd
    //   3. Allocates kernarg memory (288 bytes — from metadata)
    //   4. Copies your arguments (A, B, C, n) + hidden args into kernarg
    //   5. Builds an AQL Dispatch Packet:
    //      - header: type=KERNEL_DISPATCH, barrier=1, acquire/release fences
    //      - setup: 1 dimension
    //      - workgroup_size: {256, 1, 1}
    //      - grid_size: {1024, 1, 1}  (gridSize * blockSize)
    //      - kernel_object: address of kernel descriptor (.kd)
    //      - kernarg_address: pointer to kernarg memory
    //      - completion_signal: HSA signal for synchronisation
    //   6. Writes packet to hardware queue (doorbell ring)
    //   7. GPU Command Processor reads packet, configures CUs, launches wavefronts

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