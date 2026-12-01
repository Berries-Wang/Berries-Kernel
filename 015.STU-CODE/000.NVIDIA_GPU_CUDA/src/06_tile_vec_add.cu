// ============================================================================
// Demo 06：CUDA Tile C++ 核函数示例（与 Demo 01 §6.2 的 SIMT 写法形成直接对照）
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §6.1 SIMT 内核 vs Tile 内核核心区别对照
//   §6.2 同一个 vecAdd 的 Tile 内核写法（1024 个 float，每块处理 8 元素，<<<128, 1>>>）
//   §6.4 重要相同点：Tile 内核外围的 cudaMalloc / cudaMemcpy / 同步 / 释放与 SIMT 完全一致
//
// 编程视角差异对比（处理同样 1024 个 float）：
//   - SIMT（Demo 01 [1.2]）：程序员站在“单个线程”视角写代码，用 threadIdx/blockIdx 算下标，
//                            启动 <<<4, 256>>>（4 块 × 256 线程）；
//   - Tile（本文件）       ：程序员站在“Tile Block”视角写代码，描述每块加载 8 元素 tile、
//                            整体相加并写回，启动 <<<128, 1>>>（128 块 × 每块 1 个逻辑线程），
//                            块内到底派多少硬件线程并行执行、如何向量化完全由编译器决定！
//
// 环境要求（见笔记 §6.1）：
//   CUDA Tile C++ 从 CUDA Toolkit 13.3 起提供，需配合支持 Tile 编译的目标架构。
//   在 CUDA Toolkit >= 13.3 环境下可用 `cmake --build build --target run-tile` 单独编译运行。
// ============================================================================

// 编译期版本守卫：若当前 nvcc 版本低于 13.3，提前给出清晰的中文报错提示，
// 避免直接报一堆难以定位的头文件/语法错误。
#if defined(__CUDACC_VER_MAJOR__) &&                                           \
    (__CUDACC_VER_MAJOR__ < 13 ||                                              \
     (__CUDACC_VER_MAJOR__ == 13 && __CUDACC_VER_MINOR__ < 3))
#error "CUDA Tile C++ (__tile_global__ / cuda::tiles) 需要 CUDA Toolkit >= 13.3（见笔记 §6.1）。当前环境请运行 01~05 的 SIMT demo。"
#endif

#include <cstdio>
#include <cuda_runtime.h>

#include "cuda_tile.h"         // CUDA Toolkit 13.3+ 提供的 Tile C++ 核心头文件
#include "cuda_demo_utils.cuh"

namespace ct = cuda::tiles;
using namespace ct::literals;  // 引入编译期整型字面量后缀 `_ic`（如 8_ic、16_ic、1024_ic）

