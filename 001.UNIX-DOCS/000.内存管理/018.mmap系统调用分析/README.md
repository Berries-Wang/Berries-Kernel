# mmap 系统调用分析（LINUX-7.1.3 / arm64）

> **版本基准**：内核取 [003.LINUX-7.1.3](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3)（下称 **7.1.3**），C 库取 [002.GLIBC-2.40](../../../000.SOURCE_CODE/002.GLIBC/000.GLIBC-2.40)。文中 `file:line` 全部为 `grep -n` 实测；代码块是源码原文摘录（`...` 表示省略的行），块首注释即出处。
> **分析基座**：arm64（AArch64、LP64；举例默认 4K 页，16K/64K 页的差异单独标注）；x86_64 只在 §1.3、§2.1 作对照。
> **姊妹篇**：[013.进程内存管理/002.mmap系统调用分析](../013.进程内存管理/002.mmap系统调用分析/README.md)（映射类型、`mmap` 复制文件示例，5.9 版，本篇不重复）、[024.Linux内核内存页面类型总览](../024.Linux内核内存页面类型总览.md) §2.1（缺页时才分配物理页）、[013.进程内存管理/003.缺页异常处理](../013.进程内存管理/003.缺页异常处理/README.md)、[000.线程栈.md](../000.线程栈.md)（线程栈就是一次 `mmap`）。

## 0. 一句话总结

`mmap()` 只做一件事：**在进程地址空间里登记一段 VMA**——检查参数、把 `prot/flags` 换算成 VMA 标志、找一段空闲地址、能并入相邻 VMA 就并入（并不了才新分配一个）、最后插进 `mm->mm_mt` 这棵 maple 树。它**不分配物理页、不建页表**；页表要等第一次访问触发缺页异常时才建立。

```text
mmap(addr, len, prot, flags, fd, offset)                 glibc
  |  sysdeps/unix/sysv/linux/mmap64.c:59    __mmap64(): check offset, MMAP_CALL(mmap, ...)
  v
svc #0                                                   user -> kernel
  |  arch/arm64/kernel/entry.S:528          vector "Synchronous 64-bit EL0"
  |  arch/arm64/kernel/entry-common.c:753   el0t_64_sync_handler() -> :734 el0_svc()
  v
arch/arm64/kernel/syscall.c:138             do_el0_svc(): scno = regs[8] = 222
  |  arch/arm64/kernel/syscall.c:38         invoke_syscall() -> sys_call_table[222]
  v
arch/arm64/kernel/sys.c:21                  SYSCALL_DEFINE6(mmap)
  |                                         off (bytes) page-aligned, off >> PAGE_SHIFT
  v
mm/mmap.c:568                              ksys_mmap_pgoff()
  |                                         fd -> struct file (fget), hugetlb size align
  v
mm/util.c:565                              vm_mmap_pgoff()
  |                                         LSM/fsnotify hooks, mmap_write_lock_killable()
  v
mm/mmap.c:336                              do_mmap()
  |  :349-380   sanity checks (len, pgoff overflow, map_count)
  |  :402       vm_flags |= calc_vm_prot_bits() | calc_vm_flag_bits()
  |  :408       __get_unmapped_area()      -> :738 generic_get_unmapped_area_topdown()
  |  :424-544   MAP_TYPE branches (file / anon, shared / private)
  v
mm/vma.c:2830                              mmap_region()
  |  mm/vma.c:2732                          __mmap_region()
  |     :2420  __mmap_setup()               collect overlapping VMAs, limits, commit
  |     :2766  vma_merge_new_range()        try to merge into prev / next
  |     :2771  __mmap_new_vma()             else: vm_area_alloc() + file->f_op->mmap()
  |     :2780  __mmap_complete()            unmap overlap, vm_stat_account(), page_prot
  v
return addr                                              (no page allocated yet)
```

> 图例速读：自上而下五层——① glibc 只做**偏移量对齐检查**和寄存器传参；② `svc` 同步异常进入内核后按系统调用号 222 查表；③ arm64 自己定义了 `mmap`（`sys.c:21`），因为内核内部用的是"页偏移" `pgoff`；④ `do_mmap()` 负责所有**参数语义**；⑤ `mmap_region()` 负责所有**VMA 数据结构操作**。锁只在 `vm_mmap_pgoff()` 里拿一次写锁（`mm/util.c:579`）。

## 1. 用户态：glibc 的 `mmap` 封装

### 1.1 arm64 上 `mmap` 就是 `__mmap64`

```c
// sysdeps/unix/sysv/linux/mmap64.c:59（:45-58 是本仓库加的中文说明注释，此处略）
void *
__mmap64 (void *addr, size_t len, int prot, int flags, int fd, off64_t offset)
{
  MMAP_CHECK_PAGE_UNIT ();

  if (offset & MMAP_OFF_MASK){
      return (void *) INLINE_SYSCALL_ERROR_RETURN_VALUE (EINVAL);
    }

  MMAP_PREPARE (addr, len, prot, flags, fd, offset);
#ifdef __NR_mmap2
  return (void *) MMAP_CALL (mmap2, addr, len, prot, flags, fd,
			     (off_t) (offset / MMAP2_PAGE_UNIT));
#else
  return (void *) MMAP_CALL (mmap, addr, len, prot, flags, fd, offset);
#endif
}
weak_alias (__mmap64, mmap64)
...
#ifdef __OFF_T_MATCHES_OFF64_T
weak_alias (__mmap64, mmap)
weak_alias (__mmap64, __mmap)
#endif
```

三个要点：

- LP64 下 `__OFF_T_MATCHES_OFF64_T` 为真（`sysdeps/unix/sysv/linux/bits/typesizes.h:82`），所以 `mmap`、`mmap64`、`__mmap` 三个符号都是 `__mmap64` 的别名（`mmap64.c:79-82`）；
- arm64 没有 `__NR_mmap2`，走 `#else` 分支：**6 个参数原样进寄存器**，`offset` 按**字节**传（`MMAP_CALL` 就是 `INLINE_SYSCALL_CALL`，`sysdeps/unix/sysv/linux/mmap_call.h:19-20`）；
- glibc 只查 `offset & MMAP_OFF_MASK`，无 `mmap2` 时高位掩码为 0（`mmap64.c:35`），低位掩码是 `MMAP2_PAGE_UNIT - 1`（`mmap_internal.h:43`）。`MMAP2_PAGE_UNIT` 默认 4096（`mmap_internal.h:28`），aarch64 没有覆盖它——所以 64K 页的系统上，一个"按 4K 对齐"的 offset 能通过 glibc，随后被内核按真实页大小拒掉（§2.1）。

### 1.2 系统调用表

```
// arch/arm64/tools/syscall_64.tbl:266
222	32	mmap2				sys_mmap2
// arch/arm64/tools/syscall_64.tbl:267
222	64	mmap				sys_mmap
```

同一个号 222：AArch32 兼容进程（`32`）用 `mmap2`（偏移以 4K 页为单位），AArch64 进程（`64`）用 `mmap`（偏移为字节）。本文只走 `64` 这一列。

