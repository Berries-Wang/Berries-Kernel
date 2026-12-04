# DTS 设备树：从源码文本到驱动匹配（LINUX-7.1.3 / arm64）

> **定位**：DTS 全链路——**语法（dts/dtsi）→ 编译（dtc）→ 二进制（DTB/FDT）→ bootloader 交接（x0）→ 内核加载与解扁平化（`device_node` 树）→ 设备实例化 → 驱动匹配**。主基准 [003.LINUX-7.1.3](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3)（下称 **7.1.3**），`file:line` 全部为 `grep -n` 实测；代码块是源码原文摘录（`...` 表示省略的行），块首注释即出处。
> **姊妹篇**：[029.内核启动/002.Linux内核启动与设备树](../029.内核启动/002.Linux内核启动与设备树.md)（5.9 版，启动时间线视角：加载→解析→应用五阶段）、[029.内核启动/000.pgd_set_fixmap原理](../029.内核启动/000.pgd_set_fixmap原理.md)（`FIX_FDT` 窗口的页表机制）。本篇不重复时序，专注"设备树本身"和"驱动怎么用上它"。
> **分析基座**：arm64；示例文件用内核自带的 vexpress 板级 dts（QEMU `-M virt` 的启动日志见 [029/README](../029.内核启动/README.md)）。

## 0. 一句话总结

**设备树 = 把"板子上有什么硬件、挂在哪、怎么配"从内核代码里剥离成一份数据**：源文件是 DTS 文本，`dtc` 编译成扁平二进制 DTB，bootloader 把 DTB 物理地址放进 `x0` 交给内核，内核 `unflatten_device_tree()` 把它展开成 `struct device_node` 树，再把节点逐个实例化成设备，驱动才能匹配上。

```text
 board.dts --(cpp + dtc)--> board.dtb --(bootloader: x0 = dtb PA)--> kernel
   ^                                                                       |
   | #include                                                   fixmap: FIX_FDT window
   v                                                                       v
 soc.dtsi / vendor.dtsi                                     early_init_dt_scan()   flat scan: chosen, memory
                                                                           |
                                                                           v
                                                            unflatten_device_tree()  struct device_node tree
                                                                           |
                                                                           v
                                                 of_platform_default_populate_init()  (arch_initcall_sync)
                                                                           |
                                            +------------------------------+------------------------------+
                                            |                                                             |
                                   compatible has "arm,primecell"?                      other compatible
                                            |                                                             |
                                            v                                                             v
                                 of_amba_device_create()                          of_platform_device_create_pdata()
                                            |                                                             |
                                            v                                                             v
                                 amba bus: amba_match()                         platform bus: platform_match()
                                 reads PID/CID registers,                       of_match_table vs compatible
                                 compares with driver id_table                  string (prefix, case-insensitive)
                                            |                                                             |
                                            v                                                             v
                                        .probe()                                                       .probe()
```

> 图例速读：设备树在第 ③ 步之前只是一块**只读的字节流**（按 token 线性扫描）；解扁平化之后才有真正的树结构可以遍历；设备的实例化要等到 initcall 阶段。注意末端分叉——**带 `arm,primecell` 的节点走 AMBA 总线，靠硬件 ID 绑定驱动，而不是靠 `compatible`**（§6.2）。

## 1. 为什么要有设备树

没有设备树的年代，每块板一个 `arch/arm/mach-xxx/board-*.c`（board file），把 GPIO/IRQ/内存等**写死在内核里**——内核镜像和板子一一绑定，不可移植。设备树（源自 **Open Firmware** 的 IEEE 1275，故内核接口全是 `of_` 前缀）把这份描述变成**启动时传入的数据**：

| | board file（旧） | 设备树（新） |
| - | - | - |
| 硬件描述位置 | 内核源码 C 文件 | 独立的 DTS 文本，编译为 DTB |
| 换板子 | 改内核、重编译 | 换 DTB（或同一内核 + 不同 dtb） |
| 描述形式 | 逐个 `platform_device_register()` | 节点树，`of_platform_populate()` 批量产 device |
| 单一内核镜像多板 | 不可能 | 可以（`compatible` 匹配） |

内核侧的运行模型官方文档：[Documentation/devicetree/usage-model.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/usage-model.rst)。

## 2. DTS 语法骨架（真实文件为例）

以内核自带的板级文件 [arch/arm64/boot/dts/arm/vexpress-v2f-1xv7-ca53x2.dts](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/arch/arm64/boot/dts/arm/vexpress-v2f-1xv7-ca53x2.dts) 为例（共 152 行，可通读；下面是根节点部分）：

```dts
// arch/arm64/boot/dts/arm/vexpress-v2f-1xv7-ca53x2.dts:13
/dts-v1/;

#include <dt-bindings/interrupt-controller/arm-gic.h>
#include "arm/arm/vexpress-v2m-rs1.dtsi"

/ {
	model = "V2F-1XV7 Cortex-A53x2 SMM";
	arm,hbi = <0x247>;
	arm,vexpress,site = <0xf>;
	compatible = "arm,vexpress,v2f-1xv7,ca53x2", "arm,vexpress,v2f-1xv7", "arm,vexpress";
	interrupt-parent = <&gic>;
	#address-cells = <2>;
	#size-cells = <2>;
	...
	chosen {
		stdout-path = "serial0:38400n8";
	};

	aliases {
		serial0 = &v2m_serial0;
		serial1 = &v2m_serial1;
		...
	};

	cpus {
		#address-cells = <2>;
		#size-cells = <0>;

		cpu@0 {
			device_type = "cpu";
			compatible = "arm,cortex-a53";
			reg = <0 0>;
			next-level-cache = <&L2_0>;
		};
		...
		L2_0: l2-cache0 {
			compatible = "cache";
			cache-level = <2>;
			cache-unified;
		};
	};

	memory@80000000 {
		device_type = "memory";
		reg = <0 0x80000000 0 0x80000000>; /* 2GB @ 2GB */
	};
```

语法五要素（都能在上例找到）：

| 要素 | 写法 | 说明 |
| - | - | - |
| 节点 | `name@unitaddr { ... };` | `@` 后须与 `reg` 首单元一致；无 `reg` 的节点用纯名 |
| 属性 | `key = <u32...>;` / `"字符串"` / `[byte...]` / 三者混合列表 | 无值属性 `key;` 是开关位 |
| label + phandle | `L2_0: l2-cache0 {...}` 与 `<&L2_0>` | 编译器为被引用的节点分配 `phandle` 整数，`<&label>` 即引用它 |
| cells 约定 | `#address-cells` / `#size-cells` | 决定**子节点**的 `reg` 怎么切分：`reg = <addr... size...>`，上例 `memory` 节点 = 2 个 u32 地址 + 2 个 u32 长度 |
| include | `#include "*.dtsi"` + `dt-bindings/...` | 走 C 预处理器；`.dtsi` 是"被 include 的片段" |

