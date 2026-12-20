#!/usr/bin/env python3
"""渲染中英对照 merged.md → 单个 A4 PDF(ReportLab,仿 ARMv8-A-Programmer-Guide_CN 版式)。

用法: python3 render_pdf.py <merged.md> <out.pdf> [--assets DIR] [--meta meta.json]

约定(见 pdf-bilingual-translate 技能 references/translation-spec.md):
- 正文段落:英文原文 + 全角括号灰色中文译文(同段内联,按尾部平衡的（…）自动拆分)
- <!-- 手册 p.NN -->  → 右缘小字页锚点
- <!-- FIG:p.NN,cap --> → assets/manifest.json 查图嵌入(高宽双向缩放)
- 表格 → Markdown 表转 ReportLab 表(<br> 转真换行,列宽按内容加权)
- # / ## / ### / #### 标题双语;一二级进 TOC 与书签
"""
import argparse
import json
import os
import re
import sys

from reportlab.lib import colors
from reportlab.lib.enums import TA_CENTER, TA_LEFT, TA_RIGHT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (BaseDocTemplate, CondPageBreak, Frame, Image, PageBreak,
                                PageTemplate, Paragraph, Spacer, Table, TableStyle)
from reportlab.platypus.tableofcontents import TableOfContents

SKILL_SCRIPTS = "/home/wei/.zcode/cli/plugins/cache/zcode-plugins-official/pdf/0.2.11/skills/pdf/scripts"

# ---------------- fonts ----------------
# 本机可用的 TrueType 轮廓 CJK 字体为 AR PL UMing(明体);Noto CJK 为 CFF 轮廓,ReportLab 不支持。

def register_fonts():
    lib = "/usr/share/fonts/truetype/liberation/"
    for name, fname in [("LibSerif", "LiberationSerif-Regular.ttf"),
                        ("LibSerif-B", "LiberationSerif-Bold.ttf"),
                        ("LibSerif-I", "LiberationSerif-Italic.ttf"),
                        ("LibSans", "LiberationSans-Regular.ttf"),
                        ("LibSans-B", "LiberationSans-Bold.ttf")]:
        pdfmetrics.registerFont(TTFont(name, lib + fname))
    pdfmetrics.registerFont(TTFont("UMing", "/usr/share/fonts/truetype/arphic/uming.ttc",
                                   subfontIndex=0))
    pdfmetrics.registerFontFamily("LibSerif", normal="LibSerif", bold="LibSerif-B",
                                  italic="LibSerif-I", boldItalic="LibSerif-B")
    pdfmetrics.registerFontFamily("UMing", normal="UMing", bold="UMing",
                                  italic="UMing", boldItalic="UMing")


def install_fallback():
    """拉丁字体缺 CJK 字形时回退到 UMing;UMing 缺字形回退 LibSerif。"""
    try:
        sys.path.insert(0, SKILL_SCRIPTS)
        from pdf import FONT_FALLBACK_CHAIN, install_font_fallback
        FONT_FALLBACK_CHAIN.update({
            "LibSerif": ["UMing"], "LibSerif-B": ["UMing"], "LibSerif-I": ["UMing"],
            "LibSans": ["UMing"], "LibSans-B": ["UMing"],
            "UMing": ["LibSerif"],
        })
        install_font_fallback()
    except Exception as e:
        print("font fallback disabled:", e)


# ---------------- palette(单色系,冷灰蓝) ----------------
INK = colors.HexColor("#1f2733")        # 正文
GRAY = colors.HexColor("#57616e")       # 译文/辅助
FAINT = colors.HexColor("#8a94a1")      # 页锚点/页脚
ACCENT = colors.HexColor("#2f5d7c")     # 标题/线条
RULE = colors.HexColor("#c9d0d8")       # 表格线
HEADBG = colors.HexColor("#eef2f6")     # 表头底

PAGE_W, PAGE_H = A4
M_L = M_R = 20 * mm
M_T, M_B = 18 * mm, 16 * mm
AVAIL = PAGE_W - M_L - M_R

S = {}


