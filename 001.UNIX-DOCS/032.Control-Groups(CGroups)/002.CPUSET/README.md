# CPUSET：cpuset 控制器源码走读（Linux 7.1.3）

> 源码树：`000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3`，所有 `文件:行号` 逐条核实，代码块原样取自该树（行尾的 `// ←` 为本文标注）。
> 本文回答五个问题：**`cpuset.cpus` / `cpuset.mems` 写进去之后内核做了什么**、**`effective` 掩码是怎么推导出来的**、**进程迁入时亲和性怎么切换**、**cpuset 树怎么变成调度域**、**partition（独占 CPU）的状态机怎么运转**。
> 前置阅读：[README](../README.md)（概念）｜[009.CGroup核心机制深挖.md](../009.CGroup核心机制深挖.md)（css、`cgroup.procs` 的 attach 事务）｜[004.CGroup如何影响CPU调度.md](../004.CGroup如何影响CPU调度.md) §5（cpuset 在 CPU 调度里的位置）。
> 平台说明：cpuset 的代码在 `kernel/cgroup/cpuset.c`，与体系结构无关，正文走读通用；实例以 Arm AGI CPU 为主，EPYC 9996 作 NUMA 对照，Cortex-A725 + A520 的异构场景放在附录。

---

## 0. 结论速览

| 操作 | kernfs 回调 | 核心处理 | 最终落到哪里 |
|---|---|---|---|
| 写 `cpuset.cpus` | `cpuset_write_resmask()` kernel/cgroup/cpuset.c:3217 | `update_cpumask()` → `update_cpumasks_hier()`（kernel/cgroup/cpuset.c:2392、kernel/cgroup/cpuset.c:2087） | 每个任务的 `cpus_ptr`，经 `set_cpus_allowed_ptr()` kernel/sched/core.c:3175 |
| 写 `cpuset.mems` | `cpuset_write_resmask()` kernel/cgroup/cpuset.c:3217 | `update_nodemask()` → `update_nodemasks_hier()`（kernel/cgroup/cpuset.c:2739、kernel/cgroup/cpuset.c:2683） | 每个任务的 `mems_allowed` 与 mempolicy，经 `cpuset_change_task_nodemask()` kernel/cgroup/cpuset.c:2592 |
| 写 `cpuset.cpus.partition` | `cpuset_partition_write()` kernel/cgroup/cpuset.c:3342 | `update_prstate()` kernel/cgroup/cpuset.c:2848 | `partition_root_state`、父组的 effective 掩码、调度域 |
| 把进程写入 `cgroup.procs` | css 回调 `cpuset_can_attach()` / `cpuset_attach()`（kernel/cgroup/cpuset.c:2992、kernel/cgroup/cpuset.c:3130） | `cpuset_attach_task()` kernel/cgroup/cpuset.c:3111 | 任务的 `cpus_ptr`、`mems_allowed` |
| CPU 上下线 | 热插拔回调 `cpuset_update_active_cpus()` kernel/cgroup/cpuset.c:3969 | `cpuset_handle_hotplug()` kernel/cgroup/cpuset.c:3862 | 整棵树的 effective 掩码、任务亲和性、调度域 |

```text
+----------------------------------------------------------------------------------+
|  user space writes a file                                                        |
|----------------------------------------------------------------------------------|
|  echo 0-95     > A/cpuset.cpus            -> cpuset_write_resmask                |
|  echo 1        > A/cpuset.mems            -> cpuset_write_resmask                |
|  echo isolated > A/cpuset.cpus.partition  -> cpuset_partition_write              |
|  echo PID      > A/cgroup.procs           -> cpuset_can_attach / cpuset_attach   |
+----------------------------------+-----------------------------------------------+
                                   |
                                   v
+----------------------------------------------------------------------------------+
|  struct cpuset (kernel/cgroup/cpuset-internal.h:75)                              |
|    cpus_allowed / mems_allowed          configured: what the user wrote          |
|    effective_cpus / effective_mems      what the tasks really get                |
|    exclusive_cpus / effective_xcpus    CPUs reserved for a partition             |
|    partition_root_state                 member / root / isolated / invalid       |
+----------------------------------+-----------------------------------------------+
                                   |
                                   v
+----------------------------------------------------------------------------------+
|  task_struct (include/linux/sched.h)                                             |
|    cpus_ptr (925)      -> scheduler decides where a task may run                 |
|    mems_allowed (1323) -> page allocator decides where memory may come from      |
+----------------------------------------------------------------------------------+
```

> 图例速读：上半框是用户态的四种写操作与它们各自落到的 kernfs 回调。中间框是一个 cpuset 保存的状态——"配置掩码"是用户写进文件的值，"effective 掩码"是任务实际拿到的值，两者可以不同。下半框是状态最终作用到的任务字段：`cpus_ptr` 决定任务能上哪些 CPU，`mems_allowed` 决定能在哪些 NUMA 节点分配内存。

---

## 1. cpuset 是什么

内核文档的定义：

> The "cpuset" controller provides a mechanism for constraining the CPU and memory node placement of tasks to only the resources specified in the cpuset interface files in a task's current cgroup.（"cpuset" 控制器提供一种机制，把任务的 CPU 与内存节点放置限制在该任务当前 cgroup 的 cpuset 接口文件所指定的资源之内。）（[Documentation/admin-guide/cgroup-v2.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst>) "Cpuset" 一节，第 2442–2444 行）

> Cpusets provide a mechanism for assigning a set of CPUs and Memory Nodes to a set of tasks.（cpuset 提供一种机制，把一组 CPU 和一组内存节点分配给一组任务。）（[Documentation/admin-guide/cgroup-v1/cpusets.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cpusets.rst>) "1.1 What are cpusets ?" 一节，第 43–44 行）

一句话：**cpuset 给一组任务划两块地——能在哪些 CPU 上跑（`cpuset.cpus`），能在哪些内存节点上分配（`cpuset.mems`）**。CPU 权重（`cpu.weight`）和带宽（`cpu.max`）决定"在这块地里占多少时间"，cpuset 决定"这块地在哪里"。

cpuset 在控制器表里的登记项：

```c
/* kernel/cgroup/cpuset.c:3657 完整定义 */
struct cgroup_subsys cpuset_cgrp_subsys = {
	.css_alloc	= cpuset_css_alloc,
	.css_online	= cpuset_css_online,
	.css_offline	= cpuset_css_offline,
	.css_killed	= cpuset_css_killed,
	.css_free	= cpuset_css_free,
	.can_attach	= cpuset_can_attach,
	.cancel_attach	= cpuset_cancel_attach,
	.attach		= cpuset_attach,
	.bind		= cpuset_bind,
	.can_fork	= cpuset_can_fork,
	.cancel_fork	= cpuset_cancel_fork,
	.fork		= cpuset_fork,
#ifdef CONFIG_CPUSETS_V1
	.legacy_cftypes	= cpuset1_files,   // ← v1 接口文件表（需 CONFIG_CPUSETS_V1）
#endif
	.dfl_cftypes	= dfl_files,   // ← v2 接口文件表 dfl_files
	.early_init	= true,   // ← 启动早期即初始化
	.threaded	= true,   // ← 线程级控制器：可进 threaded 子树
};
```

三点值得注意：

- `.threaded = true`：cpuset 是线程级控制器，可以在 threaded 子树里按线程设置（写 `cgroup.threads`），这是"同一进程的不同线程绑不同 CPU 集合"的正规做法。
- `.early_init = true`：`top_cpuset` 在启动早期就存在，根 cgroup 的任务从一开始就挂在它上面。
- 回调多：`can_attach`/`attach`/`can_fork`/`fork` 都在——cpuset 是少数深度介入进程迁移与 fork 的控制器，原因见 §4。

---

## 2. 数据结构

### 2.1 `struct cpuset`：配置值与生效值分开存

```c
/* kernel/cgroup/cpuset-internal.h:75 节选（后续字段见下表） */
struct cpuset {
	struct cgroup_subsys_state css;

	unsigned long flags;		/* "unsigned long" so bitops work */

	/*
	 * On default hierarchy:   // ← 配置掩码：只能由写 cpuset.cpus / cpuset.mems 改变，不受父组限制
	 *
	 * The user-configured masks can only be changed by writing to
	 * cpuset.cpus and cpuset.mems, and won't be limited by the
	 * parent masks.
	 *
	 * The effective masks is the real masks that apply to the tasks   // ← 生效掩码：任务实际使用的
	 * in the cpuset. They may be changed if the configured masks are
	 * changed or hotplug happens.
	 *
	 * effective_mask == configured_mask & parent's effective_mask,
	 * and if it ends up empty, it will inherit the parent's mask.
	 *
	 *
	 * On legacy hierarchy:
	 *
	 * The user-configured masks are always the same with effective masks.
	 */

	/* user-configured CPUs and Memory Nodes allow to tasks */
	cpumask_var_t cpus_allowed;   // ← 用户请求的 CPU
	nodemask_t mems_allowed;

	/* effective CPUs and Memory Nodes allow to tasks */
	cpumask_var_t effective_cpus;   // ← 实际拿到的 CPU
	nodemask_t effective_mems;

	/*
	 * Exclusive CPUs dedicated to current cgroup (default hierarchy only)
	 *
	 * The effective_cpus of a valid partition root comes solely from its
	 * effective_xcpus and some of the effective_xcpus may be distributed
	 * to sub-partitions below & hence excluded from its effective_cpus.
	 * For a valid partition root, its effective_cpus have no relationship
	 * with cpus_allowed unless its exclusive_cpus isn't set.
	 *
	 * This value will only be set if either exclusive_cpus is set or
	 * when this cpuset becomes a local partition root.
	 */
	cpumask_var_t effective_xcpus;

	/*
	 * Exclusive CPUs as requested by the user (default hierarchy only)
	 *
	 * Its value is independent of cpus_allowed and designates the set of
	 * CPUs that can be granted to the current cpuset or its children when
	 * it becomes a valid partition root. The effective set of exclusive
	 * CPUs granted (effective_xcpus) depends on whether those exclusive
	 * CPUs are passed down by its ancestors and not yet taken up by
	 * another sibling partition root along the way.
	 *
	 * If its value isn't set, it defaults to cpus_allowed.
	 */
	cpumask_var_t exclusive_cpus;
```

