# Control Groups(cgroups)
## 虚拟文件系统应用之cgroup

### 本目录文档总览

| 类别 | 文档 | 内容 |
|---|---|---|
| 概念总览 | [README.md](./README.md) | cgroup 是什么、组成部分、内核实现入口、控制器 × 文档对照（本页） |
| 基础对照 | [001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md](<./001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md>) | v1 多棵层级 vs v2 统一层级：挂载流程、`cgroup.subtree_control`、no internal process 约束、threaded 模式、cpu 控制器 v1↔v2 映射、cpuset partition、EPYC 9996 / Arm AGI CPU / Cortex-A725+A520 实例 |
| 专题 | [002.CPUSET/README.md](./002.CPUSET/README.md) | cpuset 控制器源码走读：`struct cpuset`、`cpuset.cpus`/`cpuset.mems` 写入路径、effective 的自上而下推导、调度域生成、partition 状态机、v1 对照 |
| 速查 | [005.CGroup-mem.md](./005.CGroup-mem.md) | memcg 记账入口速查表（场景 → 入口函数 → `文件:行号`） |
| 背景 | [000.kswapd是什么.md](./000.kswapd是什么.md) | kswapd 与水位线：节点级全局回收的背景知识 |
| 实验 | [003.DEMO/000.memory.max.md](./003.DEMO/000.memory.max.md) | Ubuntu 5.15 上 `memory.max` 触发 OOM kill 的实测记录（含 dmesg 调用栈） |
| 资料 | [man7-cgroups.7.md](./man7-cgroups.7.md) | man7 cgroups(7) 中英对照 |
| 资料 | [cgroup-hierarchy.md](./cgroup-hierarchy.md) | 一台机器上 `/sys/fs/cgroup` 的完整 `tree` 输出（systemd 的 slice 目录树） |

### 源码走读系列（Linux 7.1.3，file:line 已逐条核实）
| 文档 | 内容 |
|---|---|
| [004.CGroup如何影响CPU调度.md](./004.CGroup如何影响CPU调度.md) | cpu.weight/cpu.max（CFS 带宽与限流 throttle）/cpuset/cpu.idle，`task_group`→`cfs_rq` 分层运行队列全链路 |
| [006.CGroup如何影响内存分配.md](./006.CGroup如何影响内存分配.md) | memcg charge 钩子全景、`try_charge_memcg()` 主流程、min/low/high/max 四层水位、memcg OOM |
| [007.CGroup如何影响IO与其他系统行为.md](./007.CGroup如何影响IO与其他系统行为.md) | io.max 限速（blk-throttle）、pids（fork 防火墙）、cgroup.freeze、BPF 设备过滤、fork/exit 总钩子 |
| [008.CGroup日常排查与实战.md](./008.CGroup日常排查与实战.md) | systemd/systemd-run/手动 cgroupfs 三种用法、排查 Playbook（限流/OOM/PSI/fork/IO）、实战配方 |
| [009.CGroup核心机制深挖.md](./009.CGroup核心机制深挖.md) | cgroupfs/kernfs、css 创建与生命周期、css_set 哈希去重、`echo PID > cgroup.procs` 的 attach 全或无事务、rstat 统计聚合 |
| [010.EEVDF与组调度深挖.md](./010.EEVDF与组调度深挖.md) | vruntime/vlag/deadline、eligible 判定、pick_eevdf 双条件搜索、place_entity 的 lag 保持、calc_group_shares 把 cpu.weight 分到每 CPU 的组实体 |
| [011.memcg记账内部深挖.md](./011.memcg记账内部深挖.md) | obj_cgroup 字节级记账、per-CPU stock（页/字节双库存）、memory.stat 的三视角聚合、PSI 标注点、memory.reclaim 主动回收 |
| [012.memcg回收内部深挖.md](./012.memcg回收内部深挖.md) | kswapd 节点级全局回收 vs memcg 触发的层级回收、`scan_control` 如何限定回收范围、min/low 保护在扫描中的落地、MGLRU 的 per-memcg lruvec |

### 控制器 × 文档对照（Linux 7.1.3）

内核把每个控制器登记在 [include/linux/cgroup_subsys.h](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/cgroup_subsys.h) 的 `SUBSYS()` 表里（7.1.3 共 16 项），每个控制器的回调与接口文件表挂在自己的 `struct cgroup_subsys` 上。"threaded"一栏为 `true` 的控制器可以进 threaded 子树做线程级控制；"仅 v1"的控制器在 v2 统一层级上不出现。

