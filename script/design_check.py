"""DESIGN.md 机械规则自查（Trama 与 Muse 共用）。

校验业务界面中的间距、圆角、硬编码颜色、已停用 API、禁用组件、禁用字号与非弹簧动画，
并列出需人工复核的直接字号、大尺寸固定 frame 与 TextEditor/ScrollView 同文件项。
"""
from __future__ import annotations

import argparse
import re
from collections import defaultdict
from collections.abc import Iterator
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path

from check_common import (
    extract_brace_block,
    iter_project_files,
    mask_comments_and_strings,
    normalize_rel_path,
)

SKIP_DIRS = frozenset({
    ".git",
    ".github",
    ".build",
    ".ryugi",
    "DerivedData",
    "build",
    "artifacts",
    "Packages",
    "SelfCheck",
    "script",
})
DESIGN_TOKEN_PREFIXES = ("Shared/Core/Design/", "Core/Design/")
NON_UI_PREFIXES = ("Core/", "Shared/Core/")

BAD_SPACING = frozenset({5.0, 7.0, 10.0, 14.0})
BAD_RADIUS = frozenset(range(1, 65)) - {8, 12, 16, 24}
REVIEW_FRAME_MIN_PT = 16.0

SPACING_PATTERNS = (
    re.compile(r"\.padding\((\d+(?:\.\d+)?)\)"),
    re.compile(r"\.padding\(\.(?:horizontal|vertical|top|bottom|leading|trailing),\s*(\d+(?:\.\d+)?)\)"),
    re.compile(r"spacing:\s*(\d+(?:\.\d+)?)"),
)
RADIUS_RE = re.compile(r"cornerRadius:\s*(\d+(?:\.\d+)?)")
COLOR_LITERAL_RE = re.compile(
    r"\b(?:Color\((?:\.sRGB|\.displayP3|red|hue|white|saturation|brightness)\s*[,:]"
    r"|UIColor\((?:red|hue|white)\s*:)"
)
REMOVED_UI_RE = re.compile(r"\b(InlineHint|AutosaveBadge|settingsNote)\b")
CAPTION2_RE = re.compile(r"\.font\(\s*\.caption2\b")
NON_SPRING_ANIM_RE = re.compile(r"(?:withAnimation|\.animation)\s*\([^)]*\.(?:easeIn|easeOut|easeInOut|linear)\b")
CONFIRMATION_DIALOG_RE = re.compile(r"\.confirmationDialog\s*\(")
GEOMETRY_READER_RE = re.compile(r"\bGeometryReader\b")
FONT_SIZE_RE = re.compile(r"\.font\(\.system\(size:\s*(\d+(?:\.\d+)?)")
FRAME_RE = re.compile(r"\.frame\((width|height):\s*(\d+(?:\.\d+)?)")
SCROLL_VIEW_OPEN_RE = re.compile(r"\bScrollView\b[^{;\n]*\{")
TEXT_EDITOR_RE = re.compile(r"\bTextEditor\b")


class Severity(StrEnum):
    ERROR = "error"
    REVIEW = "review"


@dataclass(frozen=True, slots=True)
class DesignFinding:
    rel: str
    lineno: int
    severity: Severity
    kind: str
    line: str


def is_design_token_file(norm_rel: str) -> bool:
    return norm_rel.startswith(DESIGN_TOKEN_PREFIXES)


def is_ui_view_file(norm_rel: str) -> bool:
    return not norm_rel.startswith(NON_UI_PREFIXES)


def scan_file(rel: str, text: str) -> Iterator[DesignFinding]:
    norm_rel = normalize_rel_path(rel)
    is_token = is_design_token_file(norm_rel)
    is_view = is_ui_view_file(norm_rel)
    if not is_token and not is_view:
        return

    masked = mask_comments_and_strings(text)
    raw_lines = text.splitlines()
    masked_lines = masked.splitlines()

    for lineno, (line, raw_line) in enumerate(zip(masked_lines, raw_lines), start=1):
        stripped = raw_line.strip()

        for pattern in SPACING_PATTERNS:
            for match in pattern.finditer(line):
                if float(match.group(1)) in BAD_SPACING:
                    yield DesignFinding(rel, lineno, Severity.ERROR, "间距禁用值", stripped)

        for match in RADIUS_RE.finditer(line):
            raw_val = match.group(1)
            if "." not in raw_val and int(raw_val) in BAD_RADIUS:
                yield DesignFinding(rel, lineno, Severity.ERROR, "圆角不在 8/12/16/24", stripped)

        if not is_token and COLOR_LITERAL_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "自定义颜色字面量", stripped)
        if "foregroundColor(" in line:
            yield DesignFinding(rel, lineno, Severity.ERROR, "已停用的 foregroundColor", stripped)
        if REMOVED_UI_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "已删除的解释性组件", stripped)
        if "placement: .keyboard" in line:
            yield DesignFinding(rel, lineno, Severity.ERROR, "自定义键盘工具条", stripped)

        if not is_view:
            continue

        if CAPTION2_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "禁用的 .caption2 字号", stripped)
        if NON_SPRING_ANIM_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "禁用的非弹簧动画曲线", stripped)
        if CONFIRMATION_DIALOG_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "禁用的 confirmationDialog", stripped)
        if GEOMETRY_READER_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.ERROR, "应改用 .onGeometryChange 替代 GeometryReader", stripped)

        if FONT_SIZE_RE.search(line):
            yield DesignFinding(rel, lineno, Severity.REVIEW, "直接字号 .system(size:)", stripped)
        if (fm := FRAME_RE.search(line)) and float(fm.group(2)) > REVIEW_FRAME_MIN_PT:
            yield DesignFinding(rel, lineno, Severity.REVIEW, "写死的 frame", stripped)

    if is_view:
        for sv_match in SCROLL_VIEW_OPEN_RE.finditer(masked):
            body = extract_brace_block(masked, sv_match.end() - 1)
            if TEXT_EDITOR_RE.search(body):
                lineno = masked.count("\n", 0, sv_match.start()) + 1
                yield DesignFinding(
                    rel, lineno, Severity.ERROR, "TextEditor 嵌套在 ScrollView 内",
                    raw_lines[lineno - 1].strip(),
                )


