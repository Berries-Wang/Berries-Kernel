# IOMMU / SMMU
在计算机体系结构中IOMMU（Input Output Memory Management Unit）是将设备直接内存访问（DMA）的IO总线和物理内存连接的内存管理单元，和传统的MMU一样，`IOMMU将设备可见的虚拟地址（IOVA）映射到物理地址`<sup>场景:DMA</sup>。**不同的平台有不同的IOMMU**，如**Intel的IOMMU**，PCIE图形卡使用的图形重映射表（GART），**ARM平台的IOMMU是SMMU**（System Memory Management），它们主要功能都是完成设备可见的IOVA（IO虚拟地址）到物理地址的映射

|名称|说明|参考资料|示意图|
|-|-|-|-|
|IOMMU(Input-Output Memory Management Unit)|x86 架构（Intel 和 AMD）的称呼|- [AMD I/O Virtualization Technology (IOMMU) Specification](../../../007.BOOKs/AMD-48882_IOMMU.pdf)#'Figure 1: Example Platform Architecture'|- ![20260127193716.jpg](./../999.IMGS/20260127193716.jpg)|
|-|-|-|-|
|SMMU(System Memory Management Unit)|ARM 架构|- [ARM:Learn the Architecture - SMMU Software Guide](../../../007.BOOKs/learn_the_architecture_-_smmu_software_guide_109242_0100_01_en.pdf)|- ![20260127191312.jpg](../999.IMGS/20260127191312.jpg)|
|-|-|-|-|
|- ATS(Address Translation Services)|-Address Translation Services (ATS) extends the PCIe protocol to support an SMMU that translates DMA addresses in advance. The translated addresses are subsequently cached in the local TLB of a PCIe device. The local TLB is named as Address Translation Cache (ATC). Locating translated addresses in the device aims to reduce latency and provides a scalable, distributed caching system that improves I/O performance. See the PCI Express Base Specification for more information about the mechanism of ATS.(地址转换服务（ATS，Address Translation Services）对 PCIe 协议进行了扩展，以支持 SMMU 预先转换 DMA 地址。转换后的地址随后缓存在 PCIe 设备的本地 TLB 中。该本地 TLB 称为地址转换缓存（ATC，Address Translation Cache）。将转换后的地址缓存在设备端，旨在降低延迟，并提供可扩展的分布式缓存机制，从而提升 I/O 性能。有关 ATS 机制的更多信息，请参阅《PCI Express 基础规范》。)|- [3.6 Address Translation Services](../../../007.BOOKs/learn_the_architecture_-_smmu_software_guide_109242_0100_01_en.pdf) <br/>- 参考资料中，也有很多介绍IOMMU&ATS的|-|
|-|-|-|-|
|- IOMMU|- Key capabilities: <br/>1. Memory protection for DMA <br/>2. Virtual address translation for DMA <br/>3. Interrupt remapping and virtualization <br/>4. IO can share CPU page tables|- [VIRTUALIZING IO THROUGH  THE IO MEMORY MANAGEMENT UNIT (IOMMU) ANDY KEGEL, PAUL BLINZER, ARKA BASU, MAGGIE CHAN ASPLOS 2016](../../../007.BOOKs/IOMMU_TUTORIAL_ASPLOS_2016.pdf)|-|
|-|-|-|-|
|-|-|-|-|

---

## 摘要
The IOMMU is similar to the processor's memory management unit, except that it provides address translation and page protection for direct memory accesses (DMA) by peripheral devices rather than memory accesses by the processor. (IOMMU 与处理器的内存管理单元（MMU）类似，不同之处在于它为外设的直接内存访问（DMA）提供地址转换和页保护，而不是针对处理器的内存访问。) <sup>[AMD I/O Virtualization Technology (IOMMU) Specification](../../../007.BOOKs/AMD-48882_IOMMU.pdf)</sup>

The IOMMU provides no direct indication to an I/O device of a failed translation when processing an untranslated posted request. This is in contrast to the page fault mechanism employed by CPU’s MMU.(在处理未翻译的发布请求（Untranslated Posted Request）时，如果转换失败，IOMMU 不会向 I/O 设备提供直接指示。这与 CPU MMU 所采用的缺页异常（Page Fault）机制形成了鲜明对比。)<sup>[AMD I/O Virtualization Technology (IOMMU) Specification](../../../007.BOOKs/AMD-48882_IOMMU.pdf)</sup>
- 发送出去就不管了 , 静默失败(与MMU的不同，MMU会 page fault)： IOMMU发现地址不对，会直接丢掉,不会反馈

The IOMMU uses a command queue in memory (the Command Buffer) to accept explicit translation buffer invalidation commands initiated by system software.(IOMMU（输入输出内存管理单元）利用内存中的命令队列（即命令缓冲区）来接收由系统软件发起的显式转换缓冲区无效化命令)

The I/O Memory Management Unit (IOMMU) extends the AMD64 system architecture by adding support for address translation and system memory access protection on DMA transfers from peripheral devices. IOMMU also helps filter and remap interrupts from peripheral devices.（I/O 内存管理单元（IOMMU）通过为外设的 DMA（直接内存访问）传输增加地址转换和系统内存访问保护支持，扩展了 AMD64 系统架构。同时，IOMMU 还有助于对来自外设的中断进行过滤与重定向（Remap））<sup>[AMD I/O Virtualization Technology (IOMMU) Specification](../../../007.BOOKs/AMD-48882_IOMMU.pdf)</sup>


## 参考资料
- [IOMMU和Arm SMMU介绍](https://www.openeuler.openatom.cn/zh/blog/wxggg/2020-11-21-iommu-smmu-intro.html)
  + [IOMMU和Arm SMMU介绍:png](../999.IMGS/Screenshot%202026-01-27%20at%2019-40-54%20IOMMU和Arm%20SMMU介绍%20openEuler社区.png)
- [VIRTUALIZING IO THROUGH THE IO MEMORY MANAGEMENT UNIT (IOMMU)](../../../007.BOOKs/IHI0098B_amba_chi_c2c_architecture_spec.pdf)
  + 设备（如GPU）&CPU有各自的物理内存，但是共用同一个虚拟地址空间 的实现方式
- [Accelerating Scientific Workflows with the NVIDIA Grace Hopper Platform](../../../007.BOOKs/098.NVIDIA/Accelerating_Scientific_Workflows_with_the_NVIDIA_Grace_Hopper_Platform_SC23.pdf)
  + 设备（如GPU）&CPU有各自的物理内存，但是共用同一个虚拟地址空间 的实现方式
- [Arm® System Memory Management Unit Architecture SpecificationSMMU architecture version 3](../../../007.BOOKs/SMMU_IHI0070H_a-System_Memory_Management_Unit_Architecture_Specification.pdf)
- [AMD I/O Virtualization Technology (IOMMU) Specification](../../../007.BOOKs/AMD-48882_IOMMU.pdf)
- [演讲PPT,可以详细参考] [VIRTUALIZING IO THROUGH  THE IO MEMORY MANAGEMENT UNIT (IOMMU) ANDY KEGEL, PAUL BLINZER, ARKA BASU, MAGGIE CHAN ASPLOS 2016](../../../007.BOOKs/IOMMU_TUTORIAL_ASPLOS_2016.pdf)
  + 设备（如GPU）&CPU有各自的物理内存，但是共用同一个虚拟地址空间 的实现方式
  + （ IOMMU ）Key capabilities:
    1. Memory protection for DMA
    2. Virtual address translation for DMA
    3. Interrupt remapping and virtualization
    4. IO can share CPU page tables