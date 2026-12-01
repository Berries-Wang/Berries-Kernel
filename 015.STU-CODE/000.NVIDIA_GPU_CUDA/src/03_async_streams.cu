// ============================================================================
// Demo 03：异步回传（cudaMemcpyAsync）、Stream 与 Event 同步纪律
//
// 对应笔记 007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md：
//   §3.3 方式三：cudaMemcpyAsync 异步回传（同流异步、跨流事件依赖、多流流水线重叠）
//   §3.5 同步纪律：cudaStreamSynchronize / cudaStreamQuery / cudaEventSynchronize / cudaEventQuery
//
// 核心概念速览：
//   - Stream（流）：GPU 侧的先进先出（FIFO）命令队列。
//       * 同一流内：提交的 H2D、Kernel、D2H 严格按顺序执行，天然保序；
//       * 不同流间：彼此独立，硬件可并发调度（例如拷贝引擎搬运数据同时 SM 做计算）。
//   - Pinned Memory（页锁定内存，`cudaMallocHost`）：
//       * `cudaMemcpyAsync` 必须配合页锁定主机内存才能真正异步不阻塞 CPU；
//       * 若传普通 `malloc` 内存，驱动通常被迫退化为同步拷贝。
//   - Event（事件，`cudaEvent_t`）：
//       * 插在某个流中的完成标记点，用于：
//         1) 跨流依赖：`cudaStreamWaitEvent(streamB, ev)`（GPU 侧等待，不阻塞 CPU）
//         2) 主机等待：`cudaEventSynchronize(ev)` / 非阻塞轮询 `cudaEventQuery(ev)`
//         3) GPU 计时：`cudaEventElapsedTime(&ms, startEv, stopEv)`
// ============================================================================

#include <cstdio>
#include <cuda_runtime.h>

#include "cuda_demo_utils.cuh"

// 标准轻量向量相加核函数
__global__ void vecAdd(const float *A, const float *B, float *C, int vectorLength)
{
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;
    if (workIndex < vectorLength) {
        C[workIndex] = A[workIndex] + B[workIndex];
    }
}

// 加重计算版 vecAdd：
// 普通一次加法耗时极短（纯访存受限），难以让 CPU 轮询多次观察到 cudaErrorNotReady，
// 也不易看出拷贝与计算重叠的收益；因此加入 repeat 轮 FMA（乘加）拉长计算阶段。
__global__ void vecAddHeavy(const float *A, const float *B, float *C, int vectorLength, int repeat)
{
    int workIndex = threadIdx.x + blockDim.x * blockIdx.x;
    if (workIndex < vectorLength) {
        const float sum = A[workIndex] + B[workIndex];
        float acc = sum;
        for (int r = 0; r < repeat; ++r) {
            // 数学巧思：在 IEEE-754 二进制浮点下，乘以 0.5 仅将指数减 1，不损失尾数精度，
            // 故 fmaf(sum, 0.5f, 0.5f * sum) 始终精确等于 sum，同时真实消耗 GPU 算术周期且不会被优化消除。
            acc = fmaf(acc, 0.5f, 0.5f * sum);
        }
        C[workIndex] = acc;
    }
}