源码注释里已经写明了推导规则：`effective_mask == configured_mask & parent's effective_mask`，交集为空时继承父组的掩码（kernel/cgroup/cpuset-internal.h:91–92）。

134 行之后与本篇相关的字段：

| 字段 | 行号 | 含义 |
|---|---|---|
| `old_mems_allowed` | kernel/cgroup/cpuset-internal.h:146 | 任务迁入或改 `cpuset.mems` 之前的节点集合，`memory_migrate` 迁移页时作为起点 |
| `attach_in_progress` | kernel/cgroup/cpuset-internal.h:152 | 正在迁入任务；非零时 `validate_change()` 拒绝把 cpus/mems 清空 |
| `partition_root_state` | kernel/cgroup/cpuset-internal.h:155 | 分区状态，取值见 §8 |
| `remote_partition` | kernel/cgroup/cpuset-internal.h:162 | 是否为远程分区（父组不是分区根） |
| `prs_err` | kernel/cgroup/cpuset-internal.h:179 | 分区失效的原因码，`cpuset.cpus.partition` 读出 `root invalid (<原因>)` 时用它 |

### 2.2 标志位

```c
/* kernel/cgroup/cpuset-internal.h:45 完整定义 */
	CS_MEMORY_MIGRATE,
	CS_SCHED_LOAD_BALANCE,
	CS_SPREAD_PAGE,
	CS_SPREAD_SLAB,
} cpuset_flagbits_t;

/* The various types of files and directories in a cpuset file system */

typedef enum {
```

v2 里起作用的主要是 `CS_CPU_EXCLUSIVE`（成为分区时自动置位，见 §8）和 `CS_SCHED_LOAD_BALANCE`（分区是否参与负载均衡）；其余几个（`mem_exclusive`、`mem_hardwall`、`memory_migrate`、两个 `spread`）是 v1 的开关文件，v2 没有对应接口。

### 2.3 任务侧的字段

```c
/* include/linux/sched.h:925 (节选) */
	const cpumask_t			*cpus_ptr;
	cpumask_t			*user_cpus_ptr;
	cpumask_t			cpus_mask;
```

```c
/* include/linux/sched.h:1323 (节选) */
	nodemask_t			mems_allowed;
	/* Sequence number to catch updates: */
	seqcount_spinlock_t		mems_allowed_seq;
```

- `cpus_ptr`：调度器实际读取的亲和掩码；通常指向 `cpus_mask`，迁移期间可以暂时指向别的掩码。
- `user_cpus_ptr`：用户用 `sched_setaffinity()` 请求的掩码（没有请求过时为 NULL）。cpuset 给的掩码要再和它求交集——见 §3.5 的 `__set_cpus_allowed_ptr()`。
- `mems_allowed`：允许分配内存的节点集合；`include/linux/cpuset.h:84` 把 `cpuset_current_mems_allowed` 定义成 `current->mems_allowed`。
- `mempolicy`（include/linux/sched.h:1363）：任务的 NUMA 策略，cpuset 改 `mems_allowed` 时要跟着重绑（§5）。

---

## 3. 写 `cpuset.cpus`：从 kernfs 回调到任务的 `cpus_ptr`

### 3.1 接口文件表

v2 的九个文件定义在 `dfl_files[]`（kernel/cgroup/cpuset.c:3371）：

| 文件 | 读写 | 出现位置 | 回调 |
|---|---|---|---|
| `cpuset.cpus` | 读写 | 非根组 | `cpuset_write_resmask()` |
| `cpuset.mems` | 读写 | 非根组 | `cpuset_write_resmask()` |
| `cpuset.cpus.effective` | 只读 | 所有组 | `cpuset_common_seq_show()` |
| `cpuset.mems.effective` | 只读 | 所有组 | `cpuset_common_seq_show()` |
| `cpuset.cpus.partition` | 读写 | 非根组 | `cpuset_partition_write()` |
| `cpuset.cpus.exclusive` | 读写 | 非根组 | `cpuset_write_resmask()` |
| `cpuset.cpus.exclusive.effective` | 只读 | 非根组 | `cpuset_common_seq_show()` |
| `cpuset.cpus.subpartitions` | 只读 | 仅根组（调试） | `cpuset_common_seq_show()` |
| `cpuset.cpus.isolated` | 只读 | 仅根组 | `cpuset_common_seq_show()` |

### 3.2 入口：`cpuset_write_resmask()`

`cpus`、`mems`、`cpus.exclusive` 三个文件共用一个写回调，靠 `of_cft(of)->private` 区分：

```c
/* kernel/cgroup/cpuset.c:3217 完整函数体 */
ssize_t cpuset_write_resmask(struct kernfs_open_file *of,
				    char *buf, size_t nbytes, loff_t off)
{
	struct cpuset *cs = css_cs(of_css(of));
	struct cpuset *trialcs;
	int retval = -ENODEV;

	/* root is read-only */
	if (cs == &top_cpuset)   // ← 根 cgroup 只读
		return -EACCES;

	buf = strstrip(buf);
	cpuset_full_lock();
	if (!is_cpuset_online(cs))
		goto out_unlock;

	trialcs = dup_or_alloc_cpuset(cs);   // ← 复制一份 cpuset 用于试算
	if (!trialcs) {
		retval = -ENOMEM;
		goto out_unlock;
	}

	switch (of_cft(of)->private) {
	case FILE_CPULIST:   // ← 按文件类型分派
		retval = update_cpumask(cs, trialcs, buf);
		break;
	case FILE_EXCLUSIVE_CPULIST:
		retval = update_exclusive_cpumask(cs, trialcs, buf);
		break;
	case FILE_MEMLIST:
		retval = update_nodemask(cs, trialcs, buf);
		break;
	default:
		retval = -EINVAL;
		break;
	}

	free_cpuset(trialcs);
out_unlock:
	cpuset_update_sd_hk_unlock();   // ← 必要时重建调度域、更新 housekeeping
	if (of_cft(of)->private == FILE_MEMLIST)
		schedule_flush_migrate_mm();
	return retval ?: nbytes;
}
```

"试算"是 cpuset 的固定套路：先把当前 cpuset 复制成 `trialcs`，在副本上解析、校验，全部通过后才写回真正的 cpuset。

### 3.3 `update_cpumask()`：解析、校验、落盘

```c
/* kernel/cgroup/cpuset.c:2392 完整函数体 */
static int update_cpumask(struct cpuset *cs, struct cpuset *trialcs,
			  const char *buf)
{
	int retval;
	struct tmpmasks tmp;
	bool force = false;
	int old_prs = cs->partition_root_state;

	retval = parse_cpuset_cpulist(buf, trialcs->cpus_allowed);   // ← 解析用户写的 CPU 列表
	if (retval < 0)
		return retval;

	/* Nothing to do if the cpus didn't change */
	if (cpumask_equal(cs->cpus_allowed, trialcs->cpus_allowed))
		return 0;

	compute_trialcs_excpus(trialcs, cs);   // ← 独占 CPU 的试算
	trialcs->prs_err = PERR_NONE;

	retval = validate_change(cs, trialcs);   // ← 校验（父组约束、兄弟组冲突）
	if (retval < 0)
		return retval;

	if (alloc_tmpmasks(&tmp))
		return -ENOMEM;

	/*
	 * Check all the descendants in update_cpumasks_hier() if
	 * effective_xcpus is to be changed.
	 */
	force = !cpumask_equal(cs->effective_xcpus, trialcs->effective_xcpus);

	partition_cpus_change(cs, trialcs, &tmp);

	spin_lock_irq(&callback_lock);
	cpumask_copy(cs->cpus_allowed, trialcs->cpus_allowed);
	cpumask_copy(cs->effective_xcpus, trialcs->effective_xcpus);
	if ((old_prs > 0) && !is_partition_valid(cs))
		reset_partition_data(cs);
	spin_unlock_irq(&callback_lock);

	/* effective_cpus/effective_xcpus will be updated here */
	update_cpumasks_hier(cs, &tmp, force);   // ← 自上而下重算整棵子树的 effective 掩码

	/* Update CS_SCHED_LOAD_BALANCE and/or sched_domains, if necessary */
	if (cs->partition_root_state)
		update_partition_sd_lb(cs, old_prs);

	free_tmpmasks(&tmp);
	return retval;
}
```