第 16 行 `#include "arm/arm/vexpress-v2m-rs1.dtsi"` 里的第一个 `arm` 是 `scripts/dtc/include-prefixes/` 下的目录别名（指向 `arch/arm/boot/dts`），所以这个文件实际在 `arch/arm/boot/dts/arm/vexpress-v2m-rs1.dtsi`——arm32/arm64 共用同一份外设描述。

`.dts` 与 `.dtsi` 的分层（include 链，自顶向下越来越板级专属）：

```text
 board.dts            board specific: RAM size, enabled devices, aliases
   |-- vendor.dtsi   vendor evaluation board commons        (vexpress-v2m-rs1.dtsi)
   |-- soc.dtsi      the whole SoC: CPUs, buses, controllers (per-SoC directory)
   `-- dt-bindings/  constants (GIC flags, clock ids, ...)
```

> 图例速读：后写的同名属性**覆盖**先 include 的——板级 `.dts` 就是靠覆盖 `.dtsi` 里的默认值来裁剪（`status = "okay"/"disabled"`）。

绑定（bindings）契约：每个可被驱动的节点，其必带属性在 [Documentation/devicetree/bindings/](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/bindings/) 里有 YAML 规范（DT Schema），`make dt_binding_check` 用它校验 DTS 写法。

## 3. 编译：dtc 与 DTB

规则与工具都在内核树里，一条规则两步走——**先过 C 预处理器，再过 dtc**：

```make
# scripts/Makefile.dtbs:131
quiet_cmd_dtc = DTC $(quiet_dtb_check_tag) $@
      cmd_dtc = \
	$(HOSTCC) -E $(dtc_cpp_flags) -x assembler-with-cpp -o $(dtc-tmp) $< ; \
	$(DTC) -o $@ -b 0 $(addprefix -i,$(dir $<) $(DTC_INCLUDE)) \
	       $(DTC_FLAGS) -d $(depfile).dtc.tmp $(dtc-tmp) ; \
	cat $(depfile).pre.tmp $(depfile).dtc.tmp > $(depfile) \
	$(cmd_dtb_check)
```

```shell
make dtbs                  # 按 arch/arm64/boot/dts/*/ 里的 dtb-y 清单批量编译
# 手工单发:
dtc -I dts -O dtb -o board.dtb board.dts     # -@ 选项附带符号, 供 overlay 用
dtc -I dtb -O dts -o board.roundtrip.dts board.dtb    # 反编译, 学习 DTB 的好工具
```

dtc 本体是内核自带的编译器：[scripts/dtc/dtc.c](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/scripts/dtc/dtc.c)（词法/语法 [dtc-lexer.l](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/scripts/dtc/dtc-lexer.l) / [dtc-parser.y](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/scripts/dtc/dtc-parser.y)，语义检查 [checks.c](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/scripts/dtc/checks.c)）——源文件先被解析成一棵"活树"，再按深度优先拉平成 blob。

## 4. DTB（= FDT）二进制格式

DTB 是 **FDT（Flattened Device Tree）**：一棵被"深度优先拉平"的节点树 + 公共字符串池：

```text
  +-----------------------------------------------------------------------------+
  | DTB = FDT blob, all multi-byte fields big-endian (fdt.h:12)                 |
  +-----------------------------------------------------------------------------+
  |offset 0     struct fdt_header, 40 bytes                                     |
  |             magic = 0xd00dfeed, totalsize, off_dt_struct,                   |
  |             off_dt_strings, off_mem_rsvmap, version, boot_cpuid_phys        |
  +-----------------------------------------------------------------------------+
  |             memory reservation block                                        |
  |             (fdt_reserve_entry { address, size } pairs, 16 bytes each,      |
  |              terminated by an all-zero entry)                               |
  +-----------------------------------------------------------------------------+
  |off_dt_struct   structure block: a token stream of big-endian u32            |
  |             FDT_BEGIN_NODE(0x1) "cpus\0"      padded to 4 bytes             |
  |               FDT_BEGIN_NODE      "cpu@0\0"                                 |
  |                 FDT_PROP(0x3) len nameoff      payload...                   |
  |               FDT_END_NODE(0x2)                                             |
  |             FDT_END_NODE                                                    |
  |             FDT_END(0x9)                                                    |
  +-----------------------------------------------------------------------------+
  |off_dt_strings   strings block: property names, NUL separated, de-duplicated |
  |             "compatible\0device_type\0reg\0status\0..."                     |
  +-----------------------------------------------------------------------------+
```

> 图例速读：头部 40 字节给出后面三块的位置；**保留内存块**告诉内核"哪些物理区间固件在用，不许动"（§9）；**结构块**只有三种 token（开始节点 / 属性 / 结束节点），树形关系完全靠 BEGIN/END 的配对表达，**没有任何指针**——正因如此，bootloader 才能把 blob 原样搬到任何 8 字节对齐的地址；**字符串块**把属性名去重存放，`FDT_PROP` 里只记 4 字节偏移。

对应的 C 结构：

```c
// scripts/dtc/libfdt/fdt.h:12
struct fdt_header {
	fdt32_t magic;			 /* magic word FDT_MAGIC */
	fdt32_t totalsize;		 /* total size of DT block */
	fdt32_t off_dt_struct;		 /* offset to structure */
	fdt32_t off_dt_strings;		 /* offset to strings */
	fdt32_t off_mem_rsvmap;		 /* offset to memory reserve map */
	fdt32_t version;		 /* format version */
	fdt32_t last_comp_version;	 /* last compatible version */
	...
};
...
// scripts/dtc/libfdt/fdt.h:41
struct fdt_property {
	fdt32_t tag;
	fdt32_t len;
	fdt32_t nameoff;
	char data[];
};
// scripts/dtc/libfdt/fdt.h:50
#define FDT_MAGIC	0xd00dfeed	/* 4: version, 4: total size */
...
// scripts/dtc/libfdt/fdt.h:53
#define FDT_BEGIN_NODE	0x1		/* Start node: full name */
#define FDT_END_NODE	0x2		/* End node */
#define FDT_PROP	0x3		/* Property: name off,
					   size, content */
#define FDT_NOP		0x4		/* nop */
...
#define FDT_END		0x9
```

要点：

- **全大端**（历史沿袭 Open Firmware），内核读出来要 `be32_to_cpu()`；
- 内核两道校验 `magic == 0xd00dfeed`：先在 fixmap 窗口读出 blob 时验（`fdt_magic()`，[arch/arm64/mm/fixmap.c:162](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/arch/arm64/mm/fixmap.c)），正式扫描前再走 `fdt_check_header()`（`drivers/of/fdt.c:1213`）；
- 操作库是 [scripts/dtc/libfdt/](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/scripts/dtc/libfdt/)（`fdt_magic()` / `fdt_totalsize()` / `fdt_getprop()` / `fdt_next_node()`，早期扫描与 boot loader 工具共用）。

## 5. 交接与内核侧加载（7.1.3 锚点）

boot 协议对 DTB 的要求（[Documentation/arch/arm64/booting.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/arch/arm64/booting.rst)）：

```text
# Documentation/arch/arm64/booting.rst:53
The device tree blob (dtb) must be placed on an 8-byte boundary and must
not exceed 2 megabytes in size. Since the dtb will be mapped cacheable
using blocks of up to 2 megabytes in size, it must not be placed within
any 2M region which must be mapped with any specific attributes.
```

```text
# Documentation/arch/arm64/booting.rst:165
    - x0 = physical address of device tree blob (dtb) in system RAM.
