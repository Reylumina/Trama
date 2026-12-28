"""DESIGN.md 机械规则自查（Trama 与 Muse 共用）。

仅检查可确定判定的硬约束：间距、圆角、硬编码色值、已停用 API、禁用组件、
业务层直接字号与 `.caption2`、非弹簧动画、`confirmationDialog`、`GeometryReader`
以及 `ScrollView` 内直接嵌套 `TextEditor`。
"""
from __future__ import annotations

import argparse
import re
from collections.abc import Iterator
from dataclasses import dataclass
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

SPACING_PATTERNS = (
    re.compile(r"\.padding\((\d+(?:\.\d+)?)\)"),
    re.compile(r"\.padding\(\.(?:horizontal|vertical|top|bottom|leading|trailing),\s*(\d+(?:\.\d+)?)\)"),
    re.compile(r"spacing:\s*(\d+(?:\.\d+)?)"),
)
RADIUS_RE = re.compile(r"cornerRadius:\s*(\d+(?:\.\d+)?)")
SCROLL_VIEW_RE = re.compile(r"\bScrollView\b")
TEXT_EDITOR_RE = re.compile(r"\bTextEditor\b")


@dataclass(frozen=True, slots=True)
class LineRule:
    kind: str
    regex: re.Pattern[str]
    views_only: bool = True


@dataclass(frozen=True, slots=True)
class DesignFinding:
    rel: str
    lineno: int
    kind: str
    line: str


LINE_RULES: tuple[LineRule, ...] = (
    LineRule(
        "自定义颜色字面量",
        re.compile(
            r"\b(?:Color\((?:\.sRGB|\.displayP3|red|hue|white|saturation|brightness)\s*[,:]"
            r"|UIColor\((?:red|hue|white)\s*:)"
        ),
        views_only=True,
    ),
    LineRule("已停用的 foregroundColor", re.compile(r"\bforegroundColor\s*\("), views_only=False),
    LineRule("已删除的解释性组件", re.compile(r"\b(?:InlineHint|AutosaveBadge|settingsNote)\b"), views_only=False),
    LineRule("自定义键盘工具条", re.compile(r"\bplacement:\s*\.keyboard\b"), views_only=False),
    LineRule("禁用的 .caption2 字号", re.compile(r"\.font\(\s*\.caption2\b"), views_only=True),
    LineRule("业务视图硬编码字号 .system(size:)", re.compile(r"\.font\(\s*\.system\(\s*size:\s*\d"), views_only=True),
    LineRule(
        "禁用的非弹簧动画曲线",
        re.compile(r"(?:withAnimation|\.animation)\s*\([^)]*\.(?:easeIn|easeOut|easeInOut|linear)\b"),
        views_only=True,
    ),
    LineRule("禁用的 confirmationDialog", re.compile(r"\.confirmationDialog\s*\("), views_only=True),
    LineRule("应改用 .onGeometryChange 替代 GeometryReader", re.compile(r"\bGeometryReader\b"), views_only=True),
)


def _find_scroll_view_body(masked: str, pos: int) -> str:
    """从 `ScrollView` 结尾跳过可选配对参数 `(...)`（支持多行），返回其尾随 `{...}` 体。"""
    n = len(masked)
    i = pos
    while i < n and masked[i].isspace():
        i += 1
    if i < n and masked[i] == "(":
        depth = 0
        while i < n:
            ch = masked[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    i += 1
                    break
            i += 1
        while i < n and masked[i].isspace():
            i += 1
    if i < n and masked[i] == "{":
        return extract_brace_block(masked, i)
    return ""


def scan_file(rel: str, text: str) -> Iterator[DesignFinding]:
    norm_rel = normalize_rel_path(rel)
    is_token = norm_rel.startswith(DESIGN_TOKEN_PREFIXES)
    is_view = not norm_rel.startswith(NON_UI_PREFIXES)
    if not is_token and not is_view:
        return

    masked = mask_comments_and_strings(text)
    raw_lines = text.splitlines()
    masked_lines = masked.splitlines()
    active_rules = LINE_RULES if is_view else tuple(r for r in LINE_RULES if not r.views_only)

    for lineno, (line, raw_line) in enumerate(zip(masked_lines, raw_lines), start=1):
        stripped = raw_line.strip()

        for pattern in SPACING_PATTERNS:
            for match in pattern.finditer(line):
                if float(match.group(1)) in BAD_SPACING:
                    yield DesignFinding(rel, lineno, "间距禁用值", stripped)

        for match in RADIUS_RE.finditer(line):
            raw_val = match.group(1)
            if "." not in raw_val and int(raw_val) in BAD_RADIUS:
                yield DesignFinding(rel, lineno, "圆角不在 8/12/16/24", stripped)

        for rule in active_rules:
            if rule.regex.search(line):
                yield DesignFinding(rel, lineno, rule.kind, stripped)

    if is_view:
        for sv_match in SCROLL_VIEW_RE.finditer(masked):
            body = _find_scroll_view_body(masked, sv_match.end())
            if body and TEXT_EDITOR_RE.search(body):
                lineno = masked.count("\n", 0, sv_match.start()) + 1
                yield DesignFinding(rel, lineno, "TextEditor 嵌套在 ScrollView 内", raw_lines[lineno - 1].strip())


def run_selftest() -> int:
    bad_view = "\n".join(
        [
            "import SwiftUI",
            "struct Demo: View {",
            "  var body: some View {",
            "    GeometryReader { _ in",
            "      Text(\"x\").font(.caption2).font(.system(size: 16)).foregroundColor(.red).padding(10)",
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
    kinds = {f.kind for f in hits}
    expected = {
        "应改用 .onGeometryChange 替代 GeometryReader",
        "禁用的 .caption2 字号",
        "业务视图硬编码字号 .system(size:)",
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

    # Token 文件允许颜色字面量与 .system(size:)
    token_hits = list(
        scan_file(
            "Shared/Core/Design/Theme.swift",
            "let c = Color(red: 0.1, green: 0.2, blue: 0.3)\nlet f = Text(\"x\").font(.system(size: 16))\n",
        )
    )
    assert not token_hits, token_hits

    # 多行 ScrollView 参数内嵌 TextEditor 必须检出；同文件分块并列不误报
    multiline_nested = (
        "struct A: View {\n"
        "  var body: some View {\n"
        "    ScrollView(\n"
        "      .vertical,\n"
        "      showsIndicators: false\n"
        "    ) {\n"
        "      TextEditor(text: .constant(\"\"))\n"
        "    }\n"
        "  }\n"
        "}\n"
    )
    assert any(f.kind == "TextEditor 嵌套在 ScrollView 内" for f in scan_file("Features/A.swift", multiline_nested))

    sibling_sv = (
        "struct B: View {\n"
        "  var a: some View { ScrollView(.horizontal) { Text(\"chip\") } }\n"
        "  var b: some View { TextEditor(text: .constant(\"\")) }\n"
        "}\n"
    )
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
    errors = sorted(
        (
            finding
            for rel, path in files
            for finding in scan_file(rel, path.read_text(encoding="utf-8", errors="replace"))
        ),
        key=lambda x: (x.rel, x.lineno),
    )

    print(f"DESIGN.md 自查：{root}（{len(files)} 个 Swift 文件）")
    print(f"\n[错误] {len(errors)} 处")
    for f in errors:
        print(f"  {f.rel}:{f.lineno}  {f.kind}\n    {f.line}")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
