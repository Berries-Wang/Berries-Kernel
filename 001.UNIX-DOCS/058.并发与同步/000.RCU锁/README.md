# RCU 锁（Read-Copy-Update）：读者零锁，写者付账

> **定位：并发与同步系列 · RCU 篇总览。** 原子指令解决"一次读-改-写不可分割"（[008.同步原语/001.原子指令](../../008.同步原语/001.原子指令/README.md)），内存屏障解决"别的核按什么顺序看见我的读写"（[008.同步原语/002.内存屏障](../../008.同步原语/002.内存屏障.md)）；RCU 回答的是另一个问题——**读多写少的数据，能不能让读者完全不付同步的开销**。本篇给结论和索引，细节在 001-006 六篇里。
>
> 源码基准：Linux 7.1.3（[000.SOURCE_CODE/003.LINUX-7.1.3](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3)），文中 `file:line` 全部实测，代码块首行即出处。
>
> 三份来源怎么用：
>
> | 来源 | 在本系列里承担的角色 | 说明 |
> | - | - | - |
> | [《Run Linux Kernel (2nd Edition) Volume 2: Debugging and Case Analysis》](../../../007.BOOKs/Run%20Linux%20Kernel%20%282nd%20Edition%29%20Volume%202%3A%20Debugging%20and%20Case%20Analysis.epub) 1.10 RCU、1.11.6 RCU、1.11.7 RCU停滞检测 | **例子**，以及**经典 RCU → Tree RCU** 的演进 | 书基于 Linux 5.0 讲解，与 7.1.3 的差异逐处标出 |
> | 7.1.3 源码与 [Documentation/RCU](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/RCU/whatisRCU.rst) | **实现**：每一步到底做了什么 | 行号与代码均取自 7.1.3 |
>
> 平台：分析基座为 arm64。正文举例用 **Arm AGI CPU**（SP113012，136 核）；**AMD EPYC 9996**（256 核 / 512 线程）作对照；**Cortex-A725 + A520** 异构对照放在 [002](002.读者加锁与解锁-源码剖析.md) 的附录。

## 0. 一句话总结

**RCU 严格说不是一把"锁"。读者的"加锁""解锁"只是改自己 task 私有的一个计数器（不可抢占内核里则是关抢占），不写任何共享变量，所以 64 个核同时读也不会互相碰；写者之间另外用普通锁互斥，然后把"修改"拆成三步——发布新副本、等宽限期、回收旧数据。"要等多久"由 RCU 核心替写者回答：等到每个 CPU 都至少经过一次静止状态（上下文切换、进用户态、进 idle 都算）。**

```
        reader on any CPU                           writer (writers exclude each other with a normal lock)
        -----------------                           ---------------------------------------------------------
  (1)   rcu_read_lock()                       (1)   lock
          |                                       |
  (2)   p = rcu_dereference(gp)              (2)   new = kmalloc(); *new = *old; new->a = 42
          |                                       |
  (3)   use *p                                (3)   rcu_assign_pointer(gp, new)     <- publish (STLR on arm64)
          |   old data is still alive              |
  (4)   rcu_read_unlock()                    (4)   unlock
                                                   |
  readers from now on see *new              (5)   synchronize_rcu()   or   call_rcu(&old->rcu, free_cb)
                                                   |   grace period: every CPU passes a quiescent state
                                                   v
                                             (6)   kfree(old)                          <- reclaim
```

> 图例速读: 左边是读者，只有四步，中间两步之间就是"读侧临界区"。右边是写者，(1)(4) 的 lock/unlock 与 RCU 无关，是写者们自己选的互斥手段；RCU 管的是 (3) 到 (6)：先用 `rcu_assign_pointer()` 发布新指针，再等一个宽限期，最后才释放旧数据。读者在 (2) 拿到的可能是旧指针也可能是新指针，但两者指向的数据都是完整的，因为旧数据要等 (6) 才释放。每一步的源码在 [002](002.读者加锁与解锁-源码剖析.md)（读者）和 [003](003.写者加锁与解锁-发布与回收.md)（写者）。