def build_styles():
    S["body"] = ParagraphStyle("body", fontName="LibSerif", fontSize=9.6, leading=15,
                               alignment=TA_LEFT, textColor=INK, spaceAfter=5,
                               wordWrap="CJK")
    S["bullet"] = ParagraphStyle("bullet", parent=S["body"], leftIndent=14,
                                 bulletIndent=2, spaceAfter=3)
    S["bullet2"] = ParagraphStyle("bullet2", parent=S["body"], leftIndent=28,
                                  bulletIndent=16, spaceAfter=3)
    S["h1"] = ParagraphStyle("h1", fontName="LibSans-B", fontSize=15, leading=20,
                             textColor=ACCENT, spaceBefore=16, spaceAfter=8,
                             wordWrap="CJK")
    S["h2"] = ParagraphStyle("h2", fontName="LibSans-B", fontSize=12.5, leading=17,
                             textColor=ACCENT, spaceBefore=13, spaceAfter=6,
                             wordWrap="CJK")
    S["h3"] = ParagraphStyle("h3", fontName="LibSans-B", fontSize=10.8, leading=15,
                             textColor=INK, spaceBefore=10, spaceAfter=5,
                             wordWrap="CJK")
    S["h4"] = ParagraphStyle("h4", fontName="LibSans-B", fontSize=9.8, leading=14,
                             textColor=INK, spaceBefore=8, spaceAfter=4,
                             wordWrap="CJK")
    S["caption"] = ParagraphStyle("caption", fontName="LibSans", fontSize=9.2, leading=13,
                                  alignment=TA_CENTER, textColor=INK,
                                  spaceBefore=7, spaceAfter=3, wordWrap="CJK")
    S["anchor"] = ParagraphStyle("anchor", fontName="LibSans", fontSize=7.6, leading=10,
                                 alignment=TA_RIGHT, textColor=FAINT,
                                 spaceBefore=6, spaceAfter=2)
    S["note"] = ParagraphStyle("note", fontName="LibSerif", fontSize=8.8, leading=13.5,
                               textColor=GRAY, leftIndent=14, spaceAfter=5,
                               wordWrap="CJK")
    S["cell"] = ParagraphStyle("cell", fontName="LibSerif", fontSize=8.8, leading=12.6,
                               textColor=INK, wordWrap="CJK")
    S["cellh"] = ParagraphStyle("cellh", fontName="LibSans-B", fontSize=8.9, leading=12.6,
                                textColor=INK, wordWrap="CJK")
    S["toch"] = ParagraphStyle("toch", fontName="LibSans-B", fontSize=14, leading=19,
                               textColor=ACCENT, spaceBefore=2, spaceAfter=8)
    S["title_en"] = ParagraphStyle("title_en", fontName="LibSerif-B", fontSize=19,
                                   leading=27, textColor=INK, alignment=TA_CENTER,
                                   spaceBefore=44, spaceAfter=6)
    S["title_cn"] = ParagraphStyle("title_cn", fontName="LibSans-B", fontSize=16.5,
                                   leading=24, textColor=ACCENT, alignment=TA_CENTER,
                                   spaceAfter=10)
    S["title_sub"] = ParagraphStyle("title_sub", fontName="LibSans", fontSize=10,
                                    leading=15, textColor=GRAY, alignment=TA_CENTER,
                                    spaceAfter=2)
    S["about"] = ParagraphStyle("about", fontName="LibSerif", fontSize=9.4, leading=14.6,
                                textColor=GRAY, alignment=TA_LEFT,
                                spaceBefore=16, spaceAfter=6, wordWrap="CJK")


def esc(t):
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def md_inline(t):
    """<br> → 真换行标签;转义;**bold** → <b>。"""
    t = t.replace("<br>", "\x00").replace("<br/>", "\x00")
    t = esc(t)
    t = t.replace("\x00", "<br/>")
    t = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", t)
    return t


def split_cn(text):
    """把尾部平衡的（…）块切出:(原文, 译文含括号) 或 (text, None)。"""
    if not text.endswith("）"):
        return text, None
    depth = 0
    for i in range(len(text) - 1, -1, -1):
        c = text[i]
        if c == "）":
            depth += 1
        elif c == "（":
            depth -= 1
            if depth == 0:
                return text[:i], text[i:]
    return text, None


def body_para(text, style_key="body"):
    orig, cn = split_cn(text)
    parts = [md_inline(orig)]
    if cn:
        parts.append(f'<font color="#57616e">{md_inline(cn)}</font>')
    return Paragraph("".join(parts), S[style_key])


def caption_para(text):
    orig, cn = split_cn(text)
    t = md_inline(orig) + (f' <font color="#57616e">{md_inline(cn)}</font>' if cn else "")
    return Paragraph(t, S["caption"])


def note_para(text):
    return Paragraph(f"<i>{md_inline(text)}</i>", S["note"])


def anchor_para(text):
    return Paragraph(md_inline(text), S["anchor"])


def heading(text, level):
    orig, cn = split_cn(text)
    t = "<b>" + md_inline(orig) + "</b>"
    if cn:
        t += " " + md_inline(cn)
    return Paragraph(t, S[f"h{level}"])


