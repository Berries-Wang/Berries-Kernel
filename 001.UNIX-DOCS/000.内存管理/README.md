# 内存管理
- 学习:[Run Linux Kernel (2nd Edition) Volume 1: Infrastructure.epub]#2.1　ARM64内存管理
- 学习: 000.LINUX-5.9/Documentation/translations/zh_CN/arm64/memory.txt (Linux 在 AArch64 中的内存布局)
- 学习:[001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf](../../001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf)
- 学习:[最权威的文档: Documentation/admin-guide/mm/](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/mm/concepts.rst)

## 页面类型总览(防混淆)
- [024.Linux内核内存页面类型总览.md](./024.Linux内核内存页面类型总览.md) —— 匿名页/文件页/shmem/swapcache/page_type(PGTY_*)/migratetype/zone/arm64 虚拟地址空间/大页家族, 5 个维度 + 混淆点 FAQ + file:line 速查表(7.1.3 逐条核实, 内嵌源码)

## MOS5 精读系列（Modern Operating Systems 5th Edition §10.4）
- [003.Linux内核内存组织方式.md](./003.Linux内核内存组织方式.md) —— 新增「内存区域(ZONE)划分」一节:ZONE_DMA/DMA32/NORMAL/HIGHMEM 教科书引文(书页 750-751) + x86 32 位与 64 位布局图 + `enum zone_type`(mmzone.h:872) 与 arm64 `zone_sizes_init` 对照
- [011.MMU(Memory Management Unit)](./011.MMU%28Memory%20Management%20Unit%29/011.MMU%28Memory%20Management%20Unit%29.md) —— 新增附录「MOS5 Figure 10-16:Linux 四级页表(通用模型)」:五字段逐级查表重绘图、两级/三级"折叠"实现、五级页表(4.14+)、arm64 字段宽度对照
- [025.MOS5-Figure10-18-页面回收状态机(PFRA).md](./025.MOS5-Figure10-18-页面回收状态机%28PFRA%29.md) —— Figure 10-18 重绘:PG_active×PG_referenced 四状态 + 8 条升降级箭头(纯 ASCII),与 `folio_mark_accessed`/`folio_check_references`/`shrink_active_list`(PGREFILL) 源码逐条对应;补充 PFRA 四类页面/kswapd/32 页批次/arm64 AF 位(ARM ARM D8.5.1)/vmstat 观测/MGLRU 与 5.9 对照/审核记录
- Figure 10-13(内存映射文件)在 [033.文件系统/008.地址空间/002](../033.文件系统/008.地址空间/002.MOS5-10.4-内存映射文件Figure10-13.md)

## OOM-Killer
- [016.OOM-Killer/README.md](./016.OOM-Killer/README.md) —— 目录入口:正文导航 + 参考资料 + 勘误记录
- [016.OOM-Killer/001.OOM-Killer源码机制解析.md](./016.OOM-Killer/001.OOM-Killer源码机制解析.md) —— 基于 Linux 7.1.3 的完整机制解析:`out_of_memory()` 的 4 个入口(页分配器 / memcg / kswapd+MGLRU / sysrq)、评分公式、`oom_reaper` 异步收割、victim 预留水位线折扣、memcg 充值 15 级阶梯、日志逐字段解读、5.9 vs 7.1.3 对照(file:line 逐条核实, 内嵌源码)

## 系统调用与栈(LINUX-7.1.3 / arm64)
- [018.mmap系统调用分析/README.md](./018.mmap系统调用分析/README.md) —— glibc `mmap64` -> `svc #0` -> `SYSCALL_DEFINE6(mmap)` -> `ksys_mmap_pgoff` -> `do_mmap` -> `__get_unmapped_area` -> `mmap_region`/`__mmap_region` 全链路源码走读:VMA 合并四情形、arm64 48 位窗口与 `mmap_rnd_bits`、`/proc/pid/maps` 对账、`munmap` 反向链路、5.9 vs 7.1.3 对照(file:line 逐条核实, 内嵌源码)
- [000.线程栈.md](./000.线程栈.md) —— 主线程栈 / pthread 栈 / 内核栈三种栈的来源与限制:glibc 2.40 的 `PTHREAD_STACK_MIN`(arm64 = 128K, 不是 x86_64 的 16K)、默认线程栈取自 `RLIMIT_STACK`(8MB 的真正出处)、`allocate_stack` 的 `mmap(PROT_NONE)` + guard page;内核 `create_init_stack_vma`/`expand_downwards`/`acct_stack_growth`、`THREAD_SIZE`、vmap 栈、`cpu_switch_to` 与溢出检测

