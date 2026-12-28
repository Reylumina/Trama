"""代码注释与项目文档的表述规范与文档漂移检查（Trama 与 Muse 共用）。

检查范围：
1. Markdown 文档漂移（error）：断链、无效标题锚点、已失效的仓库路径引用、未定义的 task 命令。
2. 结构化表述规范（warn）：空洞动宾搭配、单分句三重及以上“的”字堆叠、过长无停顿句子。
3. 语料库规则（error/warn）：基于 script/prose_corpus.json 检查辩护说辞、口语禁令、空泛修辞与过时注释。
"""
from __future__ import annotations

import argparse
import json
import re
import tempfile
import urllib.parse
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from check_common import SWIFT_TOKEN_RE, iter_project_files

IGNORE_MARKER = "prose-lint: ignore"

FENCE_RE = re.compile(r"^([`~]{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
MD_LINK_RE = re.compile(r"(!?)\[([^\]]*)\]\(([^)\s]+)(?:\s+[\"'][^\"']*[\"'])?\)")
URL_RE = re.compile(r"https?://\S+")
TABLE_SEP_RE = re.compile(r"^\s*\|?(?:\s*:?-{3,}:?\s*\|)+\s*:?-{3,}:?\s*\|?\s*$")
PURE_IMAGE_LINE_RE = re.compile(r"^\s*!\[[^\]]*\]\([^)]+\)\s*$")
ATX_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)(?:\s+#+)?\s*$")
TASK_CMD_RE = re.compile(r"(?:^|[\s;&|(`\"'])task\s+([A-Za-z][A-Za-z0-9_:-]*)")
CLAUSE_SPLIT_RE = re.compile(r"[，。；！？：]")
SENTENCE_SPLIT_RE = re.compile(r"[。！？]")

KNOWN_REPO_ROOT_PREFIXES = (
    "App/",
    "Core/",
    "Features/",
    "Muse/",
    "Packages/",
    "SelfCheck/",
    "Shared/",
    "assets/",
    "script/",
    "docs/",
    ".github/",
    "Trama.xcodeproj/",
)
KNOWN_REPO_ROOT_FILES = frozenset({"Taskfile.yml", "Info.plist"})
PATH_PLACEHOLDER_CHARS = set("*<>{}+$|,;()[] \t")
IGNORED_PATH_SEGMENTS = ("/.build/", "/DerivedData/")
IGNORED_LINK_SCHEMES = ("http://", "https://", "mailto:", "file://", "tel:", "data:", "javascript:")
SHELL_FENCE_LANGS = frozenset({"bash", "sh", "shell", "zsh", "console"})
SHARED_OR_PACKAGE_PREFIXES = ("Shared/", "../Shared/", "Packages/", "../Packages/")
OVERLOADED_SENTENCE_MAX_CHARS = 120
OVERLOADED_SEMICOLON_LIMIT = 5
LINK_FILENAME_LABEL_RE = re.compile(r"\[[^\]]+\.(?:swift|py|md|yml|yaml|json|sh|plist)\]\([^)]+\)", re.IGNORECASE)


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


def is_shared_or_package(rel_path: str) -> bool:
    normalized = rel_path.replace("\\", "/")
    return normalized.startswith(SHARED_OR_PACKAGE_PREFIXES)


def find_repo_root(root: Path) -> Path:
    resolved = root.resolve()
    if (resolved / "Muse").is_dir():
        return resolved
    for candidate in (resolved, *resolved.parents):
        if (candidate / ".git").exists() or (candidate / "Muse").is_dir():
            return candidate
    return resolved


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


def parse_markdown(text: str) -> tuple[list[tuple[int, str]], list[tuple[str, list[tuple[int, str]]]]]:
    """拆分 Markdown 为非代码块文本行与围栏代码块列表。"""
    prose_lines: list[tuple[int, str]] = []
    code_blocks: list[tuple[str, list[tuple[int, str]]]] = []
    fence_char: str | None = None
    fence_len = 0
    current_lang = ""
    current_block: list[tuple[int, str]] = []

    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.lstrip()
        fence_match = FENCE_RE.match(stripped)
        if fence_match:
            marker, info = fence_match.group(1), fence_match.group(2).strip()
            if fence_char is None:
                fence_char = marker[0]
                fence_len = len(marker)
                current_lang = info.split()[0].lower() if info else ""
                current_block = []
                continue
            if marker[0] == fence_char and len(marker) >= fence_len and not info:
                code_blocks.append((current_lang, current_block))
                fence_char = None
                fence_len = 0
                current_lang = ""
                current_block = []
                continue
        if fence_char is not None:
            current_block.append((lineno, line))
        elif stripped:
            prose_lines.append((lineno, stripped))

    if fence_char is not None and current_block:
        code_blocks.append((current_lang, current_block))

    return prose_lines, code_blocks


def extract_markdown_prose_lines(text: str) -> list[tuple[int, str]]:
    """提取 Markdown 非代码块文本行。"""
    prose_lines, _ = parse_markdown(text)
    return prose_lines


def strip_prose_noise(text: str, *, is_markdown: bool) -> str:
    """在执行表述规则前剥离行内代码、链接 URL 与纯 URL。"""
    cleaned = INLINE_CODE_RE.sub(" ", text)
    if is_markdown:
        cleaned = MD_LINK_RE.sub(lambda m: "" if m.group(1) == "!" else m.group(2), cleaned)
    cleaned = URL_RE.sub(" ", cleaned)
    return cleaned


def github_heading_slug(raw_heading: str) -> str:
    """按 GitHub 标题锚点规则生成 slug（保留中文与连字符，ASCII 小写，去除标点）。"""
    text = MD_LINK_RE.sub(lambda m: m.group(2), raw_heading)
    text = INLINE_CODE_RE.sub(lambda m: m.group(2), text)
    text = re.sub(r"[*_~`]", "", text)
    text = text.strip().lower()
    text = re.sub(r"[^\w\s-]", "", text)
    text = re.sub(r"\s", "-", text)
    return text


def extract_heading_slugs(text: str) -> set[str]:
    """提取 Markdown 文件内全部标题的 GitHub slug（含重复标题 `-1` / `-2` 后缀）。"""
    prose_lines, _ = parse_markdown(text)
    counts: dict[str, int] = defaultdict(int)
    slugs: set[str] = set()
    for _, line in prose_lines:
        match = ATX_HEADING_RE.match(line)
        if not match:
            continue
        base = github_heading_slug(match.group(2))
        if not base:
            continue
        idx = counts[base]
        counts[base] += 1
        slug = base if idx == 0 else f"{base}-{idx}"
        slugs.add(slug)
    return slugs


def parse_taskfile_names(taskfile_path: Path, _seen: set[Path] | None = None) -> set[str]:
    """从 Taskfile.yml 提取已定义任务名（含 includes 引入的命名空间任务）。"""
    resolved = taskfile_path.resolve()
    if not resolved.exists():
        return set()
    seen = set() if _seen is None else _seen
    if resolved in seen:
        return set()
    seen.add(resolved)

    tasks: set[str] = set()
    includes: dict[str, Path] = {}
    section: str | None = None
    include_alias: str | None = None

    for raw_line in resolved.read_text(encoding="utf-8", errors="replace").splitlines():
        if not raw_line.strip() or raw_line.lstrip().startswith("#"):
            continue
        indent = len(raw_line) - len(raw_line.lstrip(" "))
        stripped = raw_line.strip()

        if indent == 0:
            include_alias = None
            if stripped == "tasks:":
                section = "tasks"
            elif stripped == "includes:":
                section = "includes"
            else:
                section = None
            continue

        if section == "tasks" and indent == 2:
            m = re.match(r"^([A-Za-z0-9_:-]+):\s*$", stripped)
            if m:
                tasks.add(m.group(1))
        elif section == "includes":
            if indent == 2:
                m = re.match(r"^([A-Za-z0-9_:-]+):\s*(.*)$", stripped)
                if m:
                    include_alias = m.group(1)
                    if m.group(2):
                        includes[include_alias] = (resolved.parent / m.group(2).strip("'\"")).resolve()
            elif indent == 4 and include_alias:
                m = re.match(r"^taskfile:\s*(.+)$", stripped)
                if m:
                    includes[include_alias] = (resolved.parent / m.group(1).strip("'\"")).resolve()

    for alias, inc_path in includes.items():
        if inc_path.is_dir():
            inc_path = inc_path / "Taskfile.yml"
        for sub_task in parse_taskfile_names(inc_path, seen):
            tasks.add(f"{alias}:{sub_task}")

    return tasks


def _is_within(path: Path, parent: Path) -> bool:
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def _looks_like_repo_path(span: str) -> bool:
    if not span or ".." in span and span.startswith("../Frthink-Desktop/"):
        return False
    if any(ch in span for ch in PATH_PLACEHOLDER_CHARS):
        return False
    if any(seg in span for seg in IGNORED_PATH_SEGMENTS) or span.endswith(("/.build", "/DerivedData")):
        return False
    if "..." in span or "…" in span:
        return False
    candidate = span
    if candidate.startswith("../"):
        candidate = candidate[3:]
    if candidate in KNOWN_REPO_ROOT_FILES:
        return True
    return candidate.startswith(KNOWN_REPO_ROOT_PREFIXES)


def _strip_path_location_suffix(path_str: str) -> str:
    stripped = re.sub(r"#L\d+(?:-L?\d+)?$", "", path_str)
    stripped = re.sub(r":\d+(?:-\d+)?$", "", stripped)
    return stripped


def check_markdown_doc_drift(
    rel_path: str,
    file_path: Path,
    text: str,
    *,
    scan_root: Path,
    repo_root: Path,
    known_tasks: set[str],
    allowlist: list[dict],
    slug_cache: dict[Path, set[str]],
) -> list[Finding]:
    """检查单个 Markdown 文件的断链、无效锚点、死路径引用与未知 task 命令。"""
    findings: list[Finding] = []
    prose_lines, code_blocks = parse_markdown(text)

    def get_slugs(target: Path) -> set[str]:
        resolved = target.resolve()
        if resolved not in slug_cache:
            content = resolved.read_text(encoding="utf-8", errors="replace")
            slug_cache[resolved] = extract_heading_slugs(content)
        return slug_cache[resolved]

    for lineno, line in prose_lines:
        if is_allowlisted(rel_path, line, allowlist):
            continue

        # 1) 断链与无效标题锚点（跳过行内代码内的示例链接）
        line_no_code = INLINE_CODE_RE.sub(lambda m: " " * len(m.group(0)), line)
        for match in MD_LINK_RE.finditer(line_no_code):
            is_image = match.group(1) == "!"
            raw_target = match.group(3).strip("<>")
            lower_target = raw_target.lower()
            if lower_target.startswith(IGNORED_LINK_SCHEMES):
                continue
            if any(ch in raw_target for ch in "<>{}"):
                continue

            if "#" in raw_target:
                path_part, anchor_part = raw_target.split("#", 1)
                has_anchor = True
            else:
                path_part, anchor_part = raw_target, ""
                has_anchor = False

            path_part = urllib.parse.unquote(path_part)
            anchor_part = urllib.parse.unquote(anchor_part)

            if not path_part:
                target_path = file_path.resolve()
            else:
                target_path = (file_path.parent / path_part).resolve()
                if not _is_within(target_path, repo_root):
                    continue
                if not target_path.exists():
                    if is_image and lower_target.startswith(("http://", "https://")):
                        continue
                    findings.append(
                        Finding(
                            path=rel_path,
                            lineno=lineno,
                            rule_id="doc.broken_link",
                            category="文档链接失效",
                            severity="error",
                            matched=raw_target,
                            line=line,
                            suggestion="确认目标文件或目录存在，或修正相对路径",
                        )
                    )
                    continue

            if has_anchor and anchor_part and target_path.is_file() and target_path.suffix.lower() == ".md":
                slugs = get_slugs(target_path)
                if anchor_part.lower() not in slugs:
                    findings.append(
                        Finding(
                            path=rel_path,
                            lineno=lineno,
                            rule_id="doc.broken_anchor",
                            category="文档锚点失效",
                            severity="error",
                            matched=f"#{anchor_part}",
                            line=line,
                            suggestion="确认目标文档存在对应标题且锚点 slug 匹配 GitHub 规则",
                        )
                    )

        # 2) 行内代码中的死仓库路径引用 & task 命令
        for code_match in INLINE_CODE_RE.finditer(line):
            span = code_match.group(2).strip()
            if _looks_like_repo_path(span):
                clean_span = _strip_path_location_suffix(span)
                candidates = [(scan_root / clean_span).resolve()]
                if scan_root.resolve() != repo_root.resolve():
                    candidates.append((repo_root / clean_span).resolve())
                if any(not _is_within(c, repo_root) for c in candidates if clean_span.startswith("../")):
                    # 如果显式写出 ../ 且全部跳出仓库根（如 ../Frthink-Desktop/...），跳过
                    if all(not _is_within(c, repo_root) for c in candidates):
                        continue
                valid_candidates = [c for c in candidates if _is_within(c, repo_root)]
                if valid_candidates and not any(c.exists() for c in valid_candidates):
                    findings.append(
                        Finding(
                            path=rel_path,
                            lineno=lineno,
                            rule_id="doc.dead_path",
                            category="仓库路径失效",
                            severity="error",
                            matched=span,
                            line=line,
                            suggestion="确认引用的文件或目录未被删除、重命名或移动",
                        )
                    )

            if known_tasks:
                for tm in TASK_CMD_RE.finditer(span):
                    task_name = tm.group(1)
                    if task_name not in known_tasks:
                        findings.append(
                            Finding(
                                path=rel_path,
                                lineno=lineno,
                                rule_id="doc.unknown_task",
                                category="未知 task 命令",
                                severity="error",
                                matched=f"task {task_name}",
                                line=line,
                                suggestion="确认 Taskfile.yml 中存在该任务，或同步更新文档命令",
                            )
                        )

    # 3) fenced bash/sh 代码块中的 task 命令
    if known_tasks:
        for lang, block_lines in code_blocks:
            if lang not in SHELL_FENCE_LANGS:
                continue
            for lineno, line in block_lines:
                if line.lstrip().startswith("#") or is_allowlisted(rel_path, line, allowlist):
                    continue
                for tm in TASK_CMD_RE.finditer(line):
                    task_name = tm.group(1)
                    if task_name not in known_tasks:
                        findings.append(
                            Finding(
                                path=rel_path,
                                lineno=lineno,
                                rule_id="doc.unknown_task",
                                category="未知 task 命令",
                                severity="error",
                                matched=f"task {task_name}",
                                line=line.strip(),
                                suggestion="确认 Taskfile.yml 中存在该任务，或同步更新文档命令",
                            )
                        )

    return findings


def check_markdown_structure(
    rel_path: str,
    lines: list[tuple[int, str]],
    allowlist: list[dict],
) -> list[Finding]:
    """检查 Markdown 结构化表述坏味道（三重及以上“的”字链、过长无停顿句子）。"""
    findings: list[Finding] = []
    for lineno, raw_line in lines:
        if is_allowlisted(rel_path, raw_line, allowlist):
            continue
        if TABLE_SEP_RE.match(raw_line) or PURE_IMAGE_LINE_RE.match(raw_line):
            continue

        cleaned = strip_prose_noise(raw_line, is_markdown=True)
        is_table_row = raw_line.startswith("|")

        # 单个分句内出现 3 个及以上“的”
        for clause in CLAUSE_SPLIT_RE.split(cleaned):
            if clause.count("的") >= 3:
                findings.append(
                    Finding(
                        path=rel_path,
                        lineno=lineno,
                        rule_id="prose.long_de_chain",
                        category="修饰链过长",
                        severity="warn",
                        matched=clause.strip()[:40],
                        line=raw_line,
                        suggestion="拆分嵌套定语或改为动宾短句，减少单分句内连续“的”字",
                    )
                )
                break

        if is_table_row:
            continue

        # 单条 bullet/行包含 >= 5 个中文分号
        if cleaned.count("；") >= OVERLOADED_SEMICOLON_LIMIT:
            findings.append(
                Finding(
                    path=rel_path,
                    lineno=lineno,
                    rule_id="prose.overloaded_sentence",
                    category="长句过载",
                    severity="warn",
                    matched=f"分号 {cleaned.count('；')} 个",
                    line=raw_line,
                    suggestion="拆分为多条短句或列表项，避免在单行塞入过多并列信息",
                )
            )
            continue

        # 单句剥离代码、文件引用链接与链接 URL 后长度 > 120 字符
        prose_for_len = strip_prose_noise(LINK_FILENAME_LABEL_RE.sub("", raw_line), is_markdown=True)
        for sentence in SENTENCE_SPLIT_RE.split(prose_for_len):
            compact = re.sub(r"[*_~`]+|\s+", "", sentence)
            if len(compact) > OVERLOADED_SENTENCE_MAX_CHARS:
                findings.append(
                    Finding(
                        path=rel_path,
                        lineno=lineno,
                        rule_id="prose.overloaded_sentence",
                        category="长句过载",
                        severity="warn",
                        matched=f"句长 {len(compact)} 字",
                        line=raw_line,
                        suggestion="用句号或分点拆短，确保每句只表达一个核心事实",
                    )
                )
                break

    return findings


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
    is_markdown = scope == "markdown"
    for lineno, raw_text in lines:
        if is_allowlisted(rel_path, raw_text, allowlist):
            continue
        if is_markdown and (TABLE_SEP_RE.match(raw_text) or PURE_IMAGE_LINE_RE.match(raw_text)):
            continue
        text = strip_prose_noise(raw_text, is_markdown=is_markdown)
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
                        line=raw_text,
                        suggestion=rule.suggestion,
                    )
                )
                break
    return findings