| 控制器 | 作用 | v2 接口文件 | `struct cgroup_subsys`（threaded） | v2 接口文件表 | 本目录文档 |
|---|---|---|---|---|---|
| 核心（不属于任何控制器） | 进程组织、层级约束、线程模式、冻结、kill、PSI | `cgroup.procs`/`threads`/`type`/`controllers`/`subtree_control`/`events`/`stat`/`freeze`/`kill`/`pressure`/`max.depth`/`max.descendants` | — | `cgroup_base_files`（kernel/cgroup/cgroup.c:5410） | [009](./009.CGroup核心机制深挖.md)、[007 §4](./007.CGroup如何影响IO与其他系统行为.md) |
| cpu | CPU 时间按权重（`cpu.weight`）或绝对带宽（`cpu.max`）分配 | `cpu.weight`/`weight.nice`/`idle`/`max`/`max.burst`/`uclamp.min`/`uclamp.max`/`stat`/`pressure` | [kernel/sched/core.c:10550](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/sched/core.c)（是） | `cpu_files`（kernel/sched/core.c:10498） | [004](./004.CGroup如何影响CPU调度.md)、[010](./010.EEVDF与组调度深挖.md) |
| cpuset | 限定任务可用的 CPU 与内存节点 | `cpuset.cpus`/`mems`/`cpus.effective`/`mems.effective`/`cpus.exclusive`/`cpus.exclusive.effective`/`cpus.partition`/`cpus.subpartitions`/`cpus.isolated` | [kernel/cgroup/cpuset.c:3657](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/cpuset.c)（是） | `dfl_files`（kernel/cgroup/cpuset.c:3371） | [002.CPUSET](./002.CPUSET/README.md) |
| memory | 内存用量的限制、保护与统计 | `memory.current`/`min`/`low`/`high`/`max`/`reclaim`/`peak`/`oom.group`/`events`/`stat`/`numa_stat`/`swap.*`/`zswap.*`/`pressure` | [mm/memcontrol.c:4974](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/mm/memcontrol.c) | `memory_files`（mm/memcontrol.c:4900） | [005](./005.CGroup-mem.md)、[006](./006.CGroup如何影响内存分配.md)、[011](./011.memcg记账内部深挖.md)、[012](./012.memcg回收内部深挖.md) |
| io | 块设备 IO 的带宽上限、权重、延迟目标、成本模型与优先级 | `io.stat`/`max`/`weight`/`latency`/`cost.qos`/`cost.model`/`prio.class`/`pressure` | [block/blk-cgroup.c:1557](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/block/blk-cgroup.c) | `blkcg_files`（block/blk-cgroup.c:1254）、`throtl_files`（block/blk-throttle.c:1607）、`ioc_files`（block/blk-iocost.c:3519）、`iolatency_files`（block/blk-iolatency.c:1038） | [007 §3](./007.CGroup如何影响IO与其他系统行为.md) |
| pids | 组内进程/线程（任务）数量上限 | `pids.max`/`current`/`peak`/`events`/`events.local` | [kernel/cgroup/pids.c:449](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/pids.c)（是） | `pids_files`（kernel/cgroup/pids.c:390） | [007 §2](./007.CGroup如何影响IO与其他系统行为.md) |
| hugetlb | 按 cgroup 限制 HugeTLB 大页用量，在缺页路径上强制执行 | `hugetlb.<页大小>.max`/`current`/`events`/`events.local`/`numa_stat` | [mm/hugetlb_cgroup.c:914](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/mm/hugetlb_cgroup.c) | `hugetlb_files`（mm/hugetlb_cgroup.c:910） | — |
| rdma | RDMA 资源的分配与统计 | `rdma.max`/`current` | [kernel/cgroup/rdma.c:606](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/rdma.c) | `rdmacg_files`（kernel/cgroup/rdma.c:547） | [007 §6](./007.CGroup如何影响IO与其他系统行为.md) |
| dmem | 设备内存区域（例如 GPU 显存）的限制与统计，单位恒为字节 | `dmem.max`/`min`/`low`/`current`/`capacity` | [kernel/cgroup/dmem.c:880](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/dmem.c) | `files`（kernel/cgroup/dmem.c:849） | [007 §6](./007.CGroup如何影响IO与其他系统行为.md) |
| misc | 驱动注册的标量资源（AMD SEV / SEV-ES 的 ASID、Intel TDX 的 HKID） | `misc.max`/`current`/`peak`/`capacity`/`events`/`events.local` | [kernel/cgroup/misc.c:473](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/misc.c) | `misc_cg_files`（kernel/cgroup/misc.c:395） | [007 §6](./007.CGroup如何影响IO与其他系统行为.md) |
| perf_event | 按 cgroup 统计 perf 事件；没有接口文件，未被 v1 占用时自动出现在 v2 层级 | 无 | [kernel/events/core.c:15396](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/events/core.c)（是，`implicit_on_dfl`） | 无 | — |
| debug | 调试信息 | `cgroup.debug.*` | [kernel/cgroup/debug.c:362](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/debug.c)（是） | `debug_files` | — |
| device（v2） | 设备文件访问控制；v2 没有接口文件，由 cgroup BPF 程序（`BPF_PROG_TYPE_CGROUP_DEVICE`）判定 | 无 | — | — | [007 §5](./007.CGroup如何影响IO与其他系统行为.md) |
| cpuacct（仅 v1） | CPU 使用统计 | 无（v2 并入核心文件 `cpu.stat`） | [kernel/sched/cpuacct.c:360](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/sched/cpuacct.c) | — | [001 §3.4](<./001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md>) |
| devices（仅 v1） | 设备访问白名单 | 无 | [security/device_cgroup.c:809](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/security/device_cgroup.c) | v1 接口表 `dev_cgroup_files`（security/device_cgroup.c:790） | [007 §5](./007.CGroup如何影响IO与其他系统行为.md) |
| freezer（仅 v1） | 冻结/解冻整组任务 | 无（v2 用核心文件 `cgroup.freeze`） | [kernel/cgroup/legacy_freezer.c:466](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/legacy_freezer.c) | — | [007 §4](./007.CGroup如何影响IO与其他系统行为.md) |
| net_cls（仅 v1） | 给进程发出的网络包打上 classid，供 tc / iptables 使用 | 无 | [net/core/netclassid_cgroup.c:148](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/net/core/netclassid_cgroup.c) | — | — |
| net_prio（仅 v1） | 按网络接口设置各组出站流量的优先级 | 无 | [net/core/netprio_cgroup.c:256](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/net/core/netprio_cgroup.c) | — | — |