### 1.3 对照：x86_64 为什么会有 `mmap2`

`mmap2` 的存在是因为 32 位架构的寄存器放不下"字节偏移 × 大文件"。通用代码里对应两个定义：`mm/mmap.c:613` 的 `SYSCALL_DEFINE6(mmap_pgoff, ...)`（直接收页偏移，供 `mmap2` 用）和 `mm/mmap.c:620-642` 的 `old_mmap`（`__ARCH_WANT_SYS_OLD_MMAP` 下、把 6 个参数打包成一个 `struct mmap_arg_struct` 的老式接口）。arm64 两个都不用。

## 2. 入口：`svc #0` 到 `SYSCALL_DEFINE6(mmap)`

### 2.1 异常入口与查表

`svc` 是同步异常，落在向量表第 0 组"Current EL with SP0, 64-bit"的 sync 槽：

```
// arch/arm64/kernel/entry.S:528
	kernel_ventry	0, t, 64, sync		// Synchronous 64-bit EL0
```

```c
// arch/arm64/kernel/entry-common.c:734
static void noinstr el0_svc(struct pt_regs *regs)
{
	...
// arch/arm64/kernel/entry-common.c:740
	do_el0_svc(regs);
```

```c
// arch/arm64/kernel/syscall.c:138
void do_el0_svc(struct pt_regs *regs)
{
	el0_svc_common(regs, regs->regs[8], __NR_syscalls, sys_call_table);
}
// arch/arm64/kernel/syscall.c:38
static void invoke_syscall(struct pt_regs *regs, unsigned int scno,
			   unsigned int sc_nr,
			   const syscall_fn_t syscall_table[])
{
	long ret;
	...
	if (likely(scno < sc_nr)) {
		syscall_fn_t syscall_fn;
		syscall_fn = syscall_table[array_index_nospec(scno, sc_nr)];
		ret = __invoke_syscall(regs, syscall_fn);
	} else {
		ret = do_ni_syscall(regs, scno);
	}

	syscall_set_return_value(current, regs, 0, ret);
}
```

系统调用号在 `x8`（`regs[8]`），参数在 `x0`~`x5`；`array_index_nospec()` 防止越界推测执行。返回值经 `syscall_set_return_value()` 写回 `x0`。

### 2.2 arm64 自己定义的 `mmap`

```c
// arch/arm64/kernel/sys.c:21
SYSCALL_DEFINE6(mmap, unsigned long, addr, unsigned long, len,
		unsigned long, prot, unsigned long, flags,
		unsigned long, fd, unsigned long, off)
{
	if (offset_in_page(off) != 0)
		return -EINVAL;

	return ksys_mmap_pgoff(addr, len, prot, flags, fd, off >> PAGE_SHIFT);
}
```

整个函数只干两件事：**按内核真实页大小复查偏移量**（`offset_in_page`），再把**字节偏移换成页偏移**。从这里开始内核内部统一用 `pgoff`（单位：页）。

## 3. `ksys_mmap_pgoff()`：把 `fd` 变成 `struct file`

```c
// mm/mmap.c:568
unsigned long ksys_mmap_pgoff(unsigned long addr, unsigned long len,
			      unsigned long prot, unsigned long flags,
			      unsigned long fd, unsigned long pgoff)
{
	struct file *file = NULL;
	unsigned long retval;

	if (!(flags & MAP_ANONYMOUS)) {
		audit_mmap_fd(fd, flags);
		file = fget(fd);
		if (!file)
			return -EBADF;
		if (is_file_hugepages(file)) {
			len = ALIGN(len, huge_page_size(hstate_file(file)));
		} else if (unlikely(flags & MAP_HUGETLB)) {
			retval = -EINVAL;
			goto out_fput;
		}
	} else if (flags & MAP_HUGETLB) {
		struct hstate *hs;

		hs = hstate_sizelog((flags >> MAP_HUGE_SHIFT) & MAP_HUGE_MASK);
		if (!hs)
			return -EINVAL;

		len = ALIGN(len, huge_page_size(hs));
		...
		file = hugetlb_file_setup(HUGETLB_ANON_FILE, len,
				mk_vma_flags(VMA_NORESERVE_BIT),
				HUGETLB_ANONHUGE_INODE,
				(flags >> MAP_HUGE_SHIFT) & MAP_HUGE_MASK);
		if (IS_ERR(file))
			return PTR_ERR(file);
	}

	retval = vm_mmap_pgoff(file, addr, len, prot, flags, pgoff);
out_fput:
	if (file)
		fput(file);
	return retval;
}
```

| 情况 | 动作 |
| - | - |
| 文件映射（无 `MAP_ANONYMOUS`） | `fget(fd)` 拿到 `struct file`，拿不到返回 `-EBADF`；大页文件把 `len` 向上对齐到大页大小 |
| `MAP_ANONYMOUS \| MAP_HUGETLB` | 按 `MAP_HUGE_*` 码找到 `hstate`，用 `hugetlb_file_setup()` 造一个"伪文件"（大页也需要 `vm_file` 做记账） |
| 普通 `MAP_ANONYMOUS` | `file == NULL`，直接往下走 |

## 4. `vm_mmap_pgoff()`：加锁与安全钩子

```c
// mm/util.c:565
unsigned long vm_mmap_pgoff(struct file *file, unsigned long addr,
	unsigned long len, unsigned long prot,
	unsigned long flag, unsigned long pgoff)
{
	loff_t off = (loff_t)pgoff << PAGE_SHIFT;
	unsigned long ret;
	struct mm_struct *mm = current->mm;
	unsigned long populate;
	LIST_HEAD(uf);

	ret = security_mmap_file(file, prot, flag);
	if (!ret)
		ret = fsnotify_mmap_perm(file, prot, off, len);
	if (!ret) {
		if (mmap_write_lock_killable(mm))
			return -EINTR;
		ret = do_mmap(file, addr, len, prot, flag, 0, pgoff, &populate,
			      &uf);
		mmap_write_unlock(mm);
		userfaultfd_unmap_complete(mm, &uf);
		if (populate)
			mm_populate(ret, populate);
	}
	return ret;
}
```

- 整条 `mmap` 路径**只在这里拿 `mmap_lock` 写锁**，`do_mmap()` 的注释明确要求"调用者必须持写锁"（`mm/mmap.c:310`）；
- `populate` 是 `do_mmap()` 的**输出参数**：只有 `MAP_LOCKED` 或单独的 `MAP_POPULATE` 才非零（`mm/mmap.c:561-564`），此时才在**放锁之后**调 `mm_populate()` 预先填页（`include/linux/mm.h:4173` → `mm/gup.c:1925` `__mm_populate`）。普通 `mmap` 这里是 0——**这就是"mmap 不分配物理页"的出处**。

## 5. `do_mmap()`：参数语义全在这里