// ----------------------------------------------------------------------------
// 场景 A（§3.3 同流异步 + §3.5 cudaStreamQuery / cudaStreamSynchronize）：
//   把 H2D -> Kernel -> D2H 全部异步提交到同一个自定义 stream 后立即返回 CPU；
//   GPU 干活的同时，CPU 执行不依赖 h_C 的独立工作，并用 cudaStreamQuery 非阻塞查询进度。
// ----------------------------------------------------------------------------
static bool runSameStreamAsyncDemo(int N)
{
    std::printf("\n--- [3.1] §3.3 同流异步回传 + CPU 重叠执行 + cudaStreamQuery ---\n");
    const size_t bytes = static_cast<size_t>(N) * sizeof(float);
    constexpr int threads = 256;
    const int blocks = (N + threads - 1) / threads;

    // 1. 主机输入输出均使用页锁定内存（cudaMallocHost），这是 cudaMemcpyAsync 真正异步的前提
    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;
    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i % 251);
        h_B[i] = static_cast<float>((i * 3) % 257);
    }

    // 2. 创建一条非默认流（Non-default Stream）
    cudaStream_t stream = nullptr;
    CUDA_CHECK(cudaStreamCreate(&stream));

    // 3. 将整条流水线（H2D -> Kernel -> D2H）异步入队到同一条 stream：
    //    下面四行几乎立刻返回 CPU，不会等待 GPU 真正完成！
    //    同流保证执行顺序一定是：devA/devB 拷完 -> vecAddHeavy 算完 -> h_C 拷回。
    CUDA_CHECK(cudaMemcpyAsync(devA, h_A, bytes, cudaMemcpyHostToDevice, stream));
    CUDA_CHECK(cudaMemcpyAsync(devB, h_B, bytes, cudaMemcpyHostToDevice, stream));
    // 执行配置四参数：<<<网格块数, 每块线程数, 动态共享内存字节数(0), 目标流>>>
    vecAddHeavy<<<blocks, threads, 0, stream>>>(devA, devB, devC, N, 64);
    CUDA_CHECK_LAST_ERROR();
    CUDA_CHECK(cudaMemcpyAsync(h_C, devC, bytes, cudaMemcpyDeviceToHost, stream));

    // 4. 【CPU 与 GPU 并行重叠】：
    //    在 D2H 尚未完成前，CPU 绝对不能读取 h_C（否则会读到未写完的脏数据），
    //    但可以做不依赖 h_C 的其他工作，并穿插调用 cudaStreamQuery 非阻塞查询流状态（笔记 §3.5）。
    int pollNotReadyCount = 0;
    double cpuIndependentWork = 0.0;
    while (true) {
        cudaError_t q = cudaStreamQuery(stream);
        if (q == cudaSuccess) {
            // cudaSuccess 表示该流中此前提交的全部操作（含 D2H 拷贝）均已完成
            break;
        }
        if (q != cudaErrorNotReady) {
            // 既不是 cudaSuccess 也不是 cudaErrorNotReady，说明发生了真正的 CUDA 错误
            CUDA_CHECK(q);
        }
        // 返回 cudaErrorNotReady 说明 GPU 仍在忙，CPU 趁机继续做自己的独立任务
        ++pollNotReadyCount;
        for (int k = 0; k < 2000; ++k) {
            cpuIndependentWork += 1.0 / (static_cast<double>(k + 1));
        }
    }

    // 5. 常规写法中（若无需轮询），直接调用 cudaStreamSynchronize(stream) 阻塞等待该流完成即可；
    //    它只等待指定的 stream，不会不必要地阻塞其他独立流上的任务。
    CUDA_CHECK(cudaStreamSynchronize(stream));

    // 6. 同步完成后，此时 h_C 中的所有数据已完全就绪，可安全读取并校验
    bool ok = verifyVecAdd(h_A, h_B, h_C, N);
    std::printf("cudaStreamQuery observed NotReady %d times (CPU independent work sum=%.2f)\n",
                pollNotReadyCount, cpuIndependentWork);
    std::printf("C[0]=%.1f, C[%d]=%.1f | Verify: %s\n",
                h_C[0], N - 1, h_C[N - 1], ok ? "PASS" : "FAIL");

    // 7. 销毁流并释放内存（务必在确认流已空闲后再释放其引用的缓冲区）
    CUDA_CHECK(cudaStreamDestroy(stream));
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
    return ok;
}