hugetlb 管的是 hugetlbfs / `mmap(MAP_HUGETLB)` 使用的 **HugeTLB 大页**（按页大小分别计量），不是透明大页（THP）；透明大页自动归入 memory 控制器的统计项（`memory.stat` 里的 `anon_thp` 等）。

### 建议阅读路线

1. 本页：先建立"cgroup = 层级 + 控制器 + 一组文件"的整体印象。
2. [001 v1 vs v2](<./001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md>)：为什么 v2 只有一棵树、"进程只能在叶子"是什么意思。
3. [009 核心机制](./009.CGroup核心机制深挖.md)：`mkdir`、`cgroup.subtree_control`、`cgroup.procs`、`cpu.stat` 各自落在内核的哪个函数上——后面的控制器都挂在这套骨架上。
4. CPU 线：[004](./004.CGroup如何影响CPU调度.md)（接口与限流）→ [010](./010.EEVDF与组调度深挖.md)（组实体在 EEVDF 里的放置与选择）；绑核与 NUMA 节点约束看 [002.CPUSET](./002.CPUSET/README.md)。
5. 内存线：[005](./005.CGroup-mem.md)（记账入口速查）→ [006](./006.CGroup如何影响内存分配.md)（四层水位与 OOM）→ [011](./011.memcg记账内部深挖.md)（记账的快路径与统计）→ [012](./012.memcg回收内部深挖.md)（回收路径与 MGLRU）；不熟悉 kswapd 与水位线时先看 [000.kswapd是什么](./000.kswapd是什么.md)。
6. IO 与其他控制器：[007](./007.CGroup如何影响IO与其他系统行为.md)。
7. 上手与排查：[003.DEMO](./003.DEMO/000.memory.max.md)（一次真实的 memcg OOM）→ [008](./008.CGroup日常排查与实战.md)（systemd 用法与排查 Playbook）。

