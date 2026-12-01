// ============================================================================
// Demo 04：零拷贝 Mapped Pinned Memory（映射页锁定主机内存）
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §3.4 补充：零拷贝 mapped pinned memory（cudaHostAlloc + cudaHostGetDevicePointer）
//   §3.5 同步纪律：等待 GPU 写入完成后，CPU 直接读取主机缓冲区
//   §5   选型建议：适合小数据、每个元素仅访问一次的低频场景，避免显存分配和拷贝样板
//
// 与前三种方式的核心区别：
//   - 全程不调用 `cudaMalloc`（不占显存），也不调用 `cudaMemcpy`（无显式 H2D/D2H 拷贝）；
//   - 通过 `cudaHostAlloc(..., cudaHostAllocMapped)` 将页锁定主机内存映射到 GPU 地址空间，
//     GPU kernel 执行访存指令时，由硬件经 PCIe 总线按事务直接读写主机 RAM；
//   - 代价：PCIe 带宽远低于 GPU 本地显存带宽，因此不适合需要反复重用同一份数据的重计算场景！
// ============================================================================

#include <cstdio>
#include <cuda_runtime.h>

#include "cuda_demo_utils.cuh"

// Kernel 写法同样完全不变，只是传入的指针实际指向映射后的主机内存
__global__ void vecAdd(const float *A, const float *B, float *C, int vectorLength)
{
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;
    if (workIndex < vectorLength) {
        // 这里的读取和写回不会走显存控制器，而是由 GPU 经 PCIe 直接访问主机 RAM
        C[workIndex] = A[workIndex] + B[workIndex];
    }
}

