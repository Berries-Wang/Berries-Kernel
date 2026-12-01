// ============================================================================
// Demo 05：并行归约（Reduction）—— 把数组 C[i] 汇总成单个标量 sum(C)
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §4.1 方法一：逐元素原子累加（<cuda/atomic> + cuda::atomic_ref，最简单但竞争严重）
//   §4.2 方法二：块内共享内存树形归约 + 每 block 一次原子加（显著降低全局原子竞争）
//   §4.3 方法三：CUB 全数组归约（<cub/cub.cuh> + cub::DeviceReduce::Sum，生产首选）
//   §4.4 完整链路：vecAdd -> GPU 上汇总 -> 仅回传 1 个 float（3.81 MiB 缩减为 4 字节）
//   §4.5 三个坑实测复现：
//        坑 1：忘了清零原子累加目标（残留旧值污染结果 vs CUB 直接覆写）
//        坑 2：浮点加法顺序不同（并行归约与 CPU 顺序累加结果有微小差异，需用容限判断）
//        坑 3：用普通 `+=` 替代原子加（多线程数据竞争，丢失绝大部分更新）
// ============================================================================

#include <cmath>
#include <cstdio>
#include <cub/cub.cuh>     // CCCL / CUB 设备级高性能原语（cub::DeviceReduce::Sum）
#include <cuda/atomic>     // CCCL 标准风格原子操作（cuda::atomic_ref）
#include <cuda_runtime.h>

#include "cuda_demo_utils.cuh"

// 第一阶段核函数：逐元素计算 C[i] = A[i] + B[i]（各线程写不同地址，无数据竞争）
__global__ void vecAdd(const float *A, const float *B, float *C, int vectorLength)
{
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;
    if (workIndex < vectorLength) {
        C[workIndex] = A[workIndex] + B[workIndex];
    }
}

// ----------------------------------------------------------------------------
// §4.1 方法一：逐元素原子累加
//   原理：所有线程直接对同一个全局显存地址 result[0] 执行原子加（读-加-写不可分割）。
//   缺点：N 个线程争抢同一地址，硬件被迫大量串行化，全局原子操作高达 N 次（本例约 100 万次）。
//   前提：调用前必须先把 *result 清零（cudaMemset）！
// ----------------------------------------------------------------------------
__global__ void sumReductionAtomic(int n, const float *C, float *result)
{
    int tid = threadIdx.x + blockIdx.x * blockDim.x;
    if (tid < n) {
        // cuda::thread_scope_device 表示该原子操作对同一张 GPU 上所有线程块内的所有线程可见
        cuda::atomic_ref<float, cuda::thread_scope_device> ref(result[0]);
        ref.fetch_add(C[tid]); // 原子地执行 result[0] += C[tid]
    }
}

