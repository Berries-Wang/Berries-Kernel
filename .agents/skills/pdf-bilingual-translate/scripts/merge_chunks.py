#!/usr/bin/env python3
"""合并分块翻译 md 为单一 markdown,输出衔接检查报告。

用法: python3 merge_chunks.py -o OUT.md CHUNKS_DIR
按文件名排序合并 CHUNKS_DIR 下全部 .md(块文件名需零填充,如 00_、01_、11_)。
检查项: 页锚点回退、重复标题、重复 FIG 标记、相邻块首尾衔接行(供人工核对)。
"""
import argparse
import glob
import os
import re

H_RE = re.compile(r"^(#{1,3})\s+(.*)$")
P_ANCHOR = re.compile(r"<!-- 手册 p\.(\d+)")
P_FIG = re.compile(r"<!-- FIG:(p\.\d+,[^>]+) -->")


def content_lines(path):
    out = []
    for ln in open(path, encoding="utf-8"):
        s = ln.strip()
        if s and not s.startswith("<!--"):
            out.append(s)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("chunks_dir")
    args = ap.parse_args()

    paths = sorted(glob.glob(os.path.join(args.chunks_dir, "*.md")))
    if not paths:
        raise SystemExit(f"no .md chunks under {args.chunks_dir}")

    parts, report = [], []
    all_headings, anchors, figs = [], [], []
    prev_tail, prev_name = None, None
    for path in paths:
        name = os.path.basename(path)
        lines = content_lines(path)
        for ln in lines:
            m = H_RE.match(ln)
            if m:
                all_headings.append((name, ln))
        raw = open(path, encoding="utf-8").read()
        anchors += [(name, int(x)) for x in P_ANCHOR.findall(raw)]
        figs += [(name, x) for x in P_FIG.findall(raw)]
        if prev_tail is not None:
            report.append(f"衔接 {prev_name} → {name}")
            report.append(f"  上块尾行: {prev_tail[:90]}")
            report.append(f"  本块首行: {lines[0][:90] if lines else '(空)'}")
        prev_tail = lines[-1] if lines else None
        prev_name = name
        parts.append(open(path, encoding="utf-8").read().strip())

    bad = [(a, b) for (_, a), (_, b) in zip(anchors, anchors[1:]) if b < a]
    if bad:
        report.append(f"[页码回退] {bad[:5]}")
    seen = {}
    for name, htxt in all_headings:
        seen.setdefault(htxt, []).append(name)
    for htxt, names in seen.items():
        if len(names) > 1 and "(续)" not in htxt and "Continued" not in htxt:
            report.append(f"[重复标题] {htxt}  → {names}")
    fseen = {}
    for name, f in figs:
        fseen.setdefault(f, []).append(name)
    for f, names in fseen.items():
        if len(names) > 1:
            report.append(f"[重复FIG] {f} → {names}")

    open(args.output, "w", encoding="utf-8").write("\n\n".join(parts) + "\n")
    print(f"merged -> {args.output}  ({sum(len(p) for p in parts)} chars, {len(paths)} chunks)")
    print(f"headings={len(all_headings)} anchors={len(anchors)} figs={len(figs)}")
    print("\n".join(report))


if __name__ == "__main__":
    main()
