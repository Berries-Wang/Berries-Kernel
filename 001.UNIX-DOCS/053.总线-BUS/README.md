# 总线（BUS）与设备数据交互全景

> 由 [037.内核基础](../037.内核基础/README.md) 拆解而来，结合 **Linux 7.1.3** 内核源码（[000.SOURCE_CODE/003.LINUX-7.1.3](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/)）与 **arm64（Arm AGI CPU: Neoverse V3 + CMN S3 + SMMUv3 + GICv3 ITS）** 硬件基座，系统梳理总线的物理互连、内核设备模型、CPU <-> GPU 经 PCIe 及异构一致性总线的交互机制，以及设备间 P2P 与高速网卡 / NVMe / DMA-BUF 全场景。

---

## 1. 一图看懂总线驱动与全设备交互骨架

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ User Space: CUDA/ROCm | PyTorch | Socket/RDMA Verbs | io_uring | Media/DRM   │
├──────────────────────────────────────────────────────────────────────────────┤
│ Linux 7.1.3 Subsystems & Device Model (struct bus_type: pci / cxl / platform)│
│  * Control  : Shared Ring / SQ / IB  +  Posted BAR MMIO Doorbell (writel/64) │
│  * Data     : Bus Master DMA (SMMUv3/IOMMU) | HMM / SVA | P2PDMA | DMA-BUF   │
│  * Notify   : Memory Writeback (Fence/CQE/Phase)  +  MSI-X (GICv3 ITS) / Poll│
├──────────────────────────────────────────────────────────────────────────────┤
│ Host Interconnect (arm64 Arm AGI CPU | x86_64 EPYC 9996 | A725/A520 SoC):    │
│  CMN S3 (AMBA 5 CHI, Cache Stash) + UCIe/CHI C2C + PCIe Gen6 RC + CXL 3.0    │
└───────┬──────────────────────────┬──────────────────────────┬────────────────┘
        │ PCIe Gen4/5/6            │ Coherent Interconnect    │ On-Die AMBA
        v                          v                          v