```

> 中文：DTB 必须 8 字节对齐、不超过 2MB（因为内核会按最大 2MB 的块映射它），且不能落在需要特殊映射属性的 2M 区域内；`x0` = DTB 在系统内存中的物理地址。

`head.S` 的 `preserve_boot_args()`（`arch/arm64/kernel/head.S:170`）把 `x0` 存进 `__fdt_pointer`：

```text
# arch/arm64/kernel/head.S:231
	str_l	x21, __fdt_pointer, x5		// Save FDT pointer
```

内核侧三步（与 [029/002](../029.内核启动/002.Linux内核启动与设备树.md) 的五阶段图衔接，此处只列 7.1.3 行号）：

```c
// arch/arm64/kernel/setup.c:292（setup_arch 内）
	setup_machine_fdt(__fdt_pointer);
// arch/arm64/kernel/setup.c:342
		unflatten_device_tree();
```

### 5.1 ① `setup_machine_fdt()`：映射 + 早期扫描

```c
// arch/arm64/kernel/setup.c:170
static void __init setup_machine_fdt(phys_addr_t dt_phys)
{
	int size = 0;
	void *dt_virt = fixmap_remap_fdt(dt_phys, &size, PAGE_KERNEL);
	const char *name;

	if (dt_virt)
		memblock_reserve(dt_phys, size);
	...
	if (!early_init_dt_scan(dt_virt, dt_phys)) {
		pr_crit("\n"
			"Error: invalid device tree blob: PA=%pa, VA=%px, size=%d bytes\n"
			"The dtb must be 8-byte aligned and must not exceed 2 MB in size.\n"
			...
		while (true)
			cpu_relax();
	}

	/* Early fixups are done, map the FDT as read-only now */
	fixmap_remap_fdt(dt_phys, &size, PAGE_KERNEL_RO);

	name = of_flat_dt_get_machine_name();
	if (!name)
		return;

	pr_info("Machine model: %s\n", name);
```

- `fixmap_remap_fdt()`（`arch/arm64/mm/fixmap.c:137`）借 `FIX_FDT` 槽位（`MAX_FDT_SIZE = SZ_2M`，`arch/arm64/include/asm/boot.h:13`）把 blob 映射进来：先只映射 1 页读出 `magic` 和 `totalsize`，够大再补映射（`:159-172`）；不合法直接返回 `NULL`；
- `memblock_reserve()`：**把 DTB 所在物理内存保护起来**，后续 memblock 不会再把它分出去；
- `early_init_dt_scan()` 失败 → 打印原因并原地 `cpu_relax()` 死循环（此时太早，连 `BUG()` 都不能用）；
- 早期修正做完后**重映射为只读**（`PAGE_KERNEL_RO`），之后谁也改不了这份数据；
- `Machine model:` 日志就来自根节点的 `model` 属性。

早期扫描本身：

```c
// drivers/of/fdt.c:1207
bool __init early_init_dt_verify(void *dt_virt, phys_addr_t dt_phys)
{
	if (!dt_virt)
		return false;

	/* check device tree validity */
	if (fdt_check_header(dt_virt))
		return false;

	/* Setup flat device-tree pointer */
	initial_boot_params = dt_virt;
	initial_boot_params_pa = dt_phys;
	of_fdt_crc32 = crc32_be(~0, initial_boot_params,
				fdt_totalsize(initial_boot_params));

	/* Initialize {size,address}-cells info */
	early_init_dt_scan_root();

	return true;
}
...
// drivers/of/fdt.c:1229
void __init early_init_dt_scan_nodes(void)
{
	int rc;

	/* Retrieve various information from the /chosen node */
	rc = early_init_dt_scan_chosen(boot_command_line);
	if (rc)
		pr_warn("No chosen node found, continuing without\n");

	/* Setup memory, calling early_init_dt_add_memory_arch */
	early_init_dt_scan_memory();
	...
}
```

```c
// drivers/of/fdt.c:544
int __init of_scan_flat_dt(int (*it)(unsigned long node,
				     const char *uname, int depth,
				     void *data),
			   void *data)
{
	const void *blob = initial_boot_params;
	const char *pathp;
	int offset, rc = 0, depth = -1;

	if (!blob)
		return 0;

	for (offset = fdt_next_node(blob, -1, &depth);
	     offset >= 0 && depth >= 0 && !rc;
	     offset = fdt_next_node(blob, offset, &depth)) {

		pathp = fdt_get_name(blob, offset, NULL);
		rc = it(offset, pathp, depth, data);
	}
	return rc;
}
```

这一步**不建树**，只是用 `fdt_next_node()` 在 token 流上线性走一遍，摘出三样启动必需的信息：`/chosen/bootargs` → 内核命令行（`early_init_dt_scan_chosen`，`:1092`）；根节点的 `#address-cells/#size-cells`（`:1002`）；`device_type = "memory"` 节点的 `reg` → `memblock_add()`（`:1038`）。

### 5.2 ② `unflatten_device_tree()`：展开成运行期树

```c
// drivers/of/fdt.c:1283
void __init unflatten_device_tree(void)
{
	void *fdt = initial_boot_params;

	/* Save the statically-placed regions in the reserved_mem array */
	fdt_scan_reserved_mem_late();

	/* Populate an empty root node when bootloader doesn't provide one */
	if (!fdt) {
		fdt = (void *) __dtb_empty_root_begin;
		...
	}

	__unflatten_device_tree(fdt, NULL, &of_root,
				early_init_dt_alloc_memory_arch, false);

	/* Get pointer to "/chosen" and "/aliases" nodes for use everywhere */
	of_alias_scan(early_init_dt_alloc_memory_arch);

	unittest_unflatten_overlay_base();
}
```

`__unflatten_device_tree()`（`drivers/of/fdt.c:351`）是**两趟扫描**：

```c
// drivers/of/fdt.c:376
	if (fdt_check_header(blob)) {
		pr_err("Invalid device tree blob header\n");
		return NULL;
	}

	/* First pass, scan for size */
	size = unflatten_dt_nodes(blob, NULL, dad, NULL);
	if (size <= 0)
		return NULL;
	...
	mem = dt_alloc(size + 4, __alignof__(struct device_node));
	...
	/* Second pass, do actual unflattening */
	ret = unflatten_dt_nodes(blob, mem, dad, mynodes);
```

第一趟 `dryrun`（`mem == NULL`）只累计"整棵树需要多少内存"，一次性从 memblock 分配（`early_init_dt_alloc_memory_arch` → `memblock_alloc_or_panic`，`:1202-1205`）；第二趟才真正填充。所以运行期的 `device_node` 树住在**一整块连续内存**里。每个节点这样构造：

```c
// drivers/of/fdt.c:208
	len++;

	np = unflatten_dt_alloc(mem, sizeof(struct device_node) + len,
				__alignof__(struct device_node));
	if (!dryrun) {
		char *fn;
		of_node_init(np);
		np->full_name = fn = ((char *)np) + sizeof(*np);

		memcpy(fn, pathp, len);

		if (dad != NULL) {
			np->parent = dad;
			np->sibling = dad->child;
			dad->child = np;
		}
	}

	populate_properties(blob, offset, mem, np, pathp, dryrun);
```

节点名紧跟在 `struct device_node` 后面；子节点用头插法挂到 `dad->child`（所以最后要 `reverse_nodes()` 恢复 dts 里的顺序，`:329-330`）。

```text
  +-------------------------------------------------------------------------------+
  | flat DTB (tokens)  ->  struct device_node tree (of_root)                      |
  +-------------------------------------------------------------------------------+
  |DTB, depth-first token stream          device_node tree after unflatten        |
  +-------------------------------------------------------------------------------+
  |/                       <-- root       of_root (struct device_node)            |
  |  cpus                                    |-- cpus                             |
  |    cpu@0                                  |   |-- cpu@0                       |
  |    cpu@1                                  |   `-- cpu@1                       |
  |  chosen                                  |-- chosen                           |
  |  aliases                                 |-- aliases                          |
  |  memory@80000000                         `-- memory@80000000                  |
  +-------------------------------------------------------------------------------+
  |each node: one struct device_node + a singly linked list of struct property;   |
  |parent / child / sibling pointers give the tree shape (include/linux/of.h:48). |
  +-------------------------------------------------------------------------------+
```

> 图例速读：左列是 blob 里的 token 顺序（深度优先），右列是展开后的树。`of_root` 指向根节点；`of_alias_scan()`（`drivers/of/base.c:1917`）顺带缓存 `of_chosen` / `of_aliases` 两个全局指针，并把 `serial0 = &v2m_serial0` 这类别名拆成"stem + id"建索引（`of_alias_get_id()`，`:1992`）。bootloader 没给 DTB 时用内核内置的 `__dtb_empty_root` 兜底（`drivers/of/empty_root.dts`）。

运行期的两个核心结构：

```c
// include/linux/of.h:28
struct property {
	char	*name;
	int	length;
	void	*value;
	struct property *next;
	...
};
...
// include/linux/of.h:48
struct device_node {
	const char *name;
	phandle phandle;
	const char *full_name;
	struct fwnode_handle fwnode;

	struct	property *properties;
	struct	property *deadprops;	/* removed properties */
	struct	device_node *parent;
	struct	device_node *child;
	struct	device_node *sibling;
	...
	void	*data;
	...
};
```

注意 **`value` 仍是 DTB 里的大端字节流**，读整数要经过 `of_property_read_*` 系列做字节序转换（§7.2）。`struct device_node` 里没有 `type` 字段——`device_type` 只是一个普通属性，用 `of_property_read_string()` 读。

## 6. 设备实例化与驱动匹配

### 6.1 节点 → 设备：`of_platform_default_populate_init()`

```c
// drivers/of/platform.c:472
int of_platform_default_populate(struct device_node *root,
				 const struct of_dev_auxdata *lookup,
				 struct device *parent)
{
	static const struct of_device_id match_table[] = {
		{ .compatible = "simple-bus", },
		{ .compatible = "simple-mfd", },
		{ .compatible = "isa", },
#ifdef CONFIG_ARM_AMBA
		{ .compatible = "arm,amba-bus", },
#endif /* CONFIG_ARM_AMBA */
		{} /* Empty terminated list */
	};

	return of_platform_populate(root, match_table, lookup, parent);
}
```

```c
// drivers/of/platform.c:443
int of_platform_populate(struct device_node *root,
			const struct of_device_id *matches,
			const struct of_dev_auxdata *lookup,
			struct device *parent)
{
	int rc = 0;

	root = root ? of_node_get(root) : of_find_node_by_path("/");
	if (!root)
		return -EINVAL;
	...
	for_each_child_of_node_scoped(root, child) {
		rc = of_platform_bus_create(child, matches, lookup, parent, true);
		if (rc)
			break;
	}
	...
	of_node_set_flag(root, OF_POPULATED_BUS);
```

`of_platform_default_populate_init()`（`:501`，`arch_initcall_sync`，`:604`）先单独处理 `/reserved-memory`、`/firmware`、`simple-framebuffer`，最后 `of_platform_default_populate(NULL, NULL, NULL)` 处理整棵树（`:599`）。真正的递归在 `of_platform_bus_create()`：

```c
// drivers/of/platform.c:336
	/* Make sure it has a compatible property */
	if (strict && (!of_property_present(bus, "compatible"))) {
		pr_debug("%s() - skipping %pOF, no compatible prop\n",
			 __func__, bus);
		return 0;
	}

	/* Skip nodes for which we don't want to create devices */
	if (unlikely(of_match_node(of_skipped_node_table, bus))) {
		pr_debug("%s() - skipping %pOF node\n", __func__, bus);
		return 0;
	}
	...
	if (of_device_is_compatible(bus, "arm,primecell")) {
		/*
		 * Don't return an error here to keep compatibility with older
		 * device tree files.
		 */
		of_amba_device_create(bus, bus_id, platform_data, parent);
		return 0;
	}

	dev = of_platform_device_create_pdata(bus, bus_id, platform_data, parent);
	if (!dev || !of_match_node(matches, bus))
		return 0;

	for_each_child_of_node_scoped(bus, child) {
		pr_debug("   create child: %pOF\n", child);
		rc = of_platform_bus_create(child, matches, lookup, &dev->dev, strict);
		if (rc)
			break;
	}
```

```text
  +-----------------------------------------------------------------------------+
  | node -> platform_device -> driver, drivers/of/platform.c                    |
  +-----------------------------------------------------------------------------+
  |of_platform_default_populate_init()        arch_initcall_sync (:604)         |
  |  `-- of_platform_default_populate(NULL)    match_table: simple-bus etc.     |
  |        `-- of_platform_populate(root)      (:443)                           |
  |              `-- for each child: of_platform_bus_create(child, strict=true) |
  |                    |-- no "compatible"?            -> skip (:337)           |
  |                    |-- in of_skipped_node_table?   -> skip (:344)           |
  |                    |-- OF_POPULATED_BUS already?   -> skip (:349)           |
  |                    |-- compatible "arm,primecell"? -> of_amba_device_create |
  |                    |-- of_platform_device_create_pdata(np)   (:151)         |
  |                    |     |-- status not okay -> NULL (:161)                 |
  |                    |     |-- OF_POPULATED set   -> NULL (:162)              |
  |                    |     `-- of_device_alloc(): reg -> resources (:97)      |
  |                    `-- recurse into children (:374)                         |
  +-----------------------------------------------------------------------------+
```

> 图例速读：`strict = true` 表示"没有 `compatible` 的节点不实例化"（`/chosen`、`/aliases`、`/cpus` 这类纯描述节点因此不会变成设备）。**只有节点自身匹配 `matches`（`simple-bus` 等"简单总线"）才会继续向下递归**——这就是 SoC 里到处写 `compatible = "simple-bus"` 的原因。`status = "disabled"` 的节点在 `of_platform_device_create_pdata()` 里被跳过（`of_device_is_available()`，`drivers/of/platform.c:161`）。

platform 设备在这里落地：

```c
// drivers/of/platform.c:151
static struct platform_device *of_platform_device_create_pdata(
					struct device_node *np,
					const char *bus_id,
					void *platform_data,
					struct device *parent)
{
	struct platform_device *dev;

	pr_debug("create platform device: %pOF\n", np);

	if (!of_device_is_available(np) ||
	    of_node_test_and_set_flag(np, OF_POPULATED))
		return NULL;

	dev = of_device_alloc(np, bus_id, parent);
```

`of_device_alloc()`（`:97`）把 `reg` 解析成 `resource[]`（`of_address_to_resource()`），并挂上 `of_node`。设备名由 `of_device_make_bus_id()`（`drivers/of/device.c:284`）生成——能翻译 `reg` 就用 **`<地址>.<节点名>`**，这就是启动日志里 `9000000.pl011`、`pl061_gpio 9030000.pl061` 的来历。

### 6.2 匹配的第一条路：platform 总线，按 `compatible` 字符串

```c
// drivers/base/platform.c:1361
static int platform_match(struct device *dev, const struct device_driver *drv)
{
	struct platform_device *pdev = to_platform_device(dev);
	struct platform_driver *pdrv = to_platform_driver(drv);
	int ret;

	/* When driver_override is set, only bind to the matching driver */
	ret = device_match_driver_override(dev, drv);
	if (ret >= 0)
		return ret;

	/* Attempt an OF style match first */
	if (of_driver_match_device(dev, drv))
		return 1;

	/* Then try ACPI style match */
	if (acpi_driver_match_device(dev, drv))
		return 1;

	/* Then try to match against the id table */
	if (pdrv->id_table)
		return platform_match_id(pdrv->id_table, pdev) != NULL;

	/* fall-back to driver name match */
	return (strcmp(pdev->name, drv->name) == 0);
}
```

OF 匹配优先于 ACPI、id_table、名字匹配三层：

```c
// drivers/of/device.c:26
const struct of_device_id *of_match_device(const struct of_device_id *matches,
					   const struct device *dev)
{
	if (!matches || !dev->of_node || dev->of_node_reused)
		return NULL;
	return of_match_node(matches, dev->of_node);
}
```

```c
// drivers/of/base.c:338
static int __of_device_is_compatible(const struct device_node *device,
				     const char *compat, const char *type, const char *name)
{
	const struct property *prop;
	const char *cp;
	int index = 0, score = 0;

	/* Compatible match has highest priority */
	if (compat && compat[0]) {
		prop = __of_find_property(device, "compatible", NULL);
		for (cp = of_prop_next_string(prop, NULL); cp;
		     cp = of_prop_next_string(prop, cp), index++) {
			if (of_compat_cmp(cp, compat, strlen(compat)) == 0) {
				score = INT_MAX/2 - (index << 2);
				break;
			}
		}
		if (!score)
			return 0;
	}
	...
```

两个容易忽略的细节，都藏在这一段里：

- **前缀匹配**：`of_compat_cmp(cp, compat, strlen(compat))` 是 `strcasecmp()`（`include/linux/of.h:967`），只比较**驱动字符串长度**个字符——驱动的 `compatible` 是节点字符串的**前缀**（不分大小写）就算命中；
- **越靠前分越高**：节点 `compatible` 列表第 0 项命中得 `INT_MAX/2`，之后每靠后一项扣 4 分；`__of_match_node()`（`drivers/of/base.c:1139`）遍历驱动表取最高分。

驱动侧的声明（[include/linux/mod_devicetable.h:282](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/include/linux/mod_devicetable.h)）：

```c
// include/linux/mod_devicetable.h:282
struct of_device_id {
	char	name[32];
	char	type[32];
	char	compatible[128];
	const void *data;
};
```

`name`/`type` 是按节点名、`device_type` 匹配的老式字段（几乎不用）；`data` 在命中后由 `of_device_get_match_data()`（`drivers/of/device.c:173-182`）交给驱动，放设备特化数据。

### 6.3 匹配的第二条路：AMBA 总线，按硬件 ID（vexpress 的串口走这条）

示例板上的串口节点（`arch/arm/boot/dts/arm/vexpress-v2m-rs1.dtsi:299`）：

```dts
// arch/arm/boot/dts/arm/vexpress-v2m-rs1.dtsi:299
				v2m_serial0: serial@90000 {
					compatible = "arm,pl011", "arm,primecell";
					reg = <0x090000 0x1000>;
					interrupts = <5>;
					clocks = <&v2m_oscclk2>, <&smbclk>;
					clock-names = "uartclk", "apb_pclk";
				};
```

因为带 `arm,primecell`，`of_platform_bus_create()` 把它交给 `of_amba_device_create()`（`drivers/of/platform.c:206`）——建成 **`amba_device`**、挂 **amba 总线**，而不是 platform 设备：

```c
// drivers/of/platform.c:206
static struct amba_device *of_amba_device_create(struct device_node *node,
						 const char *bus_id,
						 void *platform_data,
						 struct device *parent)
{
	struct amba_device *dev;
	int ret;

	pr_debug("Creating amba device %pOF\n", node);

	if (!of_device_is_available(node) ||
	    of_node_test_and_set_flag(node, OF_POPULATED))
		return NULL;
```

节点里的 `reg`（`:240`）变成 `amba_device` 的资源；`arm,primecell-periphid` 属性可以**手工顶替硬件 ID**（`:238`），没有这个属性时由 `amba_match()` 现场读：

```c
// drivers/amba/bus.c:208
static int amba_match(struct device *dev, const struct device_driver *drv)
{
	struct amba_device *pcdev = to_amba_device(dev);
	const struct amba_driver *pcdrv = to_amba_driver(drv);

	mutex_lock(&pcdev->periphid_lock);
	if (!pcdev->periphid) {
		int ret = amba_read_periphid(pcdev);
		...
	}
	mutex_unlock(&pcdev->periphid_lock);

	/* When driver_override is set, only bind to the matching driver */
	if (pcdev->driver_override)
		return !strcmp(pcdev->driver_override, drv->name);

	return amba_lookup(pcdrv->id_table, pcdev) != NULL;
}
```

```c
// drivers/amba/bus.c:173
	/*
	 * Read pid and cid based on size of resource
	 * they are located at end of region
	 */
	for (pid = 0, i = 0; i < 4; i++)
		pid |= (readl(tmp + size - 0x20 + 4 * i) & 255) << (i * 8);
	for (cid = 0, i = 0; i < 4; i++)
		cid |= (readl(tmp + size - 0x10 + 4 * i) & 255) << (i * 8);
	...
// drivers/amba/bus.c:50
static const struct amba_id *
amba_lookup(const struct amba_id *table, struct amba_device *dev)
{
	while (table->mask) {
		if (((dev->periphid & table->mask) == table->id) &&
			((dev->cid != CORESIGHT_CID) ||
			 (amba_cs_uci_id_match(table, dev))))
			return table;
		table++;
	}
	return NULL;
}
```

PL011 驱动是 `amba_driver`，用外设 ID 表匹配：

```c
// drivers/tty/serial/amba-pl011.c:3167
static const struct amba_id pl011_ids[] = {
	{
		.id	= 0x00041011,
		.mask	= 0x000fffff,
		.data	= &vendor_arm,
	},
	...
};
...
// drivers/tty/serial/amba-pl011.c:3188
static struct amba_driver pl011_driver = {
	.drv = {
		.name	= "uart-pl011",
		...
	},
	.id_table	= pl011_ids,
	.probe		= pl011_probe,
	.remove		= pl011_remove,
};
```

所以对 vexpress/QEMU 上的串口，整条链是：**DT 提供"这里有一个 Prime Cell、地址 0x900000、中断号…"→ 内核建 `amba_device` → `amba_match()` 读出 PID/CID → `periphid = 0x00041011` 命中 `pl011_ids` → `pl011_probe()`**。`compatible = "arm,pl011"` 在这条路上**不参与绑定**，它的作用是：满足 binding 规范、生成 uevent 里的 `MODALIAS=of:N<节点名>T<compatible>C<compatible>…`（`of_device_uevent_modalias()`，`drivers/of/device.c:253`）以便 `modprobe` 按别名加载模块，以及供 `of_dev_lookup()` 按 `compatible`（和地址）匹配板级 auxdata（`drivers/of/platform.c:275`）。uevent 里另有一组 `OF_NAME` / `OF_COMPATIBLE_N` / `OF_COMPATIBLE_<i>` 变量（`of_device_uevent()`，`drivers/of/device.c:215`）。同一个驱动文件里的 SBSA 串口则走第一条路——`platform_driver` + `.of_match_table = sbsa_uart_of_match`（`amba-pl011.c:3142-3161`，`compatible = "arm,sbsa-uart"`）。

启动日志对账（QEMU virt，5.9 实测样例在 [029/README](../029.内核启动/README.md)）：

| 日志 | 出处 |
| - | - |
| `Machine model: linux,dummy-virt` | 根节点 `model` 属性（`setup.c:202-206`） |
| `9000000.pl011: ttyAMA0 at MMIO 0x9000000 (irq = 39, ...)` | 设备名 = `reg` 地址 + 节点名（`of_device_make_bus_id()`）；`ttyAMA0` 的 `0` 取自 `/aliases` 里的 `serial0`（`of_alias_get_id(np, "serial")`，`drivers/tty/serial/amba-pl011.c:2862`） |

## 7. 驱动作者视角：OF API 速查

### 7.1 找节点

| 目的 | API | 位置 |
| - | - | - |
| 按路径找 | `of_find_node_by_path()` → `of_find_node_opts_by_path()` | `drivers/of/base.c:975` |
| 按 `compatible` 找 | `of_find_compatible_node()` / `for_each_matching_node()` | `drivers/of/base.c:1091` |
| 遍历子节点 | `for_each_child_of_node_scoped(parent, child)` | `include/linux/of.h:1525` |
| 按名字找子节点 | `of_get_child_by_name()` | `drivers/of/base.c:882` |
| 按 phandle 找 | `of_find_node_by_phandle()` | `drivers/of/base.c:1258` |
| 自己的节点 | `dev->of_node`（device core 已挂好） | `drivers/of/platform.c:129` |

`_scoped` 版本用 `__free(device_node)` 自动 `of_node_put()`（`of.h:1526`），不再需要手工配对释放引用。驱动 `probe()` 里判断 `compatible` 用 `of_device_is_compatible()`（`base.c:379`）。

### 7.2 读属性

```c
// include/linux/of.h:1465
static inline int of_property_read_u32(const struct device_node *np,
				       const char *propname,
				       u32 *out_value)
{
	return of_property_read_u32_array(np, propname, out_value, 1);
}
```

```c
// drivers/of/property.c:405
int of_property_read_variable_u32_array(const struct device_node *np,
			       const char *propname, u32 *out_values,
			       size_t sz_min, size_t sz_max)
{
	size_t sz, count;
	const __be32 *val = of_find_property_value_of_size(np, propname,
						(sz_min * sizeof(*out_values)),
						(sz_max * sizeof(*out_values)),
						&sz);

	if (IS_ERR(val))
		return PTR_ERR(val);
	...
	count = sz;
	while (count--)
		*out_values++ = be32_to_cpup(val++);

	return sz;
}
```

```c
// drivers/of/property.c:131
static void *of_find_property_value_of_size(const struct device_node *np,
			const char *propname, u32 min, u32 max, size_t *len)
{
	const struct property *prop = of_find_property(np, propname, NULL);

	if (!prop)
		return ERR_PTR(-EINVAL);
	if (!prop->value)
		return ERR_PTR(-ENODATA);
	if (prop->length < min)
		return ERR_PTR(-EOVERFLOW);
	if (max && prop->length > max)
		return ERR_PTR(-EOVERFLOW);
	...
```

| 目的 | API | 位置 |
| - | - | - |
| 读单个 u32 / u64 / 字符串 | `of_property_read_u32()` / `of_property_read_u64()` / `of_property_read_string()` | `include/linux/of.h:1465`（内联）/ `drivers/of/property.c:446` / `:530` |
| 读定长数组 | `of_property_read_u32_array(np, name, out, n)` → `of_property_read_variable_u32_array()` | `drivers/of/property.c:405` |
| 读第 i 个 u32 | `of_property_read_u32_index()` | `drivers/of/property.c:234` |
| 字符串列表里找名字（`clock-names` 等） | `of_property_match_string()` | `drivers/of/property.c:560` |
| 开关位属性 | `of_property_read_bool()` | `drivers/of/property.c:45` |
| 只判断存在 | `of_property_present()` | `include/linux/of.h:1320` |
| 拿原始字节流 | `of_get_property(np, name, &len)` → `of_find_property()` | `drivers/of/base.c:299` / `:229` |

错误码约定（见上两段代码）：属性不存在 `-EINVAL`；属性没值 `-ENODATA`；长度不足或超出 `[-EOVERFLOW]`。

### 7.3 `reg` → 资源：`#address-cells` 怎么用

```c
// drivers/of/address.c:686
const __be32 *__of_get_address(struct device_node *dev, int index, int bar_no,
			       u64 *size, unsigned int *flags)
{
	const __be32 *prop;
	unsigned int psize;
	struct device_node *parent __free(device_node) = of_get_parent(dev);
	const struct of_bus *bus;
	int onesize, i, na, ns;
	...
	/* match the parent's bus type */
	bus = of_match_bus(parent);
	...
	/* Get "reg" or "assigned-addresses" property */
	prop = of_get_property(dev, bus->addresses, &psize);
	if (prop == NULL)
		return NULL;
	psize /= 4;

	bus->count_cells(dev, &na, &ns);
	if (!OF_CHECK_ADDR_COUNT(na))
		return NULL;

	onesize = na + ns;
	for (i = 0; psize >= onesize; psize -= onesize, prop += onesize, i++) {
		u32 val = be32_to_cpu(prop[0]);
		/* PCI bus matches on BAR number instead of index */
		if (((bar_no >= 0) && ((val & 0xff) == ((bar_no * 4) + PCI_BASE_ADDRESS_0))) ||
		    ((index >= 0) && (i == index))) {
			if (size)
				*size = of_read_number(prop + na, ns);
			if (flags)
				*flags = bus->get_flags(prop);
			return prop;
		}
	}
	return NULL;
}
```

`reg` 的每个表项占 `na + ns` 个 u32（`na`/`ns` 取自**父节点**的 `#address-cells/#size-cells`）。驱动里一般不直接用它，而是：

| 目的 | API | 位置 |
| - | - | - |
| 第 index 个 `reg` → `struct resource`（已做 `ranges` 地址翻译） | `of_address_to_resource()` → `__of_address_to_resource()` → `of_translate_address()` | `drivers/of/address.c:1091` / `:1041` / `:585` |
| 直接 ioremap | `of_iomap()` | `drivers/of/address.c:1116` |

`of_translate_address()` 沿父链逐级套用 `ranges` 属性（`__of_translate_address()`，`:496`），把"总线地址"换成 CPU 物理地址；没有 `ranges` 的父节点表示 1:1 透传。

### 7.4 中断

```c
// drivers/of/irq.c:39
unsigned int irq_of_parse_and_map(struct device_node *dev, int index)
{
	struct of_phandle_args oirq;
	unsigned int ret;

	if (of_irq_parse_one(dev, index, &oirq))
		return 0;

	ret = irq_create_of_mapping(&oirq);
	of_node_put(oirq.np);

	return ret;
}
```

```c
// drivers/of/irq.c:452
	/* Try the new-style interrupts-extended first */
	res = of_parse_phandle_with_args(device, "interrupts-extended",
					"#interrupt-cells", index, out_irq);
	if (!res) {
		p = out_irq->np;
	} else {
		/* Look for the interrupt parent. */
		p = of_irq_find_parent(device);
		/* Get size of interrupt specifier */
		if (!p || of_property_read_u32(p, "#interrupt-cells", &intsize))
			return -EINVAL;
		...
```

两种写法：`interrupts = <...>` 配合祖先节点的 `interrupt-parent = <&gic>`（每个 u32 的含义由中断控制器的 `#interrupt-cells` 决定）；或 `interrupts-extended = <&gic GIC_SPI 5 IRQ_TYPE_LEVEL_HIGH>` 每个中断自带 phandle。示例节点只写了 `<5>` 一个 u32，是因为母板总线节点声明了 `#interrupt-cells = <1>` 并用 `interrupt-map` 把它翻译成 GIC 格式（`arch/arm/boot/dts/arm/vexpress-v2m-rs1.dtsi:109-111`）——`of_irq_parse_one()` 最后一步的 `of_irq_parse_raw()`（`:481` → `:246`）就是处理这个映射。`of_irq_parse_one()`（`:428`）把结果整理成"中断控制器节点 + 参数"（`struct of_phandle_args`），再由 `irq_create_of_mapping()` 找到该控制器的 irq domain 翻译成 Linux IRQ 号。驱动里更常用 `platform_get_irq(pdev, i)`，它内部就是这条链。

### 7.5 phandle + 参数列表

`clocks = <&v2m_oscclk2>, <&smbclk>;` 这类"phandle 带参数"的列表，用 `of_parse_phandle_with_args()`（`include/linux/of.h:1072` → `__of_parse_phandle_with_args()`，`drivers/of/base.c:1437`）解析：被引用节点里的 `#clock-cells` 说明每个表项跟几个 u32。迭代器版 `of_phandle_iterator_init/next()`（`:1302` / `:1335`）适合遍历。

## 8. 运行期可见性：sysfs 与 procfs

```c
// drivers/of/base.c:184
void __init of_core_init(void)
{
	struct device_node *np;

	of_platform_register_reconfig_notifier();

	/* Create the kset, and register existing nodes */
	mutex_lock(&of_mutex);
	of_kset = kset_create_and_add("devicetree", NULL, firmware_kobj);
	if (!of_kset) {
		mutex_unlock(&of_mutex);
		pr_err("failed to register existing nodes\n");
		return;
	}
	for_each_of_allnodes(np) {
		__of_attach_node_sysfs(np);
		...
	}
	mutex_unlock(&of_mutex);

	/* Symlink in /proc as required by userspace ABI */
	if (of_root)
		proc_symlink("device-tree", NULL, "/sys/firmware/devicetree/base");
}
```

| 路径 | 内容 | 出处 |
| - | - | - |
| `/sys/firmware/devicetree/base/` | 每个节点一个 kobject 目录，每个属性一个二进制文件（`cat` 出来就是原始字节流） | `__of_attach_node_sysfs()`（`drivers/of/kobj.c:115`）、`__of_add_property_sysfs()`（`:63`：重名的节点/属性追加 `#1`、`#2`…，见 `safe_name()` `:40`；属性名以 `security-` 开头的只对 root 可读且大小报告为 0，防密码泄漏） |
| `/proc/device-tree` | 指向上面目录的符号链接（历史 ABI） | `drivers/of/base.c:205-207` |
| `/sys/firmware/fdt` | 原始 DTB 的副本（只读） | `of_fdt_raw_init()`（`drivers/of/fdt.c:1332`，`late_initcall`）；启动后树被改过（CRC 不符）就不创建 |

## 9. `reserved-memory`：固件专用内存

```c
// drivers/of/fdt.c:497
void __init early_init_fdt_scan_reserved_mem(void)
{
	int n;
	int res;
	u64 base, size;

	if (!initial_boot_params)
		return;

	fdt_reserve_elfcorehdr();
	fdt_scan_reserved_mem();

	/* Process header /memreserve/ fields */
	for (n = 0; ; n++) {
		res = fdt_get_mem_rsv(initial_boot_params, n, &base, &size);
		if (res) {
			pr_err("Invalid memory reservation block index %d\n", n);
			break;
		}
		if (!size)
			break;
		memblock_reserve(base, size);
	}
}
```

`/reserved-memory` 的子节点先按两种形态处理（`fdt_scan_reserved_mem()`，`drivers/of/of_reserved_mem.c:316`）：

- **静态**：带 `reg` → `__reserved_mem_reserve_reg()` 直接 `memblock_reserve()`（或 `memblock_mark_nomap()`，对应 `no-map` 属性）；
- **动态**：只有 `size`（可带 `align` / `alloc-ranges`）→ 等所有静态区域都登记完，再 `__reserved_mem_alloc_size()` 找地方分配——顺序刻意排在后面，避免动态区压到静态区上。

之后 `fdt_scan_reserved_mem_late()`（`:253`，由 `unflatten_device_tree()` 调用）把节点展开成 `struct reserved_mem` 数组，带 `compatible` 的区域再调 `RESERVEDMEM_OF_DECLARE()` 注册的回调（`__reserved_mem_init_node()`，`:573`），例如 `shared-dma-pool` → CMA（`kernel/dma/contiguous.c:601`）或 per-device 一致性 DMA 池（`kernel/dma/coherent.c:409`）、`restricted-dma-pool` → SWIOTLB（`kernel/dma/swiotlb.c:1900`）。设备通过 `memory-region = <&x>` 属性引用这些区域（`of_reserved_mem_device_init_by_idx()`，`:677`）。

## 10. overlay：运行期改树

```c
// drivers/of/overlay.c:985
int of_overlay_fdt_apply(const void *overlay_fdt, u32 overlay_fdt_size,
			 int *ret_ovcs_id, const struct device_node *base)
{
	void *new_fdt;
	void *new_fdt_align;
	void *overlay_mem;
	int ret;
	u32 size;
	struct overlay_changeset *ovcs;
```

应用一个 `.dtbo` 的步骤（同文件）：

1. `of_overlay_fdt_apply()`（`:985`）：校验头，把 blob **复制一份**，`of_fdt_unflatten_tree()` 展开成一棵**孤立的** `device_node` 树；
2. `of_overlay_apply()`（`:917`）→ `init_overlay_changeset()`（`:742`）：定位每个 fragment 的 `target`，处理 phandle 冲突和 `/__symbols__` 节点（`:781-822`）；
3. `build_changeset()`（`:630`）：把"要加/要改/要删的节点和属性"整理成 `of_changeset`；
4. 发 `OF_OVERLAY_PRE_APPLY` 通知 → `of_changeset_apply()` 真正修改活树 → `OF_OVERLAY_POST_APPLY` 通知，平台总线收到通知后为新节点补建设备（`of_platform_notify`）。

撤销用 `of_overlay_remove()`（`:1188`）。7.1.3 的 `drivers/of/` 下没有 configfs 之类的通用用户态入口，调用方是内置 dtbo 的驱动（如 `drivers/misc/lan966x_pci.c:131`）和 unittest。设计文档：[overlay-notes.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/overlay-notes.rst)、[changesets.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/changesets.rst)。

## 11. 实用工具速查

| 场景 | 工具 |
| - | - |
| 编译 / 反编译 | `make dtbs`；`dtc -I dtb -O dts` |
| 校验 DTS 是否符合 binding | `make dt_binding_check`（schema 本身）、`make CHECK_DTBS=y <板名>.dtb`（单板） |
| 运行系统上自检 | `/proc/device-tree`（即 `/sys/firmware/devicetree/base`，属性是二进制文件，用 `xxd` 看）；`/sys/firmware/fdt` 取回原始 blob |
| 查某设备命中了哪个驱动 | `/sys/devices/platform/<dev>/driver` 是符号链接；amba 设备在 `/sys/bus/amba/devices/`；`cat /sys/bus/platform/devices/<dev>/modalias` 看 `of:N...` 形式 |
| QEMU | `-machine virt,dumpdtb=virt.dtb` 导出固件视角的 DTB；`-dtb` 换自编 DTB |
| 内核源码侧 | `drivers/of/`（运行期）、`scripts/dtc/`（编译期）、`Documentation/devicetree/bindings/`（契约） |

## 12. 5.9 vs 7.1.3 对照

| 主题 | Linux 5.9（`000.SOURCE_CODE/000.LINUX-5.9`） | Linux 7.1.3 | 影响 |
| - | - | - | - |
| `setup_machine_fdt` / `unflatten_device_tree()` 调用点 | `arch/arm64/kernel/setup.c:171` / `:317` / `:364` | `arch/arm64/kernel/setup.c:170` / `:292` / `:342` | 行号平移 |
| `fixmap_remap_fdt` 所在文件 | `arch/arm64/mm/mmu.c:1720` | `arch/arm64/mm/fixmap.c:137` | 搬文件 |
| `early_init_dt_scan` | `drivers/of/fdt.c`，单参数 `(void *dt_virt)` | `drivers/of/fdt.c:1248`，`(void *dt_virt, phys_addr_t dt_phys)` | 7.1.3 记录物理地址 `initial_boot_params_pa`（`drivers/of/kexec.c:332` 在用） |
| `unflatten_dt_nodes` / `__unflatten_device_tree` | `drivers/of/fdt.c:287` / `:367` | `drivers/of/fdt.c:270` / `:351` | 行号平移，签名相同（都有 `detached`） |
| `of_platform_populate` | `drivers/of/platform.c:468` | `drivers/of/platform.c:443` | |
| 默认总线匹配表 | 全局 `of_default_bus_match_table[]`（`drivers/of/platform.c:25`） | 函数内 `static const match_table[]`（`:476`） | 四项内容相同（`simple-bus` / `simple-mfd` / `isa` / `arm,amba-bus`） |
| `of_match_device` | `drivers/of/device.c:26` | 同左 | 多了 `of_node_reused` 判断 |
| `of_irq_parse_one` / `irq_of_parse_and_map` | `drivers/of/irq.c:286` / `:36` | `drivers/of/irq.c:428` / `:39` | |
| reserved-memory 扫描入口 | `early_init_fdt_scan_reserved_mem()` 全在 `drivers/of/fdt.c:586` | 入口留在 `drivers/of/fdt.c:497`，节点处理移到 `drivers/of/of_reserved_mem.c:316` | 拆文件 |
| `of_overlay_fdt_apply` | `drivers/of/overlay.c:1014` | `drivers/of/overlay.c:985` | 多了 `base` 参数（可指定挂载点） |
| `struct device_node` | `include/linux/of.h:51` | `include/linux/of.h:48` | 两版都没有 `type` 字段 |

## 参考资料

- 内核文档：[booting.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/arch/arm64/booting.rst)（协议）、[usage-model.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/usage-model.rst)（内核如何消费 DT）、[kernel-api.rst](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/kernel-api.rst)（OF API 总览）、[bindings/](../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3/Documentation/devicetree/bindings/)（节点契约）
- 本仓库姊妹篇：[029.内核启动/002.Linux内核启动与设备树](../029.内核启动/002.Linux内核启动与设备树.md)（五阶段时序深潜，5.9）、[000.pgd_set_fixmap原理](../029.内核启动/000.pgd_set_fixmap原理.md)（`FIX_FDT` 窗口的实现机制）
- 源码锚点：`arch/arm64/kernel/setup.c:170/292/342`、`arch/arm64/mm/fixmap.c:137`、`drivers/of/fdt.c:351/1207/1248/1283`、`drivers/of/platform.c:151/443/501`、`drivers/of/base.c:338/1168/1917`、`drivers/of/device.c:26/284`、`drivers/amba/bus.c:51/208`、`include/linux/of.h:28/48`、`include/linux/mod_devicetable.h:282`