```text
+----------------------------------------------------------------------------------+
| cgroup2 filesystem on kernfs                          read 009 then 001          |
|----------------------------------------------------------------------------------|
|  mkdir /sys/fs/cgroup/A            -> cgroup_mkdir()        kernel/cgroup/       |
|  echo "+cpu" > subtree_control    -> enable / disable css    cgroup.c            |
|  echo PID > A/cgroup.procs        -> css_set + attach                            |
|  cat A/cpu.stat                   -> rstat flush                                 |
+----------------------------------------------------------------------------------+
            | one css per enabled controller
            v
+----------------------------------------------------------------------------------+
| cpu      | cpuset    | memory             | io       | pids    | hugetlb | ...   |
+----------+-----------+--------------------+----------+---------+---------+-------+
| 004      | 002       | 005 006 011 012    | 007      | 007     | -       |       |
| 010      |           | 000 (kswapd)       |          |         |         |       |
+----------------------------------------------------------------------------------+
    diagram: user-space file operations map to cgroup core functions, and each
             enabled controller owns one css below the box
```

> 图例速读：上半框是对 cgroup2 文件系统的四类操作（建组、启用控制器、迁入进程、读统计），分别对应 cgroup 核心的四个入口；下半框是各控制器，每个已启用的控制器在组上有一个 css 实例，方格里的编号是讲该控制器的文档。

---

cgroup（Control Groups）是 Linux 内核的一个功能，用于限制、记录和隔离进程组使用的物理资源（如 CPU、内存、磁盘 I/O）。

它们通过一个名为 cgroupfs 的特殊文件系统(VFS.虚拟文件系统)来暴露接口。
核心关联点：
- 层级结构 = 目录树：cgroup 的资源分配是树状的。在文件系统中，这表现为层层嵌套的"文件夹"。创建一个新的子 cgroup，只需使用 mkdir 命令创建一个文件夹。
- 控制参数 = 文件：每个 cgroup 文件夹下都有一系列自动生成的文件（v2 如 `cpu.max`、`memory.max`；v1 如 `cpu.cfs_quota_us`、`memory.limit_in_bytes`）。
- 操作行为 = 读写文件：
  + 限制资源：通过 echo "100M" > memory.max 来限制内存。
  + 加入进程：通过 echo [PID] > cgroup.procs 将一个进程移入该控制组。


---

## What is cgroup? / What are cgroups
|What is cgroup? / What are cgroups|解释说明|备注|
|-|-|-|
|cgroup-v2|cgroup is a mechanism to organize processes hierarchically and distribute system resources along the hierarchy in a controlled and configurable manner|cgroup 是一种以层级化方式组织进程，并按该层级结构，以受控且可配置的方式分配系统资源的机制。|
|-|-|-|
|cgroup-v1|Control Groups provide a mechanism for aggregating/partitioning sets of tasks, and all their future children, into hierarchical groups with specialized behaviour. |控制组（Control Groups）提供了一种机制，能够将一组任务及其所有未来生成的子任务进行聚合或划分，并将其放入具有特定行为的层级组中|


##  cgroup 组成部分
- 核心（core）：主要负责层级化地组织进程；
- 控制器（controllers）：大部分控制器负责 cgroup 层级中 特定类型的系统资源的分配，少部分 utility 控制器用于其他目的。

---

## 相关概念
|名称|说明|备注|
|-|-|-|
|任务(Task)|系统中的一个进程，在内核中使用 struct task_struct表示|在 cgroup 的语境里"任务"指单个线程（`task_struct`）；写 `cgroup.procs` 迁移整个线程组，写 `cgroup.threads` 迁移单个线程|
|-|-|-|
|层级(hierarchy)|cgroup以树的形式组织，每一个树称之为一个层级|Hierarchy 怎么理解? 参考:[Linux资源管理之cgroups简介](../999.IMGS/Screenshot%202026-01-08%20at%2023-03-23%20Linux资源管理之cgroups简介%20-%20美团技术团队.png) <sub>应该是cgroup v1</sub> <br/> - [cgroup-hierarchy.md](./cgroup-hierarchy.md)（一台机器 `/sys/fs/cgroup` 的 `tree` 输出） <br/> - [man7-cgroups.7.md](./man7-cgroups.7.md) 的 Terminology(术语) 一节 <br/> - v1 与 v2 层级模型的差别：[001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md](<./001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md>) |
|-|-|-|
|子系统(subsystem/controller)|一个资源控制器| memory:设定内存使用限制，统计内存使用情况（v2 `memory.max` 等，v1 `memory.limit_in_bytes` 等） <br/> - cpuset: 为进程指定可用的 CPU 集合与内存节点 <br/> - cpu: 限制进程CPU的使用率（v2 `cpu.weight`/`cpu.max`，v1 `cpu.shares`/`cpu.cfs_quota_us`） <br/> - cpuacct: 仅 v1，统计 cgroups 中进程的 cpu 使用情况（v2 并入 `cpu.stat`） <br/> - io: 为块设备设定输入/输出限制（v1 名为 blkio） <br/> - pids: 限制组内任务数量 <br/> - hugetlb: 限制 HugeTLB 大页的使用量（不是透明大页） <br/> - devices: 仅 v1，允许或拒绝进程访问设备；v2 改用 cgroup BPF <br/> - net_cls: 仅 v1，标记进程的网络数据包，并进行控制 <br/> - net_prio: 仅 v1，动态配置进程各个网络接口的流量优先级 <br/> - freezer: 仅 v1，挂起或恢复进程（v2 为 `cgroup.freeze`） <br/> - rdma / dmem / misc: 分别限制 RDMA 资源、设备内存区域、驱动注册的标量资源 <br/> 完整清单与源码入口见上文"控制器 × 文档对照"|