### 3.4 `update_cpumasks_hier()`：effective 的自上而下重算

普通（非分区）cpuset 的生效掩码只有一行：

```c
/* kernel/cgroup/cpuset.c:1091 完整函数体 */
static void compute_effective_cpumask(struct cpumask *new_cpus,
				      struct cpuset *cs, struct cpuset *parent)
{
	cpumask_and(new_cpus, cs->cpus_allowed, parent->effective_cpus);   // ← 本组配置掩码 ∩ 父组生效掩码
}
```

把这条规则套到整棵子树上的是 `update_cpumasks_hier()`，它对本组及其所有后代做先序遍历：

```c
/* kernel/cgroup/cpuset.c:2087 完整函数体 */
static void update_cpumasks_hier(struct cpuset *cs, struct tmpmasks *tmp,
				 bool force)
{
	struct cpuset *cp;
	struct cgroup_subsys_state *pos_css;
	int old_prs, new_prs;

	rcu_read_lock();
	cpuset_for_each_descendant_pre(cp, pos_css, cs) {
		struct cpuset *parent = parent_cs(cp);
		bool remote = is_remote_partition(cp);
		bool update_parent = false;

		old_prs = new_prs = cp->partition_root_state;

		/*
		 * For child remote partition root (!= cs), we need to call
		 * remote_cpus_update() if effective_xcpus will be changed.
		 * Otherwise, we can skip the whole subtree.
		 *
		 * remote_cpus_update() will reuse tmp->new_cpus only after
		 * its value is being processed.
		 */
		if (remote && (cp != cs)) {
			compute_excpus(cp, tmp->new_cpus);
			if (cpumask_equal(cp->effective_xcpus, tmp->new_cpus)) {
				pos_css = css_rightmost_descendant(pos_css);
				continue;
			}
			rcu_read_unlock();
			remote_cpus_update(cp, NULL, tmp->new_cpus, tmp);
			rcu_read_lock();

			/* Remote partition may be invalidated */
			new_prs = cp->partition_root_state;
			remote = (new_prs == old_prs);
		}

		if (remote || (is_partition_valid(parent) && is_partition_valid(cp)))
			compute_partition_effective_cpumask(cp, tmp->new_cpus);   // ← 分区根走另一条规则（§8）
		else
			compute_effective_cpumask(tmp->new_cpus, cp, parent);   // ← 普通组：与父组生效掩码求交

		if (remote)
			goto get_css;	/* Ready to update cpuset data */

		/*
		 * A partition with no effective_cpus is allowed as long as
		 * there is no task associated with it. Call
		 * update_parent_effective_cpumask() to check it.
		 */
		if (is_partition_valid(cp) && cpumask_empty(tmp->new_cpus)) {
			update_parent = true;
			goto update_parent_effective;
		}

		/*
		 * If it becomes empty, inherit the effective mask of the
		 * parent, which is guaranteed to have some CPUs unless
		 * it is a partition root that has explicitly distributed
		 * out all its CPUs.
		 */
		if (is_in_v2_mode() && !remote && cpumask_empty(tmp->new_cpus))   // ← 交集为空
			cpumask_copy(tmp->new_cpus, parent->effective_cpus);   // ← 继承父组的生效掩码

		/*
		 * Skip the whole subtree if
		 * 1) the cpumask remains the same,
		 * 2) has no partition root state,
		 * 3) force flag not set, and
		 * 4) for v2 load balance state same as its parent.
		 */
		if (!cp->partition_root_state && !force &&
		    cpumask_equal(tmp->new_cpus, cp->effective_cpus) &&
		    (!cpuset_v2() ||
		    (is_sched_load_balance(parent) == is_sched_load_balance(cp)))) {
			pos_css = css_rightmost_descendant(pos_css);   // ← 掩码没变就跳过整棵子树
			continue;
		}

update_parent_effective:
		/*
		 * update_parent_effective_cpumask() should have been called
		 * for cs already in update_cpumask(). We should also call
		 * cpuset_update_tasks_cpumask() again for tasks in the parent
		 * cpuset if the parent's effective_cpus changes.
		 */
		if ((cp != cs) && old_prs) {
			switch (parent->partition_root_state) {
			case PRS_ROOT:
			case PRS_ISOLATED:
				update_parent = true;
				break;

			default:
				/*
				 * When parent is not a partition root or is
				 * invalid, child partition roots become
				 * invalid too.
				 */
				if (is_partition_valid(cp))
					new_prs = -cp->partition_root_state;
				WRITE_ONCE(cp->prs_err,
					   is_partition_invalid(parent)
					   ? PERR_INVPARENT : PERR_NOTPART);
				break;
			}
		}
get_css:
		if (!css_tryget_online(&cp->css))
			continue;
		rcu_read_unlock();

		if (update_parent) {
			update_parent_effective_cpumask(cp, partcmd_update, NULL, tmp);
			/*
			 * The cpuset partition_root_state may become
			 * invalid. Capture it.
			 */
			new_prs = cp->partition_root_state;
		}

		spin_lock_irq(&callback_lock);
		cpumask_copy(cp->effective_cpus, tmp->new_cpus);
		cp->partition_root_state = new_prs;
		/*
		 * Need to compute effective_xcpus if either exclusive_cpus
		 * is non-empty or it is a valid partition root.
		 */
		if ((new_prs > 0) || !cpumask_empty(cp->exclusive_cpus))
			compute_excpus(cp, cp->effective_xcpus);
		if (new_prs <= 0)
			reset_partition_data(cp);
		spin_unlock_irq(&callback_lock);

		notify_partition_change(cp, old_prs);

		WARN_ON(!is_in_v2_mode() &&
			!cpumask_equal(cp->cpus_allowed, cp->effective_cpus));

		cpuset_update_tasks_cpumask(cp, tmp->new_cpus);   // ← 把新的生效掩码推给组里的每个任务

		/*
		 * On default hierarchy, inherit the CS_SCHED_LOAD_BALANCE
		 * from parent if current cpuset isn't a valid partition root
		 * and their load balance states differ.
		 */
		if (cpuset_v2() && !is_partition_valid(cp) &&
		    (is_sched_load_balance(parent) != is_sched_load_balance(cp))) {
			if (is_sched_load_balance(parent))
				set_bit(CS_SCHED_LOAD_BALANCE, &cp->flags);
			else
				clear_bit(CS_SCHED_LOAD_BALANCE, &cp->flags);
		}

		/*
		 * On legacy hierarchy, if the effective cpumask of any non-
		 * empty cpuset is changed, we need to rebuild sched domains.
		 * On default hierarchy, the cpuset needs to be a partition
		 * root as well.
		 */
		if (!cpumask_empty(cp->cpus_allowed) &&
		    is_sched_load_balance(cp) &&
		   (!cpuset_v2() || is_partition_valid(cp)))
			cpuset_force_rebuild();

		rcu_read_lock();
		css_put(&cp->css);
	}
	rcu_read_unlock();
}
```

三条要点：

1. **先序遍历**保证父组先于子组更新——子组的生效掩码要用父组的新值。
2. **空集回退**：用户给的 CPU 与父组给的没有交集时，本组的生效掩码等于父组的生效掩码，而不是空集。任务不会因为一次写错而无处可跑。
3. **剪枝**：掩码没变且不是分区的子树整棵跳过，大树上改一个叶子不会牵动全局。

### 3.5 `cpuset_update_tasks_cpumask()`：把掩码推给每个任务

```c
/* kernel/cgroup/cpuset.c:1057 完整函数体 */
void cpuset_update_tasks_cpumask(struct cpuset *cs, struct cpumask *new_cpus)
{
	struct css_task_iter it;
	struct task_struct *task;
	bool top_cs = cs == &top_cpuset;

	css_task_iter_start(&cs->css, 0, &it);
	while ((task = css_task_iter_next(&it))) {
		const struct cpumask *possible_mask = task_cpu_possible_mask(task);   // ← 逐任务取掩码：arm64 的 task_cpu_possible_mask() 可能因任务而异

		if (top_cs) {
			/*
			 * PF_KTHREAD tasks are handled by housekeeping.
			 * PF_NO_SETAFFINITY tasks are ignored.
			 */
			if (task->flags & (PF_KTHREAD | PF_NO_SETAFFINITY))
				continue;
			cpumask_andnot(new_cpus, possible_mask, subpartitions_cpus);
		} else {
			cpumask_and(new_cpus, possible_mask, cs->effective_cpus);   // ← 任务可运行的 CPU ∩ 组的生效掩码
		}
		set_cpus_allowed_ptr(task, new_cpus);   // ← 交给调度器
	}
	css_task_iter_end(&it);
}
```

