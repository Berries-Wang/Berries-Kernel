# Heterogeneous Memory Management (HMM)

> 异构内存管理：让 GPU / 加速器**透明地共享进程虚拟地址空间（Shared Address Space / SVM）**，并让**独立显存成为内核可托管、可迁移的内存**。
> 源码基线：**Linux 7.1.3**（本仓库 [000.SOURCE_CODE/003.LINUX-7.1.3](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/)）
> 官方文档：[Documentation/mm/hmm.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/mm/hmm.rst) ｜ NVIDIA 官方参考：[007.BOOKs/098.NVIDIA](../../../007.BOOKs/098.NVIDIA/README.md)

---

## 1. 一句话看懂 HMM 解决的三件事

```
┌────────────────────────────────────────────────────────────────────────────┐
│ [1] Address Space Mirroring (SVM / Shared Address Space)                   │
│     Mirror CPU page tables to device page tables (GMMU) so any valid CPU   │
│     pointer (malloc/stack/mmap) works identically on the GPU.              │
│     -> Core API: mmu_interval_notifier + hmm_range_fault() + hmm_dma_map_* │
├────────────────────────────────────────────────────────────────────────────┤
│ [2] Device Memory Management & Bidirectional Migration (ZONE_DEVICE)       │
│     Back VRAM with struct page/folio; migrate hot data to VRAM on demand   │
│     and auto-migrate back to DDR on CPU fault (supports 2MB THP in 7.1.3). │
│     -> Core API: memremap_pages() + migrate_vma_*()                        │
├────────────────────────────────────────────────────────────────────────────┤
│ [3] Exclusive Access Memory                                                │
│     Temporarily revoke CPU user PTEs on system DDR to grant devices an     │
│     exclusive window for atomic operations across non-coherent buses.      │
│     -> Core API: make_device_exclusive() + MMU_NOTIFY_EXCLUSIVE            │
└────────────────────────────────────────────────────────────────────────────┘
```

> 图例速读:
> 1. **地址空间镜像（SVM）**：把 CPU 页表同步镜像到设备页表（GMMU），让任意有效 CPU 指针在 GPU 上等价可用；
> 2. **设备内存托管与双向迁移**：给显存（VRAM）分配 `struct page`/`folio`，热数据按需迁入显存，CPU 访问自动缺页迁回（Linux 7.1.3 支持 2MB Compound 大页迁移）；
> 3. **独占访问内存**：在系统 DDR 上临时排斥 CPU 用户态映射，为设备提供跨总线原子操作独占窗口。

---

## 2. 学习路线（精简合并版，全部对齐 Linux 7.1.3）

| 序号 | 文件 | 核心内容 | 回答的问题 |
|-|-|-|-|
| **000** | [000.HMM异构计算总览.md](./000.HMM异构计算总览.md) | **总纲入口**：一个页面的一生 + **Shared Address Space 五大实现方式** + **NVIDIA 官方实例（CUDA 13.5 / Grace Hopper ATS / GB10）** + 内核主线/服务器/本机个人 PC 落地 + `hmm.rst` 7.1.3 全景 | 共享地址空间怎么实现？NVIDIA、服务器和本机 PC 各自用了什么？HMM 全貌是什么？ |
| **001** | [001.硬件背景-GPU内存体系结构.md](./001.硬件背景-GPU内存体系结构.md) | 显卡硬件底座：VRAM / BAR / PCIe / NVLink / ATS / GMMU / C2C | 硬件限制为什么逼出 HMM 这样的设计？ |
| **002** | [002.页表镜像与独占访问源码分析.md](./002.页表镜像与独占访问源码分析.md) | `hmm.h` + `hmm-dma.h` + `mm/hmm.c` + `mmu_notifier.c` + `mm/rmap.c`（`make_device_exclusive`） | GPU 缺页镜像、seqlock 并发同步、DMA 映射和设备原子独占在 7.1.3 怎么实现？ |
| **003** | [003.设备内存托管与双向迁移源码分析.md](./003.设备内存托管与双向迁移源码分析.md) | `memremap.h/c`（`ZONE_DEVICE` Folio 化）+ `migrate.h` + `migrate_device.c`（7 步协议 + 2M Compound 大页迁移）+ `do_swap_page`/`do_huge_pmd_device_private` + memcg/RSS | 显存如何拥有 struct folio？数据如何在 DDR↔VRAM 间（含 2M 大页）无竞态搬家？ |
| **004** | [004.真实驱动实践-Nouveau-AMDKFD-Xe-NVIDIA.md](./004.真实驱动实践-Nouveau-AMDKFD-Xe-NVIDIA.md) | `nouveau`、`amdkfd`、**Linux 7.1.3 新增 `DRM GPU SVM` + Intel `Xe`**、`nvidia-uvm` 四家对照 | 真实显卡驱动如何消费 HMM？内核主线的新演进方向是什么？ |

