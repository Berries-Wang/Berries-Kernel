#!/usr/bin/env python3
"""Check ASCII box diagrams in Markdown files for cross-font alignment hazards.

Rules enforced:
1. No non-ASCII characters (CJK, ambiguous arrows/blocks like →↔▼▲►◄✓✗█µ–)
   inside boxed ASCII diagrams (both Unicode ┌─┐/│ and ASCII +-+/| boxes),
   because non-2:1 fallback CJK/Unicode fonts misalign right borders.
2. Every contiguous boxed diagram (┌...┐ to └...┘, or +---+ to +---+) must have
   identical character length on every row that ends with a right border.

Usage:
    python3 check_ascii_diagrams.py <file_or_dir> [...]
"""

import argparse
import pathlib
import re
import sys
import unicodedata

BOX_CHARS = set("┌┐└┘├┤┬┴┼─│")
RIGHT_BORDERS_UNI = set("│┐┘┤")
RIGHT_BORDERS_ASC = set("|+")
DIAGRAM_LANGS = {"", "text", "txt", "ascii", "plaintext"}
ASCII_BORDER_RE = re.compile(r"^\+[-=+]{3,}\+$")


def is_ascii_border(stripped: str) -> bool:
    return bool(ASCII_BORDER_RE.match(stripped))


def check_file(path: pathlib.Path) -> list[str]:
    issues: list[str] = []
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except Exception as exc:
        return [f"{path}: failed to read ({exc})"]

    in_fence = False
    fence_char = ""
    fence_len = 0
    fence_lang = ""
    block_lines: list[tuple[int, str]] = []

    def analyze_block(items: list[tuple[int, str]]) -> None:
        has_uni_box = any(any(ch in BOX_CHARS for ch in text) for _, text in items)
        has_asc_box = any(is_ascii_border(text.strip()) for _, text in items)
        if not (has_uni_box or has_asc_box):
            return

        # 1. Check for non-ASCII characters inside any line of a boxed diagram
        for lineno, text in items:
            bad_chars: list[str] = []
            for ch in text:
                if ord(ch) > 127 and ch not in BOX_CHARS:
                    name = unicodedata.name(ch, f"U+{ord(ch):04X}")
                    bad_chars.append(f"{ch!r}({name})")
            if bad_chars:
                sample = ", ".join(bad_chars[:4])
                more = f" (+{len(bad_chars) - 4} more)" if len(bad_chars) > 4 else ""
                issues.append(
                    f"{path}:{lineno}: non-ASCII in ASCII diagram -> {sample}{more}"
                )

        # 2. Check right-border alignment within each contiguous top-level box
        box_kind: str | None = None  # "uni" or "asc"
        box_indent: int | None = None
        box_width: int | None = None
        box_first_line: int | None = None

        for lineno, text in items:
            stripped = text.lstrip(" ")
            if not stripped:
                box_kind = box_indent = box_width = box_first_line = None
                continue

            indent = len(text) - len(stripped)
            first_ch = stripped[0]
            last_ch = text[-1]

            if box_kind is None:
                if first_ch == "┌" and last_ch == "┐":
                    box_kind = "uni"
                    box_indent = indent
                    box_width = len(text)
                    box_first_line = lineno
                elif is_ascii_border(stripped):
                    box_kind = "asc"
                    box_indent = indent
                    box_width = len(text)
                    box_first_line = lineno
            elif box_kind == "uni":
                if indent == box_indent and first_ch in {"│", "├", "└"}:
                    if last_ch not in RIGHT_BORDERS_UNI:
                        issues.append(
                            f"{path}:{lineno}: missing right border for box started at L{box_first_line}"
                        )
                    elif len(text) != box_width:
                        issues.append(
                            f"{path}:{lineno}: right border misaligned "
                            f"(len={len(text)}, expected={box_width} from L{box_first_line})"
                        )
                    if first_ch == "└":
                        box_kind = box_indent = box_width = box_first_line = None
                else:
                    box_kind = box_indent = box_width = box_first_line = None
            elif box_kind == "asc":
                if indent == box_indent and first_ch in {"|", "+"}:
                    if last_ch not in RIGHT_BORDERS_ASC:
                        issues.append(
                            f"{path}:{lineno}: missing right border for box started at L{box_first_line}"
                        )
                    elif len(text) != box_width:
                        issues.append(
                            f"{path}:{lineno}: right border misaligned "
                            f"(len={len(text)}, expected={box_width} from L{box_first_line})"
                        )
                    if is_ascii_border(stripped):
                        box_kind = box_indent = box_width = box_first_line = None
                else:
                    box_kind = box_indent = box_width = box_first_line = None

    for lineno, line in enumerate(lines, 1):
        s = line.lstrip(" ")
        if not in_fence:
            if s.startswith("```") or s.startswith("~~~"):
                fence_char = s[0]
                fence_len = len(s) - len(s.lstrip(fence_char))
                fence_lang = s[fence_len:].strip().lower()
                in_fence = True
                block_lines = []
        else:
            if s.startswith(fence_char * fence_len) and s[fence_len:].strip() == "":
                if fence_lang in DIAGRAM_LANGS:
                    analyze_block(block_lines)
                in_fence = False
            else:
                block_lines.append((lineno, line))

    return issues


def iter_markdown_files(targets: list[str]) -> list[pathlib.Path]:
    files: list[pathlib.Path] = []
    for raw in targets:
        p = pathlib.Path(raw)
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            files.extend(sorted(p.rglob("*.md")))
        else:
            print(f"Warning: path not found: {raw}", file=sys.stderr)
    return files


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Verify ASCII diagram alignment and cross-font safety in Markdown files."
    )
    parser.add_argument("paths", nargs="+", help="Markdown file(s) or directory(ies) to check")
    args = parser.parse_args()

    files = iter_markdown_files(args.paths)
    if not files:
        print("No Markdown files found.", file=sys.stderr)
        return 2

    total_issues = 0
    for f in files:
        issues = check_file(f)
        for msg in issues:
            print(msg)
        total_issues += len(issues)

    if total_issues == 0:
        print(f"OK: {len(files)} file(s) checked, 0 ASCII diagram issues.")
        return 0

    print(f"\nFound {total_issues} issue(s) across {len(files)} file(s).", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