## ARM64内存管理
![wechat_2025-10-28_073540_557.png](../003.高速缓存/IMGS/wechat_2025-10-28_073540_557.png)
> 学习:[奔跑吧Linux内核（第2版）卷1：基础架构#2.1　ARM64内存管理](../../007.BOOKs/Run%20Linux%20Kernel%20%282nd%20Edition%29%20Volume%201:%20Infrastructure.epub)
- MMU 提供进程空间（虚拟地址空间） 到 物理地址空间的映射
- 对于多任务操作系统，每个进程都拥有独立的进程地址空间。这些进程地址空间在虚拟地址空间内是相互隔离的，但是在物理地址空间可能映射同一个物理页面,需要使用`MMU提供的映射和管理功能`完成`进程地址空间`到`物理空间`的映射

---

## 注意事项
- 关于Linux内核内存布局<sup>**与参考资料有差异**</sup>：所以，注意甄别
  + 资料[007.BOOKs/Run Linux Kernel (2nd Edition) Volume 1: Infrastructure.epub] 描述的是Linux 5.0 内核，而当前版本为5.9,内核布局已经不一样了,参考:[000.SOURCE_CODE/000.LINUX-5.9/000.LINUX-5.9/Documentation/arm64/memory.rst](../../000.SOURCE_CODE/000.LINUX-5.9/000.LINUX-5.9/Documentation/arm64/memory.rst)

---

## 从进程的角度分析内存
> 注意事项: <br/> - 有段内存是不可用的! <br/>

![wechat_2025-11-15_175849_449.png](./999.IMGS/wechat_2025-11-15_175849_449.png)
![001.UNIX-DOCS/999.IMGS/ScreenShot_2026-08-09_213444_891.png](../../001.UNIX-DOCS/999.IMGS/ScreenShot_2026-08-09_213444_891.png)<sup>[001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf](../../001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf)</sup>

ARM64 也通过虚拟地址的最高位（Bit 63）来区分用户空间和内核空间，并决定硬件使用哪个页表基址寄存器（TTBRx）进行地址翻译：
+ 用户空间地址：Bit 63 为 0（高 16 位全为 0），硬件使用 TTBR0。
+ 内核空间地址：Bit 63 为 1（高 16 位全为 1），硬件使用 TTBR1。

### 空间划分
- 用户空间地址：虚拟地址的高 16 位必须全部为 0（范围：0x0000,0000,0000,0000 到 0x0000,FFFF,FFFF,FFFF）
- 内核空间地址：虚拟地址的高 16 位必须全部为 1（范围：0xFFFF,0000,0000,0000 到 0xFFFF,FFFF,FFFF,FFFF）
- 【非规范区域(Non-canonical Address )】<sup>高 16 位既不全为 0，也不全为 1</sup>：如果你试图访问 0x0000,FFFF,FFFF,FFFF 到 0xFFFF,0000,0000,0000 之间的地址，由于该范围内地址的高 16 位既不全为 0，也不全为 1，它既不属于用户空间，也不属于内核空间。因此，任何试图访问这段空洞区域的虚拟内存地址都会被视为非法访问，从而触发硬件级别的异常（如段错误 Segfault）

### 关于内存增长方向的另一个佐证
![mmap直接映射](./999.IMGS/mmap_20251211080200_89.jpg) & [001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf](../../001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第二周：硬件环境与软件抽象-ARM指令集架构.pdf)P50~P53

![001.UNIX-DOCS/999.IMGS/ScreenShot_2026-08-20_082041_763.png](../../001.UNIX-DOCS/999.IMGS/ScreenShot_2026-08-20_082041_763.png)
+ [001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第五周：进程与线程I.pdf](../../001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026/第五周：进程与线程I.pdf)#P9


---

## 使能分页机制
在没有使能分页机制的系统中，处理器直接寻址物理地址，把物理地址发送到内存控制器中；而在使能了分页机制的系统中，处理器直接寻址虚拟地址，这个地址不会直接发给内存控制器，而是先发送给MMU的硬件单元。MMU负责虚拟地址到物理地址的转换和翻译工作。

## 内存管理数据结构
在大部分Linux操作系统中，内存设备的初始化一般在BIOS或BootLoader中完成，然后把DDR存储设备的大小传递给Linux内核，因此从Linux内核的角度来看，DDR存储设备其实就是一段物理内存空间 <sub>[Run Linux Kernel (2nd Edition) Volume 1: Infrastructure.epub]#3.3.2　内存管理之数据结构</sub>


Linux内核为每个物理页面都分配了一个page数据结构，采用mem_map[]数组来存放这些page数据结构，并且它们和物理页面是一对一的映射关系<sub>[Run Linux Kernel (2nd Edition) Volume 1: Infrastructure.epub]#图3.9　mem_map[]数组和物理页面的关系</sub>

###  pglist_data
pglist_data数据结构用来描述一个内存节点的所有资源

在UMA架构中，只有一个内存节点，即系统有一个全局的变量contig_page_data来描述这个内存节点。在NUMA架构中，整个系统的内存由一个pglist_data *的指针数组node_data[ ]来管理，在系统初始化时通过枚举BIOS固件（ACPI）来完成

---


## 物理内存映射
在内核使用内存前，需要初始化内核的页表，即 paging_init 函数

## Linux内核中的页表
4级分页模型在64位虚拟地址的划分:![va_part.png](./999.IMGS/va_part.png)

## Linux 在 AArch64 中的内存布局
> [000.LINUX-5.9/Documentation/translations/zh_CN/arm64/memory.txt](../../000.SOURCE_CODE/000.LINUX-5.9/000.LINUX-5.9/Documentation/translations/zh_CN/arm64/memory.txt)


---

## Linux 中，struct vm_area_struct  mm_struct page pgd 之间的关系
> 结合上图虚拟地址来分析

| **数据结构** | **描述**  | **所在头文件** |
|-----------|-----------|-----------|
| `struct vm_area_struct` | 描述进程的**虚拟内存区域（VMA）**，如代码段、堆、栈或文件映射。  | `linux/mm_types.h`         |
| `struct mm_struct`      | 描述进程的**完整内存布局**，包含所有 VMA、页表、堆信息等。      | `linux/mm_types.h`         |
| `struct page`           | 描述**物理内存页**的元数据（如归属、状态、引用计数）。           | `linux/mm_types.h`         |
| `pgd` (Page Global Directory) | **页全局目录**，是进程页表的顶级结构，用于虚拟地址到物理地址的转换。 | `asm/pgtable.h`    |


```txt
// 暂时记录，待分析
进程任务控制块 (task_struct)
  |
  |---> mm_struct (进程内存描述符)
         |
         |---> vm_area_struct (VMA 链表/红黑树)  —— 描述虚拟内存区域
         |       |---> vm_start, vm_end (虚拟地址范围)
         |       |---> vm_flags (权限: READ/WRITE/EXEC)
         |       |---> vm_file (关联的文件，如文件映射)
         |
         |---> pgd (页全局目录)  —— 指向页表层级结构
                 |
                 |---> 页表遍历 (PGD → P4D → PUD → PMD → PTE)
                         |
                         |---> struct page (物理页帧)
```

---

## Linux内核启动内存管理变化
memblock -> 伙伴系统


## 参考资料
- [中山大学 操作系统原理](https://www.bilibili.com/video/BV1Qx4y1271K/?spm_id_from=333.788.top_right_bar_window_history.content.click&vd_source=9eef164b234175c1ae3ca71733d5a727)
- [中山大学 操作系统原理·课件](../../001.UNIX-DOCS/001.操作系统课程/000.中山大学-操作系统2025)
- [中山大学 操作系统原理·课件`2026](../../001.UNIX-DOCS/001.操作系统课程/001.中山大学-操作系统2026)