```c
// mm/mmap.c:336
unsigned long do_mmap(struct file *file, unsigned long addr,
			unsigned long len, unsigned long prot,
			unsigned long flags, vm_flags_t vm_flags,
			unsigned long pgoff, unsigned long *populate,
			struct list_head *uf)
{
	struct mm_struct *mm = current->mm;
	int pkey = 0;

	*populate = 0;

	mmap_assert_write_locked(mm);

	if (!len)
		return -EINVAL;
	...
	/* force arch specific MAP_FIXED handling in get_unmapped_area */
	if (flags & MAP_FIXED_NOREPLACE)
		flags |= MAP_FIXED;

	if (!(flags & MAP_FIXED))
		addr = round_hint_to_min(addr);

	/* Careful about overflows.. */
	len = PAGE_ALIGN(len);
	if (!len)
		return -ENOMEM;

	/* offset overflow? */
	if ((pgoff + (len >> PAGE_SHIFT)) < pgoff)
		return -EOVERFLOW;

	/* Too many mappings? */
	if (mm->map_count > get_sysctl_max_map_count())
		return -ENOMEM;
	...
	vm_flags |= calc_vm_prot_bits(prot, pkey) | calc_vm_flag_bits(file, flags) |
			mm->def_flags | VM_MAYREAD | VM_MAYWRITE | VM_MAYEXEC;

	/* Obtain the address to map to. we verify (or select) it and ensure
	 * that it represents a valid section of the address space.
	 */
	addr = __get_unmapped_area(file, addr, len, pgoff, flags, vm_flags);
	if (IS_ERR_VALUE(addr))
		return addr;

	if (flags & MAP_FIXED_NOREPLACE) {
		if (find_vma_intersection(mm, addr, addr + len))
			return -EEXIST;
	}
	...
	addr = mmap_region(file, addr, len, vm_flags, pgoff, uf);
	if (!IS_ERR_VALUE(addr) &&
	    ((vm_flags & VM_LOCKED) ||
	     (flags & (MAP_POPULATE | MAP_NONBLOCK)) == MAP_POPULATE))
		*populate = len;
	return addr;
}
```

### 5.1 前置检查速查

| 检查 | 行 | 返回值 |
| - | - | - |
| `len == 0` | `:349` | `-EINVAL` |
| `PROT_READ` + `READ_IMPLIES_EXEC` 人格 → 补 `PROT_EXEC` | `:358-360` | （无） |
| `MAP_FIXED_NOREPLACE` 强制补 `MAP_FIXED` | `:363-364` | （无） |
| 非 `MAP_FIXED` 时把低于 `mmap_min_addr` 的 hint 抬到 `mmap_min_addr` | `:366-367` → `:221` | （无） |
| `PAGE_ALIGN(len)` 溢出为 0 | `:370-372` | `-ENOMEM` |
| `pgoff + len>>PAGE_SHIFT` 回绕 | `:375-376` | `-EOVERFLOW` |
| `mm->map_count` 超过 `vm.max_map_count` | `:379-380` | `-ENOMEM` |
| `MAP_FIXED_NOREPLACE` 与已有映射重叠 | `:412-415` | `-EEXIST` |
| `MAP_LOCKED` 但无 `CAP_IPC_LOCK` 能力 | `:417-419` | `-EPERM` |
| `VM_LOCKED` 超过 `RLIMIT_MEMLOCK` | `:421-422` → `:230` | `-EAGAIN` |

### 5.2 `prot` / `flags` → VMA 标志

```c
// include/linux/mman.h:132
#define _calc_vm_trans(x, bit1, bit2) \
  ((!(bit1) || !(bit2)) ? 0 : \
  ((bit1) <= (bit2) ? ((x) & (bit1)) * ((bit2) / (bit1)) \
   : ((x) & (bit1)) / ((bit1) / (bit2))))

/*
 * Combine the mmap "prot" argument into "vm_flags" used internally.
 */
static inline vm_flags_t
calc_vm_prot_bits(unsigned long prot, unsigned long pkey)
{
	return _calc_vm_trans(prot, PROT_READ,  VM_READ ) |
	       _calc_vm_trans(prot, PROT_WRITE, VM_WRITE) |
	       _calc_vm_trans(prot, PROT_EXEC,  VM_EXEC) |
	       arch_calc_vm_prot_bits(prot, pkey);
}

/*
 * Combine the mmap "flags" argument into "vm_flags" used internally.
 */
static inline vm_flags_t
calc_vm_flag_bits(struct file *file, unsigned long flags)
{
	return _calc_vm_trans(flags, MAP_GROWSDOWN,  VM_GROWSDOWN ) |
	       _calc_vm_trans(flags, MAP_LOCKED,     VM_LOCKED    ) |
	       _calc_vm_trans(flags, MAP_SYNC,	     VM_SYNC      ) |
#ifdef CONFIG_TRANSPARENT_HUGEPAGE
	       _calc_vm_trans(flags, MAP_STACK,	     VM_NOHUGEPAGE) |
#endif
	       arch_calc_vm_flag_bits(file, flags);
}
```

`_calc_vm_trans(x, bit1, bit2)` 是"把 `x` 里的 `bit1` 位平移成 `bit2` 位"的无分支写法（两个都是 2 的幂，所以乘/除即可）。arm64 的架构扩展把两个特有 `prot` 位也换算进来：

```c
// arch/arm64/include/uapi/asm/mman.h:7
#define PROT_BTI	0x10		/* BTI guarded page */
#define PROT_MTE	0x20		/* Normal Tagged mapping */
// arch/arm64/include/asm/mman.h:14
static inline vm_flags_t arch_calc_vm_prot_bits(unsigned long prot,
	unsigned long pkey)
{
	vm_flags_t ret = 0;

	if (system_supports_bti() && (prot & PROT_BTI))
		ret |= VM_ARM64_BTI;

	if (system_supports_mte() && (prot & PROT_MTE))
		ret |= VM_MTE;
	...
```

7.1.3 的 VMA 标志正处于从 `unsigned long vm_flags` 向**位图类型 `vma_flags_t`** 迁移的中间态（`include/linux/mm_types.h:877-880`，位号定义在 `include/linux/mm.h:293-394` 的 `DECLARE_VMA_BIT()` 枚举表里，`VM_READ = bit0`、`VM_WRITE = bit1`、`VM_EXEC = bit2`、`VM_SHARED = bit3`）。`do_mmap()` 这一层还在用旧式 `vm_flags_t`，进了 `mmap_region()` 才转成 `vma_flags_t`（`legacy_to_vma_flags()`，`mm/vma.c:2836`）。

### 5.3 `MAP_TYPE` 分支（`mm/mmap.c:424-544`）