---

## 1. 先看结论：加锁 / 解锁速查表

| 角色 | 动作 | API | 7.1.3 里实际做的事 | 详见 |
| - | - | - | - | - |
| 读者 | 加锁 | `rcu_read_lock()` | 可抢占 RCU（arm64 defconfig 走这条）：`current->rcu_read_lock_nesting++` 加一条编译器屏障；不可抢占 RCU：`preempt_disable()`。**不写共享变量，没有原子指令** | [002 §3-§4](002.读者加锁与解锁-源码剖析.md) |
| 读者 | 取数据指针 | `rcu_dereference(gp)` | `READ_ONCE(gp)`，一次普通 load | [002 §9](002.读者加锁与解锁-源码剖析.md) |
| 读者 | 解锁 | `rcu_read_unlock()` | 可抢占 RCU：`rcu_read_lock_nesting--`，归零且"特殊位"非零才进慢路径；不可抢占 RCU：`preempt_enable()` | [002 §5-§6](002.读者加锁与解锁-源码剖析.md) |
| 读者 | 加解锁的变体 | `rcu_read_lock_bh()` / `rcu_read_unlock_bh()`<br>`rcu_read_lock_sched()` / `rcu_read_unlock_sched()` | 前者 `local_bh_disable()` / `local_bh_enable()`；后者 `preempt_disable()` / `preempt_enable()` | [002 §8](002.读者加锁与解锁-源码剖析.md) |
| 写者 | 与其他写者互斥 | 自己选：`mutex_lock()`、`spin_lock()` 等 | **没有 `rcu_write_lock()`**，RCU 不管写者之间怎么互斥 | [003 §1-§2](003.写者加锁与解锁-发布与回收.md) |
| 写者 | 发布 | `rcu_assign_pointer(gp, new)` | `smp_store_release()`，arm64 上是一条 `STLR` | [003 §3](003.写者加锁与解锁-发布与回收.md) |
| 写者 | 等旧读者读完（阻塞式） | `synchronize_rcu()` | 登记一个"宽限期结束请叫醒我"的请求，`wait_for_completion()` 睡到宽限期结束；只能在可睡眠上下文调用 | [003 §4](003.写者加锁与解锁-发布与回收.md) |
| 写者 | 等旧读者读完（异步式） | `call_rcu(&old->rcu, cb)`<br>`kfree_rcu(old, rcu)` | 挂到本 CPU 的分段回调链表，宽限期结束后在 RCU 软中断里执行回调 | [003 §4-§5](003.写者加锁与解锁-发布与回收.md) |
| 写者 | 等已在途的回调跑完 | `rcu_barrier()` | 给每个 CPU 排一个 barrier 回调并等它们全执行；模块卸载前用 | [003 §5](003.写者加锁与解锁-发布与回收.md) |
| 可睡眠的读者 | 加锁 / 解锁 | `idx = srcu_read_lock(&ssp)`<br>`srcu_read_unlock(&ssp, idx)` | 本 CPU 的一对 `srcu_locks` / `srcu_unlocks` 计数器各加 1；读侧临界区里**可以睡眠** | [006 §1-§5](006.SRCU可睡眠RCU与停滞检测.md) |

两条最容易踩的规矩（出处见 [003 §7](003.写者加锁与解锁-发布与回收.md)）：

1. **普通 RCU 的读侧临界区里不能睡眠。** 不可抢占 RCU 连被抢占都不行；可抢占 RCU 可以被抢占，但不能主动阻塞。
2. **释放旧数据之前必须等宽限期。** `list_del_rcu()` 之后直接 `kfree()` 是错的，要接 `synchronize_rcu()` 或 `call_rcu()` / `kfree_rcu()`。

---

## 2. 多 CPU 多进程同时加锁，为什么不冲突