def run_selftest() -> int:
    corpus_path = Path(__file__).with_name("prose_corpus.json")
    _, rules = load_corpus(corpus_path)

    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        (repo / ".git").mkdir()
        (repo / "Muse").mkdir()
        (repo / "Shared" / "Core").mkdir(parents=True)
        (repo / "docs").mkdir()
        (repo / "script").mkdir()

        (repo / "Shared" / "Core" / "Live.swift").write_text("// ok\n", encoding="utf-8")
        (repo / "script" / "real.py").write_text("# ok\n", encoding="utf-8")
        (repo / "Taskfile.yml").write_text(
            "version: '3'\n\ntasks:\n  lint:\n    desc: lint\n  check:all:\n    desc: all\n",
            encoding="utf-8",
        )
        (repo / "Muse" / "Taskfile.yml").write_text(
            "version: '3'\n\nincludes:\n  root:\n    taskfile: ../Taskfile.yml\n    dir: ..\n\ntasks:\n  default:\n    desc: d\n",
            encoding="utf-8",
        )
        guide = repo / "docs" / "guide.md"
        guide.write_text("# 第一节 架构概览\n\n内容。\n\n## Alpha Beta\n", encoding="utf-8")

        doc = repo / "README.md"
        doc_text = "\n".join(
            [
                "有效链接：[ok](docs/guide.md#第一节-架构概览) [ab](docs/guide.md#alpha-beta)",
                "断链：[bad](docs/missing.md)",
                "坏锚点：[bad-anchor](docs/guide.md#不存在的标题)",
                "外部归档：[ext](../Frthink-Desktop/archive.md)",
                "有效路径：`Shared/Core/Live.swift`、`script/real.py`",
                "通配忽略：`Shared/Core/*.swift` `docs/<name>.md` `../Frthink-Desktop/foo.md` `Packages/TramaCore/.build/`",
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
        doc.write_text(doc_text, encoding="utf-8")

        known_tasks = parse_taskfile_names(repo / "Taskfile.yml")
        assert known_tasks == {"lint", "check:all"}, f"unexpected tasks: {known_tasks}"
        muse_tasks = parse_taskfile_names(repo / "Muse" / "Taskfile.yml")
        assert "default" in muse_tasks and "root:lint" in muse_tasks, f"unexpected muse tasks: {muse_tasks}"

        drift = check_markdown_doc_drift(
            "README.md",
            doc,
            doc_text,
            scan_root=repo,
            repo_root=repo,
            known_tasks=known_tasks,
            allowlist=[],
            slug_cache={},
        )
        drift_pairs = {(f.rule_id, f.matched) for f in drift}
        expected_drift = {
            ("doc.broken_link", "docs/missing.md"),
            ("doc.broken_anchor", "#不存在的标题"),
            ("doc.dead_path", "Shared/Core/Ghost.swift"),
            ("doc.unknown_task", "task nonexistent"),
            ("doc.unknown_task", "task bogus:cmd"),
        }
        assert drift_pairs == expected_drift, f"doc-drift mismatch: got {drift_pairs}, expected {expected_drift}"

        prose_lines = extract_markdown_prose_lines(doc_text)
        rule_hits = scan_lines("README.md", "markdown", prose_lines, rules, [])
        # 行内代码中的 `进行优化` / `无缝衔接` / `优雅地` 不得命中
        assert not any(f.lineno == 8 for f in rule_hits), f"inline code leaked into prose check: {rule_hits}"
        assert any(
            f.rule_id == "prose.empty_verb_abstract_noun" and f.lineno == 9 for f in rule_hits
        ), f"empty verb rule missed line 9: {rule_hits}"

        struct_hits = check_markdown_structure("README.md", prose_lines, [])
        assert any(
            f.rule_id == "prose.long_de_chain" and f.lineno == 10 for f in struct_hits
        ), f"long_de_chain missed line 10: {struct_hits}"

        # --exclude-shared 过滤验证
        assert is_shared_or_package("Shared/Core/Live.swift")
        assert is_shared_or_package("../Shared/Core/Live.swift")
        assert is_shared_or_package("Packages/TramaCore/Sources/A.swift")
        assert is_shared_or_package("../Packages/TramaCore/Sources/A.swift")
        assert not is_shared_or_package("Core/Local.swift")
        assert not is_shared_or_package("docs/guide.md")

    print("prose_check selftest passed")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama & Muse prose and doc-drift checker")
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument("--strict", action="store_true", help="Treat warnings as errors")
    parser.add_argument(
        "--exclude-shared",
        action="store_true",
        help="Skip files under Shared/ and Packages/ when scanning Muse alongside Trama",
    )
    parser.add_argument("--selftest", action="store_true", help="Run built-in rule selftests")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    root = Path(args.root).resolve()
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
    repo_root = find_repo_root(root)
    known_tasks = parse_taskfile_names(root / "Taskfile.yml")
    slug_cache: dict[Path, set[str]] = {}

    all_files = iter_project_files(root, suffixes={".swift", ".md"}, skip_dirs=exclude_dirs)
    if args.exclude_shared:
        all_files = [(rel, p) for rel, p in all_files if not is_shared_or_package(rel)]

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
        text = path.read_text(encoding="utf-8", errors="replace")
        lines = extract_markdown_prose_lines(text)
        findings.extend(
            check_markdown_doc_drift(
                rel,
                path,
                text,
                scan_root=root,
                repo_root=repo_root,
                known_tasks=known_tasks,
                allowlist=allowlist,
                slug_cache=slug_cache,
            )
        )
        findings.extend(scan_lines(rel, "markdown", lines, rules, allowlist))
        findings.extend(check_markdown_structure(rel, lines, allowlist))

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
    return 1 if (errors or (args.strict and warns)) else 0


if __name__ == "__main__":
    raise SystemExit(main())
