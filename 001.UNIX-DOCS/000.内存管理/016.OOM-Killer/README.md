# OOM-Killer

> 定位：内存分配链走到尽头（快路径 → 直接回收 → 直接压缩 → 重试耗尽）时的"杀进程自救"。
> 教材里的定义（[Modern Operating Systems 5th](../../../007.BOOKs/现代操作系统/Modern%20Operating%20Systems%205th%20Edition-PDF-01.pdf#page:253) §3.5.2 Load Control，书页 224，PDF 物理页 253）："Operating systems often have a special process called OOM (Out of Memory killer) that becomes active when the system is low on memory."——本目录把这个"特殊进程"落到内核源码上。
>
> 目录内只有一份正文：[001.OOM-Killer源码机制解析](001.OOM-Killer源码机制解析.md)（Linux 7.1.3，代码块按行号逐字取自源码树）。本 README 是入口：正文导航 + 参考资料 + 勘误记录。

## 1. 正文导航

| 章节 | 讲什么 | 什么时候来看 |
|-|-|-|
| §0 全景地图 | `out_of_memory()` 的 4 个调用者、全局触发链、13 个相关文件、常量速查 | 刚接触 OOM Killer |
| §1 触发路径 | 慢速路径末段、进 OOM 前的 5 个跳过条件、`should_reclaim_retry()` 的三层判断 | "内存满了为什么还没触发 OOM" |
| §2–§3 | `struct oom_control` 各入口怎么填、`out_of_memory()` 决策树 | 理清主干 |
| §4–§6 | 约束判定与评分分母、评分公式、同分/始作俑者/NUMA 等选人细节、处决顺序 | "为什么杀的是它" |
| §7–§8 | `oom_reaper` 异步收割、`MMF_UNSTABLE`、victim 预留访问权的水位线折扣表 | "杀了进程内存为什么不回来" |
| §9 memcg OOM | 充值失败的 15 级阶梯、写 `memory.max` 的第二入口、`memory.oom.group` 连坐、两组数字演算、cgroup v1 用户态接管 | 容器 / K8s `OOMKilled` |
| §10 用户态接口 | `oom_score_adj`、sysctl、sysrq-f、`process_mrelease(2)`、缺页侧入口、OOM notifier、tracepoint | 调参与观测 |
| §11–§12 | 日志逐字段解读、场景 A 数字演算、5.9 vs 7.1.3 对照 | 事后复盘 |
| §13–§16 | kswapd + MGLRU 入口、评分盲区（内核内存泄漏 / 无人可杀）、实战速查、参考资料 | 进阶与排查 |

## 2. 参考代码（历史起点）

这是本目录最早的一段笔记，取自 5.9：

```c
// 000.SOURCE_CODE/000.LINUX-5.9/000.LINUX-5.9/mm/page_alloc.c

static inline struct page *
__alloc_pages_slowpath(gfp_t gfp_mask, unsigned int order,
						struct alloc_context *ac)
{
   // ...

   	/** 
	 * Reclaim has failed us, start killing things
	 * 内存回收失败，开始终止进程
	 * OOM Killer？ YES ， OOM Killer代码就在里面
	 *  */
	page = __alloc_pages_may_oom(gfp_mask, order, ac, &did_some_progress);

   // ...
} 
```

7.1.3 里这个调用点在 mm/page_alloc.c:4909；通往它的完整链路、`__alloc_pages_may_oom()` 的 5 个跳过条件见正文 §1，5.9 → 7.1.3 的差异见正文 §12。

## 3. 参考资料

| 类别 | 资料 | 章节 / 位置 | 看什么 |
|-|-|-|-|
| 教材 | [Modern Operating Systems 5th](../../../007.BOOKs/现代操作系统/Modern%20Operating%20Systems%205th%20Edition-PDF-01.pdf#page:253) | §3.5.2 Load Control，书页 224，PDF 物理页 253 | OOM killer 的教科书定义："examine all processes and assign them a score to indicate how ''bad'' it is"、"kill the process(es) with the highest score(s)"——对应正文 §5 的 `oom_badness()` |
| 教材 | 同上 [#page:777](../../../007.BOOKs/现代操作系统/Modern%20Operating%20Systems%205th%20Edition-PDF-01.pdf#page:777) | §10.4.3 Implementation of Memory Management in Linux，书页 748 | Linux 内存管理实现总览 |
| 内核专著 | [奔跑吧 Linux 内核 卷1](../../../007.BOOKs/Run%20Linux%20Kernel%20%282nd%20Edition%29%20Volume%201%3A%20Infrastructure.epub) | 6.1.7 解读 OOM Killer 机制输出的日志信息；6.3.3 为什么无法分配一个页面；5.3.9 跟踪 LRU 活动情况 | dmesg OOM 日志逐字段解读、分配失败全链路（对照正文 §11） |
| 内核专著 | [深入 Linux 内核架构(PLKA)](../../../007.BOOKs/Professional-Linux-Kernel-Architecture.epub) | 第 18 章页面回收和页交换；3.5.5 分配页 | OOM 的上游：回收链与 `__alloc_pages` 慢速路径的思想 |
| 内核专著 | [奔跑吧 Linux 内核 卷2](../../../007.BOOKs/Run%20Linux%20Kernel%20%282nd%20Edition%29%20Volume%202%3A%20Debugging%20and%20Case%20Analysis.epub) | 第 4 / 5 章宕机难题 | OOM 类宕机的事后分析方法论 |
| 内核文档 | [Documentation/admin-guide/sysctl/vm.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/sysctl/vm.rst) | `oom_dump_tasks`、`oom_kill_allocating_task`、`panic_on_oom` | 三个 sysctl 的官方语义 |
| 内核文档 | [Documentation/filesystems/proc.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/filesystems/proc.rst) | §3.1 `oom_adj` / `oom_score_adj`、§3.2 `oom_score` | `/proc` 接口语义 |
| 内核文档 | [Documentation/admin-guide/cgroup-v2.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst) | `memory.max`、`memory.oom.group`、`memory.events` | memcg OOM 的官方语义 |
| 内核文档 | [Documentation/admin-guide/mm/multigen_lru.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/mm/multigen_lru.rst) | Thrashing prevention | `min_ttl_ms` 为什么会触发 OOM |
| 关联笔记 | [022.页面回收(page reclaim)](../022.页面回收%28page%20reclaim%29/README.md) | — | OOM 之前的回收链 |
| 关联笔记 | [038.系统监控/000.内存指标项](../../038.系统监控/000.内存指标项.md) | — | 排查 OOM 时看的内存指标 |
| 关联笔记 | [032.Control-Groups(CGroups)](../../032.Control-Groups%28CGroups%29/man7-cgroups.7.md)、[005.CGroup-mem](../../032.Control-Groups%28CGroups%29/005.CGroup-mem.md) | — | cgroup 内存控制器背景（正文 §9） |

## 4. 建议阅读顺序

1. 正文 §0（4 个入口的全景）→ 2. §1 / §3 / §5（触发、决策、打分）→ 3. §11.3 与 §9.6 两组数字演算（拿一台真机的 dmesg 复算）→ 4. §7 / §8.4（收割与预留：为什么"先杀后放"能救活分配循环）→ 5. §9（容器）→ 6. §13 / §14（kswapd 入口与盲区）→ 7. §12（5.9 对照，衔接上面那段历史代码）。

## 5. 勘误与复核记录

正文在 2026-12-04 按 7.1.3 源码树逐行复核，修正如下（依据均为 `grep -n` 实测的行号）：

| 日期 | 位置 | 原表述 | 更正 | 依据 |
|-|-|-|-|-|
| 2026-12-04 | §0 | `out_of_memory()` 只有页分配器、memcg 两个入口 | 共 4 个调用者，补上 mm/vmscan.c:4166（kswapd + MGLRU）与 drivers/tty/sysrq.c:397 | `grep -rn 'out_of_memory(&oc)'` |
| 2026-12-04 | §4 / §9.2 | memcg OOM 的评分分母 = `memory.max` | `mem_cgroup_get_max()`：`vm.swappiness != 0` 时还要加 `min(memory.swap.max, 全机 swap)` | mm/memcontrol.c:1835-1852 |
| 2026-12-04 | §9.1 | memcg OOM 只有充值路径一个入口 | 另有写 `memory.max` 时的内联 OOM | mm/memcontrol.c:4760 |
| 2026-12-04 | §10.1 | `__set_oom_adj` 位于 fs/proc/base.c:1128 | :1125 | fs/proc/base.c:1125 |
| 2026-12-04 | §1.1 | `warn_alloc` 调用点 page_alloc.c:4961 | :4962（:4961 是 `fail:` 标签） | mm/page_alloc.c:4961-4962 |
| 2026-12-04 | §11.3 | `oom_score_adj` 项按 2621.44 页/分放大 | 整数除法后按 2621 页/分：proxy 为 -1177380（原 -1177600） | mm/oom_kill.c:233 |
| 2026-12-04 | §5.1 | `oom_badness()` 代码块把一条表达式折成 3 行 | 换成按行号逐字抽取的版本 | mm/oom_kill.c:228-229 |
| 2026-12-04 | §16 | MOS5 的 OOM 出处写作 §3.4 | §3.5.2 Load Control，书页 224 / PDF 物理页 253 | 打开 PDF 该页核对 |
| 2026-12-04 | 全部图 | 图内混排中文与 `▼ ► →`，§5.1 公式框右边框错位 | 9 张图全部重绘为纯 ASCII + 图下「图例速读」 | `check_ascii_diagrams.py` 由 100 个问题降到 0 |