内核注释里专门点了 arm64：`task_cpu_possible_mask()` 在 arm64 上可以随任务不同，所以掩码要逐个任务算，不能对整组只算一次。

调度器一侧的入口：

```c
/* kernel/sched/core.c:3175 完整函数体 */
int set_cpus_allowed_ptr(struct task_struct *p, const struct cpumask *new_mask)
{
	struct affinity_context ac = {
		.new_mask  = new_mask,
		.flags     = 0,
	};

	return __set_cpus_allowed_ptr(p, &ac);
}
```

它内部调用的 `__set_cpus_allowed_ptr()` 里有 cpuset 与用户亲和性交汇的关键一步：

```c
/* kernel/sched/core.c:3167 节选 */
	if (p->user_cpus_ptr &&
	    !(ctx->flags & (SCA_USER | SCA_MIGRATE_ENABLE | SCA_MIGRATE_DISABLE)) &&
	    cpumask_and(rq->scratch_mask, ctx->new_mask, p->user_cpus_ptr))
		ctx->new_mask = rq->scratch_mask;   // ← 不是用户请求（不带 SCA_USER）时：新掩码再与用户请求的掩码求交
```

也就是说，cpuset 下发的掩码如果与用户用 `sched_setaffinity()` 请求过的掩码（`user_cpus_ptr`）有交集，任务最终只能跑在这个交集上。

---

## 4. 进程迁入 cpuset：`can_attach` 与 `attach`

`echo PID > A/cgroup.procs` 走的是 [009 §3](../009.CGroup核心机制深挖.md) 的 attach 事务，cpuset 在这个事务里占了两个位置：`can_attach` 预检，`attach` 执行。

预检的条件只有一个——目标组得有 CPU 可用：

```c
/* kernel/cgroup/cpuset.c:2976 完整函数体 */
static int cpuset_can_attach_check(struct cpuset *cs)
{
	if (cpumask_empty(cs->effective_cpus) ||   // ← v2：生效 CPU 不能为空
	   (!is_in_v2_mode() && nodes_empty(cs->mems_allowed)))   // ← v1：内存节点也不能为空
		return -ENOSPC;   // ← 否则迁入失败，errno 为 ENOSPC
	return 0;
}
```

真正切换任务状态的是 `cpuset_attach_task()`：

```c
/* kernel/cgroup/cpuset.c:3111 完整函数体 */
static void cpuset_attach_task(struct cpuset *cs, struct task_struct *task)
{
	lockdep_assert_cpuset_lock_held();

	if (cs != &top_cpuset)
		guarantee_active_cpus(task, cpus_attach);   // ← 算出任务可运行且在线的 CPU
	else
		cpumask_andnot(cpus_attach, task_cpu_possible_mask(task),
			       subpartitions_cpus);
	/*
	 * can_attach beforehand should guarantee that this doesn't
	 * fail.  TODO: have a better way to handle failure here
	 */
	WARN_ON_ONCE(set_cpus_allowed_ptr(task, cpus_attach));   // ← 切换 cpus_ptr

	cpuset_change_task_nodemask(task, &cpuset_attach_nodemask_to);   // ← 切换 mems_allowed 并重绑 mempolicy
	cpuset1_update_task_spread_flags(cs, task);
}
```

```text
  write PID to A/cgroup.procs
        |
        v
+-------------------------------------------------------------------------------------+
| cgroup core              | cpuset callbacks                                         |
+--------------------------+----------------------------------------------------------+
| cgroup_migrate_execute() | cpuset_can_attach()              cpuset.c:2992           |
|   kernel/cgroup/cgroup.c |   effective_cpus empty ? -> return -ENOSPC               |
|                          | cpuset_attach()                  cpuset.c:3130           |
|                          |   -> cpuset_attach_task()        for every task          |
|                          |        set_cpus_allowed_ptr()            core.c:3175     |
|                          |        cpuset_change_task_nodemask()      cpuset.c:2592  |
| all-or-nothing commit    |                                                          |
+-------------------------------------------------------------------------------------+
```

> 图例速读：左列是 cgroup 核心的迁移事务（[009 §3](../009.CGroup核心机制深挖.md)），右列是 cpuset 挂在事务前后两处的回调。`cpuset_can_attach()` 在事务提交前判断"目标组有没有可用的 CPU"，没有就返回 `-ENOSPC`，整个迁移取消；`cpuset_attach()` 在提交后对每个任务调用 `cpuset_attach_task()`，把 `cpus_ptr` 与 `mems_allowed` 换成新组的值。

fork 也挂钩子。子进程继承了父进程的 `cpus_ptr` 与 `mems_allowed`，但父进程可能在子进程入组之前就被迁走了，所以 `cpuset_fork()` 再对齐一次：

```c
/* kernel/cgroup/cpuset.c:3629 完整函数体 */
static void cpuset_fork(struct task_struct *task)
{
	struct cpuset *cs;
	bool same_cs;

	rcu_read_lock();
	cs = task_cs(task);
	same_cs = (cs == task_cs(current));
	rcu_read_unlock();

	if (same_cs) {   // ← 同一个 cpuset：直接抄当前进程的
		if (cs == &top_cpuset)
			return;

		set_cpus_allowed_ptr(task, current->cpus_ptr);
		task->mems_allowed = current->mems_allowed;
		return;
	}

	/* CLONE_INTO_CGROUP */   // ← CLONE_INTO_CGROUP 生成的子进程按迁入处理
	mutex_lock(&cpuset_mutex);
	guarantee_online_mems(cs, &cpuset_attach_nodemask_to);
	cpuset_attach_task(cs, task);

	dec_attach_in_progress_locked(cs);
	mutex_unlock(&cpuset_mutex);
}
```

---

## 5. `cpuset.mems`：节点的配置、生效与消费

### 5.1 写入路径

```c
/* kernel/cgroup/cpuset.c:2739 完整函数体 */
static int update_nodemask(struct cpuset *cs, struct cpuset *trialcs,
			   const char *buf)
{
	int retval;

	/*
	 * An empty mems_allowed is ok iff there are no tasks in the cpuset.
	 * The validate_change() call ensures that cpusets with tasks have memory.
	 */
	retval = nodelist_parse(buf, trialcs->mems_allowed);
	if (retval < 0)
		return retval;

	if (!nodes_subset(trialcs->mems_allowed,   // ← 必须是根组内存节点的子集
			  top_cpuset.mems_allowed))
		return -EINVAL;

	/* No change? nothing to do */
	if (nodes_equal(cs->mems_allowed, trialcs->mems_allowed))
		return 0;

	retval = validate_change(cs, trialcs);
	if (retval < 0)
		return retval;

	check_insane_mems_config(&trialcs->mems_allowed);

	spin_lock_irq(&callback_lock);
	cs->mems_allowed = trialcs->mems_allowed;
	spin_unlock_irq(&callback_lock);

	/* use trialcs->mems_allowed as a temp variable */
	update_nodemasks_hier(cs, &trialcs->mems_allowed);   // ← 自上而下重算子树
	return 0;
}
```

`update_nodemasks_hier()`（kernel/cgroup/cpuset.c:2683）与 CPU 侧同构：`effective_mems = mems_allowed ∩ 父组 effective_mems`，为空则继承父组，然后对每个任务调用 `cpuset_update_tasks_nodemask()`（kernel/cgroup/cpuset.c:2620）。

### 5.2 任务侧：`mems_allowed` 与 mempolicy 一起换

```c
/* kernel/cgroup/cpuset.c:2592 完整函数体 */
static void cpuset_change_task_nodemask(struct task_struct *tsk,
					nodemask_t *newmems)
{
	task_lock(tsk);

	local_irq_disable();
	write_seqcount_begin(&tsk->mems_allowed_seq);

	nodes_or(tsk->mems_allowed, tsk->mems_allowed, *newmems);   // ← 先取并集：让正在分配的任务不会突然看到空交集
	mpol_rebind_task(tsk, newmems);   // ← 把任务的 NUMA 策略重绑到新节点集合
	tsk->mems_allowed = *newmems;   // ← 最后才替换 mems_allowed

	write_seqcount_end(&tsk->mems_allowed_seq);
	local_irq_enable();

	task_unlock(tsk);
}
```

三步写法配合 `mems_allowed_seq` 这个顺序号：正在分配内存的任务如果读到了新旧不一致的组合，会重试，而不是直接失败。

### 5.3 谁在读 `mems_allowed`

页分配器在选节点时调用 `cpuset_current_node_allowed()`（经 include/linux/cpuset.h:92 的 `cpuset_zone_allowed()`）：