int main(int argc, char **argv)
{
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);

    // 0. 能力检测与设备标志设置：
    //    `cudaSetDeviceFlags(cudaDeviceMapHost)` 必须在首次初始化 CUDA 运行时上下文之前调用！
    //    （注：cudaGetDeviceProperties 不会初始化上下文，可安全放在它前面检查硬件是否支持）
    int dev = 0;
    cudaDeviceProp prop{};
    CUDA_CHECK(cudaGetDeviceProperties(&prop, dev));
    if (!prop.canMapHostMemory) {
        std::fprintf(stderr, "当前 GPU 不支持 mapped pinned memory (canMapHostMemory == 0)\n");
        return 0;
    }
    CUDA_CHECK(cudaSetDeviceFlags(cudaDeviceMapHost));

    printDeviceBanner("Demo 04: §3.4 零拷贝 Mapped Pinned Memory (GPU 直写 Host 内存)");

    // 按笔记 §5 选型建议，先以小数据规模（4096 个 float = 16 KiB）做典型功能验证
    constexpr int N = 4096;
    constexpr size_t bytes = N * sizeof(float);
    constexpr int threads = 256;
    constexpr int blocks = (N + threads - 1) / threads;

    // 1. 分配“页锁定 + 可映射到设备地址空间”的主机内存：
    //    cudaHostAllocMapped 标志允许 GPU 通过设备指针直接访问这块主机内存
    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    CUDA_CHECK(cudaHostAlloc(&h_A, bytes, cudaHostAllocMapped));
    CUDA_CHECK(cudaHostAlloc(&h_B, bytes, cudaHostAllocMapped));
    CUDA_CHECK(cudaHostAlloc(&h_C, bytes, cudaHostAllocMapped));

    // CPU 直接初始化主机缓冲区
    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i) + 1.0f;
        h_B[i] = static_cast<float>(i) * 2.0f;
        h_C[i] = 0.0f;
    }

    // 2. 获取对应的设备侧指针：
    //    在支持 UVA（统一虚拟寻址）的 64 位平台上，d_C 与 h_C 的地址值通常完全相同，
    //    但官方指南仍建议显式调用 cudaHostGetDevicePointer 以兼容非 UVA 平台并清晰表达意图。
    float *d_A = nullptr, *d_B = nullptr, *d_C = nullptr;
    CUDA_CHECK(cudaHostGetDevicePointer(&d_A, h_A, 0));
    CUDA_CHECK(cudaHostGetDevicePointer(&d_B, h_B, 0));
    CUDA_CHECK(cudaHostGetDevicePointer(&d_C, h_C, 0));

    std::printf("Host ptr C = %p | Mapped Device ptr C = %p\n",
                static_cast<void *>(h_C), static_cast<void *>(d_C));

    // 3. 直接把映射后的设备指针传给 kernel：
    //    全程 0 次 cudaMalloc、0 次 cudaMemcpy，GPU 算完的结果直接落在主机内存 h_C 中！
    GpuTimer timer;
    timer.start();
    vecAdd<<<blocks, threads>>>(d_A, d_B, d_C, N);
    CUDA_CHECK_LAST_ERROR();

    // 4. 【同步纪律（笔记 §3.4 & §3.5）】：
    //    kernel 是异步启动的，CPU 必须等 cudaDeviceSynchronize() 返回（确保所有经 PCIe 的写入落地）
    //    之后，再直接读取 h_C，否则会读到未写完的旧数据（0.0f）。
    CUDA_CHECK(cudaDeviceSynchronize());
    float elapsedMs = timer.stopMs();

    bool ok = verifyVecAdd(h_A, h_B, h_C, N);
    std::printf("N = %d (%.1f KiB), zero cudaMemcpy calls, elapsed = %.3f ms\n",
                N, static_cast<double>(bytes) / 1024.0, elapsedMs);
    std::printf("Sample: C[0]=%.1f, C[1024]=%.1f, C[%d]=%.1f | Verify: %s\n",
                h_C[0], h_C[1024], N - 1, h_C[N - 1], ok ? "PASS" : "FAIL");

    // 由 cudaHostAlloc 分配的内存，统一用 cudaFreeHost 释放
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));

    // 5. nvidia-smi 持续观察阶段：
    //    仍坚持零显存分配、零 cudaMemcpy，放大到 1M 元素（4 MiB/数组）持续通过 PCIe 读写主机内存。
    //    此时在 nvidia-smi 中可观察到一个很有趣的现象：
    //      GPU-Util 接近 100%，但显存占用几乎只有 CUDA 上下文基础开销、显存控制器利用率极低（因为数据在主机 RAM 中）！
    if (holdSeconds > 0.0) {
        constexpr int bigN = 1 << 20; // 1,048,576 个 float（单数组 4 MiB 映射主机内存）
        constexpr size_t bigBytes = static_cast<size_t>(bigN) * sizeof(float);
        constexpr int bigBlocks = (bigN + threads - 1) / threads;

        float *mh_A = nullptr, *mh_B = nullptr, *mh_C = nullptr;
        float *md_A = nullptr, *md_B = nullptr, *md_C = nullptr;
        CUDA_CHECK(cudaHostAlloc(&mh_A, bigBytes, cudaHostAllocMapped));
        CUDA_CHECK(cudaHostAlloc(&mh_B, bigBytes, cudaHostAllocMapped));
        CUDA_CHECK(cudaHostAlloc(&mh_C, bigBytes, cudaHostAllocMapped));
        CUDA_CHECK(cudaHostGetDevicePointer(&md_A, mh_A, 0));
        CUDA_CHECK(cudaHostGetDevicePointer(&md_B, mh_B, 0));
        CUDA_CHECK(cudaHostGetDevicePointer(&md_C, mh_C, 0));

        for (int i = 0; i < bigN; ++i) {
            mh_A[i] = static_cast<float>(i % 512);
            mh_B[i] = static_cast<float>((i * 2) % 256);
        }

        runGpuForDuration("Demo 04 零拷贝 Mapped Pinned Memory (PCIe 直读写 Host)", holdSeconds, [&]() {
            for (int k = 0; k < 16; ++k) {
                vecAdd<<<bigBlocks, threads>>>(md_A, md_B, md_C, bigN);
            }
            CUDA_CHECK_LAST_ERROR();
            CUDA_CHECK(cudaDeviceSynchronize());
        });

        bool bigOk = verifyVecAdd(mh_A, mh_B, mh_C, bigN);
        std::printf("Sustained zero-copy final verify (N=%d): %s\n", bigN, bigOk ? "PASS" : "FAIL");
        ok = ok && bigOk;

        CUDA_CHECK(cudaFreeHost(mh_C));
        CUDA_CHECK(cudaFreeHost(mh_B));
        CUDA_CHECK(cudaFreeHost(mh_A));
    }

    return ok ? 0 : 1;
}
