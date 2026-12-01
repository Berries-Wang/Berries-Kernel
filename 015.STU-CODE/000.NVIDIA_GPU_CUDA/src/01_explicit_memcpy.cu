// ============================================================================
// Demo 01：CUDA 计算与结果回传全景示例（显式 cudaMemcpy 经典流程）
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §1   全景数据流（4 元素追踪：CPU 初始化 -> H2D -> GPU 计算 -> D2H -> CPU 读取）
//   §2   GPU 是怎么算的（vecAdd 贯穿示例、线程索引映射、向上取整除法、异步启动）
//   §3.1 方式一：cudaMemcpy 显式回传（含页锁定内存 cudaMallocHost、UVA cudaMemcpyDefault）
//   §6.2 SIMT 对照示例（1024 元素 <<<4, 256>>>，与 Demo 06 Tile 写法形成对照）
//
// 数据流全景（默认流 Stream 0 上按提交顺序依次执行）：
//   Host (CPU 内存)                              Device (GPU 显存)
//   h_A, h_B  --- cudaMemcpy (H2D) ----------->  devA, devB
//                                                   |
//                                                   v  vecAdd<<<blocks, threads>>>
//                                                 devC[i] = devA[i] + devB[i]
//                                                   |
//   h_C       <-- cudaMemcpy (D2H, 同步等待) ---- devC
// ============================================================================

#include <cstdio>
#include <cuda/cmath>      // CCCL 数学工具头文件，提供 cuda::ceil_div（向上取整除法）
#include <cuda_runtime.h>  // CUDA Runtime API 头文件（cudaMalloc / cudaMemcpy / dim3 等）

#include "cuda_demo_utils.cuh"

// ----------------------------------------------------------------------------
// GPU 核函数（Kernel）：向量相加 C[i] = A[i] + B[i]（对应笔记 §2.1）
//
// 关键字与参数说明：
//   - `__global__`：声明这是一个由 CPU（Host）发起启动、在 GPU（Device）上执行的核函数，
//                   返回值必须为 `void`，只能通过输出指针把结果写回内存。
//   - `A, B, C`   ：必须指向 GPU 可访问的地址（本例中为 cudaMalloc 分配的显存指针）。
//   - `vectorLength`：按值传递的标量参数，CUDA 启动时会自动拷贝到设备常量/参数区。
//
// 执行模型（SIMT，单指令多线程）：
//   所有启动的线程都执行同一份代码，每 32 个连续线程组成一个 Warp 在 SM 上锁步执行，
//   通过内建线程坐标变量区分各自处理的数据下标：
//     - `blockIdx.x` ：当前线程所属线程块（Block）在网格（Grid）中的编号（0 ~ gridDim.x-1）
//     - `blockDim.x` ：每个线程块包含的线程数（即 <<<blocks, threads>>> 中的 threads）
//     - `threadIdx.x`：当前线程在本块内的编号（0 ~ blockDim.x-1）
// ----------------------------------------------------------------------------
__global__ void vecAdd(const float *A, const float *B, float *C, int vectorLength)
{
    // 将二维层次坐标 (blockIdx.x, threadIdx.x) 展平为一维全局元素下标
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;

    // 边界检查（极其关键）：
    // 因为总线程数 = blocks * threads 往往大于等于 vectorLength（向上取整），
    // 最后一个 block 末尾多出来的线程必须被拦截，否则会越界读写显存造成非法访存或数据破坏。
    if (workIndex < vectorLength) {
        // 每个线程从全局显存读取 A[i]、B[i] 到寄存器，相加后写回全局显存 C[i]
        C[workIndex] = A[workIndex] + B[workIndex];
    }
}

