# 中英对照翻译规范(模板)

> 复制本文件到工作目录(如 `_翻译规范.md`),按目标文档领域填好【术语表】再分发给各翻译子代理。
> 所有分块翻译必须严格遵守,保证格式与术语全局一致。
> 排版目标:"原文（译文）"对照(仿 ARMv8-A-Programmer-Guide_CN.pdf)。

## 一、输出格式

1. **正文段落**:英文原文照抄(保留原句标点与排版错误),段落后紧跟全角括号包裹的中文译文:

   ```md
   The IOMMU intercepts the access and performs address translation.（IOMMU 截获该访问并执行地址翻译。）
   ```

   - 原文换行处以空格连接成完整段落;不得合并/拆分原文段落。
   - 全角括号（），括号内紧贴译文。
   - 表格单元格内多子项用 `<br>` 连接(渲染器会转成真换行)。

2. **标题**:Markdown 标题,原文后紧跟全角括号中文:`## 2.2.2 Device Table（设备表）`;小节层级与源文档一致(# 到 ####)。

3. **图/表标题**:一行式双语:

   ```md
   Table 7: Device Table Entry (DTE) Field Definitions（表 7：设备表项（DTE）字段定义）
   ```

4. **表格**:Markdown 表格;表头单元格 `Field（字段）`;字段名/位名/寄存器名/缩写保留英文,描述性文字翻译;数值/位宽原样;跨页长表在页界断开,续段重排表头并在图题行加 `(Continued)（续）`;PDF 合并单元格以首行承载、后行留空。

5. **页锚点**:每个原始手册页起始处插入 HTML 注释(不渲染):

   ```md
   <!-- 手册 p.61 -->
   ```

5a. **插图/框图**:矢量图与位图**一律不重绘**(严禁 ASCII 画图),插入机器可读标记行 + 双语图题:

   ```md
   <!-- FIG:p.63,Figure 7: Example Device Table Entry Format -->
   Figure 7: Example Device Table Entry Format（图 7：设备表项格式示例）
   ```

   标记紧跟原图在文流中的位置;合并阶段按标记从源 PDF 裁剪原图嵌入。纯文字版式不视为图。

6. **页眉页脚/法律文本**:忽略 `[AMD Public Use]` 等页眉、页脚页码,不写入译文。

7. **不增不删**:逐段翻译,禁止总结、省略;不加译注(源文档错误英文原样保留,译文按本义翻;确需说明时用 `[译注:...]`,尽量少)。

8. **列表**:逐条 `原文（译文）`;嵌套列表保持层级(2 空格缩进)。

## 二、【术语表】(按目标文档填写)

| 英文 | 中文 |
|-|-|
| <核心术语 1> | <统一译法（缩写）> |
| <核心术语 2> | <统一译法> |

- 缩写首次出现:中文名（缩写）,之后保留缩写。
- 位/字段名、寄存器名、指令名一律英文。

<details>
<summary>已填实例:AMD IOMMU 规范 48882 术语表(可直接复用)</summary>

| 英文 | 中文 |
|-|-|
| IOMMU | IOMMU（I/O 内存管理单元）,后文直接用 IOMMU |
| Device Table / Device Table Entry (DTE) | 设备表 / 设备表项 |
| I/O Page Table / Entry | I/O 页表 / I/O 页表项 |
| Interrupt Remapping Table / IRTE | 中断重映射表 / 中断重映射表项 |
| Peripheral Page Request (PPR) | 外设页请求 |
| Event Log / Entry | 事件日志 / 事件日志条目 |
| PPR Log / GA Log | 外设页请求日志 / 客户机虚拟 APIC 日志 |
| Guest Virtual APIC (vAPIC) | 客户机虚拟 APIC |
| Guest Virtual / Physical Address (GVA/GPA) | 客户机虚拟地址 / 客户机物理地址 |
| System Physical Address (SPA) | 系统物理地址 |
| host / guest translation; nested translation | 主机 / 客户机翻译;嵌套翻译 |
| domain | 域 |
| exclusion range / Device Exclusion Vector | 排除范围 / 设备排除向量 |
| command buffer / Command Queue | 命令缓冲区 / 命令队列 |
| invalidate / invalidation | 失效 / 失效操作 |
| IOTLB | IOTLB（I/O 旁路转换缓冲） |
| page fault | 页故障 |
| GART | GART（图形地址重映射表） |
| SMI (System Management Interrupt) | 系统管理中断（SMI） |
| guest / host / VMM / hypervisor | 客户机 / 主机 / 虚拟机监视器（VMM） / 管理程序 |
| MARC | 内存地址路由与控制（MARC） |
| SEV-SNP (Secure Nested Paging) | 安全嵌套分页（SEV-SNP） |
| RMP (Reverse Map Table) | 反向映射表（RMP） |
| vIOMMU | 虚拟 IOMMU（vIOMMU） |
| access bit / dirty bit | 访问位 / 脏位 |
| privilege level | 特权级 |
| Guard Page | 保护页 |
| coherent / snoop | 一致 / 侦听 |
| upstream / downstream | 上行 / 下行 |
| peer-to-peer | 对等（P2P） |
| SMM (System Management Mode) | 系统管理模式（SMM） |
| translation table / root pointer | 翻译表 / 根指针 |
| abort | 中止 |

</details>

## 三、分块衔接规则

- 相邻块页码连续。每块以"起始页上由本块负责的第一个元素"开始,以"末页上最后一个**起始**元素"(段落/列表项/表格行)结束;起始元素跨页则整段归起始块。
- 若末页出现下一块的小节标题,止于该标题之前;续块从该标题或下一元素开始,**不重复**已有标题。
- 长表跨块在行边界切分;续块重复表头并标注 `(Continued)（续）`。
