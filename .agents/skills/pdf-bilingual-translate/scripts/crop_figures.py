#!/usr/bin/env python3
"""从源 PDF 按合并 md 中的 <!-- FIG:p.NN,caption --> 标记裁剪插图,输出 PNG + manifest.json。

用法: python3 crop_figures.py <merged.md> <source.pdf> <assets_dir>
输出: assets_dir/fig_<NN>_<k>.png 与 assets_dir/manifest.json ({marker_key: png_path})

裁剪策略: 在页 NN 上定位图题文本位置;取位于图题上方(或下方)的矢量绘图簇
(PyMuPDF cluster_drawings)或位图区域(get_image_rects),沿垂直方向吸收相邻簇
(间隙 <28pt),排除明显属于正文行(高<14pt 且宽>80%页宽)的区域。
无图题的图会 MISSED —— 手动渲染该页定位 region 重裁,并把
"<p.NN,<标记原文>>": <png路径> 补进 manifest.json。
"""
import json
import os
import re
import sys

import pymupdf

FIG_RE = re.compile(r"<!-- FIG:p\.(\d+),(.+?) -->")


def caption_rect(page, caption):
    """定位图题行;返回其行框。"""
    needle = caption.strip()[:60]
    rects = page.search_for(needle)
    if not rects:
        m = re.match(r"(Figure \d+:)", needle)
        if m:
            rects = page.search_for(m.group(1))
    if not rects:
        return None
    r = rects[0]
    line_rect = pymupdf.Rect(r)
    for w in page.get_text("words"):
        wr = pymupdf.Rect(w[:4])
        if wr.y0 <= r.y0 + 2 and wr.y1 >= r.y1 - 2 and wr.x0 < line_rect.x0:
            line_rect.x0 = min(line_rect.x0, wr.x0)
    return line_rect


def is_body_line(rect, page_width):
    """细而横贯整页的矮条 = 正文文本,不是图。"""
    return rect.height < 14 and rect.width > 0.8 * page_width


def figure_bbox(page, cap):
    """返回插图 bbox:以图题为界,收集上方(优先)或下方的绘图簇/位图。"""
    pw = page.rect.width
    cr = caption_rect(page, cap)
    if cr is None:
        return None
    clusters = [c for c in page.cluster_drawings() if not is_body_line(c, pw)]
    for img in page.get_images(full=True):
        for r in page.get_image_rects(img[0]):
            if r.height > 40:
                clusters.append(r)
    above = [c for c in clusters if c.y1 <= cr.y0 + 4]
    below = [c for c in clusters if c.y0 >= cr.y1 - 4]
    above = [c for c in above if cr.y0 - c.y1 < 500]
    below = [c for c in below if c.y0 - cr.y1 < 500]
    if above and (not below or (cr.y0 - max(c.y1 for c in above)) <= (min(c.y0 for c in below) - cr.y1)):
        side = above
    elif below:
        side = below
    else:
        return None
    side.sort(key=lambda c: -c.y1 if side is above else c.y0)
    merged = [side[0]]
    for c in side[1:]:
        last = merged[-1]
        gap = (last.y0 - c.y1) if side is above else (c.y0 - last.y1)
        if gap < 28:
            merged.append(c)
        else:
            break
    bbox = merged[0]
    for c in merged[1:]:
        bbox |= c
    bbox = pymupdf.Rect(bbox.x0 - 3, bbox.y0 - 1, bbox.x1 + 3, bbox.y1 + 1) & page.rect
    if bbox.height < 20:
        return None
    return bbox


def main():
    if len(sys.argv) < 4:
        raise SystemExit(__doc__)
    merged_md, pdf_path, out_dir = sys.argv[1], sys.argv[2], sys.argv[3]
    os.makedirs(out_dir, exist_ok=True)
    doc = pymupdf.open(pdf_path)
    text = open(merged_md, encoding="utf-8").read()
    markers, seen = [], set()
    for m in FIG_RE.finditer(text):
        key = f"p.{m.group(1)},{m.group(2)}"
        if key not in seen:
            seen.add(key)
            markers.append((m.group(1), m.group(2), key))
    manifest, misses, counters = {}, [], {}
    for page_no, caption, key in markers:
        page = doc[int(page_no) - 1]
        bbox = figure_bbox(page, caption)
        if bbox is None:
            misses.append(key)
            continue
        counters[page_no] = counters.get(page_no, 0) + 1
        name = f"fig_{page_no}_{counters[page_no]}.png"
        pix = page.get_pixmap(matrix=pymupdf.Matrix(4, 4), clip=bbox, alpha=False)
        pix.save(os.path.join(out_dir, name))
        manifest[key] = os.path.join(out_dir, name)
    json.dump(manifest, open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8"),
              ensure_ascii=False, indent=1)
    print(f"cropped {len(manifest)} figures -> {out_dir}")
    if misses:
        print("MISSED (need manual crop, then add to manifest.json):")
        for k in misses:
            print("  ", k)


if __name__ == "__main__":
    main()