// ----------------------------------------------------------------------------
// 子示例 1.1：对应笔记 §1 全景数据流（4 元素追踪）
// 跟踪 A = [1, 2, 3, 4], B = [10, 20, 30, 40] -> C = [11, 22, 33, 44] 的完整生命周期
// ----------------------------------------------------------------------------
static void runSmallTraceDemo()
{
    std::printf("\n--- [1.1] §1 全景数据流（4 元素追踪） ---\n");
    constexpr int N = 4;
    constexpr size_t bytes = N * sizeof(float);

    // 输入数组放在普通 CPU 栈内存（可分页内存，pageable memory）
    float h_A[N] = {1.0f, 2.0f, 3.0f, 4.0f};
    float h_B[N] = {10.0f, 20.0f, 30.0f, 40.0f};
    float *h_C = nullptr;                       // 输出缓冲区，将分配为页锁定主机内存
    float *devA = nullptr, *devB = nullptr, *devC = nullptr; // GPU 显存指针

    // 1. 分配内存：
    //    - cudaMallocHost：在 CPU 内存分配页锁定（pinned）缓冲区，不会被 OS 换出到磁盘，
    //                      GPU DMA 引擎可直接传输，带宽更高（释放时必须配对 cudaFreeHost）。
    //    - cudaMalloc    ：在 GPU 显存（Global Memory）上分配空间（释放时必须配对 cudaFree）。
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    // 2. Host -> Device：把 CPU 上的输入数据经 PCIe 拷贝到 GPU 显存
    //    参数顺序与标准 C 的 memcpy 一致：cudaMemcpy(dst, src, count, kind)
    CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));

    // 3. 启动 GPU 核函数：
    //    <<<1, N>>> 表示启动 1 个 Block、每块 N=4 个线程，默认提交到默认流（Stream 0）。
    //    【注意】kernel 启动对 CPU 线程是异步的：这行代码返回时，GPU 可能还没算完甚至还没开始算！
    vecAdd<<<1, N>>>(devA, devB, devC, N);
    // 紧跟 kernel 启动后调用 cudaGetLastError()，用于捕获启动参数非法等同步错误（如每块线程超 1024）
    CUDA_CHECK_LAST_ERROR();

    // 4. Device -> Host：把显存中的结果 devC 拷回主机内存 h_C
    //    【同步语义（笔记 §3.1）】：
    //      H2D、vecAdd、D2H 都在同一个默认流中，GPU 会严格按提交顺序 FIFO 执行；
    //      而同步版 D2H cudaMemcpy 会阻塞 CPU 线程，直到前面 vecAdd 算完且数据全部拷回 h_C 才返回。
    //      因此此处成功返回后，CPU 可直接安全读取 h_C，无需额外再写一行 cudaDeviceSynchronize()。
    CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));

    std::printf("Host A = [%.0f, %.0f, %.0f, %.0f]\n", h_A[0], h_A[1], h_A[2], h_A[3]);
    std::printf("Host B = [%.0f, %.0f, %.0f, %.0f]\n", h_B[0], h_B[1], h_B[2], h_B[3]);
    std::printf("Host C = [%.0f, %.0f, %.0f, %.0f] (verify: %s)\n",
                h_C[0], h_C[1], h_C[2], h_C[3],
                verifyVecAdd(h_A, h_B, h_C, N) ? "PASS" : "FAIL");

    // 5. 释放显存与页锁定主机内存（注意 API 必须配对：cudaFree 对 cudaMalloc，cudaFreeHost 对 cudaMallocHost）
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
}

// ----------------------------------------------------------------------------
// 子示例 1.2：对应笔记 §2.2 & §3.1 & §6.2
// 1024 个元素、<<<4, 256>>> 配置，验证每个 block 负责的 workIndex 区间映射：
//   blockIdx.x = 0 -> [  0 .. 255]
//   blockIdx.x = 1 -> [256 .. 511]
//   blockIdx.x = 2 -> [512 .. 767]
//   blockIdx.x = 3 -> [768 .. 1023]
// （此示例也作为笔记 §6.2 中 SIMT 写法与 Demo 06 Tile 写法的直接对照）
// ----------------------------------------------------------------------------
static void run1024SimtDemo()
{
    std::printf("\n--- [1.2] §2.2 / §3.1 / §6.2 SIMT vecAdd (N=1024, <<<4, 256>>>) ---\n");
    constexpr int N = 1024;
    // 每块取 256 个线程（8 个 warp，32 的整数倍且不超过硬件上限 1024），是常见的通用经验值
    constexpr int threads = 256;
    // 经典的整数向上取整除法：(N + threads - 1) / threads，此处恰好整除得 4 个 block
    constexpr int blocks = (N + threads - 1) / threads;
    constexpr size_t bytes = N * sizeof(float);

    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;

    // 三个主机缓冲区均采用页锁定内存，避免拷贝时经过驱动内部中转缓冲区（staging buffer）
    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    // 在 CPU 端构造测试数据：A[i] = i, B[i] = 10*i，则预期 C[i] = 11*i
    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i);
        h_B[i] = static_cast<float>(i * 10);
    }

    CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));

    // 启动 4 个 block × 每块 256 线程 = 1024 个并行 CUDA 线程
    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    CUDA_CHECK_LAST_ERROR();

    // 同步回传全部 1024 个计算结果
    CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));

    std::printf("Launch config: <<<%d, %d>>> -> total threads = %d\n",
                blocks, threads, blocks * threads);
    // 打印每个线程块首尾元素的计算结果，直观对照笔记 §2.2 的下标映射表
    for (int b = 0; b < blocks; ++b) {
        int first = b * threads;
        int last = first + threads - 1;
        std::printf("  blockIdx.x=%d -> workIndex [%4d .. %4d] | C[%d]=%.1f, C[%d]=%.1f\n",
                    b, first, last, first, h_C[first], last, h_C[last]);
    }
    std::printf("Verify 1024 elements: %s\n",
                verifyVecAdd(h_A, h_B, h_C, N) ? "PASS" : "FAIL");

    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
}