```c
/* kernel/cgroup/cpuset.c:4218 完整函数体 */
bool cpuset_current_node_allowed(int node, gfp_t gfp_mask)
{
	struct cpuset *cs;		/* current cpuset ancestors */
	bool allowed;			/* is allocation in zone z allowed? */
	unsigned long flags;

	if (in_interrupt())   // ← 中断上下文不限制
		return true;
	if (node_isset(node, current->mems_allowed))   // ← 节点在任务的 mems_allowed 里：允许
		return true;
	/*
	 * Allow tasks that have access to memory reserves because they have
	 * been OOM killed to get memory anywhere.
	 */
	if (unlikely(tsk_is_oom_victim(current)))
		return true;
	if (current->flags & PF_EXITING) /* Let dying task have memory */
		return true;
	if (gfp_mask & __GFP_HARDWALL)	/* If hardwall request, stop here */   // ← 硬墙（hardwall）请求：到此为止
		return false;

	/* Not hardwall and node outside mems_allowed: scan up cpusets */
	spin_lock_irqsave(&callback_lock, flags);

	cs = nearest_hardwall_ancestor(task_cs(current));   // ← 非硬墙：沿 cpuset 向上找最近的 mem_exclusive / mem_hardwall 祖先
	allowed = node_isset(node, cs->mems_allowed);

	spin_unlock_irqrestore(&callback_lock, flags);
	return allowed;
}
```

NUMA 策略这边，`policy_nodemask()`（mm/mempolicy.c:2269）在把策略里的节点集交给分配器之前，用 `cpuset_nodemask_valid_mems_allowed()`（kernel/cgroup/cpuset.c:4157）确认它与当前任务的 `mems_allowed` 有交集（mm/mempolicy.c:2287）。

---

## 6. effective 的推导规则

把 §3.4 的规则套到一棵具体的树上（以 Arm AGI CPU 的 136 个 CPU、单节点为例）：

```text
  cgroup          cpuset.cpus          partition     cpuset.cpus.effective      why
  --------------  -------------------  ------------  -------------------------  -------------------------
  /               (all)                root          0-135                      root always has everything
  +- svc/         0-95                 member        0-95                       0-95 & 0-135
  |  +- web/      64-159               member        64-95                      64-159 & 0-95
  |  +- idle/     200-209              member        0-95                       empty -> inherit parent
  +- rt/          128-135              isolated      128-135                    exclusive (taken from root)
  -  (root again)  (all)                root          0-127                      128-135 now belongs to rt/
```

> 图例速读：每行一个 cgroup。前三行是普通组，生效掩码依次是"自身配置 ∩ 父组生效"（`svc/`）、再次求交（`web/`）、交集为空所以继承父组（`idle/`）。`rt/` 是 isolated 分区，它的 8 个 CPU 从根组的生效掩码里拿走，所以最后一行里根组自己只剩下 0–127。

四条规则，对应四处源码：

| 规则 | 源码 |
|---|---|
| 普通组：生效 = 配置 ∩ 父组生效 | `compute_effective_cpumask()` kernel/cgroup/cpuset.c:1091 |
| 交集为空：继承父组生效 | kernel/cgroup/cpuset.c:2149–2150 |
| 分区根：生效来自独占 CPU，不再与父组求交 | `compute_partition_effective_cpumask()` kernel/cgroup/cpuset.c:2020 |
| 分区的 CPU 从父组生效掩码里扣除 | `update_parent_effective_cpumask()` kernel/cgroup/cpuset.c:1689 |
| 热插拔：下线的 CPU 从生效掩码里消失 | `cpuset_handle_hotplug()` kernel/cgroup/cpuset.c:3862 |

内核文档对"配置值与生效值不同"的说明：

> It lists the requested CPUs to be used by tasks within this cgroup. The actual list of CPUs to be granted, however, is subjected to constraints imposed by its parent and can differ from the requested CPUs.（它列出请求给本组内任务使用的 CPU。但实际授予的 CPU 列表受父组施加的约束，可以与请求的 CPU 不同。）（[Documentation/admin-guide/cgroup-v2.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst>) `cpuset.cpus` 一节，第 2461–2463 行）

> Its value will be affected by CPU hotplug events.（它的值会受 CPU 热插拔事件影响。）（[Documentation/admin-guide/cgroup-v2.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst>) `cpuset.cpus.effective` 一节，第 2494 行）

---

## 7. 调度域：cpuset 树怎么变成 sched domain

### 7.1 生成：`generate_sched_domains()`

```c
/* kernel/cgroup/cpuset.c:811 完整函数体 */
static int generate_sched_domains(cpumask_var_t **domains,
			struct sched_domain_attr **attributes)
{
	struct cpuset *cp;	/* top-down scan of cpusets */
	struct cpuset **csa;	/* array of all cpuset ptrs */
	int i, j;		/* indices for partition finding loops */
	cpumask_var_t *doms;	/* resulting partition; i.e. sched domains */
	struct sched_domain_attr *dattr;  /* attributes for custom domains */
	int ndoms = 0;		/* number of sched domains in result */
	struct cgroup_subsys_state *pos_css;

	if (!cpuset_v2())
		return cpuset1_generate_sched_domains(domains, attributes);   // ← v1 走另一套算法

	doms = NULL;
	dattr = NULL;
	csa = NULL;

	/* Special case for the 99% of systems with one, full, sched domain */
	if (cpumask_empty(subpartitions_cpus)) {   // ← 没有任何分区：全系统只有一个域
		ndoms = 1;
		/* !csa will be checked and can be correctly handled */
		goto generate_doms;
	}

	csa = kmalloc_objs(cp, nr_cpusets());
	if (!csa)
		goto done;

	/* Find how many partitions and cache them to csa[] */
	rcu_read_lock();
	cpuset_for_each_descendant_pre(cp, pos_css, &top_cpuset) {
		/*
		 * Only valid partition roots that are not isolated and with
		 * non-empty effective_cpus will be saved into csa[].
		 */
		if ((cp->partition_root_state == PRS_ROOT) &&   // ← 有分区：每个有效且非 isolated 的分区根各成一个域
		    !cpumask_empty(cp->effective_cpus))
			csa[ndoms++] = cp;

		/*
		 * Skip @cp's subtree if not a partition root and has no
		 * exclusive CPUs to be granted to child cpusets.
		 */
		if (!is_partition_valid(cp) && cpumask_empty(cp->exclusive_cpus))
			pos_css = css_rightmost_descendant(pos_css);
	}
	rcu_read_unlock();

	for (i = 0; i < ndoms; i++) {
		for (j = i + 1; j < ndoms; j++) {
			if (cpusets_overlap(csa[i], csa[j]))
				/*
				 * Cgroup v2 shouldn't pass down overlapping
				 * partition root cpusets.
				 */
				WARN_ON_ONCE(1);
		}
	}

generate_doms:
	doms = alloc_sched_domains(ndoms);
	if (!doms)
		goto done;

	/*
	 * The rest of the code, including the scheduler, can deal with
	 * dattr==NULL case. No need to abort if alloc fails.
	 */
	dattr = kmalloc_objs(struct sched_domain_attr, ndoms);

	/*
	 * Cgroup v2 doesn't support domain attributes, just set all of them
	 * to SD_ATTR_INIT. Also non-isolating partition root CPUs are a
	 * subset of HK_TYPE_DOMAIN_BOOT housekeeping CPUs.
	 */
	for (i = 0; i < ndoms; i++) {
		/*
		 * The top cpuset may contain some boot time isolated
		 * CPUs that need to be excluded from the sched domain.
		 */
		if (!csa || csa[i] == &top_cpuset)
			cpumask_and(doms[i], top_cpuset.effective_cpus,   // ← 根组的域还要扣掉启动时就隔离的 CPU
				    housekeeping_cpumask(HK_TYPE_DOMAIN_BOOT));
		else
			cpumask_copy(doms[i], csa[i]->effective_cpus);
		if (dattr)
			dattr[i] = SD_ATTR_INIT;
	}

done:
	kfree(csa);

	/*
	 * Fallback to the default domain if kmalloc() failed.
	 * See comments in partition_sched_domains().
	 */
	if (doms == NULL)
		ndoms = 1;

	*domains    = doms;
	*attributes = dattr;
	return ndoms;
}
```

读这段代码能得到三个结论：

1. **没有任何分区时**（`subpartitions_cpus` 为空）全系统只有一个调度域——这是绝大多数机器的常态，代码注释称之为"99% of systems"。
2. **有分区时**，每个有效的 `PRS_ROOT` 分区根贡献一个域（内容是它的 `effective_cpus`）；根组自己也是分区根（kernel/cgroup/cpuset.c:290 把 `top_cpuset.partition_root_state` 初始化为 `PRS_ROOT`），所以不在任何分区里的 CPU 属于根组这个域。
3. **isolated 分区的 CPU 不在任何域里**：循环条件只收 `PRS_ROOT`，而 isolated 分区的 CPU 又已经从根组的生效掩码里扣掉了。

cpuset 只决定"顶层切成哪几个域"；每个域内部的层级（SMT、MC、LLC 等）由调度器按硬件拓扑搭建。

### 7.2 重建：`rebuild_sched_domains_locked()`

