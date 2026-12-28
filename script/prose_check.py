"""代码注释与项目文档的漂移与表述检查（Trama 与 Muse 共用）。

检查分为三层：
1. 文档漂移（error）：断链、失效标题锚点、失效仓库路径引用、未定义 task 命令。
2. 结构化表述（warn）：空洞动宾搭配、单分句三重及以上“的”字链、过长无停顿句子。
3. 语料规则（error/warn）：按 script/prose_corpus.json 拦截辩护措辞、情绪禁令、营销套话与过时注释。
"""
from __future__ import annotations

import argparse
import itertools
import json
import re
import tempfile
import urllib.parse
from collections import defaultdict
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from enum import StrEnum
from pathlib import Path

from check_common import SWIFT_TOKEN_RE, iter_project_files

IGNORE_MARKER = "prose-lint: ignore"

FENCE_RE = re.compile(r"^([`~]{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
MD_LINK_RE = re.compile(r"(!?)\[([^\]]*)\]\(([^)\s]+)(?:\s+[\"'][^\"']*[\"'])?\)")
LINK_FILENAME_LABEL_RE = re.compile(
    r"\[[^\]]+\.(?:swift|py|md|yml|yaml|json|sh|plist)\]\([^)]+\)",
    re.IGNORECASE,
)
URL_RE = re.compile(r"https?://\S+")
TABLE_SEP_RE = re.compile(r"^\s*\|?(?:\s*:?-{3,}:?\s*\|)+\s*:?-{3,}:?\s*\|?\s*$")
PURE_IMAGE_LINE_RE = re.compile(r"^\s*!\[[^\]]*\]\([^)]+\)\s*$")
ATX_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)(?:\s+#+)?\s*$")
TASK_CMD_RE = re.compile(r"(?:^|[\s;&|(`\"'])task\s+([A-Za-z][A-Za-z0-9_:-]*)")
CLAUSE_SPLIT_RE = re.compile(r"[，。；！？：]")
SENTENCE_SPLIT_RE = re.compile(r"[。！？]")
PATH_LOC_SUFFIX_RE = re.compile(r"(?:#L\d+(?:-L?\d+)?|:\d+(?:-\d+)?)$")
YAML_KEY_RE = re.compile(r"^([A-Za-z0-9_:-]+):\s*(.*)$")
YAML_COMMENT_RE = re.compile(r"(?:^|\s)#.*$")

PATH_PLACEHOLDER_CHARS = frozenset("*<>{}+$|,;()[] \t")
IGNORED_PATH_SEGMENTS = ("/.build/", "/DerivedData/")
IGNORED_LINK_SCHEMES = ("http://", "https://", "mailto:", "file://", "tel:", "data:", "javascript:")
SHELL_FENCE_LANGS = frozenset({"bash", "sh", "shell", "zsh", "console"})
SHARED_OR_PACKAGE_PREFIXES = ("Shared/", "../Shared/", "Packages/", "../Packages/")
OVERLOADED_SENTENCE_MAX_CHARS = 120
OVERLOADED_SEMICOLON_LIMIT = 5


class Severity(StrEnum):
    ERROR = "error"
    WARN = "warn"


@dataclass(frozen=True, slots=True)
class Rule:
    id: str
    category: str
    severity: Severity
    scopes: frozenset[str]
    suggestion: str
    regex: re.Pattern[str]


@dataclass(frozen=True, slots=True)
class AllowEntry:
    path_prefix: str
    contains: str

    def matches(self, rel_path: str, line: str) -> bool:
        if self.path_prefix and not rel_path.startswith(self.path_prefix):
            return False
        return bool(self.contains) and self.contains in line


@dataclass(frozen=True, slots=True)
class Finding:
    path: str
    lineno: int
    rule_id: str
    category: str
    severity: Severity
    matched: str
    line: str
    suggestion: str


@dataclass(frozen=True, slots=True)
class CodeBlock:
    lang: str
    lines: tuple[tuple[int, str], ...]


@dataclass(frozen=True, slots=True)
class MarkdownDoc:
    rel_path: str
    file_path: Path
    prose_lines: tuple[tuple[int, str], ...]
    code_blocks: tuple[CodeBlock, ...]
    heading_slugs: frozenset[str]


@dataclass(slots=True)
class RepoContext:
    scan_root: Path
    repo_root: Path
    top_dirs: frozenset[str]
    top_files: frozenset[str]
    known_tasks: frozenset[str]
    rules: tuple[Rule, ...]
    allowlist: tuple[AllowEntry, ...]
    slug_cache: dict[Path, frozenset[str]] = field(default_factory=dict)

    def slugs_for(self, target: Path) -> frozenset[str]:
        resolved = target.resolve()
        cached = self.slug_cache.get(resolved)
        if cached is not None:
            return cached
        doc = parse_markdown(resolved.name, resolved, resolved.read_text(encoding="utf-8", errors="replace"))
        self.slug_cache[resolved] = doc.heading_slugs
        return doc.heading_slugs

    def is_allowlisted(self, rel_path: str, line: str) -> bool:
        return IGNORE_MARKER in line or any(e.matches(rel_path, line) for e in self.allowlist)


def is_shared_or_package(rel_path: str) -> bool:
    return rel_path.replace("\\", "/").startswith(SHARED_OR_PACKAGE_PREFIXES)


def find_repo_root(root: Path) -> Path:
    resolved = root.resolve()
    for candidate in (resolved, *resolved.parents):
        if (candidate / ".git").exists() or (candidate / "Muse").is_dir():
            return candidate
    return resolved


def discover_repo_entries(roots: Iterable[Path]) -> tuple[frozenset[str], frozenset[str]]:
    """从工作树动态收集顶层目录名与文件名，避免手写白名单漂移。"""
    dirs: set[str] = set()
    files: set[str] = set()
    for root in roots:
        if not root.is_dir():
            continue
        for entry in root.iterdir():
            if entry.name == ".git":
                continue
            if entry.is_dir():
                dirs.add(entry.name)
            else:
                files.add(entry.name)
    return frozenset(dirs), frozenset(files)


def load_corpus(corpus_path: Path) -> tuple[dict, tuple[Rule, ...], tuple[AllowEntry, ...]]:
    raw = json.loads(corpus_path.read_text(encoding="utf-8"))
    rules = tuple(
        Rule(
            id=item["id"],
            category=item["category"],
            severity=Severity(item["severity"]),
            scopes=frozenset(item["scopes"]),
            suggestion=item.get("suggestion", ""),
            regex=re.compile("|".join(f"(?:{p})" for p in item["patterns"]), re.IGNORECASE),
        )
        for item in raw.get("rules", [])
    )
    allowlist = tuple(
        AllowEntry(path_prefix=e.get("path", ""), contains=e.get("contains", ""))
        for e in raw.get("allowlist", [])
    )
    return raw, rules, allowlist


def extract_swift_comment_lines(text: str) -> list[tuple[int, str]]:
    """单遍词法扫描提取 Swift 注释行，跳过字符串字面量内的 `//` 与 `/*`。"""
    by_line: dict[int, list[str]] = defaultdict(list)
    for match in SWIFT_TOKEN_RE.finditer(text):
        kind = match.lastgroup
        if kind == "string":
            continue
        start_line = text.count("\n", 0, match.start()) + 1
        token = match.group(0)
        if kind == "line_comment":
            by_line[start_line].append(token.strip())
            continue
        for offset, part in enumerate(token[2:-2].splitlines()):
            if stripped := part.strip():
                by_line[start_line + offset].append(stripped)
    return [(lineno, " ".join(parts)) for lineno, parts in sorted(by_line.items())]


def github_heading_slug(raw_heading: str) -> str:
    """按 GitHub 锚点规则生成标题 slug（保留中文与连字符，ASCII 小写，去标点）。"""
    text = MD_LINK_RE.sub(lambda m: m.group(2), raw_heading)
    text = INLINE_CODE_RE.sub(lambda m: m.group(2), text)
    text = re.sub(r"[*_~`]", "", text).strip().lower()
    text = re.sub(r"[^\w\s-]", "", text)
    return re.sub(r"\s", "-", text)


def parse_markdown(rel_path: str, file_path: Path, text: str) -> MarkdownDoc:
    """单遍解析 Markdown，同时产出正文行、围栏代码块与标题锚点集合。"""
    prose: list[tuple[int, str]] = []
    blocks: list[CodeBlock] = []
    slug_counts: dict[str, int] = defaultdict(int)
    slugs: set[str] = set()

    fence_char: str | None = None
    fence_len = 0
    block_lang = ""
    block_lines: list[tuple[int, str]] = []

    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.lstrip()
        if m := FENCE_RE.match(stripped):
            marker, info = m.group(1), m.group(2).strip()
            if fence_char is None:
                fence_char, fence_len = marker[0], len(marker)
                block_lang = info.split()[0].lower() if info else ""
                block_lines = []
                continue
            if marker[0] == fence_char and len(marker) >= fence_len and not info:
                blocks.append(CodeBlock(lang=block_lang, lines=tuple(block_lines)))
                fence_char, fence_len, block_lang, block_lines = None, 0, "", []
                continue

        if fence_char is not None:
            block_lines.append((lineno, line))
            continue
        if not stripped:
            continue

        prose.append((lineno, stripped))
        if hm := ATX_HEADING_RE.match(stripped):
            if base := github_heading_slug(hm.group(2)):
                idx = slug_counts[base]
                slug_counts[base] += 1
                slugs.add(base if idx == 0 else f"{base}-{idx}")

    if fence_char is not None and block_lines:
        blocks.append(CodeBlock(lang=block_lang, lines=tuple(block_lines)))

    return MarkdownDoc(
        rel_path=rel_path,
        file_path=file_path,
        prose_lines=tuple(prose),
        code_blocks=tuple(blocks),
        heading_slugs=frozenset(slugs),
    )


def strip_prose_noise(text: str, *, is_markdown: bool) -> str:
    """剥离行内代码、链接目标与纯 URL。"""
    cleaned = INLINE_CODE_RE.sub(" ", text)
    if is_markdown:
        cleaned = MD_LINK_RE.sub(lambda m: "" if m.group(1) == "!" else m.group(2), cleaned)
    return URL_RE.sub(" ", cleaned)


def parse_taskfile_names(taskfile_path: Path, _seen: set[Path] | None = None) -> frozenset[str]:
    """提取 Taskfile.yml 任务名（动态识别缩进、忽略行尾注释、展开 includes 命名空间）。"""
    resolved = taskfile_path.resolve()
    seen = set() if _seen is None else _seen
    if not resolved.exists() or resolved in seen:
        return frozenset()
    seen.add(resolved)

    tasks: set[str] = set()
    includes: dict[str, Path] = {}
    section: str | None = None
    item_indent: int | None = None
    include_alias: str | None = None

    for raw_line in resolved.read_text(encoding="utf-8", errors="replace").splitlines():
        line = YAML_COMMENT_RE.sub("", raw_line).rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()

        if indent == 0:
            section = stripped[:-1] if stripped in {"tasks:", "includes:"} else None
            item_indent = None
            include_alias = None
            continue

        if section is None:
            continue
        if item_indent is None:
            item_indent = indent

        if section == "tasks" and indent == item_indent:
            if m := YAML_KEY_RE.match(stripped):
                tasks.add(m.group(1))
        elif section == "includes":
            if indent == item_indent and (m := YAML_KEY_RE.match(stripped)):
                include_alias = m.group(1)
                if val := m.group(2).strip().strip("'\""):
                    includes[include_alias] = (resolved.parent / val).resolve()
            elif indent > item_indent and include_alias and (m := YAML_KEY_RE.match(stripped)):
                if m.group(1) == "taskfile" and (val := m.group(2).strip().strip("'\"")):
                    includes[include_alias] = (resolved.parent / val).resolve()

    for alias, inc_path in includes.items():
        target = inc_path / "Taskfile.yml" if inc_path.is_dir() else inc_path
        tasks.update(f"{alias}:{name}" for name in parse_taskfile_names(target, seen))

    return frozenset(tasks)


def _is_within(path: Path, parent: Path) -> bool:
    return path.resolve().is_relative_to(parent.resolve())


def _is_candidate_repo_path(span: str, ctx: RepoContext) -> bool:
    if not span or any(ch in span for ch in PATH_PLACEHOLDER_CHARS):
        return False
    if "..." in span or "…" in span:
        return False
    if any(seg in span for seg in IGNORED_PATH_SEGMENTS) or span.endswith(("/.build", "/DerivedData")):
        return False
    head = span.removeprefix("../")
    first, sep, _ = head.partition("/")
    if not sep:
        return head in ctx.top_files
    return first in ctx.top_dirs


def check_links(doc: MarkdownDoc, ctx: RepoContext) -> Iterator[Finding]:
    """检查 Markdown 相对文件链接与标题锚点。"""
    for lineno, line in doc.prose_lines:
        if ctx.is_allowlisted(doc.rel_path, line):
            continue
        masked = INLINE_CODE_RE.sub(lambda m: " " * len(m.group(0)), line)
        for match in MD_LINK_RE.finditer(masked):
            raw_target = match.group(3).strip("<>")
            if raw_target.lower().startswith(IGNORED_LINK_SCHEMES) or any(c in raw_target for c in "<>{}"):
                continue

            path_part, sep, anchor_part = raw_target.partition("#")
            path_part = urllib.parse.unquote(path_part)
            anchor_part = urllib.parse.unquote(anchor_part)

            target_path = (doc.file_path.parent / path_part).resolve() if path_part else doc.file_path.resolve()
            if not _is_within(target_path, ctx.repo_root):
                continue

            if not target_path.exists():
                yield Finding(
                    doc.rel_path, lineno, "doc.broken_link", "文档链接失效", Severity.ERROR,
                    raw_target, line, "确认目标文件或目录存在，或修正相对路径",
                )
                continue

            if sep and anchor_part and target_path.is_file() and target_path.suffix.lower() == ".md":
                if anchor_part.lower() not in ctx.slugs_for(target_path):
                    yield Finding(
                        doc.rel_path, lineno, "doc.broken_anchor", "文档锚点失效", Severity.ERROR,
                        f"#{anchor_part}", line, "确认目标文档存在对应标题且锚点与 GitHub 规则一致",
                    )


def check_dead_paths(doc: MarkdownDoc, ctx: RepoContext) -> Iterator[Finding]:
    """检查行内代码引用的仓库文件或目录路径是否仍然存在。"""
    search_roots = (ctx.scan_root,) if ctx.scan_root == ctx.repo_root else (ctx.scan_root, ctx.repo_root)
    for lineno, line in doc.prose_lines:
        if ctx.is_allowlisted(doc.rel_path, line):
            continue
        for match in INLINE_CODE_RE.finditer(line):
            span = match.group(2).strip()
            if not _is_candidate_repo_path(span, ctx):
                continue
            clean = PATH_LOC_SUFFIX_RE.sub("", span)
            in_repo = [(root / clean).resolve() for root in search_roots if _is_within(root / clean, ctx.repo_root)]
            if in_repo and not any(p.exists() for p in in_repo):
                yield Finding(
                    doc.rel_path, lineno, "doc.dead_path", "仓库路径失效", Severity.ERROR,
                    span, line, "确认引用路径未被删除、重命名或迁移",
                )


def _iter_task_refs(doc: MarkdownDoc, ctx: RepoContext) -> Iterator[tuple[int, str, str]]:
    for lineno, line in doc.prose_lines:
        if ctx.is_allowlisted(doc.rel_path, line):
            continue
        for code_match in INLINE_CODE_RE.finditer(line):
            for tm in TASK_CMD_RE.finditer(code_match.group(2)):
                yield lineno, tm.group(1), line

    for block in doc.code_blocks:
        if block.lang not in SHELL_FENCE_LANGS:
            continue
        for lineno, line in block.lines:
            if line.lstrip().startswith("#") or ctx.is_allowlisted(doc.rel_path, line):
                continue
            for tm in TASK_CMD_RE.finditer(line):
                yield lineno, tm.group(1), line.strip()


def check_task_refs(doc: MarkdownDoc, ctx: RepoContext) -> Iterator[Finding]:
    """统一校验行内代码与 Shell 代码块中的 `task <name>` 命令。"""
    if not ctx.known_tasks:
        return
    for lineno, task_name, line in _iter_task_refs(doc, ctx):
        if task_name not in ctx.known_tasks:
            yield Finding(
                doc.rel_path, lineno, "doc.unknown_task", "未知 task 命令", Severity.ERROR,
                f"task {task_name}", line, "确认 Taskfile.yml 中存在该任务，或同步更新文档命令",
            )


def iter_cleaned_prose(
    rel_path: str,
    lines: Iterable[tuple[int, str]],
    ctx: RepoContext,
    *,
    is_markdown: bool,
) -> Iterator[tuple[int, str, str]]:
    """统一执行 allowlist 过滤、表格/图片跳过与行内代码/URL 剥离。"""
    for lineno, raw in lines:
        if ctx.is_allowlisted(rel_path, raw):
            continue
        if is_markdown and (TABLE_SEP_RE.match(raw) or PURE_IMAGE_LINE_RE.match(raw)):
            continue
        yield lineno, raw, strip_prose_noise(raw, is_markdown=is_markdown)


def check_corpus_rules(
    rel_path: str,
    scope: str,
    cleaned_lines: Iterable[tuple[int, str, str]],
    rules: tuple[Rule, ...],
) -> Iterator[Finding]:
    active = tuple(r for r in rules if scope in r.scopes)
    for lineno, raw, cleaned in cleaned_lines:
        matched_spans: list[tuple[int, int]] = []
        for rule in active:
            for match in rule.regex.finditer(cleaned):
                span = match.span()
                if any(s <= span[0] and span[1] <= e for s, e in matched_spans):
                    continue
                matched_spans.append(span)
                yield Finding(
                    rel_path, lineno, rule.id, rule.category, rule.severity,
                    match.group(0), raw, rule.suggestion,
                )
                break


def check_markdown_structure(
    rel_path: str,
    cleaned_lines: Iterable[tuple[int, str, str]],
) -> Iterator[Finding]:
    """检查单分句三重“的”字嵌套与过长无停顿句子。"""
    for lineno, raw, cleaned in cleaned_lines:
        if bad_clause := next((c for c in CLAUSE_SPLIT_RE.split(cleaned) if c.count("的") >= 3), None):
            yield Finding(
                rel_path, lineno, "prose.long_de_chain", "修饰链过长", Severity.WARN,
                bad_clause.strip()[:40], raw, "拆分嵌套定语或改为动宾短句，减少单分句内连续“的”字",
            )

        if raw.startswith("|"):
            continue

        if (semi := cleaned.count("；")) >= OVERLOADED_SEMICOLON_LIMIT:
            yield Finding(
                rel_path, lineno, "prose.overloaded_sentence", "长句过载", Severity.WARN,
                f"分号 {semi} 个", raw, "拆分为多条短句或列表项，减少单行并列密度",
            )
            continue

        prose_for_len = strip_prose_noise(LINK_FILENAME_LABEL_RE.sub("", raw), is_markdown=True)
        for sentence in SENTENCE_SPLIT_RE.split(prose_for_len):
            compact = re.sub(r"[*_~`]+|\s+", "", sentence)
            if len(compact) > OVERLOADED_SENTENCE_MAX_CHARS:
                yield Finding(
                    rel_path, lineno, "prose.overloaded_sentence", "长句过载", Severity.WARN,
                    f"句长 {len(compact)} 字", raw, "用句号或分点拆短，使每句聚焦单一事实",
                )
                break


def check_markdown_file(doc: MarkdownDoc, ctx: RepoContext) -> Iterator[Finding]:
    ctx.slug_cache[doc.file_path.resolve()] = doc.heading_slugs
    cleaned = tuple(iter_cleaned_prose(doc.rel_path, doc.prose_lines, ctx, is_markdown=True))
    yield from itertools.chain(
        check_links(doc, ctx),
        check_dead_paths(doc, ctx),
        check_task_refs(doc, ctx),
        check_corpus_rules(doc.rel_path, "markdown", cleaned, ctx.rules),
        check_markdown_structure(doc.rel_path, cleaned),
    )


def run_selftest() -> int:
    _, rules, _ = load_corpus(Path(__file__).with_name("prose_corpus.json"))
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        for sub in (".git", "Muse", "Shared/Core", "docs", "script"):
            (repo / sub).mkdir(parents=True)
        (repo / "Shared/Core/Live.swift").write_text("// ok\n", encoding="utf-8")
        (repo / "script/real.py").write_text("# ok\n", encoding="utf-8")
        (repo / "Taskfile.yml").write_text(
            "version: '3'\ntasks:\n    lint: # inline comment\n        desc: lint\n    check:all:\n        desc: all\n",
            encoding="utf-8",
        )
        (repo / "Muse/Taskfile.yml").write_text(
            "version: '3'\nincludes:\n  root:\n    taskfile: ../Taskfile.yml\ntasks:\n  default:\n    desc: d\n",
            encoding="utf-8",
        )
        (repo / "docs/guide.md").write_text("# 第一节 架构概览\n\n## Alpha Beta\n", encoding="utf-8")

        doc_text = "\n".join(
            [
                "有效链接：[ok](docs/guide.md#第一节-架构概览) [ab](docs/guide.md#alpha-beta)",
                "断链：[bad](docs/missing.md)",
                "坏锚点：[bad-anchor](docs/guide.md#不存在的标题)",
                "外部归档：[ext](../OtherRepo/archive.md)",
                "有效路径：`Shared/Core/Live.swift`、`script/real.py`",
                "通配忽略：`Shared/Core/*.swift` `docs/<name>.md` `../OtherRepo/foo.md` `Packages/TramaCore/.build/`",
                "死路径：`Shared/Core/Ghost.swift`",
                "行内代码不误报：`进行优化`、`无缝衔接`、`优雅地`",
                "空洞动宾：我们对模块进行全面优化。",
                "三重定语：这是一个非常复杂的系统的核心的配置项。",
                "未知任务：`task lint` 与 `task nonexistent`",
                "```bash",
                "task check:all",
                "task bogus:cmd",
                "```",
            ]
        )
        doc_path = repo / "README.md"
        doc_path.write_text(doc_text, encoding="utf-8")

        root_tasks = parse_taskfile_names(repo / "Taskfile.yml")
        assert root_tasks == {"lint", "check:all"}, root_tasks
        muse_tasks = parse_taskfile_names(repo / "Muse/Taskfile.yml")
        assert {"default", "root:lint", "root:check:all"} <= muse_tasks, muse_tasks

        top_dirs, top_files = discover_repo_entries((repo,))
        ctx = RepoContext(repo, repo, top_dirs, top_files, root_tasks, rules, ())
        doc = parse_markdown("README.md", doc_path, doc_text)
        all_hits = list(check_markdown_file(doc, ctx))

        drift = {(f.rule_id, f.matched) for f in all_hits if f.rule_id.startswith("doc.")}
        assert drift == {
            ("doc.broken_link", "docs/missing.md"),
            ("doc.broken_anchor", "#不存在的标题"),
            ("doc.dead_path", "Shared/Core/Ghost.swift"),
            ("doc.unknown_task", "task nonexistent"),
            ("doc.unknown_task", "task bogus:cmd"),
        }, drift
        assert not any(f.lineno == 8 for f in all_hits), all_hits
        assert any(f.rule_id == "prose.empty_verb_abstract_noun" and f.lineno == 9 for f in all_hits)
        assert any(f.rule_id == "prose.long_de_chain" and f.lineno == 10 for f in all_hits)
        assert is_shared_or_package("../Shared/A.swift") and not is_shared_or_package("Core/A.swift")

    print("prose_check selftest passed")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama & Muse 表述与文档漂移检查")
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument("--strict", action="store_true", help="将提示视为错误")
    parser.add_argument("--exclude-shared", action="store_true", help="跳过 Shared/ 与 Packages/")
    parser.add_argument("--selftest", action="store_true", help="运行内置规则自检")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    root = Path(args.root).resolve()
    corpus_path = Path(__file__).with_name("prose_corpus.json")
    if not root.exists():
        print(f"找不到目录：{root}")
        return 1
    if not corpus_path.exists():
        print(f"找不到语料库：{corpus_path}")
        return 1

    corpus, rules, allowlist = load_corpus(corpus_path)
    exclude_dirs = set(corpus.get("exclude_dirs", []))
    md_exclude_prefixes = tuple(corpus.get("markdown_exclude_paths", []))
    repo_root = find_repo_root(root)
    top_dirs, top_files = discover_repo_entries((root, repo_root))
    ctx = RepoContext(
        scan_root=root,
        repo_root=repo_root,
        top_dirs=top_dirs,
        top_files=top_files,
        known_tasks=parse_taskfile_names(root / "Taskfile.yml"),
        rules=rules,
        allowlist=allowlist,
    )

    files = iter_project_files(root, suffixes={".swift", ".md"}, skip_dirs=exclude_dirs)
    if args.exclude_shared:
        files = [(rel, p) for rel, p in files if not is_shared_or_package(rel)]

    swift_files = [(rel, p) for rel, p in files if p.suffix == ".swift"]
    md_files = [
        (rel, p)
        for rel, p in files
        if p.suffix.lower() == ".md" and not rel.startswith(md_exclude_prefixes)
    ]

    findings: list[Finding] = []
    for rel, path in swift_files:
        raw_lines = extract_swift_comment_lines(path.read_text(encoding="utf-8", errors="replace"))
        cleaned = iter_cleaned_prose(rel, raw_lines, ctx, is_markdown=False)
        findings.extend(check_corpus_rules(rel, "swift_comment", cleaned, ctx.rules))
    for rel, path in md_files:
        doc = parse_markdown(rel, path, path.read_text(encoding="utf-8", errors="replace"))
        findings.extend(check_markdown_file(doc, ctx))

    errors = sorted((f for f in findings if f.severity is Severity.ERROR), key=lambda x: (x.path, x.lineno))
    warns = sorted((f for f in findings if f.severity is Severity.WARN), key=lambda x: (x.path, x.lineno))

    print(f"表述规范检查：{root.name}（{len(swift_files)} 个 Swift 文件，{len(md_files)} 个 Markdown 文件，{len(rules)} 组规则）")
    print(f"\n[错误] {len(errors)} 处")
    for f in errors:
        print(f"  {f.path}:{f.lineno}  [{f.rule_id}] 命中「{f.matched}」\n    原文：{f.line}")
        if f.suggestion:
            print(f"    建议：{f.suggestion}")
    if warns:
        print(f"\n[提示] {len(warns)} 处")
        for f in warns:
            print(f"  {f.path}:{f.lineno}  [{f.rule_id}] 命中「{f.matched}」\n    原文：{f.line}")
    print(f"\n错误 {len(errors)} 处，提示 {len(warns)} 处。")
    return 1 if (errors or (args.strict and warns)) else 0


if __name__ == "__main__":
    raise SystemExit(main())