┌───────────────────────┐ ┌────────────────────────┐ ┌─────────────────────────┐
│ PCIe Switch & P2P     │ │ NVLink-C2C / xGMI /CXL │ │ Hetero SoC UMA          │
│  GPU <-> RDMA NIC     │ │  2-way Cache Coherent  │ │  iGPU / ISP / NPU / DPU │
│  GPU <-> Devmem TCP   │ │  NUMA RAM / DEVICE_COH │ │  Shared LPDDR + DMA-BUF │
│  GPU <-> NVMe (P2P)   │ │  Full Atomics + ATS    │ │  Zero CPU Copy          │
└───────────────────────┘ └────────────────────────┘ └─────────────────────────┘
```

> 图例速读:
> - **上层统一抽象**：Linux 通过 `struct bus_type`（`pci_bus_type` / `cxl_bus_type` / `platform_bus_type`）统一发现设备并匹配驱动；
> - **PCIe 四件套共性**：无论是 GPU、高速网卡（TCP/RDMA）还是 NVMe SSD，底层都收敛为“共享内存队列 + Posted BAR Doorbell + Bus Master DMA + 写回状态与 MSI-X/轮询”；
> - **突破 PCIe 墙的两条路**：设备间走 **PCIe Switch P2P / NVLink / GPUDirect RDMA / Devmem TCP / DMA-BUF** 绕过主机 DDR；CPU-设备间走 **NVLink-C2C / xGMI / CXL / 片上 AMBA CHI UMA** 打通硬件双向缓存一致性。

---

## 2. 本目录学习路线

| 序号 | 文档 | 核心主题 | 回答的问题 |
|-|-|-|-|
| **000** | [000.总线BUS-学习资料索引.md](./000.总线BUS-学习资料索引.md) | 教材、Arm TRM（CMN/DSU/CCI/AMBA）与源码资料总索引 | 查原始手册与延伸资料去哪找？ |
| **001** | [001.分布式软总线.md](./001.分布式软总线.md) | 鸿蒙分布式软总线与微内核 IPC 总线抽象 | 无线/跨设备“软总线”和硬件总线有什么区别？ |
| **002** | [002.MOS5-1.3.5-总线.md](./002.MOS5-1.3.5-总线.md) | 《现代操作系统》§1.3.5 精读 + arm64 mesh 对照 | 单总线为何演化出多总线、PCIe 串行化与 USB 轮询？ |
| **003** | [003.Linux总线驱动模型与PCIe体系结构.md](./003.Linux总线驱动模型与PCIe体系结构.md) | **`bus_type` + PCIe TLP/ECAM/BAR/MSI-X + arm64 硬件通路** | Linux 7.1.3 如何枚举 PCIe？MMIO/DMA/MSI-X 在 Arm AGI CPU 上怎么走？ |
| **004** | [004.CPU与GPU数据交互-PCIe与异构互连全景.md](./004.CPU与GPU数据交互-PCIe与异构互连全景.md) | **CPU <-> GPU：PCIe 五种模式 + NVLink-C2C/xGMI/CXL/UMA** | 内核怎么用 PCIe 驱动 GPU 搬数据？CXL/NVLink/片上 UMA 又如何演进？ |
| **005** | [005.设备间直连交互P2P与典型外设总线场景-网卡-NVMe-DMA-BUF.md](./005.设备间直连交互P2P与典型外设总线场景-网卡-NVMe-DMA-BUF.md) | **设备间 P2P + 高速网卡(Stash/RDMA) + NVMe + DMA-BUF** | NIC/NVMe 如何直接喂给 GPU？网卡、NVMe 和 GPU 的总线骨架有何共通？ |

---

## 3. 总线分类速查（三层语义辨析）

| 总线层面 | 类型 | 说明 | 备注 |
|-|-|-|-|
| **Layer 1 硬件互连** | 硬总线（Hard Bus / Interconnect） | 主板与片上物理互联：AMBA CHI/CMN、UCIe、PCIe、CXL、NVLink、USB、I2C/SPI | I2C 等低速嵌入式总线另见 [Firmware-Engineer](https://github.com/Berries-Wang/Firmware-Engineer) |
| **Layer 2 内核模型** | Linux `struct bus_type` | `pci`、`cxl`、`platform`、`usb`、`i2c`、`spi` 等内核设备-驱动匹配框架 | 源码拆解见 [003](./003.Linux总线驱动模型与PCIe体系结构.md) |
| **Layer 3 软件通信** | 分布式软总线（Soft Bus） | 跨多台终端通过 Wi-Fi/蓝牙/P2P 在软件层模拟的通信总线（如 HarmonyOS） | 详见 [001.分布式软总线.md](./001.分布式软总线.md) |

---

## 4. 关联笔记

- **MMIO 与 DMA 基础**：[052.INPUT_OUTPUT/023.MMIO(内存映射IO)](../052.INPUT_OUTPUT/023.MMIO%28内存映射IO%29/README.md) ｜ [052.INPUT_OUTPUT/006.DMA](../052.INPUT_OUTPUT/006.DMA/README.md) ｜ [052.INPUT_OUTPUT/001.设备驱动程序如何装入操作系统.md](../052.INPUT_OUTPUT/001.设备驱动程序如何装入操作系统.md)
- **GPU 异构内存与 IOMMU**：[000.内存管理/017.Heterogeneous-Memory-Management](../000.内存管理/017.Heterogeneous-Memory-Management/README.md) ｜ [000.内存管理/019.IOMMU](../000.内存管理/019.IOMMU/README.md)
- **Arm 基座与多路一致性**：[000.OS学习基座-ARM/002.协议指令集与系统IP分类总览.md](../000.OS学习基座-ARM/002.协议指令集与系统IP分类总览.md) ｜ [000.OS学习基座-ARM/005.Arm-AGI-CPU架构核验.md](../000.OS学习基座-ARM/005.Arm-AGI-CPU架构核验.md) ｜ [025.MULTIPLE_PROCESSOR_SYSTEM/000.NUMA](../025.MULTIPLE_PROCESSOR_SYSTEM/000.NUMA/README.md)
- **网络收包逐行案例**：[051.AI-ASSISANT/001.CPU与DMA双向交互(网络收包事件全流程).md](../051.AI-ASSISANT/001.CPU与DMA双向交互%28网络收包事件全流程%29.md)
