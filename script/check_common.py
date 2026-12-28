"""Shared file discovery and Swift lexing helpers for local check scripts."""
from __future__ import annotations

import os
import re
from pathlib import Path

# Single-pass Swift comment & string tokenizer (raw/multiline before single-line).
SWIFT_TOKEN_RE = re.compile(
    r"(?P<line_comment>//[^\n]*)"
    r"|(?P<block_comment>/\*[\s\S]*?\*/)"
    r"|(?P<string>#+\"\"\"[\s\S]*?\"\"\"#+|\"\"\"[\s\S]*?\"\"\"|#+\"(?:\\#+\"|[^\"])*?\"#+|\"(?:\\.|[^\"\\\n])*\")",
)


def mask_comments_and_strings(text: str) -> str:
    """将 Swift 注释替换为空行并清空字符串内容，保留原始行号。"""
    def _replace(match: re.Match[str]) -> str:
        newlines = "\n" * match.group(0).count("\n")
        return f'""{newlines}' if match.lastgroup == "string" else newlines

    return SWIFT_TOKEN_RE.sub(_replace, text)


def iter_project_files(
    root: Path,
    *,
    suffixes: set[str],
    skip_dirs: set[str],
) -> list[tuple[str, Path]]:
    """Collect matching files under `root`, excluding nested `Muse/` at repo root
    and including sibling `../Shared/` when scanning `Muse/`."""
    root = root.resolve()
    is_monorepo_root = (root / "Muse").is_dir()
    effective_skip = skip_dirs | ({"Muse"} if is_monorepo_root else set())

    scan_roots = [root]
    if not is_monorepo_root:
        for sibling_name in ("Shared", "Packages"):
            sibling = root.parent / sibling_name
            if sibling.is_dir():
                scan_roots.append(sibling)

    found: list[tuple[str, Path]] = []
    for scan_root in scan_roots:
        for path in sorted(scan_root.rglob("*")):
            if not path.is_file() or path.suffix.lower() not in suffixes:
                continue
            if set(path.relative_to(scan_root).parts) & effective_skip:
                continue
            rel = os.path.relpath(path, root).replace("\\", "/")
            found.append((rel, path))
    return found
