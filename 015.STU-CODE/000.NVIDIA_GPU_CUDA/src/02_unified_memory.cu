// ============================================================================
// Demo 02：Unified Memory（统一内存 / 托管内存）免显式拷贝
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §3.2 方式二：Unified Memory 免显式拷贝（cudaMallocManaged + cudaDeviceSynchronize）
//   §3.5 同步纪律：确认结果就绪后再读
//   §5   选型建议：图省事 / 通用场景代码最简，无需手写 H2D / D2H 拷贝样板
//
// 核心原理（独立显卡 PCIe 平台，如 RTX 4060 Ti）：
//   1. `cudaMallocManaged` 分配一段由驱动托管的统一虚拟地址内存，CPU 和 GPU 使用同一个指针。
//   2. CPU 初始化 A/B 时，物理页先落盘在主机 RAM（first-touch）。
//   3. GPU 执行 kernel 访问 A/B/C 时，若页不在显存中，会触发 GPU 缺页中断，驱动自动按页把数据
//      经 PCIe 迁移到显存（UVM 按需迁移）；因此首次执行 kernel 往往比后续执行更慢。
//   4. kernel 启动是异步的，必须先调用 `cudaDeviceSynchronize()` 等待 GPU 完成写入，
//      然后 CPU 再直接读取 C（此时驱动再将结果页迁回 CPU 供读取）。
// ============================================================================

#include <cstdio>
#include <cuda_runtime.h>

#include "cuda_demo_utils.cuh"

// Kernel 代码与显式显存版本完全一致：
// GPU 核函数本身不关心指针是 cudaMalloc 分配的显存，还是 cudaMallocManaged 分配的托管内存。
__global__ void vecAdd(const float *A, const float *B, float *C, int vectorLength)
{
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;
    if (workIndex < vectorLength) {
        C[workIndex] = A[workIndex] + B[workIndex];
    }
}

int main(int argc, char **argv)
{
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);
    printDeviceBanner("Demo 02: §3.2 Unified Memory 免显式拷贝 (cudaMallocManaged)");

    constexpr int N = 1 << 23; // 8,388,608 个 float（单数组 32 MiB，三数组共 96 MiB）
    constexpr size_t bytes = static_cast<size_t>(N) * sizeof(float);
    constexpr int threads = 256;
    constexpr int blocks = (N + threads - 1) / threads; // 向上取整计算 block 数

    // 1. 分配托管内存：
    //    只需一套指针 A/B/C，不再需要像 Demo 01 那样同时维护 h_A/devA 两套指针
    float *A = nullptr, *B = nullptr, *C = nullptr;
    CUDA_CHECK(cudaMallocManaged(&A, bytes));
    CUDA_CHECK(cudaMallocManaged(&B, bytes));
    CUDA_CHECK(cudaMallocManaged(&C, bytes));

    // 2. CPU 直接解引用同一组指针初始化输入 A 和 B（此时物理页首次接触并分配在主机内存中）
    for (int i = 0; i < N; ++i) {
        A[i] = static_cast<float>(i % 1000) * 0.5f;
        B[i] = static_cast<float>(i % 500) * 1.5f;
    }

    // 3. 直接把托管指针传给 kernel，全程无需调用 cudaMemcpy：
    //    GPU 访问 A/B 时由驱动自动完成按需页迁移（在 Grace Hopper / GB10 等平台上则走一致性互连/共享池）
    GpuTimer timer;
    timer.start();
    vecAdd<<<blocks, threads>>>(A, B, C, N);
    CUDA_CHECK_LAST_ERROR(); // 检查核函数启动配置是否合法

    // 4. 【关键同步纪律（笔记 §3.2 & §3.5）】：
    //    与 Demo 01 不同，这里没有同步的 D2H cudaMemcpy 充当隐式同步屏障！
    //    因为 kernel 启动对 CPU 是异步的，所以 CPU 读取 C 之前**必须**显式同步：
    //      - 否则读到的可能是尚未写完的旧值/零值；
    //      - 且在不支持并发托管访问（concurrentManagedAccess == 0）的老设备上，
    //        GPU 运行期间 CPU 访问托管内存还会直接触发段错误（segmentation fault）。
    CUDA_CHECK(cudaDeviceSynchronize());
    float elapsedMs = timer.stopMs();

    // 5. 同步完成后，CPU 直接通过指针 C 读取并校验结果（首次读取会触发结果页迁回 CPU 内存）
    bool ok = verifyVecAdd(A, B, C, N);
    std::printf("N = %d (%.2f MiB per array), launch <<<%d, %d>>>\n",
                N, static_cast<double>(bytes) / (1024.0 * 1024.0), blocks, threads);
    std::printf("Sample: A[0]=%.2f + B[0]=%.2f = C[0]=%.2f\n", A[0], B[0], C[0]);
    std::printf("Sample: A[%d]=%.2f + B[%d]=%.2f = C[%d]=%.2f\n",
                N - 1, A[N - 1], N - 1, B[N - 1], N - 1, C[N - 1]);
    // 第一次耗时明显偏大，是因为包含了 CPU -> GPU 的按需缺页迁移开销
    std::printf("First kernel + UM migration time: %.3f ms | Verify: %s\n",
                elapsedMs, ok ? "PASS" : "FAIL");

    // 6. nvidia-smi 持续观察阶段：
    //    数据迁移到 GPU 显存后，持续执行纯 GPU 侧计算，此时不再发生反复 PCIe 迁移，
    //    可在 nvidia-smi 中观察到 GPU-Util 与显存控制器利用率均接近 100%。
    runGpuForDuration("Demo 02 Unified Memory (cudaMallocManaged 96 MiB) 持续计算", holdSeconds, [&]() {
        for (int k = 0; k < 32; ++k) {
            vecAdd<<<blocks, threads>>>(A, B, C, N);
        }
        CUDA_CHECK_LAST_ERROR();
        CUDA_CHECK(cudaDeviceSynchronize());
    });

    if (holdSeconds > 0.0) {
        // 持续计算结束后，由 CPU 再次读取托管内存 C 校验正确性
        ok = ok && verifyVecAdd(A, B, C, N);
        std::printf("Sustained Unified Memory final verify: %s\n", ok ? "PASS" : "FAIL");
    }

    // 7. 托管内存统一使用 cudaFree 释放（不可用 free 或 cudaFreeHost）
    CUDA_CHECK(cudaFree(C));
    CUDA_CHECK(cudaFree(B));
    CUDA_CHECK(cudaFree(A));
    return ok ? 0 : 1;
}
