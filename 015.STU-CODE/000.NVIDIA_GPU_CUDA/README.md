# CUDA 计算与结果回传 Demo 项目

配套笔记：[005.CUDA计算与结果回传.md](../../007.BOOKs/098.NVIDIA/005.CUDA计算与结果回传.md)

以向量相加（`vecAdd`）和并行归约（`sum(C)`）为主线，将笔记中 **§1 ~ §6** 的核心机制、回传方式、同步纪律、归约演进与常见坑点拆成 6 个独立可运行的 CUDA C++ 示例。

---

## 目录结构与章节对照

| 文件 | 对应笔记章节 | 演示内容 |
|---|---|---|
| `common/cuda_demo_utils.cuh` | §3 / §3.5 | `CUDA_CHECK`、`CUDA_CHECK_LAST_ERROR`（`cudaGetLastError()`）、设备能力打印、事件计时器与校验工具 |
| `src/01_explicit_memcpy.cu` | §1 / §2 / §3.1 / §6.2 | 4 元素全景数据流追踪；1024 元素 `<<<4, 256>>>` 索引映射（SIMT 对照）；非整除长度与 `cuda::ceil_div`；显式 `cudaMemcpy` 及 UVA `cudaMemcpyDefault` |
| `src/02_unified_memory.cu` | §3.2 / §3.5 | Unified Memory（`cudaMallocManaged`）免显式拷贝，演示 `cudaDeviceSynchronize()` 同步后再由 CPU 直接读取 |
| `src/03_async_streams.cu` | §3.3 / §3.5 | 同流 `cudaMemcpyAsync` + 页锁定内存 + CPU 重叠计算 + `cudaStreamQuery`；跨流（计算流/拷贝流）`cudaEventRecord` / `cudaStreamWaitEvent` / `cudaEventQuery` / `cudaEventSynchronize`；单流 vs 4 流分块流水线性能对比 |
| `src/04_mapped_zero_copy.cu` | §3.4 / §5 | 零拷贝 mapped pinned memory（`cudaHostAllocMapped` + `cudaHostGetDevicePointer`），无 `cudaMemcpy`，GPU 直写主机内存 |
| `src/05_parallel_reduction.cu` | §4.1 ~ §4.5 | 三级并行归约对比：① `cuda::atomic_ref` 逐元素原子加、② 共享内存 `blockReduce` + 每块一次 `atomicAdd`、③ `cub::DeviceReduce::Sum`；§4.4 完整链路（回传 3.81 MiB 缩减为 4 bytes）；§4.5 三个坑实测复现（不清零污染、浮点加法顺序差异、非原子加数据竞争丢更新） |
| `src/06_tile_vec_add.cu` | §6.2 / §6.4 | CUDA Tile C++（`__tile_global__`、`cuda::tiles::partition_view`、`<<<128, 1>>>`）完整示例，展示其外围 Host 流程与 SIMT 完全一致（**需要 CUDA Toolkit >= 13.3**） |

---

## 编译与运行（CMake）

`CMakeLists.txt` 会自动定位 `nvcc`（优先 `PATH`，否则回退到 `/usr/local/cuda/bin/nvcc`），并在 CMake 3.22 环境下通过 `nvidia-smi` 自动探测本机 GPU 算力（如 RTX 4060 Ti → `CMAKE_CUDA_ARCHITECTURES=89`；CMake >= 3.24 使用 `native`）。

每个 demo 完成功能校验后，默认都会继续在 GPU 上按本 demo 对应的内存与执行模式持续运行 **10 秒**（按短批次循环提交，既保持高 `GPU-Util` 又避免桌面显示卡超时），方便你在另一个终端实时观察 `nvidia-smi`。

```bash
# 终端 1：实时监控 GPU 利用率、显存和进程
watch -n 0.5 nvidia-smi
# 或查看每秒采样的精简监控曲线：
nvidia-smi dmon -s um

# 终端 2：配置并并行编译全部 01~05 SIMT demo
cmake -S . -B build
cmake --build build -j

# 运行单个 demo（默认在 GPU 上持续执行 10 秒）
cmake --build build --target run-01_explicit_memcpy
cmake --build build --target run-02_unified_memory
cmake --build build --target run-03_async_streams
cmake --build build --target run-04_mapped_zero_copy
cmake --build build --target run-05_parallel_reduction

# 也可以直接运行二进制或通过环境变量自定义持续秒数
./build/01_explicit_memcpy --seconds 10
./build/05_parallel_reduction -s 15
DEMO_SECONDS=5 cmake --build build --target run-03_async_streams

# 依次运行全部 01~05（默认每个跑 10 秒，共约 50 秒）
cmake --build build --target run

# 快速回归校验（跳过 10 秒持续观察阶段，也可直接用 ctest）
cmake --build build --target run-fast
ctest --test-dir build --output-on-failure

# 若本机无 GPU 或需跨架构编译，可手动指定架构（支持 Ninja 生成器）
cmake -S . -B build -G Ninja -DCMAKE_CUDA_ARCHITECTURES=89

# 在 CUDA Toolkit >= 13.3 环境下编译运行 §6.2 Tile 内核示例
cmake --build build --target 06_tile_vec_add
cmake --build build --target run-tile

# 清理编译目录
rm -rf build
```

---

## 本机实测环境与结果参考

实测环境：**NVIDIA GeForce RTX 4060 Ti（sm_89） + CUDA Toolkit 13.0（V13.0.88）**：

- `01_explicit_memcpy` ~ `05_parallel_reduction` 全部编译通过并 `PASS`：
  - **异步多流流水线（Demo 03）**：单默认流 `4.332 ms` → 4 流分块流水线 `2.943 ms`（约 `1.47x` 加速）
  - **三级并行归约（Demo 05，N = 1,000,003）**：
    - 方法一 逐元素 `cuda::atomic_ref`（1,000,003 次全局原子加）：`1.331 ms`
    - 方法二 块内共享内存 `blockReduce`（3,907 次全局原子加）：`0.036 ms`
    - 方法三 `cub::DeviceReduce::Sum`：`0.018 ms`（相对 `double` 参考值误差 `1.523e-08`）
  - **三个坑复现（Demo 05）**：
    - 坑 1（不清零）：残留值直接叠加进 `blockReduce` 结果；`cub::DeviceReduce::Sum` 直接覆写输出不受影响
    - 坑 2（浮点顺序）：CPU `float` 顺序累加与 GPU 树形/CUB 归约相对 `double` 误差量级不同，需按容限比较
    - 坑 3（无原子加）：`result[0] += C[tid]` 丢失约 `99.9976%` 的累加值
- `06_tile_vec_add` 对应笔记 §6.1/§6.2，CUDA Tile C++（`cuda::tiles` / `__tile_global__`）需 **CUDA Toolkit >= 13.3**；在 CUDA 13.0 下默认跳过，手动执行 `cmake --build build --target 06_tile_vec_add` 会触发源码内的版本检查并给出明确提示。