---

## 在内核中的实现

任务与 cgroup 之间没有直接指针，中间隔着一层 `struct css_set`：

```c
/* include/linux/sched.h:1328 (节选) */
#ifdef CONFIG_CGROUPS
	/* Control Group info protected by css_set_lock: */
	struct css_set __rcu		*cgroups;
	/* cg_list protected by css_set_lock and tsk->alloc_lock: */
	struct list_head		cg_list;
#endif
```

```c
/* include/linux/cgroup-defs.h:267 (节选, 只保留 subsys[] 字段) */
/*
 * A css_set is a structure holding pointers to a set of
 * cgroup_subsys_state objects. This saves space in the task struct
 * object and speeds up fork()/exit(), since a single inc/dec and a
 * list_add()/del() can bump the reference count on the entire cgroup
 * set for a task.
 */
struct css_set {
	/*
	 * Set of subsystem states, one for each subsystem. This array is
	 * immutable after creation apart from the init_css_set during
	 * subsystem registration (at boot time).
	 */
	struct cgroup_subsys_state *subsys[CGROUP_SUBSYS_COUNT];
	...
};
```

内核文档对这段设计的说明（[Documentation/admin-guide/cgroup-v1/cgroups.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cgroups.rst) "1.3 How are cgroups implemented?" 一节，第 180–188 行）：

> A css_set contains a set of reference-counted pointers to cgroup_subsys_state objects, one for each cgroup subsystem registered in the system. There is no direct link from a task to the cgroup of which it's a member in each hierarchy, but this can be determined by following pointers through the cgroup_subsys_state objects.（一个 css_set 包含一组带引用计数的指针，指向 cgroup_subsys_state 对象，系统中注册的每个 cgroup 子系统各对应一个。任务与它在各层级里所属的 cgroup 之间没有直接链接，只能沿着 cgroup_subsys_state 对象的指针推导出来。）
>
> This is because accessing the subsystem state is something that's expected to happen frequently and in performance-critical code, whereas operations that require a task's actual cgroup assignments (in particular, moving between cgroups) are less common.（这样设计是因为：访问子系统状态是高频且处于性能关键路径的操作，而需要知道任务实际 cgroup 归属（尤其是迁移）的操作相对少见。）
>
> A linked list runs through the cg_list field of each task_struct using the css_set, anchored at css_set->tasks.（每个使用该 css_set 的 task_struct 通过 cg_list 字段串成一条链表，链表头是 css_set->tasks。）

- **为什么要引入 css_set？（性能优化）** 在 Linux 中，一个进程可能同时属于多个 cgroup 层级（例如 CPU 限流在 A 组，内存限流在 B 组）。如果每次调度进程都要去遍历所有的层级来查找资源限制，性能会很差。css_set 就像是一个缓存代理，它把这个进程在所有子系统中的状态（CSS）打包在一起。进程只需要持有一个指向 css_set 的指针，就能以 O(1) 的复杂度直接访问到 CPU、内存等所有限制数据。
- **"间接链接"的含义**：任务（task_struct）不直接指向 cgroup 对象，而是指向 css_set。
    - 路径： task_struct → css_set → cgroup_subsys_state → cgroup
- **多对一的映射**：通常，系统中成百上千个进程（比如同一个容器内的所有进程）拥有完全相同的资源限制。在这种情况下，它们会共享同一个 css_set 对象。内核通过 css_set->tasks 这个链表头，将所有共享该配置的进程（task_struct）串联起来。
- 源码级细节（哈希去重、attach 事务、fork/exit 钩子）见 [009.CGroup核心机制深挖.md](./009.CGroup核心机制深挖.md)。