// ----------------------------------------------------------------------------
// 场景 B（§3.3 第二段 跨流回传 + §3.5 Event 同步纪律）：
//   将计算和拷贝拆分到两条专用流（computeStream 与 copyStream），用 Event 建立跨流因果链：
//     [copyStream]    H2D(A, B) -> cudaEventRecord(h2dDone)
//                                          | (cudaStreamWaitEvent，GPU 侧等待，不阻塞 CPU)
//                                          v
//     [computeStream]              vecAdd(...) -> cudaEventRecord(computeDone)
//                                                          | (cudaStreamWaitEvent)
//                                                          v
//     [copyStream]                                 D2H(C) -> cudaEventRecord(copyDone)
//                                                                    | (cudaEventSynchronize，阻塞 CPU)
//                                                                    v
//     [CPU]                                                     安全读取 h_C
// ----------------------------------------------------------------------------
static bool runCrossStreamEventDemo(int N)
{
    std::printf("\n--- [3.2] §3.3 跨流回传 (computeStream -> copyStream) + Event 同步 ---\n");
    const size_t bytes = static_cast<size_t>(N) * sizeof(float);
    constexpr int threads = 256;
    const int blocks = (N + threads - 1) / threads;

    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;
    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i % 100) + 0.25f;
        h_B[i] = static_cast<float>(i % 50) + 0.75f;
    }

    // 创建两条独立流和三个同步/计时事件
    cudaStream_t computeStream = nullptr, copyStream = nullptr;
    cudaEvent_t h2dDone = nullptr, computeDone = nullptr, copyDone = nullptr;
    CUDA_CHECK(cudaStreamCreate(&computeStream));
    CUDA_CHECK(cudaStreamCreate(&copyStream));
    CUDA_CHECK(cudaEventCreate(&h2dDone));
    CUDA_CHECK(cudaEventCreate(&computeDone));
    CUDA_CHECK(cudaEventCreate(&copyDone));

    // 第 1 步：在 copyStream 上提交 H2D 拷入，并在拷入完成后打下事件标记 h2dDone
    CUDA_CHECK(cudaMemcpyAsync(devA, h_A, bytes, cudaMemcpyHostToDevice, copyStream));
    CUDA_CHECK(cudaMemcpyAsync(devB, h_B, bytes, cudaMemcpyHostToDevice, copyStream));
    CUDA_CHECK(cudaEventRecord(h2dDone, copyStream));

    // 第 2 步：让 computeStream 在 GPU 侧等待 h2dDone（防止数据还没拷完就开算）
    //          注意：cudaStreamWaitEvent 是异步调用，不会阻塞 CPU 线程！
    CUDA_CHECK(cudaStreamWaitEvent(computeStream, h2dDone, 0));
    vecAdd<<<blocks, threads, 0, computeStream>>>(devA, devB, devC, N);
    CUDA_CHECK_LAST_ERROR();
    // 在计算流的 kernel 之后记录事件 computeDone
    CUDA_CHECK(cudaEventRecord(computeDone, computeStream));

    // 第 3 步：copyStream 先等待 computeDone（确保 devC 已写完），再提交 D2H 拷贝
    //          【笔记 §3.3 要点】：用于通知 CPU 何时可读结果的完成事件 copyDone，
    //          必须记录在“拷贝流”中，并且必须位于 D2H 拷贝“之后”！
    CUDA_CHECK(cudaStreamWaitEvent(copyStream, computeDone, 0));
    CUDA_CHECK(cudaMemcpyAsync(h_C, devC, bytes, cudaMemcpyDeviceToHost, copyStream));
    CUDA_CHECK(cudaEventRecord(copyDone, copyStream));

    // 非阻塞查询一次 copyDone（通常刚提交完时为 cudaErrorNotReady），随后阻塞等待其完成
    cudaError_t q = cudaEventQuery(copyDone);
    if (q != cudaSuccess && q != cudaErrorNotReady) {
        CUDA_CHECK(q);
    }
    // 阻塞 CPU 直到 GPU 执行到达 copyDone 标记点（此时 D2H 拷贝必已完成）
    CUDA_CHECK(cudaEventSynchronize(copyDone));

    // 利用已记录的事件精确测量 GPU 侧各阶段耗时（单位：毫秒）
    float computeMs = 0.0f, d2hMs = 0.0f;
    CUDA_CHECK(cudaEventElapsedTime(&computeMs, h2dDone, computeDone));
    CUDA_CHECK(cudaEventElapsedTime(&d2hMs, computeDone, copyDone));

    bool ok = verifyVecAdd(h_A, h_B, h_C, N);
    std::printf("Initial cudaEventQuery(copyDone): %s\n",
                (q == cudaErrorNotReady) ? "cudaErrorNotReady (GPU still running)" : "cudaSuccess");
    std::printf("Compute phase: %.3f ms | D2H phase: %.3f ms | Verify: %s\n",
                computeMs, d2hMs, ok ? "PASS" : "FAIL");

    // 清理事件、流与内存
    CUDA_CHECK(cudaEventDestroy(copyDone));
    CUDA_CHECK(cudaEventDestroy(computeDone));
    CUDA_CHECK(cudaEventDestroy(h2dDone));
    CUDA_CHECK(cudaStreamDestroy(copyStream));
    CUDA_CHECK(cudaStreamDestroy(computeStream));
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
    return ok;
}