// ----------------------------------------------------------------------------
// §4.2 方法二：块内局部归约 + 每 block 一次原子加
//   核心优化思路：分治！先在速度极快的 SM 片上共享内存（Shared Memory）里把 256 个数
//   折叠成 1 个局部和，最后每个 block 只由 0 号线程向全局显存做 1 次 atomicAdd。
//   结果：全局原子加次数从 N（1,000,003 次）骤降为 ceil(N / 256)（3,907 次），提速数十倍！
//   约定：一维线程块大小固定为 256（2 的幂，便于折半归约）。
// ----------------------------------------------------------------------------
__global__ void blockReduce(const float *C, float *result, int n)
{
    // `__shared__` 声明块内共享内存：位于 SM 片上 SRAM，仅当前 block 内 256 个线程共享，
    // 延迟比全局显存低一个数量级、带宽极高。
    __shared__ float smem[256];
    int tid = threadIdx.x + blockIdx.x * blockDim.x;

    // 1. 每个线程搬运自己负责的 1 个元素到共享内存：
    //    【重要】对于最后一个残缺 block 的越界线程（tid >= n），填加法单位元 0.0f，
    //    不要直接 return！因为后面有 __syncthreads()，所有线程都必须到达同步栅栏，否则会死锁。
    smem[threadIdx.x] = (tid < n) ? C[tid] : 0.0f;
    // 等待本 block 内全部 256 个线程完成写入 smem，确保后续读取安全
    __syncthreads();

    // 2. 块内树形折半归约（256 -> 128 -> 64 -> 32 -> 16 -> 8 -> 4 -> 2 -> 1，共 8 轮）：
    //    - s = 128：线程 0..127 把 smem[i] += smem[i + 128]
    //    - s =  64：线程 0..63  把 smem[i] += smem[i + 64]
    //    - ...
    //    - s =   1：线程 0      把 smem[0] += smem[1]，最终整块局部和汇聚到 smem[0]
    for (int s = blockDim.x / 2; s > 0; s >>= 1) {
        if (threadIdx.x < s) {
            smem[threadIdx.x] += smem[threadIdx.x + s];
        }
        // 每轮折半后必须同步，保证本轮所有写入对下一轮读取可见
        __syncthreads();
    }

    // 3. 每个 block 只需 0 号线程把块内局部和 smem[0] 原子累加到全局结果 result
    if (threadIdx.x == 0) {
        atomicAdd(result, smem[0]);
    }
}

// ----------------------------------------------------------------------------
// §4.5 坑 3 反面教材：用普通加法替代原子加
//   `result[0] += C[tid]` 会被编译成三条非原子指令：读全局内存 -> 寄存器加 -> 写回全局内存。
//   当成千上万个线程并发读取同一个旧值并各自写回时，后写者会直接覆盖先写者的成果，
//   导致严重的数据竞争（Data Race）和海量更新丢失！
// ----------------------------------------------------------------------------
__global__ void sumReductionRacy(int n, const float *C, float *result)
{
    int tid = threadIdx.x + blockIdx.x * blockDim.x;
    if (tid < n) {
        result[0] += C[tid]; // 故意不使用原子操作，用于实测复现更新丢失
    }
}

// 浮点结果相对误差校验（对应 §4.5 坑 2：不要用 `==` 比较并行归约的浮点结果）
static bool checkRelClose(float got, double ref, double relTol = 1e-4)
{
    double absDiff = std::fabs(static_cast<double>(got) - ref);
    double relDiff = absDiff / (std::fabs(ref) + 1e-12); // 加极小值防止 ref == 0 时除零
    return relDiff <= relTol;
}