| 输入 | 动作 | 行号 / 返回值 |
| - | - | - |
| 文件 + `MAP_SHARED` | 先把 `flags` 截成 `LEGACY_MAP_MASK`（未知标志静默丢弃，兼容老程序），再落入下一行 | `:437-446` |
| 文件 + `MAP_SHARED_VALIDATE` | 有非 legacy 标志 → `-EOPNOTSUPP`；`PROT_WRITE` 但文件没开写 → `-EACCES`；写交换文件 → `-ETXTBSY`；只追加（append-only）文件 → `-EACCES`；置 `VM_SHARED \| VM_MAYSHARE`，只读文件时清掉 `VM_MAYWRITE \| VM_SHARED` | `:447-467` |
| 文件 + `MAP_PRIVATE` | 文件没打开读 → `-EACCES`；`noexec` 挂载上要 `VM_EXEC` → `-EPERM`（并清 `VM_MAYEXEC`）；`can_mmap_file()` 不通过 → `-ENODEV`；带 `MAP_GROWSDOWN/GROWSUP` → `-EINVAL` | `:468-481` |
| 文件通用 | `memfd_check_seals_mmap()`（`mm/memfd.c:397`）把 sealing 限制反映到 `vm_flags` 上 | `:491-493` |
| 无文件 + `MAP_SHARED` | `pgoff = 0`，置 `VM_SHARED \| VM_MAYSHARE`（后面由 `shmem_zero_setup()` 配一个 shmem 文件）；带 `MAP_GROWSDOWN/GROWSUP` → `-EINVAL` | `:496-504` |
| 无文件 + `MAP_DROPPABLE` | 置 `VM_DROPPABLE \| VM_NORESERVE \| VM_WIPEONFORK \| VM_DONTDUMP`；和 `MAP_LOCKED \| MAP_HUGETLB` 或 `MAP_GROWSDOWN/GROWSUP` 同用 → `-EINVAL` | `:505-534` |
| 无文件 + `MAP_PRIVATE` | `pgoff = addr >> PAGE_SHIFT`（给 anon_vma 用） | `:535-540` |
| 其它 `MAP_TYPE` 值 | 文件分支 `:483-484`、匿名分支 `:541-542`，都返回 | `-EINVAL` |

`MAP_SHARED 0x01 / MAP_PRIVATE 0x02 / MAP_SHARED_VALIDATE 0x03 / MAP_DROPPABLE 0x08` 定义在 `include/uapi/linux/mman.h:17-20`，`MAP_FIXED 0x10 / MAP_ANONYMOUS 0x20 / MAP_POPULATE / MAP_STACK / MAP_FIXED_NOREPLACE` 等在 `include/uapi/asm-generic/mman-common.h:21-31`。

## 6. 找一段空闲地址：`__get_unmapped_area()`

```c
// mm/mmap.c:812
__get_unmapped_area(struct file *file, unsigned long addr, unsigned long len,
		unsigned long pgoff, unsigned long flags, vm_flags_t vm_flags)
{
	unsigned long (*get_area)(struct file *, unsigned long,
				  unsigned long, unsigned long, unsigned long)
				  = NULL;

	unsigned long error = arch_mmap_check(addr, len, flags);
	if (error)
		return error;

	/* Careful about overflows.. */
	if (len > TASK_SIZE)
		return -ENOMEM;

	if (file) {
		if (file->f_op->get_unmapped_area)
			get_area = file->f_op->get_unmapped_area;
	} else if (flags & MAP_SHARED) {
		...
		get_area = shmem_get_unmapped_area;
	}

	/* Always treat pgoff as zero for anonymous memory. */
	if (!file)
		pgoff = 0;

	if (get_area) {
		addr = get_area(file, addr, len, pgoff, flags);
	} else if (IS_ENABLED(CONFIG_TRANSPARENT_HUGEPAGE) && !file
		   && !addr /* no hint */
		   && IS_ALIGNED(len, PMD_SIZE)) {
		/* Ensures that larger anonymous mappings are THP aligned. */
		addr = thp_get_unmapped_area_vmflags(file, addr, len,
						     pgoff, flags, vm_flags);
	} else {
		addr = mm_get_unmapped_area_vmflags(file, addr, len,
						    pgoff, flags, vm_flags);
	}
	if (IS_ERR_VALUE(addr))
		return addr;

	if (addr > TASK_SIZE - len)
		return -ENOMEM;
	if (offset_in_page(addr))
		return -EINVAL;

	error = security_mmap_addr(addr);
	return error ? error : addr;
}
```

选路优先级：**文件自带 `get_unmapped_area`** > **共享匿名的 shmem 版本** > **THP 对齐版本**（匿名、无 hint、`len` 是 PMD 对齐）> **通用版本** `mm_get_unmapped_area_vmflags()`（`mm/mmap.c:802`），后者按 `MMF_TOPDOWN` 标志在 top-down / bottom-up 之间二选一。

### 6.1 默认路径：`generic_get_unmapped_area_topdown()`

```c
// mm/mmap.c:738
generic_get_unmapped_area_topdown(struct file *filp, unsigned long addr,
				  unsigned long len, unsigned long pgoff,
				  unsigned long flags, vm_flags_t vm_flags)
{
	struct vm_area_struct *vma, *prev;
	struct mm_struct *mm = current->mm;
	struct vm_unmapped_area_info info = {};
	const unsigned long mmap_end = arch_get_mmap_end(addr, len, flags);

	/* requested length too big for entire address space */
	if (len > mmap_end - mmap_min_addr)
		return -ENOMEM;

	if (flags & MAP_FIXED)
		return addr;

	/* requesting a specific address */
	if (addr) {
		addr = PAGE_ALIGN(addr);
		vma = find_vma_prev(mm, addr, &prev);
		if (mmap_end - len >= addr && addr >= mmap_min_addr &&
				(!vma || addr + len <= vm_start_gap(vma)) &&
				(!prev || addr >= vm_end_gap(prev)))
			return addr;
	}

	info.flags = VM_UNMAPPED_AREA_TOPDOWN;
	info.length = len;
	info.low_limit = PAGE_SIZE;
	info.high_limit = arch_get_mmap_base(addr, mm->mmap_base);
	info.start_gap = stack_guard_placement(vm_flags);
	if (filp && is_file_hugepages(filp))
		info.align_mask = huge_page_mask_align(filp);
	addr = vm_unmapped_area(&info);
	...
```

三步：① `MAP_FIXED` 直接返回；② 有 hint 且 `[addr, addr+len)` 不压任何 VMA、不越界 → 采纳 hint（**hint 只是建议**，不满足就丢弃）；③ 否则在 `[PAGE_SIZE, mm->mmap_base)` 里从高向低找第一个够大的洞（`vm_unmapped_area()` → `mm/vma.c:3023` `unmapped_area_topdown()`，基于 maple 树的 `mas_empty_area_rev`）。top-down 失败会退回从 `TASK_UNMAPPED_BASE` 自底向上再找一次（`:780-786`）。

### 6.2 arm64 的两个宏：48 位窗口与 52 位 opt-in

```c
// arch/arm64/include/asm/processor.h:55
#define DEFAULT_MAP_WINDOW_64	(UL(1) << VA_BITS_MIN)
#define TASK_SIZE_64		(UL(1) << vabits_actual)
#define TASK_SIZE_MAX		(UL(1) << VA_BITS)
...
// arch/arm64/include/asm/processor.h:96
#ifndef CONFIG_ARM64_FORCE_52BIT
#define arch_get_mmap_end(addr, len, flags) \
		(((addr) > DEFAULT_MAP_WINDOW) ? TASK_SIZE : DEFAULT_MAP_WINDOW)

#define arch_get_mmap_base(addr, base) ((addr > DEFAULT_MAP_WINDOW) ? \
					base + TASK_SIZE - DEFAULT_MAP_WINDOW :\
					base)
#endif /* CONFIG_ARM64_FORCE_52BIT */
```