```
                 shared data (read only by readers)
                +---------+   +---------+
                | oldData |   | newData |
                +----+----+   +----+----+
                     |             |
     gp  ............|.............|.............  (one pointer, published by the writer)
                     |             |
     +---------------+-------------+---------------+--------------+
     |               |             |               |              |
  CPU0            CPU1          CPU2            CPU3        (any number of CPUs)
  task A          task B        idle            in user mode
  rcu_read_lock_nesting = 1     --              --            each task only touches
  preempt.count unchanged       --              --            a field of its OWN task_struct
                                                                  (no shared cache line)
```

> 图例速读: 四个 CPU 上四个执行流同时"持有" RCU 读锁。每个读者改的是**自己 task_struct 里的一个字段**（`rcu_read_lock_nesting`，或者不可抢占内核里的 `preempt.count`），正常运行时只有本核读写它，任务迁移时这条缓存行跟着任务走。所以读者的加锁不会产生任何核间一致性流量——这就是知乎文章说的"读线程不需要改任何一行内存"的准确含义：**不改共享内存，只改自己的私有状态**。读者从共享的 `gp` 读指针，读到的要么是 `oldData` 要么是 `newData`，两者都完整。对照与指令级证据见 [002 §5、§10](002.读者加锁与解锁-源码剖析.md)。

---

## 3. 目录

| 篇 | 回答的问题 | 主要图 |
| - | - | - |
| [001 RCU是什么-为什么要它](001.RCU是什么-为什么要它.md) | 传统读写锁在读多写少时输在哪；RCU 怎么把更新拆成"移除 + 等待 + 回收"；书的例子逐段讲；**知乎说法逐条核对** | 锁变量在核间弹跳、书图 1.21 重绘 |
| [002 读者加锁与解锁-源码剖析](002.读者加锁与解锁-源码剖析.md) | `rcu_read_lock()` / `rcu_read_unlock()` 的两种实现；arm64 上落到哪几条指令；临界区里能做什么 | 多 CPU 私有计数器、解锁慢路径、发布-订阅的访存顺序 |
| [003 写者加锁与解锁-发布与回收](003.写者加锁与解锁-发布与回收.md) | 为什么没有 `rcu_write_lock()`；`rcu_assign_pointer()`、`synchronize_rcu()`、`call_rcu()`、`kfree_rcu()`、`rcu_barrier()` 各做什么 | 写者六步流程、回调何时执行 |
| [004 宽限期与静止状态](004.宽限期与静止状态-多CPU如何等到读者读完.md) | **多 CPU 时写者怎么知道所有读者都读完了**：QS 从哪里上报、`rcu_node` 树怎么把位图一层层清干净、宽限期状态机、被抢占的读者怎么办 | 四核宽限期时序、书图 1.22 / 1.23 重绘、状态机 |
| [005 RCU链表与内核实战案例](005.RCU链表与内核实战案例.md) | 链表的增删改查怎么配合 RCU；`anon_vma`、OOM 选进程两个内核案例在 7.1.3 的现状 | 链表增删时指针怎么接 |
| [006 SRCU可睡眠RCU与停滞检测](006.SRCU可睡眠RCU与停滞检测.md) | 要在读侧临界区里睡眠怎么办（SRCU）；宽限期迟迟不结束怎么查（stall） | SRCU 两套计数器翻转、停滞检测调用链 |

---

## 4. 术语表

