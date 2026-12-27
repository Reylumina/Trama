"""DESIGN.md 机械规则自查（Trama 与 Muse 共用）。

检查间距、圆角、硬编码色值、已停用 API、禁用组件与自定义键盘工具条，
并将需要人工确认的直接字号、写死 frame 与 TextEditor/ScrollView 同文件项列出提示。
"""
from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path

from check_common import SWIFT_TOKEN_RE, iter_project_files

SKIP_DIRS = {".delta", ".github", "build", "tools", "reverse", ".ryugi"}
BAD_SPACING = {5, 7, 10, 14}
BAD_RADIUS = set(range(1, 65)) - {8, 12, 16, 24}

SPACING_PATTERNS = (
    re.compile(r"\.padding\((\d+(?:\.\d+)?)\)"),
    re.compile(r"\.padding\(\.(?:horizontal|vertical|top|bottom|leading|trailing),\s*(\d+(?:\.\d+)?)\)"),
    re.compile(r"spacing:\s*(\d+(?:\.\d+)?)"),
)
RADIUS_RE = re.compile(r"cornerRadius:\s*(\d+(?:\.\d+)?)")
FONT_RE = re.compile(r"\.font\(\.system\(size:\s*(\d+(?:\.\d+)?)")
FRAME_RE = re.compile(r"\.frame\((width|height):\s*(\d+(?:\.\d+)?)")
COLOR_RE = re.compile(r"Color\((red|hue|white|saturation|brightness):")
REMOVED_UI_RE = re.compile(r"\b(InlineHint|AutosaveBadge|settingsNote)\b")


def mask_comments_and_strings(text: str) -> str:
    def _replace(match: re.Match[str]) -> str:
        newlines = "\n" * match.group(0).count("\n")
        return f'""{newlines}' if match.lastgroup == "string" else newlines

    return SWIFT_TOKEN_RE.sub(_replace, text)


@dataclass(frozen=True)
class DesignFinding:
    rel: str
    lineno: int
    kind: str
    line: str


def scan_file(rel: str, text: str) -> tuple[list[DesignFinding], dict[str, list[DesignFinding]]]:
    errors: list[DesignFinding] = []
    reviews: dict[str, list[DesignFinding]] = {
        "写死的 frame": [],
        "直接字号 .system(size:)": [],
        "TextEditor 与 ScrollView 同文件": [],
    }

    masked = mask_comments_and_strings(text)
    raw_lines = text.splitlines()
    masked_lines = masked.splitlines()

    for lineno, (line, raw_line) in enumerate(zip(masked_lines, raw_lines), start=1):
        stripped = raw_line.strip()

        for pattern in SPACING_PATTERNS:
            for match in pattern.finditer(line):
                if float(match.group(1)) in BAD_SPACING:
                    errors.append(DesignFinding(rel, lineno, "间距禁用值", stripped))

        for match in RADIUS_RE.finditer(line):
            raw = match.group(1)
            if "." not in raw and int(raw) in BAD_RADIUS:
                errors.append(DesignFinding(rel, lineno, "圆角不在 8/12/16/24", stripped))

        if COLOR_RE.search(line):
            errors.append(DesignFinding(rel, lineno, "自定义颜色字面量", stripped))
        if "foregroundColor(" in line:
            errors.append(DesignFinding(rel, lineno, "已停用的 foregroundColor", stripped))
        if REMOVED_UI_RE.search(line):
            errors.append(DesignFinding(rel, lineno, "已删除的解释性组件", stripped))
        if "placement: .keyboard" in line:
            errors.append(DesignFinding(rel, lineno, "自定义键盘工具条", stripped))

        if FONT_RE.search(line):
            reviews["直接字号 .system(size:)"].append(DesignFinding(rel, lineno, "直接字号", stripped))
        frame_match = FRAME_RE.search(line)
        if frame_match and float(frame_match.group(2)) > 1:
            reviews["写死的 frame"].append(DesignFinding(rel, lineno, "写死的 frame", stripped))

    if "TextEditor" in masked and "ScrollView" in masked:
        reviews["TextEditor 与 ScrollView 同文件"].append(
            DesignFinding(rel, 0, "TextEditor", "需确认不是 TextEditor 套在外层 ScrollView")
        )

    return errors, reviews


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    root = Path(args[0] if args else ".")
    if not root.exists():
        print(f"找不到目录：{root}")
        return 1

    files = iter_project_files(root, suffixes={".swift"}, skip_dirs=SKIP_DIRS)
    all_errors: list[DesignFinding] = []
    all_reviews: dict[str, list[DesignFinding]] = {
        "写死的 frame": [],
        "直接字号 .system(size:)": [],
        "TextEditor 与 ScrollView 同文件": [],
    }

    for rel, path in files:
        errors, reviews = scan_file(rel, path.read_text(encoding="utf-8", errors="replace"))
        all_errors.extend(errors)
        for kind, rows in reviews.items():
            all_reviews[kind].extend(rows)

    print(f"DESIGN.md 自查：{root}（{len(files)} 个 Swift 文件）")
    if all_errors:
        print(f"\n[错误] {len(all_errors)} 处")
        for f in sorted(all_errors, key=lambda x: (x.rel, x.lineno)):
            print(f"  {f.rel}:{f.lineno}  {f.kind}\n    {f.line}")
    else:
        print("\n[错误] 0 处")

    for kind, rows in all_reviews.items():
        if rows:
            print(f"\n[待人工确认] {kind}：{len(rows)} 处（前 5 条）")
            for f in rows[:5]:
                loc = f"{f.rel}:{f.lineno}" if f.lineno else f.rel
                print(f"  {loc}  {f.line}")

    review_count = sum(len(rows) for rows in all_reviews.values())
    print(f"\n错误 {len(all_errors)} 处，提示 {review_count} 处。")
    return 1 if all_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
