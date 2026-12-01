#pragma once

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cuda_runtime.h>
#include <unistd.h>

// 对应笔记 §3：检查 CUDA Runtime API 返回值（p.52–54）
#define CUDA_CHECK(call)                                                       \
    do {                                                                       \
        cudaError_t err__ = (call);                                            \
        if (err__ != cudaSuccess) {                                            \
            std::fprintf(stderr, "[CUDA ERROR] %s:%d: %s -> %s (%d)\n",        \
                         __FILE__, __LINE__, #call, cudaGetErrorString(err__), \
                         static_cast<int>(err__));                             \
            std::exit(EXIT_FAILURE);                                           \
        }                                                                      \
    } while (0)

// 对应笔记 §3：kernel 启动后立即用 cudaGetLastError() 检查启动参数/配置错误
#define CUDA_CHECK_LAST_ERROR()                                                \
    do {                                                                       \
        cudaError_t err__ = cudaGetLastError();                                \
        if (err__ != cudaSuccess) {                                            \
            std::fprintf(stderr,                                               \
                         "[CUDA LAUNCH ERROR] %s:%d: %s (%d)\n",               \
                         __FILE__, __LINE__, cudaGetErrorString(err__),        \
                         static_cast<int>(err__));                             \
            std::exit(EXIT_FAILURE);                                           \
        }                                                                      \
    } while (0)

inline void printDeviceBanner(const char *demoTitle)
{
    int dev = 0;
    CUDA_CHECK(cudaGetDevice(&dev));
    cudaDeviceProp prop{};
    CUDA_CHECK(cudaGetDeviceProperties(&prop, dev));

    std::printf("================================================================\n");
    std::printf("%s\n", demoTitle);
    std::printf("PID: %ld | GPU[%d]: %s | CC %d.%d | SMs: %d | MaxThreads/Block: %d\n",
                static_cast<long>(getpid()), dev, prop.name, prop.major, prop.minor,
                prop.multiProcessorCount, prop.maxThreadsPerBlock);
    std::printf("UVA: %s | ConcurrentManagedAccess: %s | CanMapHostMemory: %s\n",
                prop.unifiedAddressing ? "Yes" : "No",
                prop.concurrentManagedAccess ? "Yes" : "No",
                prop.canMapHostMemory ? "Yes" : "No");
    std::printf("================================================================\n");
    std::fflush(stdout);
}

// 解析 GPU 持续运行时间（默认 10.0 秒），优先级：命令行 --seconds/-s > 环境变量 DEMO_SECONDS > 默认值
inline double parseHoldSeconds(int argc, char **argv, double defaultSeconds = 10.0)
{
    double seconds = defaultSeconds;

    if (const char *env = std::getenv("DEMO_SECONDS")) {
        char *end = nullptr;
        double v = std::strtod(env, &end);
        if (end != env && v >= 0.0) {
            seconds = v;
        }
    }

    for (int i = 1; i < argc; ++i) {
        if ((std::strcmp(argv[i], "--seconds") == 0 || std::strcmp(argv[i], "-s") == 0) &&
            i + 1 < argc) {
            char *end = nullptr;
            double v = std::strtod(argv[++i], &end);
            if (end != argv[i] && v >= 0.0) {
                seconds = v;
            }
        }
    }
    return seconds;
}

// 让 GPU 按本 demo 的真实负载持续执行指定秒数，便于在另一个终端用 nvidia-smi 观察
// 注意：按短批次循环提交并同步，既保持高 GPU-Util，又避免桌面显示卡被单次长 kernel 触发超时
template <typename BatchFn>
inline void runGpuForDuration(const char *stageLabel, double seconds, BatchFn &&runOneBatch)
{
    if (seconds <= 0.0) {
        return;
    }

    std::printf("\n--- [nvidia-smi 观察阶段] %s ---\n", stageLabel);
    std::printf("PID=%ld | GPU 将持续执行 %.1f 秒，可在另一终端运行: watch -n 0.5 nvidia-smi\n",
                static_cast<long>(getpid()), seconds);
    std::fflush(stdout);

    using Clock = std::chrono::steady_clock;
    const auto tStart = Clock::now();
    auto tLastReport = tStart;
    unsigned long long batches = 0;

    while (true) {
        runOneBatch();
        ++batches;

        const auto now = Clock::now();
        const double elapsed = std::chrono::duration<double>(now - tStart).count();
        const double sinceReport = std::chrono::duration<double>(now - tLastReport).count();

        if (sinceReport >= 1.0 && elapsed < seconds) {
            std::printf("  运行中: %4.1f / %.1f s (已完成批次: %llu)\n",
                        elapsed, seconds, batches);
            std::fflush(stdout);
            tLastReport = now;
        }
        if (elapsed >= seconds) {
            std::printf("  观察阶段完成: 耗时 %.2f s (共完成批次: %llu)\n", elapsed, batches);
            std::fflush(stdout);
            break;
        }
    }
}

// 简单验证 C[i] == A[i] + B[i]
inline bool verifyVecAdd(const float *A, const float *B, const float *C,
                         int n, float eps = 1e-5f)
{
    for (int i = 0; i < n; ++i) {
        float expected = A[i] + B[i];
        float diff = std::fabs(C[i] - expected);
        if (diff > eps) {
            std::fprintf(stderr,
                         "[VERIFY FAIL] index=%d: got=%f, expected=%f (diff=%g)\n",
                         i, C[i], expected, diff);
            return false;
        }
    }
    return true;
}

// 基于 CUDA Event 的 GPU 计时辅助类（对应 §3.5 Event 机制）
class GpuTimer {
public:
    GpuTimer()
    {
        CUDA_CHECK(cudaEventCreate(&start_));
        CUDA_CHECK(cudaEventCreate(&stop_));
    }

    ~GpuTimer()
    {
        cudaEventDestroy(start_);
        cudaEventDestroy(stop_);
    }

    void start(cudaStream_t stream = nullptr)
    {
        CUDA_CHECK(cudaEventRecord(start_, stream));
    }

    float stopMs(cudaStream_t stream = nullptr)
    {
        CUDA_CHECK(cudaEventRecord(stop_, stream));
        CUDA_CHECK(cudaEventSynchronize(stop_));
        float ms = 0.0f;
        CUDA_CHECK(cudaEventElapsedTime(&ms, start_, stop_));
        return ms;
    }

private:
    cudaEvent_t start_{nullptr};
    cudaEvent_t stop_{nullptr};
};