含义：即使硬件支持 52 位 VA，内核默认也只在 48 位窗口（`DEFAULT_MAP_WINDOW_64 = 1 << 48`，256TB）里返回地址；只有 hint 本身大于窗口时才切到完整地址空间（官方说明见 [Documentation/arch/arm64/memory.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/arch/arm64/memory.rst) § "52-bit userspace VAs"）。

### 6.3 `mm->mmap_base` 从哪来

```c
// mm/util.c:399
unsigned long arch_mmap_rnd(void)
{
	unsigned long rnd;
	...
		rnd = get_random_long() & ((1UL << mmap_rnd_bits) - 1);

	return rnd << PAGE_SHIFT;
}
...
// mm/util.c:431
#define MIN_GAP		(SZ_128M)
#define MAX_GAP		(STACK_TOP / 6 * 5)

static unsigned long mmap_base(const unsigned long rnd, const struct rlimit *rlim_stack)
{
	...
	unsigned long gap = rlim_stack->rlim_cur;
	unsigned long pad = stack_guard_gap;

	/* Account for stack randomization if necessary */
	if (current->flags & PF_RANDOMIZE)
		pad += (STACK_RND_MASK << PAGE_SHIFT);

	/* Values close to RLIM_INFINITY can overflow. */
	if (gap + pad > gap)
		gap += pad;

	if (gap < MIN_GAP && MIN_GAP < MAX_GAP)
		gap = MIN_GAP;
	else if (gap > MAX_GAP)
		gap = MAX_GAP;

	return PAGE_ALIGN(STACK_TOP - gap - rnd);
}
...
// mm/util.c:465
void arch_pick_mmap_layout(struct mm_struct *mm, const struct rlimit *rlim_stack)
{
	unsigned long random_factor = 0UL;

	if (current->flags & PF_RANDOMIZE)
		random_factor = arch_mmap_rnd();

	if (mmap_is_legacy(rlim_stack)) {
		mm->mmap_base = TASK_UNMAPPED_BASE + random_factor;
		mm_flags_clear(MMF_TOPDOWN, mm);
	} else {
		mm->mmap_base = mmap_base(random_factor, rlim_stack);
		mm_flags_set(MMF_TOPDOWN, mm);
	}
}
```

- `arch_pick_mmap_layout()` 在 `execve` 时调一次（`fs/exec.c:1320`），所以 `mmap_base` **每个进程不同**（ASLR）；
- `gap` = 栈的软限制 + `stack_guard_gap`（256 页，`mm/mmap.c:940`）+ 栈随机化范围（`STACK_RND_MASK = 0x3ffff` 页，`arch/arm64/include/asm/elf.h:195`），下限 128MB、上限 `STACK_TOP/6*5`；
- **`ulimit -s unlimited` 会切到 legacy 布局**：`mmap_is_legacy()`（`mm/util.c:413`）在 `rlim_cur == RLIM_INFINITY` 时返回 1，`mmap_base = TASK_UNMAPPED_BASE + rnd`，改为自底向上分配。

随机化位数由 Kconfig 决定（`arch/arm64/Kconfig:297-314`），arm64 没定义 `ARCH_MMAP_RND_BITS_DEFAULT`，所以取 `ARCH_MMAP_RND_BITS_MIN`（`arch/Kconfig:1217-1218`）：

| 页大小 | `ARCH_MMAP_RND_BITS_MIN` | `ARCH_MMAP_RND_BITS_MAX`（VA_BITS=48/52） |
| - | - | - |
| 4K | 18（随机跨度 1GB） | 33 |
| 16K | 16（随机跨度 1GB） | 31 |
| 64K | 14（随机跨度 1GB） | 29 |

> 随机跨度 = `2^bits × 页大小`，三种页大小下都是 1GB；上限来自公式 `VA_BITS - PTDESC_TABLE_SHIFT`（`arch/arm64/Kconfig:302-303`）。运行期可用 `/proc/sys/vm/mmap_rnd_bits` 调整（`mm/mmap.c:1539-1547`）。

### 6.4 放到地址空间里看

```text
  +---------------------------------------------------------------------------+
  | user VA, arm64, 48-bit VA bits, 4K pages, randomize_va_space=2            |
  +---------------------------------------------------------------------------+
  |0x0000_ffff_ffff_ffff   STACK_TOP_MAX = DEFAULT_MAP_WINDOW_64 = 1<<48      |
  |   [stack]   VM_GROWSDOWN, grows downward, rlimit = RLIMIT_STACK           |
  |   ...                                                                     |
  |   <- STACK_TOP - gap - rnd   (gap: stack rlimit + guard gap + stack rnd)  |
  |   ^                                                                       |
  |   |   mmap area, top-down: high_limit = mm->mmap_base                     |
  |   |      PIE base (ELF_ET_DYN_BASE = 2/3 of the window), shared libs,     |
  |   |      anon maps, pthread stacks                                        |
  |   |      low_limit = PAGE_SIZE; overflow -> bottom-up from                |
  |   |      TASK_UNMAPPED_BASE = DEFAULT_MAP_WINDOW / 4                      |
  |   |                                                                       |
  |   <- mm->brk   (heap, grows upward, randomize_page(brk, SZ_1G))           |
  |   [bss] [data]                                                            |
  |   [text]                                                                  |
  |   ...                                                                     |
  |0x0000_0000_0001_0000   mmap_min_addr, e.g. 65536 with SELinux compiled in |
  |0x0000_0000_0000_0000   reserved, the null page                            |
  +---------------------------------------------------------------------------+
```

> 图例速读：新映射默认从 `mm->mmap_base`（紧贴栈下方、带随机偏移）**向下**长；`mmap_base` 的精确公式在 `mmap_base()`（`mm/util.c:434`）。PIE 可执行文件的基线 `ELF_ET_DYN_BASE = 2 * DEFAULT_MAP_WINDOW_64 / 3`（`arch/arm64/include/asm/elf.h:133`）是窗口 2/3 处的固定点，与 `mmap_base` 的随机无关。`mmap_min_addr` 取 `vm.mmap_min_addr` 与 `CONFIG_LSM_MMAP_MIN_ADDR` 的较大者（`security/min_addr.c:17-22`；后者在有 SELinux 时默认 65536，`security/Kconfig:173`），防止进程把内存映射到低地址配合空指针漏洞。

## 7. `mmap_region()`：真正建立 VMA