def col_widths(rows):
    """按内容长度加权列宽,归一化到 AVAIL(CJK 字符按 2 计)。"""
    ncol = max(len(r) for r in rows)
    weights = []
    for c in range(ncol):
        lens = []
        for r in rows[1:]:
            if c < len(r):
                cell = r[c]
                w = sum(2 if ord(ch) > 0x2E7F else 1 for ch in cell)
                lens.append(min(w, 400))
        avg = sum(lens) / max(len(lens), 1)
        weights.append(max(avg, 12))
    total = sum(weights)
    widths = [max(AVAIL * w / total, 56) for w in weights]
    scale = AVAIL / sum(widths)
    return [w * scale for w in widths]


def make_table(rows):
    data = []
    for i, r in enumerate(rows):
        style_key = "cellh" if i == 0 else "cell"
        cells = [re.sub(r"<!--.*?-->", "", c).strip() for c in r]
        data.append([Paragraph(md_inline(c), S[style_key]) for c in cells])
    t = Table(data, colWidths=col_widths(rows), repeatRows=1, hAlign="CENTER")
    t.setStyle(TableStyle([
        ("BACKGROUND", (0, 0), (-1, 0), HEADBG),
        ("GRID", (0, 0), (-1, -1), 0.4, RULE),
        ("VALIGN", (0, 0), (-1, -1), "TOP"),
        ("TOPPADDING", (0, 0), (-1, -1), 2.5),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 2.5),
        ("LEFTPADDING", (0, 0), (-1, -1), 4),
        ("RIGHTPADDING", (0, 0), (-1, -1), 4),
    ]))
    return t


class Doc(BaseDocTemplate):
    def __init__(self, path, **kw):
        super().__init__(path, pagesize=A4, leftMargin=M_L, rightMargin=M_R,
                         topMargin=M_T, bottomMargin=M_B, **kw)
        frame = Frame(M_L, M_B, AVAIL, PAGE_H - M_T - M_B, id="main")
        self.addPageTemplates([PageTemplate(id="page", frames=[frame], onPage=draw_page)])

    def afterFlowable(self, fl):
        if isinstance(fl, Paragraph) and fl.style.name in ("h1", "h2"):
            text = re.sub(r"<[^>]+>", "", fl.text)
            level = 0 if fl.style.name == "h1" else 1
            key = f"toc_{id(fl)}"
            self.canv.bookmarkPage(key)
            self.canv.addOutlineEntry(text, key, level=level, closed=(level == 0))
            self.notify("TOCEntry", (level, text, self.page, key))


def draw_page(canv, doc):
    canv.saveState()
    canv.setFillColor(FAINT)
    if doc.page > 1:
        canv.setFont("LibSans", 7.6)
        hdr = META.get("header", "Bilingual Translation · ")
        canv.drawRightString(PAGE_W - M_R - canv.stringWidth(META.get("header_cn", ""),
                                                             "UMing", 7.6),
                             PAGE_H - 12 * mm, hdr)
        canv.setFont("UMing", 7.6)
        canv.drawRightString(PAGE_W - M_R, PAGE_H - 12 * mm, META.get("header_cn", ""))
        canv.setStrokeColor(RULE)
        canv.setLineWidth(0.4)
        canv.line(M_L, PAGE_H - 13 * mm, PAGE_W - M_R, PAGE_H - 13 * mm)
        canv.drawCentredString(PAGE_W / 2, 9 * mm, str(doc.page))
    canv.restoreState()


FIG_RE = re.compile(r"^\s*<!-- FIG:p\.(\d+),(.+?) -->\s*$")
ANCHOR_RE = re.compile(r"^\s*<!-- 手册 p\.(\d+)\s*-->\s*$")
CAPTION_RE = re.compile(r"^((?:Figure|Table)\s+\d+[^（]*)\s*（(.+)）\s*$")
NOTE_RE = re.compile(r"^\[译注:.*\]\s*$")

META = {}


