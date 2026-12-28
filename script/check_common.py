"""本地静态检查脚本共用的文件发现、路径归一化与 Swift 词法掩码工具。"""
from __future__ import annotations

import os
import re
from collections.abc import Iterable
from pathlib import Path

# 单遍 Swift 注释与字符串词法正则（原始/多行字符串优先于单行字符串）。
SWIFT_TOKEN_RE = re.compile(
    r"(?P<line_comment>//[^\n]*)"
    r"|(?P<block_comment>/\*[\s\S]*?\*/)"
    r"|(?P<string>#+\"\"\"[\s\S]*?\"\"\"#+|\"\"\"[\s\S]*?\"\"\"|#+\"(?:\\#+\"|[^\"])*?\"#+|\"(?:\\.|[^\"\\\n])*\")",
)

SHARED_OR_PACKAGE_PREFIXES = ("Shared/", "Packages/")


def normalize_rel_path(rel: str) -> str:
    """统一斜杠并去掉相对前缀 `../`，使 Trama 与 Muse 扫描结果共享同一规范路径。"""
    normalized = rel.replace("\\", "/")
    while normalized.startswith("../"):
        normalized = normalized[3:]
    return normalized


def is_shared_or_package(rel: str) -> bool:
    return normalize_rel_path(rel).startswith(SHARED_OR_PACKAGE_PREFIXES)


def mask_comments_and_strings(text: str) -> str:
    """将 Swift 注释替换为空行并清空字符串内容，保持原始行号不变。"""
    def _replace(match: re.Match[str]) -> str:
        newlines = "\n" * match.group(0).count("\n")
        return f'""{newlines}' if match.lastgroup == "string" else newlines

    return SWIFT_TOKEN_RE.sub(_replace, text)


def extract_brace_block(text: str, start_brace: int) -> str:
    """从 `{` 位置起提取成对闭合的大括号体（调用方传入已掩码文本）。"""
    depth = 0
    for index in range(start_brace, len(text)):
        ch = text[index]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start_brace + 1 : index]
    return ""


def iter_project_files(
    root: Path,
    *,
    suffixes: Iterable[str],
    skip_dirs: Iterable[str],
    exclude_shared: bool = False,
) -> list[tuple[str, Path]]:
    """按后缀收集项目文件，原地剪枝跳过目录；扫描 Muse 时附带同级 Shared 与 Packages。"""
    resolved_root = root.resolve()
    suffix_set = {s.lower() for s in suffixes}
    is_monorepo_root = (resolved_root / "Muse").is_dir()
    effective_skip = set(skip_dirs) | ({"Muse"} if is_monorepo_root else set())

    scan_roots = [resolved_root]
    if not is_monorepo_root and not exclude_shared:
        for sibling_name in ("Shared", "Packages"):
            sibling = resolved_root.parent / sibling_name
            if sibling.is_dir():
                scan_roots.append(sibling)

    found: list[tuple[str, Path]] = []
    for scan_root in scan_roots:
        for dirpath, dirnames, filenames in os.walk(scan_root):
            dirnames[:] = sorted(d for d in dirnames if d not in effective_skip)
            base = Path(dirpath)
            for name in sorted(filenames):
                path = base / name
                if path.suffix.lower() not in suffix_set:
                    continue
                rel = os.path.relpath(path, resolved_root).replace("\\", "/")
                if exclude_shared and is_shared_or_package(rel):
                    continue
                found.append((rel, path))
    return found