```c
// mm/vma.c:2830
unsigned long mmap_region(struct file *file, unsigned long addr,
			  unsigned long len, vm_flags_t vm_flags,
			  unsigned long pgoff, struct list_head *uf)
{
	unsigned long ret;
	bool writable_file_mapping = false;
	const vma_flags_t vma_flags = legacy_to_vma_flags(vm_flags);

	mmap_assert_write_locked(current->mm);

	/* Check to see if MDWE is applicable. */
	if (map_deny_write_exec(&vma_flags, &vma_flags))
		return -EACCES;

	/* Allow architectures to sanity-check the vm_flags. */
	if (!arch_validate_flags(vm_flags))
		return -EINVAL;

	/* Map writable and ensure this isn't a sealed memfd. */
	if (file && is_shared_maywrite(&vma_flags)) {
		int error = mapping_map_writable(file->f_mapping);

		if (error)
			return error;
		writable_file_mapping = true;
	}

	ret = __mmap_region(file, addr, len, vma_flags, pgoff, uf);

	/* Clear our write mapping regardless of error. */
	if (writable_file_mapping)
		mapping_unmap_writable(file->f_mapping);

	validate_mm(current->mm);
	return ret;
}
```

`mmap_region()` 只是外壳：MDWE（Memory Deny Write-Execute）检查、架构标志校验、共享可写映射的 `i_mmap_rwsem` 记账。真正的内容在 `__mmap_region()`：

```c
// mm/vma.c:2732
static unsigned long __mmap_region(struct file *file, unsigned long addr,
		unsigned long len, vma_flags_t vma_flags,
		unsigned long pgoff, struct list_head *uf)
{
	struct mm_struct *mm = current->mm;
	struct vm_area_struct *vma = NULL;
	bool have_mmap_prepare = file && file->f_op->mmap_prepare;
	VMA_ITERATOR(vmi, mm, addr);
	MMAP_STATE(map, mm, &vmi, addr, len, pgoff, vma_flags, file);
	struct vm_area_desc desc = {
		.mm = mm,
		.file = file,
		.action = {
			.type = MMAP_NOTHING, /* Default to no further action. */
		},
	};
	bool allocated_new = false;
	int error;

	map.check_ksm_early = can_set_ksm_flags_early(&map);

	error = __mmap_setup(&map, &desc, uf);
	if (!error && have_mmap_prepare)
		error = call_mmap_prepare(&map, &desc);
	if (error)
		goto abort_munmap;

	if (map.check_ksm_early)
		update_ksm_flags(&map);

	/* Attempt to merge with adjacent VMAs... */
	if (map.prev || map.next) {
		VMG_MMAP_STATE(vmg, &map, /* vma = */ NULL);

		vma = vma_merge_new_range(&vmg);
	}

	/* ...but if we can't, allocate a new VMA. */
	if (!vma) {
		error = __mmap_new_vma(&map, &vma, &desc.action);
		if (error)
			goto unacct_error;
		allocated_new = true;
	}

	if (have_mmap_prepare)
		set_vma_user_defined_fields(vma, &map);

	__mmap_complete(&map, vma);
	...
	return addr;
	...
}
```

7.1.3 把整次映射的上下文收进一个 `struct mmap_state`（`mm/vma.c:10-43`，用 `MMAP_STATE` 宏初始化，`:45-56`）；`have_mmap_prepare` 是新增的 `f_op->mmap_prepare` 驱动钩子（`include/linux/mm_types.h:825` `struct mmap_action`，`:899` `struct vm_area_desc`），旧的 `f_op->mmap` 路径仍然保留。内核文档已经把旧回调标为废弃（[Documentation/filesystems/mmap_prepare.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/filesystems/mmap_prepare.rst)）：

> The ``struct file->f_op->mmap()`` callback has been deprecated as it is both a stability and security risk, and doesn't always permit the merging of adjacent mappings resulting in unnecessary memory fragmentation.
>
> （`f_op->mmap()` 回调已被弃用：它既是稳定性风险也是安全风险，而且并不总能允许相邻映射合并，导致不必要的内存碎片。）

新钩子在**合并尝试之前**调用（`__mmap_region()` 里 `call_mmap_prepare()` 排在 `vma_merge_new_range()` 前面，`mm/vma.c:2754-2766`），所以驱动改写 VMA 字段不会破坏合并。

### 7.1 `__mmap_setup()`：先清场、再查限额

```c
// mm/vma.c:2420
static int __mmap_setup(struct mmap_state *map, struct vm_area_desc *desc,
			struct list_head *uf)
{
	...
	/* Find the first overlapping VMA and initialise unmap state. */
	vms->vma = vma_find(vmi, map->end);
	init_vma_munmap(vms, vmi, vms->vma, map->addr, map->end, uf,
			/* unlock = */ false);

	/* OK, we have overlapping VMAs - prepare to unmap them. */
	if (vms->vma) {
		...
		/* Prepare to unmap any existing mapping in the area */
		error = vms_gather_munmap_vmas(vms, &map->mas_detach);
		if (error) {
			/* On error VMAs will already have been reattached. */
			vms->nr_pages = 0;
			return error;
		}

		map->next = vms->next;
		map->prev = vms->prev;
	} else {
		map->next = vma_iter_next_rewind(vmi, &map->prev);
	}

	/* Check against address space limit. */
	if (!may_expand_vm(map->mm, &map->vma_flags, map->pglen - vms->nr_pages))
		return -ENOMEM;

	/* Private writable mapping: check memory availability. */
	if (accountable_mapping(map)) {
		map->charged = map->pglen;
		map->charged -= vms->nr_accounted;
		if (map->charged) {
			error = security_vm_enough_memory_mm(map->mm, map->charged);
			if (error)
				return error;
		}

		vms->nr_accounted = 0;
		vma_flags_set(&map->vma_flags, VMA_ACCOUNT_BIT);
	}
	...
	vms_clean_up_area(vms, &map->mas_detach);

	set_desc_from_map(desc, map);
	return 0;
}
```

- `MAP_FIXED` 压住旧映射时，这里先把重叠的 VMA 从树上"摘下"放进 `mas_detach`，并清掉它们的页表项（`vms_clean_up_area`）；**旧映射的解除要等新 VMA 建好之后才真正完成**（见 `__mmap_complete`）；
- `may_expand_vm()`（`mm/mmap.c:1333`）查 `RLIMIT_AS` / `RLIMIT_DATA`；
- `accountable_mapping()`（`mm/vma.c:2341`）：**私有可写、非大页、无 `VM_NORESERVE`** 的映射才向 overcommit 记账（`VM_ACCOUNT`），并置 `VMA_ACCOUNT_BIT`。

### 7.2 `__mmap_new_vma()`：合并不了就新分配

```c
// mm/vma.c:2535
static int __mmap_new_vma(struct mmap_state *map, struct vm_area_struct **vmap,
	struct mmap_action *action)
{
	...
	vma = vm_area_alloc(map->mm);
	if (!vma)
		return -ENOMEM;

	vma_iter_config(vmi, map->addr, map->end);
	vma_set_range(vma, map->addr, map->end, map->pgoff);
	vma->flags = map->vma_flags;
	vma->vm_page_prot = map->page_prot;

	if (vma_iter_prealloc(vmi, vma)) {
		error = -ENOMEM;
		goto free_vma;
	}

	if (map->file)
		error = __mmap_new_file_vma(map, vma);
	else if (vma_flags_test(&map->vma_flags, VMA_SHARED_BIT))
		error = shmem_zero_setup(vma);
	else
		vma_set_anonymous(vma);
	...
	/* Lock the VMA since it is modified after insertion into VMA tree */
	vma_start_write(vma);
	vma_iter_store_new(vmi, vma);
	map->mm->map_count++;
	vma_link_file(vma, action->hide_from_rmap_until_complete);
	...
}
```