def parse(md_lines, manifest):
    story = title_block()
    i = 0
    n = len(md_lines)
    while i < n:
        line = md_lines[i].rstrip("\n")
        stripped = line.strip()
        if not stripped:
            i += 1
            continue
        m = ANCHOR_RE.match(stripped)
        if m:
            story.append(anchor_para(f"— 手册 p.{m.group(1)} —"))
            i += 1
            continue
        m = FIG_RE.match(stripped)
        if m:
            story.append(Spacer(1, 4))
            key = f"p.{m.group(1)},{m.group(2)}"
            path = manifest.get(key)
            if path and os.path.exists(path):
                img = Image(path)
                avail_h = PAGE_H - M_T - M_B - 30  # 预留图题与间距
                scale = min(1.0, AVAIL / img.drawWidth, avail_h / img.drawHeight)
                img.drawWidth *= scale
                img.drawHeight *= scale
                img.hAlign = "CENTER"
                story.append(img)
            else:
                story.append(Paragraph(
                    f'<font color="#8a94a1">【原图裁剪缺失:{esc(m.group(2))}】</font>',
                    S["caption"]))
            i += 1
            continue
        if stripped.startswith("<!--"):
            i += 1
            continue
        m = re.match(r"^(#{1,4})\s+(.*)$", stripped)
        if m:
            level = len(m.group(1))
            story.append(CondPageBreak(PAGE_H * (0.25 if level == 1 else 0.14)))
            story.append(heading(m.group(2), level))
            i += 1
            continue
        m = CAPTION_RE.match(stripped)
        if m and not stripped.startswith("|"):
            story.append(caption_para(stripped))
            i += 1
            continue
        if stripped.startswith("|"):
            rows = []
            while i < n and md_lines[i].strip().startswith("|"):
                cells = [c.strip() for c in md_lines[i].strip().strip("|").split("|")]
                if not all(re.fullmatch(r":?-{3,}:?", c) for c in cells):
                    rows.append(cells)
                i += 1
            if rows:
                story.append(make_table(rows))
                story.append(Spacer(1, 6))
            continue
        if NOTE_RE.match(stripped):
            story.append(note_para(stripped))
            i += 1
            continue
        m2 = re.match(r"^(\s*)-\s+(.*)$", line)
        if m2:
            key = "bullet2" if len(m2.group(1)) >= 2 else "bullet"
            story.append(body_para(m2.group(2), key))
            i += 1
            continue
        # 普通段落(可能跨行合并)
        buf = [stripped]
        i += 1
        while i < n:
            nxt = md_lines[i].strip()
            if (not nxt or nxt.startswith(("#", "|", "<!--", "- ", "Figure ", "Table "))
                    or NOTE_RE.match(nxt)):
                break
            buf.append(nxt)
            i += 1
        story.append(body_para(" ".join(buf)))
    return story


def title_block():
    els = []
    els.append(Paragraph(META.get("title_en", ""), S["title_en"]))
    els.append(Paragraph(META.get("title_cn", ""), S["title_cn"]))
    for sub in META.get("sublines", []):
        els.append(Paragraph(sub, S["title_sub"]))
    els.append(Paragraph(META.get("about", ""), S["about"]))
    els.append(Spacer(1, 10))
    els.append(Paragraph("<b>目录 · Contents</b>", S["toch"]))
    toc = TableOfContents()
    toc.levelStyles = [
        ParagraphStyle("toc0", fontName="LibSans-B", fontSize=10.5, leading=16,
                       textColor=INK, leftIndent=2, wordWrap="CJK"),
        ParagraphStyle("toc1", fontName="LibSans", fontSize=9.2, leading=13.6,
                       textColor=GRAY, leftIndent=18, wordWrap="CJK"),
    ]
    toc.dotsMinLevel = 0
    els.append(toc)
    els.append(PageBreak())
    return els


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("merged_md")
    ap.add_argument("out_pdf")
    ap.add_argument("--assets", default=None, help="插图目录(默认 <md目录>/assets)")
    ap.add_argument("--meta", default=None, help="meta.json: title_en/title_cn/sublines/about/header/header_cn")
    args = ap.parse_args()
    assets = args.assets or os.path.join(os.path.dirname(os.path.abspath(args.merged_md)), "assets")

    global META
    if args.meta and os.path.exists(args.meta):
        META = json.load(open(args.meta, encoding="utf-8"))
    META.setdefault("header", os.path.basename(args.out_pdf))
    META.setdefault("header_cn", "中英对照译文")

    manifest_path = os.path.join(assets, "manifest.json")
    manifest = json.load(open(manifest_path, encoding="utf-8")) if os.path.exists(manifest_path) else {}
    register_fonts()
    build_styles()
    install_fallback()
    md_lines = open(args.merged_md, encoding="utf-8").readlines()
    story = parse(md_lines, manifest)
    doc = Doc(args.out_pdf, title=META.get("title_en") or os.path.basename(args.out_pdf),
              author=META.get("author", "Bilingual Translation"),
              subject=META.get("title_cn") or "中英对照译文")
    doc.multiBuild(story)
    print(f"OK -> {args.out_pdf}")


if __name__ == "__main__":
    main()