| 术语 | 含义 | 首次展开处 |
| - | - | - |
| **读侧临界区**（read-side critical section） | `rcu_read_lock()` 到 `rcu_read_unlock()` 之间的代码。v5.0 起，关抢占、关软中断、关中断的区间也算读侧临界区 | [002 §8](002.读者加锁与解锁-源码剖析.md) |
| **宽限期**（Grace Period，GP） | 这样一段时间：在它开始之前就已存在的读侧临界区，到它结束时全部都已经结束 | [004 §1](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| **静止状态**（Quiescent State，QS） | CPU 不在任何读侧临界区里的时刻，例如一次上下文切换 | [004 §2](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| **扩展静止状态**（Extended Quiescent State，EQS） | 整段都不在内核读侧临界区里的状态：用户态、idle | [004 §2](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| **发布 / 订阅**（publish / subscribe） | 写者用 `rcu_assign_pointer()` 发布指针，读者用 `rcu_dereference()` 订阅 | [003 §3](003.写者加锁与解锁-发布与回收.md) |
| **移除 / 回收**（removal / reclamation） | 移除：让新读者再也拿不到旧数据的指针；回收：释放旧数据 | [001 §2](001.RCU是什么-为什么要它.md) |
| **回调**（callback） | `call_rcu()` 登记的函数，宽限期结束后由 RCU 在软中断里调用，通常就是 `kfree()` | [003 §5](003.写者加锁与解锁-发布与回收.md) |
| **可抢占 RCU**（`CONFIG_PREEMPT_RCU`） | 读侧临界区允许被抢占的 RCU 实现；arm64 defconfig 的 `CONFIG_PREEMPT=y` 会选中它 | [002 §4](002.读者加锁与解锁-源码剖析.md) |
| **`rcu_node` 树** | 把 CPU 分组、逐级合并静止状态报告的树，用来避免所有 CPU 争同一把锁 | [004 §5](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| **SRCU**（Sleepable RCU） | 读侧临界区里可以睡眠的 RCU，代价是读者真的要改计数器 | [006 §1](006.SRCU可睡眠RCU与停滞检测.md) |

---

## 5. 核心资料（原文摘录）

英文原句后括号内为译文；出处为 7.1.3 源码或内核文档的 `file:line`。

| 原文摘录 | 说明 | 出处 |
| - | - | - |
| "RCU is a synchronization mechanism that was added to the Linux kernel during the 2.5 development effort that is optimized for read-mostly situations."（RCU 是在 2.5 开发期间加入 Linux 内核的一种同步机制，针对读多场景做了优化。） | RCU 的定位与出生时间，与书 1.10.2 的说法一致 | [Documentation/RCU/whatisRCU.rst:30-32](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/RCU/whatisRCU.rst) |
| "The basic idea behind RCU is to split updates into "removal" and "reclamation" phases."（RCU 的基本思路是把更新拆成"移除"和"回收"两个阶段。） | 整个 RCU 的设计起点 | [Documentation/RCU/whatisRCU.rst:79-82](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/RCU/whatisRCU.rst) |
| "So where is rcu_write_lock()?  It does not exist, as there is no way for writers to lock out RCU readers."（那么 rcu_write_lock() 在哪里？它并不存在，因为写者没有办法把 RCU 读者挡在外面。） | "写者怎么加锁"的直接回答 | [include/linux/rcupdate.h:844-846](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/rcupdate.h) |
| "Preemptible RCU implementation for rcu_read_lock(). Just increment ->rcu_read_lock_nesting, shared state will be updated if we block."（rcu_read_lock() 的可抢占 RCU 实现。只是把 ->rcu_read_lock_nesting 加一，共享状态等我们阻塞时才会更新。） | 读者"加锁"的全部内容 | [kernel/rcu/tree_plugin.h:408-410](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/rcu/tree_plugin.h) |
| "When synchronize_rcu() is invoked on one CPU while other CPUs are within RCU read-side critical sections, then the synchronize_rcu() is guaranteed to block until after all the other CPUs exit their critical sections."（当某个 CPU 调用 synchronize_rcu() 时，如果其他 CPU 正处于 RCU 读侧临界区内，那么 synchronize_rcu() 保证阻塞到所有那些 CPU 退出其临界区之后。） | 写者"等"的语义 | [include/linux/rcupdate.h:791-794](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/rcupdate.h) |
| "Control will return to the caller some time after a full grace period has elapsed, in other words after all currently executing RCU read-side critical sections have completed."（控制权会在一个完整宽限期过去之后的某个时刻返回给调用者，换句话说，是在所有当前正在执行的 RCU 读侧临界区都结束之后。） | `synchronize_rcu()` 返回的时刻 | [kernel/rcu/tree.c:3314-3316](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/rcu/tree.c) |
| "Note a quiescent state for PREEMPTION=n.  Because we do not need to know how many quiescent states passed, just if there was at least one since the start of the grace period, this just sets a flag."（为 PREEMPTION=n 记一次静止状态。因为我们不需要知道过去了多少次静止状态，只需要知道自宽限期开始以来是否至少有过一次，所以这里只是置一个标志。） | 为什么上报 QS 这么便宜 | [kernel/rcu/tree_plugin.h:944-949](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/rcu/tree_plugin.h) |
| "Wait for a grace period to elapse.  But it is illegal to invoke synchronize_rcu() from within an RCU read-side critical section.  Therefore, any legal call to synchronize_rcu() is a quiescent state, and so on a UP system, synchronize_rcu() need do nothing, other than let the polled APIs know that another grace period elapsed."（等待一个宽限期过去。但在 RCU 读侧临界区内调用 synchronize_rcu() 是非法的。因此，任何合法的 synchronize_rcu() 调用本身就处在静止状态，所以在单处理器系统上 synchronize_rcu() 什么都不用做，只需让轮询类 API 知道又过去了一个宽限期。） | 单核上宽限期的本质 | [kernel/rcu/tiny.c:130-135](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/rcu/tiny.c) |
| "Note that the caller is not permitted to immediately free the newly deleted entry.  Instead, either synchronize_rcu() or call_rcu() must be used to defer freeing until an RCU grace period has elapsed."（注意，调用者不允许立刻释放刚删除的条目。必须改用 synchronize_rcu() 或 call_rcu() 把释放推迟到一个 RCU 宽限期过去之后。） | 删除之后不能马上释放 | [include/linux/rculist.h:171-174](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/rculist.h) |
| "This delays freeing the SLAB page by a grace period, it does _NOT_ delay object freeing."（它推迟的是一个宽限期后才释放 SLAB 页，并不推迟对象的释放。） | `SLAB_TYPESAFE_BY_RCU` 保证的是内存类型不变，不是对象内容不变 | [include/linux/slab.h:106-107](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/slab.h) |

书的定义（中文原文，出处为 1.10.2 节）：

- 宽限期：“GP有生命周期，有开始和结束之分。从GP开始算起，如果所有处于读者临界区的CPU都离开了临界区，也就是都至少经历了一次QS，那么认为一个GP可以结束了。”
- 静止状态：“在不支持抢占的RCU实现中，只要检测到CPU有上下文切换，就可以知道离开了读者临界区。”注意书里加了"在不支持抢占的RCU实现中"这个前提，可抢占 RCU 下这句话不成立，见 [004 §2](004.宽限期与静止状态-多CPU如何等到读者读完.md)。

---

## 6. 书章首 RCU 面试题索引

《Run Linux Kernel (2nd Edition) Volume 2》第 1 章章首"本章高频面试题"里与 RCU 相关的题，对应到本系列的小节：

| 题号 | 题目 | 答案所在 |
| - | - | - |
| 27 | RCU相比读写锁有哪些优势？ | [001 §1](001.RCU是什么-为什么要它.md) |
| 28 | 请解释静止状态和宽限期。 | [004 §1-§2](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| 29 | 请简述RCU实现的基本原理。 | [001 §2](001.RCU是什么-为什么要它.md)、[002](002.读者加锁与解锁-源码剖析.md)、[003](003.写者加锁与解锁-发布与回收.md) |
| 30 | 在大型系统中，经典RCU遇到了什么问题？Tree RCU又是如何解决该问题的？ | [004 §5](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| 31 | 为什么要使用ULONG_CMP_GE()和ULONG_CMP_LT()宏来比较两个数的大小，而不直接使用大于号或者小于号来比较？ | [004 §6.3](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| 32 | 请简述一个宽限期的生命周期及其状态机的变化。 | [004 §6](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| 33 | 请阐述原子操作、自旋锁、信号量、互斥锁以及RCU的特点和使用规则。 | 本文 §1 速查表；RCU 部分的规则见 [003 §7](003.写者加锁与解锁-发布与回收.md) |
| 34 | 在KSM中扫描某个VMA以寻找有效的匿名页面时，假设此VMA恰巧被其他CPU销毁了，会不会有问题呢？ | 不在本篇范围；同一类"拿指针的一方要防对象被释放"的问题，可对照 [005 §5](005.RCU链表与内核实战案例.md) 的 anon_vma 案例 |
| 36 | 在mm/rmap.c文件中的page_get_anon_vma()函数中，为什么要使用rcu_read_lock()函数？什么时候注册RCU回调函数呢？ | [005 §5](005.RCU链表与内核实战案例.md) |
| 37 | 在mm/oom_kill.c的select_bad_process()函数中，为什么要使用rcu_read_lock()函数？什么时候注册RCU回调函数呢？ | [005 §6](005.RCU链表与内核实战案例.md) |

---

## 7. 阅读前须知

**关于"锁"字。** 系列名称沿用"RCU 锁"的说法，但读完全篇会发现：读者那边没有锁（只有私有计数），写者那边 RCU 也不提供锁（写者自己互斥）。RCU 提供的是一套"**什么时候释放旧数据才安全**"的协定。内核源码注释对这一点的原话见 §5 第三条。

**书与 7.1.3 的差异一览**（细节在各篇）：

| 项目 | 书（Linux 5.0） | 7.1.3 | 所在小节 |
| - | - | - | - |
| slab 标志名 | `SLAB_DESTROY_BY_RCU` | `SLAB_TYPESAFE_BY_RCU` | [005 §5](005.RCU链表与内核实战案例.md) |
| 由页取 anon_vma 的函数 | `page_get_anon_vma()` | `folio_get_anon_vma()` | [005 §5](005.RCU链表与内核实战案例.md) |
| `vmap_area` 用 RCU 链表释放 | `list_del_rcu()` + `kfree_rcu()` | 该做法已不存在，空闲区改由自旋锁加红黑树管理 | [005 §7](005.RCU链表与内核实战案例.md) |
| 停滞检测的调用链 | `rcu_check_callbacks()` | `rcu_sched_clock_irq()` 直接调 `rcu_pending()` | [006 §7](006.SRCU可睡眠RCU与停滞检测.md) |
| 图 1.23 的层号 | 叶子层标 Level0、根标 Level1 | `rcu_node.level` 相反：根是 0，叶子层编号最大 | [004 §5](004.宽限期与静止状态-多CPU如何等到读者读完.md) |
| 书 1.10.1 示例模块 | 两处缺分号、线程函数返回类型不符 | 正确写法见该小节 | [001 §4](001.RCU是什么-为什么要它.md) |

**图的体例。** 所有图框内只用 ASCII，每张图下面紧跟 `> 图例速读:` 用中文解释。书的原图放在 `imgs/` 下，与 ASCII 重绘图并排，便于对照。

**版本事实的边界。** 本系列只依据 7.1.3 源码、内核自带文档和上面这份 epub。知乎文章属于作者的叙述，凡本系列三份来源里找不到佐证的说法（例如社区对 RCU 的争议经过），一律标注"未核实"，不作为结论使用。

---

## 8. 复核记录

| 日期 | 检查项 | 结果 |
| - | - | - |
| 2026-12-07 | ASCII 图检查器（`.agents/skills/ascii-diagram-align/scripts/check_ascii_diagrams.py`） | 全部文件 0 issue |
| 2026-12-07 | 代码块逐块核对（每个 ```c 块与 7.1.3 源码按行号逐行比对，含制表符） | 全部一致 |
| 2026-12-07 | 相对链接目标存在性 | 全部可达 |
