---
name: pdf-bilingual-translate
description: 把英文技术 PDF 翻译成"原文（译文）"中英对照 PDF。Use whenever the user asks to 翻译 PDF、生成中英对照/双语版、按"原文（译文）"格式翻译、保留原文的技术书籍/规范翻译, or mentions bilingual PDF, 对照翻译, 中英对照译文 — even if they just say "翻译一下这本书/这份规范" and the source is an English PDF.
---

# 英文技术 PDF → 原文（译文）中英对照 PDF

把英文技术文档(规范/手册/书籍)整本地翻译为单个对照 PDF:英文原文逐段保留,后跟全角括号灰色中文译文;插图从源 PDF 矢量裁剪嵌入;表格重建为双语表格;带目录、书签、原始页码锚点。产出仿照 `ARMv8-A-Programmer-Guide_CN.pdf` 的版式。

已验证实战:AMD IOMMU 规范 48882(301 页源文档,前言+第 1-2 章约 165 页 → 192 页对照 PDF)。整条流水线脚本在本技能 `scripts/`。

## 0. 环境依赖

```bash
# 缺什么装什么(本机无 root,pip 需 --user;PyPI 慢时用清华镜像)
python3 -m pip install --user --break-system-packages -i https://pypi.tuna.tsinghua.edu.cn/simple \
  reportlab pypdf PyMuPDF fonttools
# 质检脚本来自 pdf 技能:
PDF_SKILL_DIR="<pdf 技能目录>"   # scripts/pdf_qa.py, scripts/pdf.py
```

字体(本机路径,渲染脚本内置):拉丁文 Liberation Serif/Sans,中文 AR PL UMing(`uming.ttc` 子字体 0,TrueType 轮廓)。
**不要用 Noto CJK**——它是 CFF 轮廓,ReportLab 报 "postscript outlines are not supported"。

## 1. 侦察与切分

用 `pdfinfo` + `pdftotext -f N -l N -layout` 探明:① PDF 物理页码与印刷页码的偏移(常为 0);② 目标范围的章节起止页;③ 跨页长表(在字段/行边界切分)。

切分规则(子代理各译一块,块间靠这些规则无缝咬合):
- 每块以"起始页上由它负责的第一个元素"开始,以"末页上最后一个**起始**元素"结束;起始元素若跨页,整段归起始块。
- 末页若出现下一块的小节标题,止于该标题前;续块从标题接起,**不重复**标题。
- 长表跨块:在表格行边界切,续块重排表头、图题行加 `(Continued)（续）`。
- 块大小 7–12 页为宜;按小节边界取整。块文件名零填充排序即为合并顺序(如 `00_front.md`、`01_ch1-p31-36.md`、`11_ch2-p58-67.md`)。

## 2. 写规范文件 → 并行子代理翻译

1. 复制 `references/translation-spec.md` 到工作目录,按目标文档领域填好术语表(术语不统一是多人并行翻译的最大风险)。
2. 先发 3–4 个**试点**块,验收格式与术语后再放量,每波 4–8 个并发。

子代理提示词模板(每块一份,要点齐全;子代理有 Read/Bash,能自己读 PDF):

```
You are a technical translator producing a bilingual English（Chinese）Markdown translation of <文档名>.
## Setup (do first)
Read <工作目录>/_翻译规范.md and follow its format rules, terminology table, FIG-marker rule (5a)
and chunk-boundary rule EXACTLY. For format reference you may Read <已验收块路径>.
## Source
PDF: <绝对路径> (N pages; PDF page number == printed page number).
- Use Read with the pages parameter (e.g. "49-58"), and cross-check wording with Bash:
  pdftotext -f 49 -l 58 -layout "<path>" -
## Your scope
PDF pages X–Y: <起止小节与边界元素,含 STOP 点与"下一块从哪接">
## Output
Write to <chunks/NN_...md>; page anchors; tables per 规范; append in multiple writes if long.
## Self-check before finishing
Read your output back; confirm coverage/clean boundaries, no drops. Fix gaps.
## Report
Sections covered, figure/table counts, first/last elements, any extraction problems.
```

关键纪律(写进每个提示词):
- **不增不删**:逐段翻译,禁止总结省略;源文档排版错误英文原样保留(译文明晰化,必要时一处 `[译注:...]`)。
- **图一律用 FIG 标记**,严禁 ASCII 重绘(见规范 5a)。
- 让子代理自检回读,并在 Report 里报告首尾元素——用于相邻块衔接核对。

## 3. 合并 + 衔接检查

```bash
python3 <skill>/scripts/merge_chunks.py -o 合并稿.md chunks/
```

输出各块首尾衔接行、页锚点回退、重复标题、重复 FIG 检查。**零警告才继续**;人工核对报告里的每对"上块尾行/本块首行"。

## 4. 裁图

```bash
python3 <skill>/scripts/crop_figures.py 合并稿.md <源.pdf> assets/
```

- 原理:按 FIG 标记定位页码+图题文本,取图题上/下方矢量绘图簇(PyMuPDF `cluster_drawings`)或位图区域,4× 渲染成 PNG,写 `assets/manifest.json`。
- **MISSED 处理**(无图题的图、位标尺被切):渲染该页 PNG 目检 → 手动定 region 重裁 → 把 `<页码>,<标记原文>: 路径` 补进 manifest.json。命令:
  ```python
  pix = page.get_pixmap(matrix=pymupdf.Matrix(4,4), clip=Rect(...), alpha=False); pix.save(path)
  ```

## 5. 渲染

写 `meta.json`(标题/副题行/关于本文档段),然后:

```bash
python3 <skill>/scripts/render_pdf.py 合并稿.md 输出.pdf --meta meta.json
```

渲染器:原文黑色 Liberation Serif + 译文灰色 UMing(自动拆尾部平衡的（…）块)、标题双语蓝色、表格双语(列宽按内容加权)、TOC+书签、页眉页脚、`<!-- 手册 p.N -->` 渲染为右缘小字锚点、`[译注:...]` 灰色斜体。

## 6. QA 验收

```bash
python3 "$PDF_SKILL_DIR/scripts/pdf_qa.py" 输出.pdf        # 核心项须全过
python3 "$PDF_SKILL_DIR/scripts/pdf.py" font.check 输出.pdf # 须 0 issues
```

再目检抽页:扉页/目录/一张位段图页/一张宽表页/块衔接处/末页。行首标点警告多为页锚点与图题的误报,"封面非满版"是本版式刻意为之,可忽略。

## 已知坑(每条都踩过)

| 坑 | 处理 |
|-|-|
| 子代理在表格单元格里写 `<br>` | 渲染器 `md_inline` 已转成真换行;若手改 md 注意保持 |
| canvas 直绘页眉含中文用了拉丁字体 → 大量 U+0000 缺字形 | 渲染器已拆两段(拉丁 LibSans + 中文 UMing);font.check 验证 |
| 竖版大图按宽缩放后仍超页高 | 渲染器已按高宽双向约束 |
| CFF 轮廓字体(Noto CJK) | 用 UMing/Liberation |
| TOC 小节编号与正文不一致 | **以正文为准**,让块代理按 PDF 实际标题翻译 |
| 无图题的位段图裁剪 MISSED | 第 4 节手动 region 流程 |
| pip 装 C 扩展慢/失败 | 清华镜像 + `--user --break-system-packages` |

## 工作目录布局(交付后)

```
<工作目录>/
├── <输出>.pdf            # 唯一交付物
├── 合并稿.md             # 可选:可搜索文本版
├── chunks/  assets/  _翻译规范.md   # 中间产物,用户不要时可删
└── meta.json
```