```c
/* kernel/cgroup/cpuset.c:982 完整函数体 */
void rebuild_sched_domains_locked(void)
{
	struct sched_domain_attr *attr;
	cpumask_var_t *doms;
	int ndoms;
	int i;

	lockdep_assert_cpus_held();
	lockdep_assert_cpuset_lock_held();
	force_sd_rebuild = false;   // ← 清掉"需要重建"的标记

	/* Generate domain masks and attrs */
	ndoms = generate_sched_domains(&doms, &attr);   // ← 生成新的域划分

	/*
	* cpuset_hotplug_workfn is invoked synchronously now, thus this
	* function should not race with CPU hotplug. And the effective CPUs
	* must not include any offline CPUs. Passing an offline CPU in the
	* doms to partition_sched_domains() will trigger a kernel panic.
	*
	* We perform a final check here: if the doms contains any
	* offline CPUs, a warning is emitted and we return directly to
	* prevent the panic.
	*/
	for (i = 0; doms && i < ndoms; i++) {
		if (WARN_ON_ONCE(!cpumask_subset(doms[i], cpu_active_mask)))
			return;
	}

	/* Have scheduler rebuild the domains */
	partition_sched_domains(ndoms, doms, attr);   // ← 交给调度器真正重建
}
```

`partition_sched_domains()` 定义在 kernel/sched/topology.c:3014。

### 7.3 谁触发重建

cpuset 不在每次写文件时都重建，而是"先记标记、最后统一做"：

- `update_cpumasks_hier()` 发现某个组需要重均衡时调用 `cpuset_force_rebuild()`（kernel/cgroup/cpuset.c:3734）把 `force_sd_rebuild` 置位；
- 文件写操作结束时 `cpuset_update_sd_hk_unlock()`（kernel/cgroup/cpuset.c:1341）检查这个标记，置位了才调 `rebuild_sched_domains_locked()`；
- isolated 分区增减时还要更新 housekeeping 掩码，让这些 CPU 退出非绑定的工作队列等内核后台线程（`housekeeping_update(isolated_hk_cpus)`，kernel/cgroup/cpuset.c:1360）。

### 7.4 CPU 热插拔

```c
/* kernel/cgroup/cpuset.c:3969 完整函数体 */
void cpuset_update_active_cpus(void)
{
	/*
	 * We're inside cpu hotplug critical region which usually nests
	 * inside cgroup synchronization.  Bounce actual hotplug processing   // ← 不在热插拔临界区里直接处理，丢给工作队列
	 * to a work item to avoid reverse locking order.
	 */
	cpuset_handle_hotplug();
}
```

实际处理在 `cpuset_handle_hotplug()`（kernel/cgroup/cpuset.c:3862）：自上而下更新每个 cpuset 的生效掩码；如果一个组下线后没有任何可用 CPU 或内存节点，它的任务被迁到最近的、两样都还有的祖先（`cpuset_hotplug_update_tasks()` kernel/cgroup/cpuset.c:3748）。

---

## 8. partition：独占 CPU 的状态机

### 8.1 状态常量与十种失效原因

```c
/* kernel/cgroup/cpuset.c:206 五个状态常量（206-210 行，逐行照录） */
#define PRS_MEMBER		0
#define PRS_ROOT		1
#define PRS_ISOLATED		2
#define PRS_INVALID_ROOT	-1
#define PRS_INVALID_ISOLATED	-2
```

```c
/* kernel/cgroup/cpuset-internal.h:26 完整定义 */
enum prs_errcode {
	PERR_NONE = 0,
	PERR_INVCPUS,
	PERR_INVPARENT,
	PERR_NOTPART,
	PERR_NOTEXCL,
	PERR_NOCPUS,
	PERR_HOTPLUG,
	PERR_CPUSEMPTY,
	PERR_HKEEPING,
	PERR_ACCESS,
	PERR_REMOTE,
};
```

失效原因的字符串表（`cpuset.cpus.partition` 读出 `root invalid (<原因>)` 时用）：

| 原因码 | 文件里的字符串 | 触发场景 |
|---|---|---|
| `PERR_INVCPUS` | `Invalid cpu list in cpuset.cpus.exclusive` | 请求的独占 CPU 无效 |
| `PERR_INVPARENT` | `Parent is an invalid partition root` | 父组是失效的分区根 |
| `PERR_NOTPART` | `Parent is not a partition root` | 需要父组是分区根而它不是 |
| `PERR_NOTEXCL` | `Cpu list in cpuset.cpus not exclusive` | 本组的 CPU 与兄弟组冲突，置不了独占标志 |
| `PERR_NOCPUS` | `Parent unable to distribute cpu downstream` | 父组没有 CPU 可分 |
| `PERR_HOTPLUG` | `No cpu available due to hotplug` | 热插拔后没有可用 CPU |
| `PERR_CPUSEMPTY` | `cpuset.cpus and cpuset.cpus.exclusive are empty` | 两个文件都空 |
| `PERR_HKEEPING` | `partition config conflicts with housekeeping setup` | 与 housekeeping 配置冲突 |
| `PERR_ACCESS` | `Enable partition not permitted` | 没有 `CAP_SYS_ADMIN` |
| `PERR_REMOTE` | `Have remote partition underneath` | 下面挂着远程分区 |

（字符串表在 kernel/cgroup/cpuset.c:51。）

### 8.2 读写入口

```c
/* kernel/cgroup/cpuset.c:3342 完整函数体 */
static ssize_t cpuset_partition_write(struct kernfs_open_file *of, char *buf,
				     size_t nbytes, loff_t off)
{
	struct cpuset *cs = css_cs(of_css(of));
	int val;
	int retval = -ENODEV;

	buf = strstrip(buf);

	if (!strcmp(buf, "root"))   // ← 只接受三个字符串
		val = PRS_ROOT;
	else if (!strcmp(buf, "member"))
		val = PRS_MEMBER;
	else if (!strcmp(buf, "isolated"))
		val = PRS_ISOLATED;
	else
		return -EINVAL;

	cpuset_full_lock();
	if (is_cpuset_online(cs))
		retval = update_prstate(cs, val);   // ← 转成状态值后交给 update_prstate
	cpuset_update_sd_hk_unlock();
	return retval ?: nbytes;
}
```

读出端把状态翻译成 `member` / `root` / `isolated` / `<类型> invalid (<原因>)`（`cpuset_partition_show()` kernel/cgroup/cpuset.c:3311）。

### 8.3 状态迁移：`update_prstate()`

```c
/* kernel/cgroup/cpuset.c:2848 完整函数体 */
static int update_prstate(struct cpuset *cs, int new_prs)
{
	int err = PERR_NONE, old_prs = cs->partition_root_state;
	struct cpuset *parent = parent_cs(cs);
	struct tmpmasks tmpmask;
	bool isolcpus_updated = false;

	if (old_prs == new_prs)
		return 0;

	/*
	 * Treat a previously invalid partition root as if it is a "member".
	 */
	if (new_prs && is_partition_invalid(cs))
		old_prs = PRS_MEMBER;

	if (alloc_tmpmasks(&tmpmask))
		return -ENOMEM;

	err = update_partition_exclusive_flag(cs, new_prs);
	if (err)
		goto out;

	if (!old_prs) {
		/*
		 * cpus_allowed and exclusive_cpus cannot be both empty.
		 */
		if (xcpus_empty(cs)) {
			err = PERR_CPUSEMPTY;   // ← 独占 CPU 与 cpus 都为空：报错
			goto out;
		}

		/*
		 * We don't support the creation of a new local partition with
		 * a remote partition underneath it. This unsupported
		 * setting can happen only if parent is the top_cpuset because
		 * a remote partition cannot be created underneath an existing
		 * local or remote partition.
		 */
		if ((parent == &top_cpuset) &&
		    cpumask_intersects(cs->exclusive_cpus, subpartitions_cpus)) {
			err = PERR_REMOTE;   // ← 已有分区下面不能再建远程分区
			goto out;
		}

		/*
		 * If parent is valid partition, enable local partiion.
		 * Otherwise, enable a remote partition.
		 */
		if (is_partition_valid(parent)) {   // ← 父组是有效分区：建本地分区
			enum partition_cmd cmd = (new_prs == PRS_ROOT)
					       ? partcmd_enable : partcmd_enablei;

			err = update_parent_effective_cpumask(cs, cmd, NULL, &tmpmask);
		} else {
			err = remote_partition_enable(cs, new_prs, &tmpmask);   // ← 否则：从根组直接拿 CPU，建远程分区
		}
	} else if (old_prs && new_prs) {
		/*
		 * A change in load balance state only, no change in cpumasks.
		 * Need to update isolated_cpus.
		 */
		if (((new_prs == PRS_ISOLATED) &&
		     !isolated_cpus_can_update(cs->effective_xcpus, NULL)) ||
		    prstate_housekeeping_conflict(new_prs, cs->effective_xcpus))
			err = PERR_HKEEPING;
		else
			isolcpus_updated = true;   // ← root <-> isolated 互转：只改均衡标志
	} else {
		/*
		 * Switching back to member is always allowed even if it
		 * disables child partitions.
		 */
		if (is_remote_partition(cs))
			remote_partition_disable(cs, &tmpmask);   // ← 改回 member：总是允许，子分区随之失效
		else
			update_parent_effective_cpumask(cs, partcmd_disable,
							NULL, &tmpmask);

		/*
		 * Invalidation of child partitions will be done in
		 * update_cpumasks_hier().
		 */
	}
out:
	/*
	 * Make partition invalid & disable CS_CPU_EXCLUSIVE if an error
	 * happens.
	 */
	if (err) {
		new_prs = -new_prs;
		update_partition_exclusive_flag(cs, new_prs);
	}

	spin_lock_irq(&callback_lock);
	cs->partition_root_state = new_prs;   // ← 落盘新状态
	WRITE_ONCE(cs->prs_err, err);
	if (!is_partition_valid(cs))
		reset_partition_data(cs);
	else if (isolcpus_updated)
		isolated_cpus_update(old_prs, new_prs, cs->effective_xcpus);
	spin_unlock_irq(&callback_lock);

	/* Force update if switching back to member & update effective_xcpus */
	update_cpumasks_hier(cs, &tmpmask, !new_prs);

	/* A newly created partition must have effective_xcpus set */
	WARN_ON_ONCE(!old_prs && (new_prs > 0)
			      && cpumask_empty(cs->effective_xcpus));

	/* Update sched domains and load balance flag */
	update_partition_sd_lb(cs, old_prs);   // ← 更新均衡标志并按需重建调度域

	notify_partition_change(cs, old_prs);
	if (force_sd_rebuild)
		rebuild_sched_domains_locked();
	free_tmpmasks(&tmpmask);
	return 0;
}
```

