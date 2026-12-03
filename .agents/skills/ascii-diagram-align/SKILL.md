---
name: ascii-diagram-align
description: Author and fix ASCII architecture/flow/topology diagrams in Markdown technical docs so box borders align cleanly in every editor, browser, and font. Use whenever creating, editing, or fixing ASCII diagrams, box drawings, flowcharts, memory layouts, or hardware topologies in Markdown files, or when the user mentions diagram alignment, crooked right borders, or ASCII art formatting.
---

# ASCII Diagram Alignment & Authoring

## Why ASCII diagrams break in Markdown viewers

In most editors and Markdown previewers (VSCode, Obsidian, Typora, GitHub, browsers), code blocks combine an English monospace font with a CJK fallback font where **1 CJK character renders at ~1.7–1.85 columns instead of an exact 2.0 columns**, and ambiguous Unicode symbols (`→`, `↔`, `▼`, `▲`, `►`, `◄`, `✓`, `✗`, `█`, `µ`, `–`) vary between 1 and 2 columns depending on locale and font.

Whenever a boxed ASCII diagram puts different counts of CJK characters or ambiguous symbols inside lines that end with a right border (`│`), the right border inevitably jaggedly misaligns — even if Python `east_asian_width` counts them as equal.

## Core rules

1. **Keep boxed ASCII diagrams 100% pure ASCII inside borders.**
   - Allowed box-drawing characters: `┌ ┐ └ ┘ ├ ┤ ┬ ┴ ┼ ─ │` (only for borders/connectors).
   - Replace all ambiguous Unicode symbols inside diagrams with fixed-width ASCII equivalents:
     - Arrows: `->`, `<-`, `<->`, `v`, `^`, `>`, `<` (never `→`, `↔`, `▼`, `▲`, `►`, `◄`)
     - Status marks: `[Y]` / `[N]` or `OK` / `NO` (never `✓`, `✗`)
     - Bar charts: `#` (never `█`)
     - Units & dashes: `us`, `-`, `~` (never `µs`, `–`, `—`)
   - Use concise standard English technical terms inside boxes (`SM/CU`, `GMMU + TLB`, `IOMMU`, `DDR5`, `Copy Engine`, `fault buffer`, `Linux Kernel (HMM)`).

2. **Put Chinese explanations outside the boxes.**
   - Immediately below the code block, add a short `> 图例速读:` or bulleted Chinese summary explaining each path/step so Chinese readers get full clarity without sacrificing alignment.
   - For multi-column comparison matrices (like bus feature tables or latency/capability grids), use **native Markdown tables** instead of boxed ASCII art — Markdown tables align natively across all fonts and support rich Chinese text directly.

3. **Keep vertical connectors strictly on the same column.**
   - Every `┬`, `┴`, `┼`, `│`, `v`, and `^` along the same signal line must share the exact same 0-based column index.
   - Avoid placing mixed CJK text outside the left border of a box; keep every box starting at a fixed pure-space indent.

4. **Show hardware units and bus capabilities explicitly (for architecture diagrams).**
   - When drawing system/hardware topologies, name concrete hardware blocks (e.g., `SM/CU + L1`, `GMMU + TLB + ATC`, `L2`, `HBM`, `Copy Engine/SDMA`, `fault buffer`, `PCIe BAR0/1`, `NVLink/xGMI`, `PCIe Switch + Root Complex + IOMMU + IOTLB + PRI`, `CPU MMU + IMC + DDR5`) and label each interconnect with its actual capabilities (`DMA`, `BAR MMIO`, `MSI-X`, `PASID+ATS+PRI`, `2-way Cache Coherency`).

## Example (before vs after)

Bad (CJK + `→`/`▼` inside box causes jagged right border in non-2:1 fonts):

```text
┌─────────────────────────┐
│ GPU 访存 → GMMU 查页表  │
│          ▼ 写中断       │
└─────────────────────────┘
```

Good (pure ASCII inside box + Chinese legend below):

```text
┌───────────────────────────────┐
│ GPU Access -> GMMU PT Walk    │
│                 | miss        │
│                 v             │
│           fault buffer (IRQ)  │
└───────────────────────────────┘
```

> 图例: GPU 访存未命中 GMMU 页表时，写入 `fault buffer` 并触发中断交由驱动处理。

## Verification gate (mandatory after editing any diagram)

Run the bundled checker script on every modified Markdown file and fix all reported issues until it exits `0`:

```bash
python3 .agents/skills/ascii-diagram-align/scripts/check_ascii_diagrams.py <path/to/file.md>
```

You can also scan an entire directory to find existing crooked diagrams:

```bash
python3 .agents/skills/ascii-diagram-align/scripts/check_ascii_diagrams.py 001.UNIX-DOCS/000.内存管理/017.Heterogeneous-Memory-Management/
```