三种"身份"在这里定下来：文件映射调 `f_op->mmap()`（`__mmap_new_file_vma`，`mm/vma.c:2483` → `:2496` `mmap_file`）；**共享匿名**调 `shmem_zero_setup()`（`mm/shmem.c:5929`）挂一个 shmem 文件；**私有匿名**只是 `vma_set_anonymous()`（`include/linux/mm.h:1526`）。然后 `vma_iter_store_new()` 把 VMA 插进 maple 树 `mm->mm_mt`（`include/linux/mm_types.h:1189`）。

VMA 本体（节选）：

```c
// include/linux/mm_types.h:932
struct vm_area_struct {
	/* The first cache line has the info for VMA tree walking. */

	union {
		struct {
			/* VMA covers [vm_start; vm_end) addresses within mm */
			unsigned long vm_start;
			unsigned long vm_end;
		};
		freeptr_t vm_freeptr; /* Pointer used by SLAB_TYPESAFE_BY_RCU */
	};
	...
	struct mm_struct *vm_mm;
	pgprot_t vm_page_prot;          /* Access permissions of this VMA. */

	/*
	 * Flags, see mm.h.
	 * To modify use vm_flags_{init|reset|set|clear|mod} functions.
	 * Preferably, use vma_flags_xxx() functions.
	 */
	union {
		/* Temporary while VMA flags are being converted. */
		const vm_flags_t vm_flags;
		vma_flags_t flags;
	};
	...
	struct anon_vma *anon_vma;	/* Serialized by page_table_lock */

	/* Function pointers to deal with this struct. */
	const struct vm_operations_struct *vm_ops;

	/* Information about our backing store: */
	unsigned long vm_pgoff;		/* Offset (within vm_file) in PAGE_SIZE
					   units */
	struct file * vm_file;		/* File we map to (can be NULL). */
	void * vm_private_data;		/* was vm_pte (shared mem) */
	...
} __randomize_layout;
```

### 7.3 `__mmap_complete()`：收尾

```c
// mm/vma.c:2610
static void __mmap_complete(struct mmap_state *map, struct vm_area_struct *vma)
{
	struct mm_struct *mm = map->mm;

	perf_event_mmap(vma);

	/* Unmap any existing mapping in the area. */
	vms_complete_munmap_vmas(&map->vms, &map->mas_detach);

	vm_stat_account(mm, vma->vm_flags, map->pglen);
	if (vma_test(vma, VMA_LOCKED_BIT)) {
		if (!vma_supports_mlock(vma))
			vma_clear_flags_mask(vma, VMA_LOCKED_MASK);
		else
			mm->locked_vm += map->pglen;
	}
	...
	if (pgtable_supports_soft_dirty())
		vma_set_flags(vma, VMA_SOFTDIRTY_BIT);

	vma_set_page_prot(vma);
}
```

`vma_set_page_prot()`（`mm/mmap.c:81`）按 VMA 标志算出 `vm_page_prot`，arm64 的查表在 `arch/arm64/mm/mmap.c:16-35` `protection_map[16]`（下标就是 `READ|WRITE|EXEC|SHARED` 四位）。

## 8. VMA 合并：`vma_merge_new_range()`

合并的目的不只是"省一个 `vm_area_struct`"——VMA 少了，`/proc/pid/maps` 短了、缺页路径的查找快了、`mprotect`/`munmap` 的分裂也少。条件写在 `is_mergeable_vma()`：

```c
// mm/vma.c:84
static inline bool is_mergeable_vma(struct vma_merge_struct *vmg, bool merge_next)
{
	struct vm_area_struct *vma = merge_next ? vmg->next : vmg->prev;
	vma_flags_t diff;

	if (!mpol_equal(vmg->policy, vma_policy(vma)))
		return false;

	diff = vma_flags_diff_pair(&vma->flags, &vmg->vma_flags);
	vma_flags_clear_mask(&diff, VMA_IGNORE_MERGE_FLAGS);

	if (!vma_flags_empty(&diff))
		return false;
	if (vma->vm_file != vmg->file)
		return false;
	if (!is_mergeable_vm_userfaultfd_ctx(vma, vmg->uffd_ctx))
		return false;
	if (!anon_vma_name_eq(anon_vma_name(vma), vmg->anon_name))
		return false;
	return true;
}
```

再加上"偏移要接得上"（私有匿名映射的 `pgoff = addr >> PAGE_SHIFT`，所以这一条对匿名映射自动成立）：

```c
// mm/vma.c:198
static bool can_vma_merge_before(struct vma_merge_struct *vmg)
{
	pgoff_t pglen = PHYS_PFN(vmg->end - vmg->start);

	if (is_mergeable_vma(vmg, /* merge_next = */ true) &&
	    is_mergeable_anon_vma(vmg, /* merge_next = */ true)) {
		if (vmg->next->vm_pgoff == vmg->pgoff + pglen)
			return true;
	}

	return false;
}
```

> `VMA_IGNORE_MERGE_FLAGS` 就是 `VMA_STICKY_FLAGS`（`include/linux/mm.h:643`、`:630`）：软脏标记和"可能有 guard region"这两位不同不阻止合并，合并后统一置上。

```text
  +---------------------------------------------------------------------+
  | vma_merge_new_range(), mm/vma.c:1058  (### = the new mapping)       |
  +---------------------------------------------------------------------+
  |case 1  merge into NEXT: expand next->vm_start downward              |
  |    new           |####|                                             |
  |    existing             |************|                              |
  +---------------------------------------------------------------------+
  |case 2  merge into PREV: expand prev->vm_end upward                  |
  |    new                  |####|                                      |
  |    existing  |************|                                         |
  +---------------------------------------------------------------------+
  |case 3  merge both: expand PREV and remove NEXT                      |
  |    new                  |####|                                      |
  |    existing  |***********|    |***********|                         |
  +---------------------------------------------------------------------+
  |case 4  no merge: flags / file / pgoff differ, or no neighbor at all |
  |    new                  |####|                                      |
  |    existing  |*****|                  |*********|                   |
  |                          -> fall through to __mmap_new_vma()        |
  +---------------------------------------------------------------------+
```

> 图例速读：四种情形与函数头注释一一对应（`mm/vma.c:1014-1056`）。① 只与后邻合并：`next->vm_start` 下移；② 只与前邻合并：`prev->vm_end` 上移；③ 两边都能合并：扩展 `prev` 并**删除 `next`**（要先 `dup_anon_vma()`，`mm/vma.c:1203-1204`）；④ 都不行：回到 §7.2 新建。特殊 VMA（`VM_IO`/`VM_PFNMAP`/`VM_MIXEDMAP`/`VM_DONTEXPAND`，合称 `VMA_SPECIAL_FLAGS`）一律不合并（`:1074`）。

## 9. 回到那句话：`mmap` 不碰物理页