迁移关系整理成表：

| 当前状态 \ 写入 | `member` | `root` | `isolated` |
|---|---|---|---|
| `member` | 无变化 | 本地或远程分区（看父组） | 同左，且不参与负载均衡 |
| `root` | 回收 CPU，子分区失效 | 无变化 | 只改均衡标志 |
| `isolated` | 回收 CPU，子分区失效 | 只改均衡标志 | 无变化 |
| 失效的分区 | 视同 `member` 处理 | 视同 `member` 处理 | 视同 `member` 处理 |

"本地"与"远程"的区别（内核文档原话）：

> There are two types of partitions - local and remote. A local partition is one whose parent cgroup is also a valid partition root. A remote partition is one whose parent cgroup is not a valid partition root itself.（分区有两种——本地与远程。本地分区是指其父 cgroup 本身也是有效的分区根；远程分区是指其父 cgroup 本身不是有效的分区根。）（[Documentation/admin-guide/cgroup-v2.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst>) `cpuset.cpus.partition` 一节，第 2620–2623 行）

远程分区绕过中间各层，直接从根组拿 CPU，所以要求 `CAP_SYS_ADMIN`，并且必须先沿路径写好 `cpuset.cpus.exclusive`（`remote_partition_enable()` kernel/cgroup/cpuset.c:1490）。

### 8.4 `isolated` 多做了什么

普通分区（`root`）只是独占 CPU，域内照常负载均衡；`isolated` 在此基础上再关掉均衡，并把 CPU 登记到全局的 `isolated_cpus`：

```c
/* kernel/cgroup/cpuset.c:1137 完整函数体 */
static void update_partition_sd_lb(struct cpuset *cs, int old_prs)
{
	int new_prs = cs->partition_root_state;
	bool rebuild_domains = (new_prs > 0) || (old_prs > 0);
	bool new_lb;

	/*
	 * If cs is not a valid partition root, the load balance state
	 * will follow its parent.
	 */
	if (new_prs > 0) {
		new_lb = (new_prs != PRS_ISOLATED);   // ← isolated：不参与负载均衡
	} else {
		new_lb = is_sched_load_balance(parent_cs(cs));
	}
	if (new_lb != !!is_sched_load_balance(cs)) {
		rebuild_domains = true;
		if (new_lb)
			set_bit(CS_SCHED_LOAD_BALANCE, &cs->flags);
		else
			clear_bit(CS_SCHED_LOAD_BALANCE, &cs->flags);
	}

	if (rebuild_domains)
		cpuset_force_rebuild();   // ← 需要重建调度域
}
```

```c
/* kernel/cgroup/cpuset.c:1203 完整函数体 */
static void isolated_cpus_update(int old_prs, int new_prs, struct cpumask *xcpus)
{
	WARN_ON_ONCE(old_prs == new_prs);
	lockdep_assert_held(&callback_lock);
	lockdep_assert_held(&cpuset_mutex);
	if (new_prs == PRS_ISOLATED) {
		if (cpumask_subset(xcpus, isolated_cpus))
			return;
		cpumask_or(isolated_cpus, isolated_cpus, xcpus);   // ← 进入 isolated：把这些 CPU 并入 isolated_cpus
	} else {
		if (!cpumask_intersects(xcpus, isolated_cpus))
			return;
		cpumask_andnot(isolated_cpus, isolated_cpus, xcpus);
	}
	update_housekeeping = true;   // ← 标记 housekeeping 需要更新
}
```

`isolated_cpus` 可以从根组的 `cpuset.cpus.isolated` 读到。

---

## 9. v1 对照

v1 的接口文件表是 `cpuset1_files[]`（kernel/cgroup/cpuset-v1.c:774，需要 `CONFIG_CPUSETS_V1`）：

| v1 文件 | v2 等价物 | 差异 |
|---|---|---|
| `cpuset.cpus` | `cpuset.cpus` | v1 的生效掩码恒等于配置掩码（`WARN_ON` 断言两者相等，kernel/cgroup/cpuset.c:2224）；v2 分成配置与生效两个值 |
| `cpuset.mems` | `cpuset.mems` | v1 的生效节点集合恒等于配置值（kernel/cgroup/cpuset.c:2715 的断言）；v2 分成配置与生效两个值 |
| `cpuset.effective_cpus` / `cpuset.effective_mems` | `cpuset.cpus.effective` / `cpuset.mems.effective` | 改名 |
| `cpuset.cpu_exclusive` | 无独立文件 | v2 成为分区时由 `update_partition_exclusive_flag()` 自动置位（kernel/cgroup/cpuset.c:1116） |
| `cpuset.mem_exclusive` / `cpuset.mem_hardwall` | 无 | v2 不提供；硬墙逻辑只在内核内部保留（§5.3） |
| `cpuset.sched_load_balance` | `cpuset.cpus.partition = root / isolated` | v1 按组关均衡，调度域由 `cpuset1_generate_sched_domains()` 另算；v2 用分区表达"独占 + 是否均衡" |
| `cpuset.sched_relax_domain_level` | 无 | v1 专属 |
| `cpuset.memory_migrate` | 无 | v1 专属；v2 改 `cpuset.mems` 时只重绑策略，不迁页 |
| `cpuset.memory_pressure` | 无 | v1 专属的内存压力计量 |
| `cpuset.memory_spread_page` / `cpuset.memory_spread_slab` | 无 | v1 专属 |

---

## 10. 平台实例

### 10.1 Arm AGI CPU：给实时任务留 8 个 isolated CPU

Arm AGI CPU（SP113012：136 核 Neoverse V3，双 chiplet，无 SMT），单 NUMA 节点。把 128–135 留给一个低延迟服务并隔离，其余 CPU 照常：

```bash
cd /sys/fs/cgroup
mkdir rt
echo "+cpuset" > cgroup.subtree_control
echo "128-135"  > rt/cpuset.cpus
echo "0"        > rt/cpuset.mems
echo isolated   > rt/cpuset.cpus.partition
cat rt/cpuset.cpus.partition        # 按源码推导应读到: isolated
cat cpuset.cpus.isolated            # 按源码推导应读到: 128-135
cat cpuset.cpus.effective           # 按源码推导应读到: 0-127（128-135 已划给 rt）
echo $PID > rt/cgroup.procs
```

每一步在内核里的落点：

| 步骤 | 内核落点 | 结果 |
|---|---|---|
| 写 `cpuset.cpus` | `update_cpumask()` → `update_cpumasks_hier()` | `rt/` 的 `effective_cpus` = 128–135 ∩ 0–135 |
| 写 `cpuset.cpus.partition` | `update_prstate()` → `update_parent_effective_cpumask()` | 128–135 从根组的生效掩码里扣掉；`isolated_cpus_update()` 把它们并入 `isolated_cpus` |
| 文件写操作返回前 | `cpuset_update_sd_hk_unlock()` | 重建调度域：根组一个域（0–127），`rt/` 不进任何域；housekeeping 更新，128–135 退出非绑定工作队列 |
| 写 `cgroup.procs` | `cpuset_can_attach()` → `cpuset_attach()` | 任务的 `cpus_ptr` 变成 128–135 |

由于 `rt/` 没有调度域，这 8 个 CPU 之间也不会互相迁移任务；想让某个线程固定在其中一个 CPU 上，再用 `sched_setaffinity()` 收窄（落点是 §3.5 的交集规则）。域内的具体层级取决于固件提供的 CPU 拓扑，以 `/sys/kernel/debug/sched/domains/` 的实际内容为准。

把第 4 步换成 `echo root > rt/cpuset.cpus.partition`，`rt/` 就成为独立的调度域并在域内均衡，其余效果不变。

### 10.2 EPYC 9996：按 NUMA 节点绑 CPU 与内存

