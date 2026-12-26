"""代码注释与项目文档的表述规范 Lint（Trama 与 Muse 共用）。

基于 script/prose_corpus.json 检查 Swift 注释与 Markdown 文档中的
辩护向说辞、口语化禁令、空泛修辞与过时变更流水账。
"""
from __future__ import annotations

import json
import re
import sys
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from check_common import SWIFT_TOKEN_RE, iter_project_files

IGNORE_MARKER = "prose-lint: ignore"


@dataclass(frozen=True)
class Rule:
    id: str
    category: str
    severity: str
    scopes: frozenset[str]
    suggestion: str
    regex: re.Pattern[str]


@dataclass(frozen=True)
class Finding:
    path: str
    lineno: int
    rule_id: str
    category: str
    severity: str
    matched: str
    line: str
    suggestion: str


def load_corpus(corpus_path: Path) -> tuple[dict, list[Rule]]:
    raw = json.loads(corpus_path.read_text(encoding="utf-8"))
    rules = [
        Rule(
            id=item["id"],
            category=item["category"],
            severity=item["severity"],
            scopes=frozenset(item["scopes"]),
            suggestion=item.get("suggestion", ""),
            regex=re.compile("|".join(f"(?:{p})" for p in item["patterns"]), re.IGNORECASE),
        )
        for item in raw.get("rules", [])
    ]
    return raw, rules


def extract_swift_comment_lines(text: str) -> list[tuple[int, str]]:
    """通过单遍正则词法扫描提取 Swift 注释行，自动跳过字符串字面量内的 `//` 与 `/*`。"""
    by_line: dict[int, list[str]] = defaultdict(list)
    for match in SWIFT_TOKEN_RE.finditer(text):
        kind = match.lastgroup
        if kind == "string":
            continue
        start_line = text.count("\n", 0, match.start()) + 1
        token = match.group(0)
        if kind == "line_comment":
            by_line[start_line].append(token.strip())
        else:
            inner = token[2:-2]
            for offset, part in enumerate(inner.splitlines()):
                stripped = part.strip()
                if stripped:
                    by_line[start_line + offset].append(stripped)
    return [(lineno, " ".join(parts)) for lineno, parts in sorted(by_line.items())]


def extract_markdown_prose_lines(text: str) -> list[tuple[int, str]]:
    """提取 Markdown 非代码块文本行。"""
    results: list[tuple[int, str]] = []
    fence: str | None = None
    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.lstrip()
        if stripped.startswith(("```", "~~~")):
            marker = stripped[:3]
            if fence is None:
                fence = marker[0]
            elif marker[0] == fence:
                fence = None
            continue
        if fence is None and stripped:
            results.append((lineno, stripped))
    return results


def is_allowlisted(rel_path: str, line: str, allowlist: list[dict]) -> bool:
    if IGNORE_MARKER in line:
        return True
    for entry in allowlist:
        path_prefix = entry.get("path", "")
        contains = entry.get("contains", "")
        if path_prefix and not rel_path.startswith(path_prefix):
            continue
        if contains and contains in line:
            return True
    return False


def scan_lines(
    rel_path: str,
    scope: str,
    lines: list[tuple[int, str]],
    rules: list[Rule],
    allowlist: list[dict],
) -> list[Finding]:
    findings: list[Finding] = []
    active_rules = [r for r in rules if scope in r.scopes]
    for lineno, text in lines:
        if is_allowlisted(rel_path, text, allowlist):
            continue
        matched_spans: list[tuple[int, int]] = []
        for rule in active_rules:
            for match in rule.regex.finditer(text):
                span = match.span()
                if any(s <= span[0] and span[1] <= e for s, e in matched_spans):
                    continue
                matched_spans.append(span)
                findings.append(
                    Finding(
                        path=rel_path,
                        lineno=lineno,
                        rule_id=rule.id,
                        category=rule.category,
                        severity=rule.severity,
                        matched=match.group(0),
                        line=text,
                        suggestion=rule.suggestion,
                    )
                )
                break
    return findings


def main(argv: list[str] | None = None) -> int:
    raw_args = sys.argv[1:] if argv is None else argv
    strict = "--strict" in raw_args
    args = [a for a in raw_args if a != "--strict"]
    root = Path(args[0] if args else ".").resolve()
    if not root.exists():
        print(f"找不到目录：{root}")
        return 1

    corpus_path = Path(__file__).with_name("prose_corpus.json")
    if not corpus_path.exists():
        print(f"找不到语料库：{corpus_path}")
        return 1

    corpus, rules = load_corpus(corpus_path)
    exclude_dirs = set(corpus.get("exclude_dirs", []))
    md_exclude_prefixes = tuple(corpus.get("markdown_exclude_paths", []))
    allowlist = corpus.get("allowlist", [])

    all_files = iter_project_files(root, suffixes={".swift", ".md"}, skip_dirs=exclude_dirs)
    swift_files = [(rel, p) for rel, p in all_files if p.suffix == ".swift"]
    md_files = [
        (rel, p)
        for rel, p in all_files
        if p.suffix.lower() == ".md"
        and not any(rel.startswith(prefix) for prefix in md_exclude_prefixes)
    ]

    findings: list[Finding] = []
    for rel, path in swift_files:
        lines = extract_swift_comment_lines(path.read_text(encoding="utf-8", errors="replace"))
        findings.extend(scan_lines(rel, "swift_comment", lines, rules, allowlist))
    for rel, path in md_files:
        lines = extract_markdown_prose_lines(path.read_text(encoding="utf-8", errors="replace"))
        findings.extend(scan_lines(rel, "markdown", lines, rules, allowlist))

    errors = [f for f in findings if f.severity == "error"]
    warns = [f for f in findings if f.severity == "warn"]

    print(
        f"表述规范检查：{root.name}（{len(swift_files)} 个 Swift 文件，{len(md_files)} 个 Markdown 文件，"
        f"{len(rules)} 组规则）"
    )
    if errors:
        print(f"\n[错误] {len(errors)} 处")
        for f in sorted(errors, key=lambda x: (x.path, x.lineno)):
            print(f"  {f.path}:{f.lineno}  [{f.rule_id}] 命中「{f.matched}」")
            print(f"    原文：{f.line}")
            if f.suggestion:
                print(f"    建议：{f.suggestion}")
    else:
        print("\n[错误] 0 处")

    if warns:
        print(f"\n[提示] {len(warns)} 处")
        for f in sorted(warns, key=lambda x: (x.path, x.lineno)):
            print(f"  {f.path}:{f.lineno}  [{f.rule_id}] 命中「{f.matched}」")
            print(f"    原文：{f.line}")

    print(f"\n错误 {len(errors)} 处，提示 {len(warns)} 处。")
    return 1 if (errors or (strict and warns)) else 0


if __name__ == "__main__":
    raise SystemExit(main())