def run_selftest() -> int:
    bad_view = "\n".join(
        [
            "import SwiftUI",
            "struct Demo: View {",
            "  var body: some View {",
            "    GeometryReader { _ in",
            "      Text(\"x\").font(.caption2).foregroundColor(.red).padding(10)",
            "        .confirmationDialog(\"t\", isPresented: .constant(false)) {}",
            "        .animation(.easeInOut(duration: 0.2), value: true)",
            "    }",
            "    .background(Color(red: 1, green: 0, blue: 0))",
            "    .toolbar { ToolbarItem(placement: .keyboard) { EmptyView() } }",
            "    .clipShape(RoundedRectangle(cornerRadius: 10))",
            "  }",
            "}",
            "// 注释中的 .caption2 与 Color(red: 1, green: 0, blue: 0) 不应误报",
        ]
    )
    hits = list(scan_file("Features/Demo.swift", bad_view))
    kinds = {f.kind for f in hits if f.severity is Severity.ERROR}
    expected = {
        "应改用 .onGeometryChange 替代 GeometryReader",
        "禁用的 .caption2 字号",
        "已停用的 foregroundColor",
        "间距禁用值",
        "禁用的 confirmationDialog",
        "禁用的非弹簧动画曲线",
        "自定义颜色字面量",
        "自定义键盘工具条",
        "圆角不在 8/12/16/24",
    }
    assert kinds == expected, f"mismatch: got {kinds}, expected {expected}"
    assert not any(f.lineno == 14 for f in hits), hits

    # Token 文件允许颜色字面量与 .system(size:)，不报业务视图规则
    token_hits = list(scan_file("Shared/Core/Design/Theme.swift", "let c = Color(red: 0.1, green: 0.2, blue: 0.3)\nlet f = Text(\"x\").font(.system(size: 16))\n"))
    assert not token_hits, token_hits

    # 小于等于 16pt 的装饰圆点不报写死 frame
    dot_hits = list(scan_file("Features/Chart.swift", "Circle().frame(width: 8, height: 8)\n"))
    assert not dot_hits, dot_hits

    # ScrollView 内嵌套 TextEditor 报错，同文件分块并列不误报
    nested_sv = "struct A: View { var body: some View { ScrollView { TextEditor(text: .constant(\"\")) } } }\n"
    assert any(f.kind == "TextEditor 嵌套在 ScrollView 内" for f in scan_file("Features/A.swift", nested_sv))
    sibling_sv = "struct B: View { var a: some View { ScrollView(.horizontal) { Text(\"chip\") } }; var b: some View { TextEditor(text: .constant(\"\")) } }\n"
    assert not list(scan_file("Features/B.swift", sibling_sv))

    print("design_check selftest passed")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="DESIGN.md 机械规则自查")
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument("--exclude-shared", action="store_true", help="跳过 Shared/ 与 Packages/")
    parser.add_argument("--selftest", action="store_true", help="运行内置规则自检")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    root = Path(args.root)
    if not root.exists():
        print(f"找不到目录：{root}")
        return 1

    files = iter_project_files(
        root,
        suffixes={".swift"},
        skip_dirs=SKIP_DIRS,
        exclude_shared=args.exclude_shared,
    )
    errors: list[DesignFinding] = []
    reviews: dict[str, list[DesignFinding]] = defaultdict(list)

    for rel, path in files:
        for finding in scan_file(rel, path.read_text(encoding="utf-8", errors="replace")):
            if finding.severity is Severity.ERROR:
                errors.append(finding)
            else:
                reviews[finding.kind].append(finding)

    print(f"DESIGN.md 自查：{root}（{len(files)} 个 Swift 文件）")
    print(f"\n[错误] {len(errors)} 处")
    for f in sorted(errors, key=lambda x: (x.rel, x.lineno)):
        print(f"  {f.rel}:{f.lineno}  {f.kind}\n    {f.line}")

    for kind, rows in reviews.items():
        print(f"\n[待人工确认] {kind}：{len(rows)} 处（前 5 条）")
        for f in rows[:5]:
            loc = f"{f.rel}:{f.lineno}" if f.lineno else f.rel
            print(f"  {loc}  {f.line}")

    review_count = sum(len(rows) for rows in reviews.values())
    print(f"\n错误 {len(errors)} 处，提示 {review_count} 处。")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