The implementation of cgroups requires a few, simple hooks into the rest of the kernel, none in performance-critical paths:（cgroups 的实现只需在内核其余部分埋少量简单的钩子，且都不在性能关键路径上。）（[Documentation/admin-guide/cgroup-v1/cgroups.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cgroups.rst) 第 198 行）
- in init/main.c, to initialize the root cgroups and initial css_set at system boot.（在 init/main.c 里初始化根 cgroup 与初始 css_set。）
- in fork and exit, to attach and detach a task from its css_set.（在 fork 与 exit 里把任务挂到 / 摘出它的 css_set。）（在 fork and exit 过程中，用于将任务关联至其 css_set 或从中分离。）

### 在系统运行时，cgroup是如何生效的呢?
| 阶段 | 行为 | cgroup 是否干预 | 理由 |
| --- | --- | --- | --- |
| **虚拟内存申请** (`malloc`) | 仅修改 VMA 结构体 | **否** | 尚未消耗物理资源。 |
| **首次写匿名页**（缺页异常） | 触发缺页异常，申请物理页 | **是** | 这是物理内存占用的入口点，必须在此处记账（Charge）。调用点：`alloc_anon_folio()` 内的 `mem_cgroup_charge()`（mm/memory.c:5274；`mem_cgroup_charge()` 是 include/linux/memcontrol.h:639 的内联包装，转入 `__mem_cgroup_charge()` mm/memcontrol.c:5035）。 |
| **读文件装入页缓存**（缺页异常） | 把文件页加入 page cache | **是** | `filemap_add_folio()` 内调用 `mem_cgroup_charge()`（mm/filemap.c:960）。 |
| **内存交换/换入** (Swap In) | 从磁盘读取数据回内存 | **是** | 数据回到物理内存，占用重新增加。`__alloc_swap_folio()` / `alloc_swap_folio()` 调用 `mem_cgroup_swapin_charge_folio()`（调用点 mm/memory.c:4623、mm/memory.c:4756；定义在 mm/memcontrol.c:5093）。 |
| **写入已存在页** | 仅仅修改页表权限 | **否** | 物理页早已被计费过，不涉及新资源分配。 |

完整的入口清单（匿名页、文件页、shmem、slab 对象、页表、swap、hugetlb……）见 [005.CGroup-mem.md](./005.CGroup-mem.md)，各入口的展开见 [006 §2](./006.CGroup如何影响内存分配.md)。

---

## 实操
> 手动 cgroupfs 实测: [003.DEMO/000.memory.max.md](./003.DEMO/000.memory.max.md)（Ubuntu 5.15, memory.max 触发 OOM）
> systemd/临时任务/排查 Playbook/配方: [008.CGroup日常排查与实战.md](./008.CGroup日常排查与实战.md)

---

## 参考资料
- 本地内核文档（Linux 7.1.3 源码树）：
  - [Documentation/admin-guide/cgroup-v2.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst)
  - [Documentation/admin-guide/cgroup-v1/cgroups.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cgroups.rst)
  - [Documentation/admin-guide/cgroup-v1/cpusets.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cpusets.rst)
  - [Documentation/admin-guide/cgroup-v1/memory.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/memory.rst)
- 在线文档：
  - [https://www.kernel.org/doc/html/v5.9/admin-guide/cgroup-v1/cgroups.html](https://www.kernel.org/doc/html/v5.9/admin-guide/cgroup-v1/cgroups.html)（v1 说明，v5.9 在线版）
  - [https://www.kernel.org/doc/html/v6.1/admin-guide/cgroup-v2.html](https://www.kernel.org/doc/html/v6.1/admin-guide/cgroup-v2.html)（v2 说明，v6.1 在线版）
  - [https://docs.kernel.org/admin-guide/cgroup-v2.html](https://docs.kernel.org/admin-guide/cgroup-v2.html)（最新版）
- [Alibaba Cloud Linux: cgroup v1与cgroup v2的区别](https://www.alibabacloud.com/help/zh/alinux/differences-between-cgroup-v1-and-cgroup-v2?spm=a2c63.p38356.help-menu-2632541.d_4_0_2.7c0555d0sdvMjQ)
- [openEuler kernel 技术分享-第17期-cgroup介绍](https://www.bilibili.com/video/BV1e34y1q7bR?spm_id_from=333.788.videopod.sections&vd_source=9eef164b234175c1ae3ca71733d5a727)