// ----------------------------------------------------------------------------
// 对应笔记 §6.2：Tile 视角的 vec_add 核函数
//
// 语法与关键原语说明：
//   - `__tile_global__`：声明这是一个 Tile 核函数入口（区别于 SIMT 的 `__global__`）。
//                        当前限制：__tile__ 函数与 __global__/__device__ 函数不可互相调用（§6.4）。
//   - `__restrict__`   ：向编译器承诺 a、b、out 三个指针指向的显存区域互不重叠（无指针别名），
//                        帮助编译器安全地做向量化搬运与指令重排优化。
//   - `16_ic / 8_ic`   ：编译期整型常量（integral constant），Tile 形状必须在编译期已知。
// ----------------------------------------------------------------------------
__tile_global__ void vec_add(float *__restrict__ a,
                             float *__restrict__ b,
                             float *__restrict__ out)
{
    // 1. 告知编译器指针满足 16 字节对齐（即 4 个 float 对齐），便于生成 128-bit 宽加载/存储指令
    a = ct::assume_aligned(a, 16_ic);
    b = ct::assume_aligned(b, 16_ic);
    out = ct::assume_aligned(out, 16_ic);

    // 2. 构建张量视图并划分为固定形状的 Tile：
    //    - `ct::tensor_span{ptr, ct::extents{1024_ic}}`：将裸指针包装成长度为 1024 的 1D 张量视图
    //    - `ct::partition_view{..., ct::shape{8_ic}}`  ：把 1024 个元素按每块 8 个元素切成 128 个 Tile
    auto aView = ct::partition_view{ct::tensor_span{a, ct::extents{1024_ic}}, ct::shape{8_ic}};
    auto bView = ct::partition_view{ct::tensor_span{b, ct::extents{1024_ic}}, ct::shape{8_ic}};
    auto oView = ct::partition_view{ct::tensor_span{out, ct::extents{1024_ic}}, ct::shape{8_ic}};

    // 3. 获取当前 Tile Block 的块索引（类似 SIMT 中的 blockIdx.x，但不再需要写 threadIdx.x）
    int bx = ct::bid().x;

    // 4. 以整块（Tile）为单位加载、相加并写回：
    //    这里 1024 恰好能被 8 整除，每块都是完整 Tile，直接用 load() / store()；
    //    若数组长度不能被 Tile 大小整除，则应换用 `load_masked()` / `store_masked()` 处理边缘越界（§6.1）。
    auto aTile = aView.load(bx);     // 加载第 bx 个长度为 8 的 float tile
    auto bTile = bView.load(bx);     // 加载第 bx 个长度为 8 的 float tile
    oView.store(aTile + bTile, bx);  // 对 8 对元素逐项相加，并将结果 tile 写回 out 的第 bx 块
}

int main(int argc, char **argv)
{
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);
    printDeviceBanner("Demo 06: §6.2 CUDA Tile C++ vec_add (N=1024, tile=8, <<<128, 1>>>)");

    constexpr int N = 1024;
    constexpr size_t bytes = N * sizeof(float);

    // 【笔记 §6.4 核心结论】：
    // Tile 内核外围的一切 Host 侧代码与 SIMT 完全一样——
    // 同样是 cudaMallocHost / cudaMalloc / cudaMemcpy(H2D) / <<<>>> 启动 / cudaMemcpy(D2H) / 释放！
    // 并且 __tile_global__ 与 __global__ 可以共存在同一个 .cu 文件中由同一份主机代码启动。
    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;

    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i);
        h_B[i] = static_cast<float>(i * 10);
    }

    CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));

    // 启动配置 <<<128, 1>>> 说明（§6.1 & §6.2）：
    //   - 128：Grid 中的 Tile Block 数（1024 元素 / 每块 8 元素 = 128 块）
    //   - 1  ：表示每块“1 个逻辑线程”，实际映射到 SM 的底层硬件线程数由编译器自动决定
    vec_add<<<128, 1>>>(devA, devB, devC);
    CUDA_CHECK_LAST_ERROR();

    // 同步 D2H 回传结果并校验
    CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));

    bool ok = verifyVecAdd(h_A, h_B, h_C, N);
    std::printf("Tile vec_add <<<128, 1>>>: C[0]=%.1f, C[1023]=%.1f | Verify: %s\n",
                h_C[0], h_C[1023], ok ? "PASS" : "FAIL");

    // nvidia-smi 持续观察阶段（默认 10 秒，与 01~05 保持一致）
    runGpuForDuration("Demo 06 CUDA Tile vec_add <<<128, 1>>> 持续执行", holdSeconds, [&]() {
        for (int k = 0; k < 256; ++k) {
            vec_add<<<128, 1>>>(devA, devB, devC);
        }
        CUDA_CHECK_LAST_ERROR();
        CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));
    });

    if (holdSeconds > 0.0) {
        ok = ok && verifyVecAdd(h_A, h_B, h_C, N);
        std::printf("Sustained Tile vec_add final verify: %s\n", ok ? "PASS" : "FAIL");
    }

    // 释放设备显存与页锁定主机内存
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
    return ok ? 0 : 1;
}