int main(int argc, char **argv)
{
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);
    printDeviceBanner("Demo 05: §4 并行归约（三级实现 + 完整链路 + §4.5 三个坑实测）");

    // 故意选取不能被 256 整除的长度（1000003 = 3906 * 256 + 67），充分检验末块边界填零逻辑
    constexpr int N = 1000003;
    constexpr int threads = 256;
    constexpr int blocks = 1 + (N - 1) / threads; // 等价于 ceil(N / threads) = 3907（对应笔记 §4.4）
    constexpr size_t vecBytes = static_cast<size_t>(N) * sizeof(float);

    float *h_A = nullptr, *h_B = nullptr;
    CUDA_CHECK(cudaMallocHost(&h_A, vecBytes));
    CUDA_CHECK(cudaMallocHost(&h_B, vecBytes));

    // 构造输入并同时计算两份 CPU 参考和：
    //   - cpuFloatSum ：单精度顺序累加（随着总和变大，"大数吃小数"舍入误差会逐步累积）
    //   - cpuDoubleRef：双精度参考值（作为高精度真值基准，用于展示 §4.5 坑 2）
    // 使用 0.1f / 0.03f 这类二进制无法精确表示的小数，便于观察不同加法顺序带来的精度差异
    float cpuFloatSum = 0.0f;
    double cpuDoubleRef = 0.0;
    for (int i = 0; i < N; ++i) {
        h_A[i] = 0.1f * static_cast<float>((i % 97) + 1);
        h_B[i] = 0.03f * static_cast<float>((i % 53) + 1);
        float c = h_A[i] + h_B[i];
        cpuFloatSum += c;
        cpuDoubleRef += static_cast<double>(c);
    }

    // 分配设备显存：devC 存中间向量（3.81 MiB），devResult 仅存 1 个标量 float（4 bytes）
    float *devA = nullptr, *devB = nullptr, *devC = nullptr, *devResult = nullptr;
    CUDA_CHECK(cudaMalloc(&devA, vecBytes));
    CUDA_CHECK(cudaMalloc(&devB, vecBytes));
    CUDA_CHECK(cudaMalloc(&devC, vecBytes));
    CUDA_CHECK(cudaMalloc(&devResult, sizeof(float)));

    CUDA_CHECK(cudaMemcpy(devA, h_A, vecBytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, vecBytes, cudaMemcpyHostToDevice));

    // ------------------------------------------------------------------
    // §4.3 CUB 临时存储两阶段协议：
    //   阶段 1：传 d_temp = nullptr，CUB 不会执行归约，只把所需临时显存字节数写入 tempBytes；
    //   阶段 2：按 tempBytes 分配 d_temp 后，再调用一次才真正执行归约。
    //   （这种设计把显存生命周期管理权交给调用方，方便复用缓冲区或接入显存池）
    // ------------------------------------------------------------------
    void *d_temp = nullptr;
    size_t tempBytes = 0;
    CUDA_CHECK(cub::DeviceReduce::Sum(nullptr, tempBytes, devC, devResult, N));
    CUDA_CHECK(cudaMalloc(&d_temp, tempBytes));

    // 对全部 kernel 预热一次：消除首次执行时的模块加载与初始化延迟，保证下面三级归约耗时对比公平
    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    CUDA_CHECK(cudaMemset(devResult, 0, sizeof(float)));
    sumReductionAtomic<<<blocks, threads>>>(N, devC, devResult);
    CUDA_CHECK(cudaMemset(devResult, 0, sizeof(float)));
    blockReduce<<<blocks, threads>>>(devC, devResult, N);
    CUDA_CHECK(cub::DeviceReduce::Sum(d_temp, tempBytes, devC, devResult, N));
    CUDA_CHECK_LAST_ERROR();
    CUDA_CHECK(cudaDeviceSynchronize());

    std::printf("\n--- [5.1] §4.4 完整链路与三种归约方法对比 (N=%d, blocks=%d) ---\n", N, blocks);
    std::printf("回传数据量对比：整个数组 = %.2f MiB  vs  归约标量 = %zu bytes\n",
                static_cast<double>(vecBytes) / (1024.0 * 1024.0), sizeof(float));
    std::printf("CPU double 高精度参考值 : %.6f\n", cpuDoubleRef);
    std::printf("CPU float  顺序累加结果 : %.6f (relErr vs double = %.3e)\n\n",
                cpuFloatSum, std::fabs(cpuFloatSum - cpuDoubleRef) / cpuDoubleRef);

    // ------------------------------------------------------------------
    // §4.1 方法一：vecAdd -> 逐元素原子累加 -> 回传 4 字节标量
    // ------------------------------------------------------------------
    float h_atomic = 0.0f;
    GpuTimer timer;
    CUDA_CHECK(cudaMemset(devResult, 0, sizeof(float))); // 原子累加前必须清零！
    timer.start();
    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    // 同一默认流中，sumReductionAtomic 会自动等待 vecAdd 全部写完 devC 后再开始执行
    sumReductionAtomic<<<blocks, threads>>>(N, devC, devResult);
    CUDA_CHECK_LAST_ERROR();
    float msAtomic = timer.stopMs();
    CUDA_CHECK(cudaMemcpy(&h_atomic, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    // ------------------------------------------------------------------
    // §4.2 方法二：vecAdd -> 块内共享内存树形归约 -> 回传 4 字节标量
    // ------------------------------------------------------------------
    float h_block = 0.0f;
    CUDA_CHECK(cudaMemset(devResult, 0, sizeof(float))); // 原子累加前必须清零！
    timer.start();
    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    blockReduce<<<blocks, threads>>>(devC, devResult, N);
    CUDA_CHECK_LAST_ERROR();
    float msBlock = timer.stopMs();
    CUDA_CHECK(cudaMemcpy(&h_block, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    // ------------------------------------------------------------------
    // §4.3 方法三：vecAdd -> CUB DeviceReduce::Sum（生产代码首选）-> 回传 4 字节标量
    //   CUB 内部采用向量化加载、warp shuffle、两级块归约等深度优化，
    //   且直接覆写 devResult，无需预先 cudaMemset 清零。
    // ------------------------------------------------------------------
    float h_cub = 0.0f;
    timer.start();
    vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
    CUDA_CHECK(cub::DeviceReduce::Sum(d_temp, tempBytes, devC, devResult, N));
    CUDA_CHECK_LAST_ERROR();
    float msCub = timer.stopMs();
    CUDA_CHECK(cudaMemcpy(&h_cub, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    bool ok1 = checkRelClose(h_atomic, cpuDoubleRef);
    bool ok2 = checkRelClose(h_block, cpuDoubleRef);
    bool ok3 = checkRelClose(h_cub, cpuDoubleRef);

    std::printf("[方法一 §4.1] 逐元素 cuda::atomic_ref  : sum=%.4f | time=%.3f ms | global atomics=%d | %s\n",
                h_atomic, msAtomic, N, ok1 ? "PASS" : "FAIL");
    std::printf("[方法二 §4.2] 块内共享内存 blockReduce : sum=%.4f | time=%.3f ms | global atomics=%d | %s\n",
                h_block, msBlock, blocks, ok2 ? "PASS" : "FAIL");
    std::printf("[方法三 §4.3] cub::DeviceReduce::Sum   : sum=%.4f | time=%.3f ms | tempBytes=%zu | %s\n",
                h_cub, msCub, tempBytes, ok3 ? "PASS" : "FAIL");

    // ------------------------------------------------------------------
    // §4.5 三个常见坑的实测复现
    // ------------------------------------------------------------------
    std::printf("\n--- [5.2] §4.5 三个坑实测复现 ---\n");

    // 【坑 1：忘了初始化累加目标】
    // 模拟 devResult 里残留旧值 100000.0f，直接执行 blockReduce（会在旧值上继续原子加，结果被污染）；
    // 作为对比，CUB 直接写出最终结果，完全不受目标缓冲区旧值影响。
    float staleSeed = 100000.0f;
    CUDA_CHECK(cudaMemcpy(devResult, &staleSeed, sizeof(float), cudaMemcpyHostToDevice));
    blockReduce<<<blocks, threads>>>(devC, devResult, N);
    CUDA_CHECK_LAST_ERROR();
    float h_polluted = 0.0f;
    CUDA_CHECK(cudaMemcpy(&h_polluted, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    CUDA_CHECK(cudaMemcpy(devResult, &staleSeed, sizeof(float), cudaMemcpyHostToDevice));
    CUDA_CHECK(cub::DeviceReduce::Sum(d_temp, tempBytes, devC, devResult, N));
    float h_cubOverwrite = 0.0f;
    CUDA_CHECK(cudaMemcpy(&h_cubOverwrite, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    std::printf("[坑 1: 忘了清零累加目标]\n");
    std::printf("  预先写入残留值 %.1f 后不调用 cudaMemset(..., 0, ...):\n", staleSeed);
    std::printf("  - blockReduce (原子累加) -> %.4f (比正确值多出 %.1f!)\n",
                h_polluted, h_polluted - h_block);
    std::printf("  - cub::DeviceReduce::Sum -> %.4f (直接覆写输出，不受旧值影响)\n",
                h_cubOverwrite);

    // 【坑 2：浮点加法顺序不同】
    // IEEE-754 浮点加法不满足结合律 (a + b) + c != a + (b + c)：
    //   - CPU 顺序累加越往后总和越大，小数被截断越多，误差反而比 GPU 树形成对相加更大；
    //   - 跨块原子加的到达顺序每次运行都可能变化；
    //   因此验证时必须按业务精度要求设置合理误差容限，切忌直接用 `==` 比较。
    std::printf("[坑 2: 浮点加法顺序不同]\n");
    std::printf("  CPU float 顺序求和  = %.6f (与 double 误差 %.3e)\n",
                cpuFloatSum, std::fabs(cpuFloatSum - cpuDoubleRef) / cpuDoubleRef);
    std::printf("  GPU blockReduce     = %.6f (与 double 误差 %.3e)\n",
                h_block, std::fabs(h_block - cpuDoubleRef) / cpuDoubleRef);
    std::printf("  GPU CUB Sum         = %.6f (与 double 误差 %.3e)\n",
                h_cub, std::fabs(h_cub - cpuDoubleRef) / cpuDoubleRef);
    std::printf("  -> 结论：切勿用 `==` 比较浮点归约结果，应按数据范围与精度需求设误差容限。\n");

    // 【坑 3：普通加法替代原子加（严重丢更新）】
    CUDA_CHECK(cudaMemset(devResult, 0, sizeof(float)));
    sumReductionRacy<<<blocks, threads>>>(N, devC, devResult);
    CUDA_CHECK_LAST_ERROR();
    float h_racy = 0.0f;
    CUDA_CHECK(cudaMemcpy(&h_racy, devResult, sizeof(float), cudaMemcpyDeviceToHost));

    std::printf("[坑 3: 普通加法 result[0] += C[tid] 替代原子加]\n");
    std::printf("  正确总和 = %.4f | 数据竞争结果 = %.4f (丢失了 %.4f%% 的累加值!)\n",
                cpuDoubleRef, h_racy,
                (1.0 - static_cast<double>(h_racy) / cpuDoubleRef) * 100.0);

    // ------------------------------------------------------------------
    // nvidia-smi 持续观察阶段：
    //   持续运行 §4.4 完整链路（vecAdd + blockReduce + CUB），且每次仅回传 4 字节标量。
    //   循环内使用 cudaMemsetAsync 异步清零，避免每小步就阻塞主机，保证 GPU 保持高占用。
    // ------------------------------------------------------------------
    float h_sustained = 0.0f;
    runGpuForDuration("Demo 05 §4.4 完整链路 (vecAdd + blockReduce + CUB, 仅回传 4 bytes)", holdSeconds, [&]() {
        for (int k = 0; k < 64; ++k) {
            vecAdd<<<blocks, threads>>>(devA, devB, devC, N);
            CUDA_CHECK(cudaMemsetAsync(devResult, 0, sizeof(float)));
            blockReduce<<<blocks, threads>>>(devC, devResult, N);
            CUDA_CHECK(cub::DeviceReduce::Sum(d_temp, tempBytes, devC, devResult, N));
        }
        CUDA_CHECK_LAST_ERROR();
        CUDA_CHECK(cudaMemcpy(&h_sustained, devResult, sizeof(float), cudaMemcpyDeviceToHost));
    });

    bool okSustained = true;
    if (holdSeconds > 0.0) {
        okSustained = checkRelClose(h_sustained, cpuDoubleRef);
        std::printf("Sustained reduction final verify: sum=%.4f (%s)\n",
                    h_sustained, okSustained ? "PASS" : "FAIL");
    }

    // 释放所有设备与主机内存（含 CUB 的临时缓冲 d_temp）
    CUDA_CHECK(cudaFree(d_temp));
    CUDA_CHECK(cudaFree(devResult));
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));

    return (ok1 && ok2 && ok3 && okSustained) ? 0 : 1;
}
