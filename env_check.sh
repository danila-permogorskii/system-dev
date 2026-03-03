# GPU detection (Helix terminal: `:sh` or use split terminal)
rocminfo | head -40

# ROCm version
rocm-smi

# HIP compiler
which hipcc && hipcc --version

# LLVM tools (critical for pipeline inspection)
which llvm-objdump && llvm-objdump --version
which llvm-dis && llvm-dis --version

# Check available GPU ISA targets
/opt/rocm/llvm/bin/clang --print-targets 2>/dev/null | grep amdgcn