整条链路上没有 `alloc_pages*()`、没有 `set_pte_at()`。物理页是**缺页异常**时才分配的：第一次访问这段地址 → MMU 查不到页表项 → `do_mem_abort()`（`arch/arm64/mm/fault.c:975`）→ `handle_mm_fault()`（`mm/memory.c:6699`）→ `handle_pte_fault()`（`:6383`）→ 匿名私有映射走 `do_anonymous_page()`（`:5337`）、文件映射走 `do_fault()`（`:6013`）。这一段详见 [024 §2.1](../024.Linux内核内存页面类型总览.md) 与 [013/003.缺页异常处理](../013.进程内存管理/003.缺页异常处理/README.md)。

唯一例外是 `MAP_POPULATE` / `MAP_LOCKED`：`do_mmap()` 置 `*populate = len`（`mm/mmap.c:561-564`），`vm_mmap_pgoff()` 在**放锁后**调 `mm_populate()` 预先触发缺页（`mm/util.c:585-586`）。

## 10. 反向操作：`munmap`

```c
// mm/mmap.c:1076
SYSCALL_DEFINE2(munmap, unsigned long, addr, size_t, len)
{
	addr = untagged_addr(addr);
	return __vm_munmap(addr, len, true);
}
```

```c
// mm/vma.c:3275
int __vm_munmap(unsigned long start, size_t len, bool unlock)
{
	int ret;
	struct mm_struct *mm = current->mm;
	LIST_HEAD(uf);
	VMA_ITERATOR(vmi, mm, start);

	if (mmap_write_lock_killable(mm))
		return -EINTR;

	ret = do_vmi_munmap(&vmi, mm, start, len, &uf, unlock);
	if (ret || !unlock)
		mmap_write_unlock(mm);

	userfaultfd_unmap_complete(mm, &uf);
	return ret;
}
```

链路：`do_vmi_munmap()`（`mm/vma.c:1630`，检查对齐/范围）→ `do_vmi_align_munmap()`（`:1583`：`vms_gather_munmap_vmas()` 把目标 VMA 摘到临时树上 → `vma_iter_clear_gfp()` 清 maple 树 → `vms_complete_munmap_vmas()` 清页表、刷 TLB、释放 VMA）。"先摘后清"的两段式与 `mmap` 的 `MAP_FIXED` 路径共用同一套 `vma_munmap_struct`。

## 11. 和 `/proc/pid/maps` 对账

每行由 `show_map_vma()`（`fs/proc/task_mmu.c:463`）打印，字段都来自 §7.2 那个 `vm_area_struct`：

| maps 字段 | 来源（`fs/proc/task_mmu.c`） |
| - | - |
| `start-end` | `vm_start` / `vm_end`（`:481-482`） |
| `rwxp/s` | `vm_flags`（`:467`）里的 `VM_READ/WRITE/EXEC/SHARED` 与 `VM_MAY*` |
| `offset` | 仅 `vm_file` 非空时：`vm_pgoff << PAGE_SHIFT`（`:478`）；匿名映射恒为 0 |
| `dev inode` | 仅 `vm_file` 非空时：`inode->i_sb->s_dev` 与 `inode->i_ino`（`:476-477`）；匿名映射恒为 `00:00 0` |
| `[stack]` / `[heap]` / `[anon:name]` / 文件路径 | `get_vma_name()`（`:485`）按 VMA 类型给出 |

调试时对不上，先看这一行是不是**被合并进了相邻 VMA**（§8）——返回的地址并不一定是某个 VMA 的 `vm_start`。

## 12. 5.9 vs 7.1.3 对照

| 主题 | Linux 5.9（`000.SOURCE_CODE/000.LINUX-5.9`） | Linux 7.1.3 | 影响 |
| - | - | - | - |
| 系统调用入口 | `arch/arm64/kernel/sys.c:21`（相同） | 同左 | 无变化 |
| `do_mmap` | `mm/mmap.c:1458` | `mm/mmap.c:336` | 基本检查未变 |
| `ksys_mmap_pgoff` | `mm/mmap.c:1645` | `mm/mmap.c:568` | |
| `vm_mmap_pgoff` | `mm/util.c:493` | `mm/util.c:565` | |
| 地址空间搜索 | 通用 `arch_get_unmapped_area(_topdown)` 已在 `mm/mmap.c:2215/2254` | `mm/mmap.c:725/793`（弱符号包装 `generic_*`） | 同为通用实现 |
| `mmap_base` / 布局 | `mm/util.c:343` `arch_mmap_rnd`、`:396` `arch_pick_mmap_layout` | `mm/util.c:399`、`:465` | 同为通用实现 |
| `mmap_region` | `mm/mmap.c:1780`，一个大函数 | 拆成 `mm/vma.c:2830` + `__mmap_region` `:2732` + `__mmap_setup/__mmap_new_vma/__mmap_complete` | 结构化，逻辑等价 |
| VMA 组织 | 链表 `mm->mmap` + 红黑树 `mm_rb`（`include/linux/mm_types.h:528/534`） | maple 树 `mm->mm_mt`（`include/linux/mm_types.h:1189`） | 查找/区间操作更简单 |
| 合并 | `vma_merge(mm, prev, addr, ...)` 多参数（`mm/mmap.c:1210`） | `vma_merge_new_range(struct vma_merge_struct *)`（`mm/vma.c:1058`） | 参数打包进 `vmg`，三种场景各自成函数 |
| VMA 标志类型 | `unsigned long vm_flags`（`include/linux/mm_types.h:449`） | 位图 `vma_flags_t`（`include/linux/mm_types.h:877-880`）+ 旧式 union | 迁移中间态 |
| 驱动钩子 | 只有 `f_op->mmap` | 新增 `f_op->mmap_prepare` + `struct mmap_action`（`include/linux/mm_types.h:825/899`） | 新驱动可只写声明式的 `mmap_prepare` |
| `munmap` | `__do_munmap` `mm/mmap.c:2879`、`do_munmap` `:2989` | `do_vmi_munmap` `mm/vma.c:1630`、`do_vmi_align_munmap` `:1583` | |

## 参考资料

- 内核文档：[Documentation/mm/process_addrs.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/mm/process_addrs.rst)（进程地址空间/VMA 总览，7.1.3 里原 `Documentation/mm/mmap.rst` 的内容并入了这里）、[Documentation/filesystems/mmap_prepare.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/filesystems/mmap_prepare.rst)（驱动 `mmap_prepare` 回调 HOWTO）、[Documentation/arch/arm64/memory.rst](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/arch/arm64/memory.rst)（arm64 地址空间）
- glibc 2.40：`sysdeps/unix/sysv/linux/mmap64.c`、`mmap_internal.h`、`mmap_call.h`
- 本仓库姊妹篇：见文首。示例代码：[003.TEST-SPACE/012.File_Copy_Use_mmap.c](../../../003.TEST-SPACE/012.File_Copy_Use_mmap.c)
- 源码锚点：`arch/arm64/kernel/sys.c:21`、`mm/mmap.c:336/568/613/812`、`mm/util.c:399/465/565`、`mm/vma.c:1058/2535/2732/2830`