EPYC 9996（256 核 / 512 线程，SMT2），按 NPS4 取 4 个 NUMA 节点、每节点 64 核 / 128 线程。把一个服务整体放进节点 1（CPU 64–127 与它们的 SMT 副核 320–383）：

```bash
mkdir /sys/fs/cgroup/svc-n1
echo "+cpuset" > /sys/fs/cgroup/cgroup.subtree_control
echo "64-127,320-383" > /sys/fs/cgroup/svc-n1/cpuset.cpus
echo "1"               > /sys/fs/cgroup/svc-n1/cpuset.mems
cat /sys/fs/cgroup/svc-n1/cpuset.cpus.effective
cat /sys/fs/cgroup/svc-n1/cpuset.mems.effective
echo $PID > /sys/fs/cgroup/svc-n1/cgroup.procs
```

这里 `cpuset.mems` 是主角：任务的 `mems_allowed` 只含节点 1，页分配器在节点 1 本地分配，避免跨节点访问内存。CPU 编号与节点的对应关系以 `lscpu` 与 `/sys/devices/system/node/node*/cpulist` 为准。

### 10.3 两者的差别

| 项 | Arm AGI CPU（SP113012） | EPYC 9996（NPS4） |
|---|---|---|
| `cpuset.cpus` 写法 | 一段连续编号（无 SMT） | 主核与 SMT 副核分成两段 |
| `cpuset.mems` 的收益 | 单节点形态下无拓扑收益 | 限定本地节点，避免跨节点访存 |
| `task_cpu_possible_mask()` | 可随任务不同，掩码逐任务计算（§3.5） | 所有任务相同 |
| partition 的用途 | 给实时任务隔离 CPU | 同左，另可按节点边界切分 |

---

## 11. Q&A

**Q1：cpuset 和 `taskset`（`sched_setaffinity`）是什么关系？**
两层掩码。cpuset 给的掩码由内核下发到 `cpus_ptr`；`sched_setaffinity()` 的请求保存在 `user_cpus_ptr`（include/linux/sched.h:926）。cpuset 下发新掩码时，如果任务有用户请求的掩码，最终取两者的交集（`__set_cpus_allowed_ptr()` kernel/sched/core.c:3157）。所以 `taskset` 只能在 cpuset 划定的范围内收窄，收窄的结果在 cpuset 再次变化时会被重新求交。

**Q2：`cpuset.cpus.effective` 什么时候不等于 `cpuset.cpus`？**
四种情况：本组请求的 CPU 超出父组给的（求交后变小）；请求的 CPU 与父组没有交集（继承父组）；本组是分区根（生效掩码来自独占 CPU）；热插拔让部分 CPU 下线。

**Q3：把进程迁到一个生效 CPU 为空的组会怎样？**
迁移失败。`cpuset_can_attach()` 里的 `cpuset_can_attach_check()`（kernel/cgroup/cpuset.c:2976）对生效 CPU 为空的组返回 `-ENOSPC`，attach 事务整体取消。不过普通组生效掩码为空的情况很少见——空集会继承父组；只有把 CPU 全部分给子分区的分区根才会出现。

**Q4：v1 的 `cpuset.sched_load_balance` 和 v2 的 `cpuset.cpus.partition` 有什么区别？**
v1 是一个按组开关的布尔值，关掉后调度域由 `cpuset1_generate_sched_domains()` 按"互不重叠的子集"另算。v2 把"独占"和"是否均衡"合成一个状态机：`root` 独占且均衡，`isolated` 独占且不均衡，`member` 不独占；状态迁移有明确的失败原因（§8.1），失效原因能从文件里读出来。

**Q5：isolated 分区的 CPU 上还会跑什么？**
没有调度域，所以不会负载均衡；housekeeping 掩码更新后，非绑定的工作队列等内核后台线程也不再使用这些 CPU（kernel/cgroup/cpuset.c:1360）。中断亲和性不归 cpuset 管，需要另外用 `/proc/irq/*/smp_affinity` 设置。

**Q6：CPU 下线后，原来只能在它上面跑的任务怎么办？**
`cpuset_handle_hotplug()` 把下线的 CPU 从所有生效掩码里去掉；某个组因此没有可用 CPU 时，`cpuset_hotplug_update_tasks()` 把它的任务迁到最近的、CPU 与内存都还有的祖先（kernel/cgroup/cpuset.c:3748）。

---

## 12. 学习锚点（按阅读顺序）

1. `struct cpuset` kernel/cgroup/cpuset-internal.h:75 → `cpuset_cgrp_subsys` kernel/cgroup/cpuset.c:3657；
2. `dfl_files[]` kernel/cgroup/cpuset.c:3371 → `cpuset_write_resmask()` kernel/cgroup/cpuset.c:3217；
3. `update_cpumask()` kernel/cgroup/cpuset.c:2392 → `compute_effective_cpumask()` kernel/cgroup/cpuset.c:1091 → `update_cpumasks_hier()` kernel/cgroup/cpuset.c:2087；
4. `cpuset_update_tasks_cpumask()` kernel/cgroup/cpuset.c:1057 → `set_cpus_allowed_ptr()` kernel/sched/core.c:3175 → `__set_cpus_allowed_ptr()` kernel/sched/core.c:3157；
5. `cpuset_can_attach()` kernel/cgroup/cpuset.c:2992 → `cpuset_attach()` kernel/cgroup/cpuset.c:3130 → `cpuset_attach_task()` kernel/cgroup/cpuset.c:3111 → `cpuset_fork()` kernel/cgroup/cpuset.c:3629；
6. `update_nodemask()` kernel/cgroup/cpuset.c:2739 → `cpuset_change_task_nodemask()` kernel/cgroup/cpuset.c:2592 → `cpuset_current_node_allowed()` kernel/cgroup/cpuset.c:4218；
7. `generate_sched_domains()` kernel/cgroup/cpuset.c:811 → `rebuild_sched_domains_locked()` kernel/cgroup/cpuset.c:982 → `partition_sched_domains()` kernel/sched/topology.c:3014；
8. `cpuset_partition_write()` kernel/cgroup/cpuset.c:3342 → `update_prstate()` kernel/cgroup/cpuset.c:2848 → `update_parent_effective_cpumask()` kernel/cgroup/cpuset.c:1689。

---

## 附录：Cortex-A725 + A520 异构教学对照

异构 SoC 上 cpuset 最常见的用法是给大小核划界：以 4 个 Cortex-A725（大核，capacity 1024）加 4 个 Cortex-A520（小核，capacity 约 252，按 `capacity-dmips-mhz` 归一化）为例。

```bash
mkdir /sys/fs/cgroup/bg /sys/fs/cgroup/fg
echo "+cpuset +cpu" > /sys/fs/cgroup/cgroup.subtree_control
echo "4-7" > /sys/fs/cgroup/bg/cpuset.cpus      # A520 cluster
echo "0-3" > /sys/fs/cgroup/fg/cpuset.cpus      # A725 cluster
echo $BG_PID > /sys/fs/cgroup/bg/cgroup.procs
echo $FG_PID > /sys/fs/cgroup/fg/cgroup.procs
```

两处只有异构才成立的语义：

- **`cpu.max` 的额度是 CPU 时间，不是算力。** 同样是 1 个 CPU 的额度，在小核簇上做完的功约是大核簇的 252/1024。
- **cpuset 划界之后，跨簇的放置不再由 cpu.weight 决定。** 两个组的 `cpuset.cpus` 没有交集，它们不为同一个 CPU 竞争，`cpu.weight` 只在各自的簇内起作用；"任务更适合大核还是小核"的判断只在同一个 cpuset 内部同时包含两类核时才由调度器（EAS）来做，cpuset 负责把边界画出来。

同构的 Arm AGI CPU 与 EPYC 9996 上没有这两条。

---

## 参考资料
- 源码：[kernel/cgroup/cpuset.c](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/cpuset.c>)｜[kernel/cgroup/cpuset-internal.h](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/cpuset-internal.h>)｜[kernel/cgroup/cpuset-v1.c](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/cgroup/cpuset-v1.c>)｜[include/linux/cpuset.h](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/cpuset.h>)｜[include/linux/sched.h](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/sched.h>)｜[kernel/sched/core.c](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/sched/core.c>)｜[kernel/sched/topology.c](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/kernel/sched/topology.c>)｜[mm/mempolicy.c](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/mm/mempolicy.c>)
- 内核文档：[Documentation/admin-guide/cgroup-v2.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v2.rst>)（"Cpuset" 一节，第 2439 行起）｜[Documentation/admin-guide/cgroup-v1/cpusets.rst](<../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/admin-guide/cgroup-v1/cpusets.rst>)
- 同系列：[README](../README.md)｜[009.CGroup核心机制深挖.md](../009.CGroup核心机制深挖.md)（attach 事务）｜[004.CGroup如何影响CPU调度.md](../004.CGroup如何影响CPU调度.md) §5｜[001 v1 vs v2](<../001.CGroup-v1Vsv2/000.Hierarchy(层级)的区别.md>) §6