// ----------------------------------------------------------------------------
// 场景 C（§3.3 性能实战：单默认流串行 vs 4 流分块流水线重叠）：
//   单流串行时：  [==== 整块 H2D ====][==== 整块 Compute ====][==== 整块 D2H ====]
//   4 流分块时：
//     Stream 0:   [H2D 0][Calc 0][D2H 0]
//     Stream 1:          [H2D 1][Calc 1][D2H 1]
//     Stream 2:                 [H2D 2][Calc 2][D2H 2]
//     Stream 3:                        [H2D 3][Calc 3][D2H 3]
//   由于 GPU 的 DMA 拷贝引擎和 SM 计算单元彼此独立，分块入队到多个非默认流后，
//   一块在计算的同时下一块可经 PCIe 预取，上一块可同时回传，从而缩短端到端总耗时。
// ----------------------------------------------------------------------------
static bool runMultiStreamPipelineDemo(int N, double holdSeconds)
{
    std::printf("\n--- [3.3] §3.3 进阶：单流串行 vs 4 流分块流水线重叠对比 ---\n");
    constexpr int numStreams = 4;
    const size_t bytes = static_cast<size_t>(N) * sizeof(float);
    constexpr int threads = 256;

    float *h_A = nullptr, *h_B = nullptr, *h_C = nullptr;
    float *devA = nullptr, *devB = nullptr, *devC = nullptr;
    CUDA_CHECK(cudaMallocHost(&h_A, bytes));
    CUDA_CHECK(cudaMallocHost(&h_B, bytes));
    CUDA_CHECK(cudaMallocHost(&h_C, bytes));
    CUDA_CHECK(cudaMalloc(&devA, bytes));
    CUDA_CHECK(cudaMalloc(&devB, bytes));
    CUDA_CHECK(cudaMalloc(&devC, bytes));

    for (int i = 0; i < N; ++i) {
        h_A[i] = static_cast<float>(i % 128);
        h_B[i] = static_cast<float>(i % 64);
    }

    // 先做一次预热，排除首次上下文/模块加载抖动，使后续对比耗时更准确
    vecAdd<<<(N + threads - 1) / threads, threads>>>(devA, devB, devC, N);
    CUDA_CHECK(cudaDeviceSynchronize());

    // 1. 基准对照：单默认流串行执行（H2D 全部完成 -> 计算全部完成 -> D2H 全部完成）
    GpuTimer seqTimer;
    seqTimer.start();
    CUDA_CHECK(cudaMemcpy(devA, h_A, bytes, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(devB, h_B, bytes, cudaMemcpyHostToDevice));
    vecAddHeavy<<<(N + threads - 1) / threads, threads>>>(devA, devB, devC, N, 64);
    CUDA_CHECK_LAST_ERROR();
    CUDA_CHECK(cudaMemcpy(h_C, devC, bytes, cudaMemcpyDeviceToHost));
    float seqMs = seqTimer.stopMs();
    bool okSeq = verifyVecAdd(h_A, h_B, h_C, N);

    // 2. 多流流水线：创建 4 个独立流，把长度 N 的数组均分为 4 段（chunk）
    cudaStream_t streams[numStreams];
    for (int s = 0; s < numStreams; ++s) {
        CUDA_CHECK(cudaStreamCreate(&streams[s]));
    }

    const int chunkSize = (N + numStreams - 1) / numStreams;
    auto runOnePipeline = [&]() {
        // 将每个分块的 [H2D -> Kernel -> D2H] 分别异步提交到对应的 streams[s]
        for (int s = 0; s < numStreams; ++s) {
            int offset = s * chunkSize;
            int len = (offset + chunkSize <= N) ? chunkSize : (N - offset); // 处理末块不足 chunkSize 的情况
            if (len <= 0) continue;
            size_t chunkBytes = static_cast<size_t>(len) * sizeof(float);
            int blocks = (len + threads - 1) / threads;

            CUDA_CHECK(cudaMemcpyAsync(devA + offset, h_A + offset, chunkBytes,
                                       cudaMemcpyHostToDevice, streams[s]));
            CUDA_CHECK(cudaMemcpyAsync(devB + offset, h_B + offset, chunkBytes,
                                       cudaMemcpyHostToDevice, streams[s]));
            vecAddHeavy<<<blocks, threads, 0, streams[s]>>>(devA + offset, devB + offset,
                                                            devC + offset, len, 64);
            CUDA_CHECK_LAST_ERROR();
            CUDA_CHECK(cudaMemcpyAsync(h_C + offset, devC + offset, chunkBytes,
                                       cudaMemcpyDeviceToHost, streams[s]));
        }
        // 等待 4 条流各自完成所有分块的回传
        for (int s = 0; s < numStreams; ++s) {
            CUDA_CHECK(cudaStreamSynchronize(streams[s]));
        }
    };

    // 使用默认流上的起止事件统计 4 流整体端到端耗时
    cudaEvent_t pipeStart = nullptr, pipeStop = nullptr;
    CUDA_CHECK(cudaEventCreate(&pipeStart));
    CUDA_CHECK(cudaEventCreate(&pipeStop));
    CUDA_CHECK(cudaEventRecord(pipeStart, nullptr));
    runOnePipeline();
    CUDA_CHECK(cudaEventRecord(pipeStop, nullptr));
    CUDA_CHECK(cudaEventSynchronize(pipeStop));

    float pipeMs = 0.0f;
    CUDA_CHECK(cudaEventElapsedTime(&pipeMs, pipeStart, pipeStop));
    bool okPipe = verifyVecAdd(h_A, h_B, h_C, N);

    std::printf("Single default stream : %.3f ms (verify: %s)\n", seqMs, okSeq ? "PASS" : "FAIL");
    std::printf("4-stream pipeline     : %.3f ms (verify: %s, speedup: %.2fx)\n",
                pipeMs, okPipe ? "PASS" : "FAIL", seqMs / pipeMs);

    // 3. nvidia-smi 持续观察阶段：循环执行 4 流异步流水线
    runGpuForDuration("Demo 03 4 流 cudaMemcpyAsync + vecAddHeavy 流水线", holdSeconds, [&]() {
        runOnePipeline();
    });

    if (holdSeconds > 0.0) {
        okPipe = okPipe && verifyVecAdd(h_A, h_B, h_C, N);
        std::printf("Sustained 4-stream pipeline final verify: %s\n", okPipe ? "PASS" : "FAIL");
    }

    // 释放所有 CUDA 资源
    CUDA_CHECK(cudaEventDestroy(pipeStop));
    CUDA_CHECK(cudaEventDestroy(pipeStart));
    for (int s = 0; s < numStreams; ++s) {
        CUDA_CHECK(cudaStreamDestroy(streams[s]));
    }
    CUDA_CHECK(cudaFree(devC));
    CUDA_CHECK(cudaFree(devB));
    CUDA_CHECK(cudaFree(devA));
    CUDA_CHECK(cudaFreeHost(h_C));
    CUDA_CHECK(cudaFreeHost(h_B));
    CUDA_CHECK(cudaFreeHost(h_A));
    return okSeq && okPipe;
}

int main(int argc, char **argv)
{
    const double holdSeconds = parseHoldSeconds(argc, argv, 10.0);
    printDeviceBanner("Demo 03: §3.3 cudaMemcpyAsync 异步回传 & §3.5 同步纪律");
    constexpr int N = 1 << 21; // 2,097,152 个 float（单数组 8 MiB）
    bool ok1 = runSameStreamAsyncDemo(N);
    bool ok2 = runCrossStreamEventDemo(N);
    bool ok3 = runMultiStreamPipelineDemo(N, holdSeconds);
    return (ok1 && ok2 && ok3) ? 0 : 1;
}