// ----------------------------------------------------------------------------
// 子示例 1.3：对应笔记 §2.2（非整除长度 + cuda::ceil_div）与 §3.1（cudaMemcpyDefault）
// 演示当 N=1000 不能被 threads=256 整除时：
//   - 启动 4*256=1024 个线程，末尾 24 个线程（workIndex 1000..1023）会被 kernel 内的边界检查跳过
//   - 若设备支持统一虚拟寻址（UVA），可用 cudaMemcpyDefault 让 CUDA 运行时自动识别指针所在位置
// ----------------------------------------------------------------------------
static void runNonMultipleAndDefaultDirectionDemo()
{
    std::printf("\n--- [1.3] §2.2 向上取整除法(cuda::ceil_div) & §3.1 cudaMemcpyDefault ---\n");
    constexpr int N = 1000; // 故意取非 256 整倍数，验证边界检查
    constexpr int threads = 256;
    // 使用 CCCL 标准工具 cuda::ceil_div 替代手写 (N + threads - 1) / threads，语义清晰且避免大数加法溢出
    const int blocks = cuda::ceil_div(N, threads);
    constexpr size_t bytes = N * sizeof(float);

    // 查询当前 GPU 是否支持统一虚拟寻址（UVA：Unified Virtual Addressing，64 位系统现代 GPU 普遍支持）
    int dev = 0;
    cudaDeviceProp prop{};
    CUDA_CHECK(cudaGetDevice(&dev));
    CUDA_CHECK(cudaGetDeviceProperties(&prop, dev));

    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;

    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = 1.5f * static_cast<float>(i);
        h_B[i] = 0.5f * static_cast<float>(i);
    }

    // 在支持 UVA 的平台上，Host 内存和各张 GPU 显存位于互不重叠的统一虚拟地址段中，
    // 传入 cudaMemcpyDefault 时，驱动可直接根据 dst/src 指针地址推断出 H2D / D2H / D2D 方向
    if (prop.unifiedAddressing) {
        CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyDefault));
        CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyDefault));
    } else {
        CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
        CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));
    }

    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    CUDA_CHECK_LAST_ERROR();

    CUDA_CHECK(cudaMemcpy(h_C, devC, bytes,
                          prop.unifiedAddressing ? cudaMemcpyDefault : cudaMemcpyDeviceToHost));

    std::printf("N=%d, threads=%d, blocks=cuda::ceil_div(N, threads)=%d (idle boundary threads=%d)\n",
                N, threads, blocks, blocks * threads - N);
    std::printf("Memcpy kind: %s | C[0]=%.1f, C[%d]=%.1f | Verify: %s\n",
                prop.unifiedAddressing ? "cudaMemcpyDefault (UVA)" : "explicit H2D/D2H",
                h_C[0], N - 1, h_C[N - 1],
                verifyVecAdd(h_A, h_B, h_C, N) ? "PASS" : "FAIL");

    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
}

// ----------------------------------------------------------------------------
// 子示例 1.4：nvidia-smi 持续观察阶段（默认持续运行 10 秒）
// 通过放大数据规模到 8M 元素（三数组共占 96 MiB 显存）并按短批次循环执行，
// 让你可以在另一个终端用 `watch -n 0.5 nvidia-smi` 直观看到：
//   - 进程列表出现 Type=C 的本进程及显存占用
//   - GPU-Util 稳定拉高、功耗和性能状态（如 P2）切换
//   - 同时单批耗时控制在 ~20ms，避免桌面显卡因单次 kernel 过长触发显示看门狗超时
// ----------------------------------------------------------------------------
static bool runSustainedExplicitDemo(double holdSeconds)
{
    if (holdSeconds <= 0.0) {
        return true;
    }

    constexpr int N = 1 << 23; // 8,388,608 个 float（单数组 32 MiB，三数组共 96 MiB 显存）
    constexpr size_t bytes = static_cast<size_t>(N) * sizeof(float);
    constexpr int threads = 256;
    constexpr int blocks = (N + threads - 1) / threads;

    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;
    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i % 1024);
        h_B[i] = static_cast<float>((i * 3) % 512);
    }

    // 预先将输入 A、B 拷入显存
    CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));

    runGpuForDuration("Demo 01 显式 cudaMalloc + vecAdd + cudaMemcpy (96 MiB 显存)", holdSeconds, [&]() {
        // 每批连续排队 32 次 vecAdd（减少同步空隙，让 GPU-Util 保持高位），随后执行一次 D2H 回传并同步
        for (int k = 0; k < 32; ++k) {
            vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
        }
        CUDA_CHECK_LAST_ERROR();
        CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));
    });

    bool ok = verifyVecAdd(h_A, h_B, h_C, N);
    std::printf("Sustained explicit memcpy final verify (N=%d): %s\n", N, ok ? "PASS" : "FAIL");

    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
    return ok;
}

int main(int argc, char **argv)
{
    // 解析持续观察时间：命令行 --seconds/-s > 环境变量 DEMO_SECONDS > 默认 10.0 秒
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);
    printDeviceBanner("Demo 01: §1 全景数据流 / §2 vecAdd / §3.1 显式 cudaMemcpy 回传");
    runSmallTraceDemo();
    run1024SimtDemo();
    runNonMultipleAndDefaultDirectionDemo();
    bool ok = runSustainedExplicitDemo(holdSeconds);
    return ok ? 0 : 1;
}