---

## 3. 全景图：HMM 在 Linux 7.1.3 内核中的位置

```
┌────────────────────────────────────────────────────────────────────────────┐
│ User Space:  CUDA (Unified/HMM/ATS) | ROCm (HIP) | oneAPI | C++ std::par   │
└─────────┬───────────────────┬─────────────────────┬──────────────────┬─────┘
          v                   v                     v                  v
┌──────────────────┐ ┌────────────────┐ ┌──────────────────────┐ ┌───────────┐
│  nvidia-uvm.ko   │ │ amdkfd (ROCm)  │ │ Intel xe (drm_gpusvm)│ │  nouveau  │
└─────────┬────────┘ └────────┬───────┘ └───────────┬──────────┘ └─────┬─────┘
          └───────────────────┴────────┬────────────┴──────────────────┘
                                       v
┌────────────────────── Core mm Layer (Linux 7.1.3) ─────────────────────────┐
│ mm/hmm.c + hmm-dma.h   PT Mirror & DMA : hmm_range_fault() / hmm_dma_map_* │
│ mm/mmu_notifier.c      Range Sync      : mmu_interval_notifier (seqlock)   │
│ mm/memremap.c          ZONE_DEVICE     : memremap_pages() / Folio ops      │
│ mm/migrate_device.c    Migration       : migrate_vma_*() (incl. 2M THP)    │
│ mm/rmap.c + memory.c   Exclusive/Fault : make_device_exclusive() /         │
│   + huge_memory.c                        do_huge_pmd_device_private()      │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       v
┌────────────────────────────────────────────────────────────────────────────┐
│ Kernel Infra: CPU Page Table (PUD/PMD/PTE) | softleaf_t | rmap | memcg/RSS │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       v
┌────────────────────────────────────────────────────────────────────────────┐
│ Hardware: CPU MMU + DDR <-- PCIe / NVLink-C2C / xGMI / CXL --> GMMU + VRAM │
└────────────────────────────────────────────────────────────────────────────┘
```

> 图例速读: 用户态并行计算框架（CUDA/ROCm/oneAPI/C++ `std::par`）经四大 GPU 驱动（`nvidia-uvm`、`amdkfd`、`Intel xe + drm_gpusvm`、`nouveau`）统一汇聚到 Linux 7.1.3 核心 `mm` 的五大 HMM 模块，底层依托 CPU 页表、`softleaf_t`、rmap 与 memcg/RSS，最终驱动 CPU MMU+DDR 与 GPU GMMU+VRAM（及可选 IOMMU/ATS）协同工作。

---

## 参考资料
- 内核文档：[Documentation/mm/hmm.rst (Linux 7.1.3)](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/mm/hmm.rst)
- NVIDIA 官方白皮书与指南：[007.BOOKs/098.NVIDIA/README.md](../../../007.BOOKs/098.NVIDIA/README.md)
- 相关目录：[019.IOMMU](../019.IOMMU/README.md) / [011.MMU](../011.MMU%28Memory%20Management%20Unit%29) / [022.页面回收](../022.页面回收%28page%20reclaim%29) / [005.内存分配](../005.内存分配)
