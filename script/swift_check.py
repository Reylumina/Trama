"""Trama 与 Muse 共用的跨文件架构、依赖边界与卫生门禁。

所有分层 DAG 约束、符号边界与 Swift 卫生规则均直接强制校验。
"""
from __future__ import annotations

import argparse
import itertools
import re
from collections import defaultdict
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path

from check_common import (
    is_shared_or_package,
    iter_project_files,
    mask_comments_and_strings,
    normalize_rel_path,
)

SKIP_DIRS = frozenset({".git", ".build", "DerivedData", "build", "artifacts", ".ryugi", "script"})

DECL_RE = re.compile(
    r"^(?P<head>(?:@\w+(?:\([^)]*\))?\s+|[ \t])*?"
    r"(?:(?:public|internal|private|fileprivate|final|static|indirect)\s+)*)"
    r"(?P<kind>struct|class|enum|protocol|extension|actor)\s+"
    r"(?P<name>[A-Za-z_][A-Za-z0-9_]*)",
    re.MULTILINE,
)
PRIVATE_RE = re.compile(r"\b(?:private|fileprivate)\b")
IMPORT_RE = re.compile(r"^\s*import\s+([A-Za-z_][A-Za-z0-9_]*)\b", re.MULTILINE)
DUP_IMPORT_RE = re.compile(r"^\s*(?:@testable\s+)?import\s+([A-Za-z_][A-Za-z0-9_]*)\b")
COND_DIRECTIVE_RE = re.compile(r"^\s*#(if|elseif|else|endif)\b")
CODABLE_STRUCT_RE = re.compile(r"\bstruct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^{]+)\{")
CODABLE_CONFORM_RE = re.compile(r"\b(?:Codable|Decodable)\b")
INIT_FROM_RE = re.compile(r"\binit\s*\(\s*from\s+")
CODABLE_PROP_RE = re.compile(
    r"^(?P<indent>[ \t]*)(?P<attrs>(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*)"
    r"(?:(?:public|internal|private|fileprivate)\s+)?var\s+"
    r"(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*:\s*(?P<type>[^={]+?)\s*=\s*(?P<val>[^\n{]+)$"
)
CODABLE_WRAPPER_RE = re.compile(
    r"@(?:Default|LenientDefault|Trimmed|LossyArray|DelimitedStringList|Clamp)\b"
)
TYPE_REF_RE = re.compile(r"(?<![.\w])([A-Z][A-Za-z0-9_]*)\b")
VIEW_DECL_RE = re.compile(r":\s*View\s*\{")


@dataclass(frozen=True, slots=True)
class SourceFile:
    rel: str
    norm_rel: str
    masked: str
    is_selfcheck: bool


@dataclass(frozen=True, slots=True)
class Finding:
    rule: str
    file: str
    detail: str

    @property
    def key(self) -> tuple[str, str, str]:
        return (self.rule, self.file, self.detail)


@dataclass(frozen=True, slots=True)
class LayerSymbolRule:
    rule_id: str
    source_prefixes: tuple[str, ...]
    forbidden_target_prefixes: tuple[str, ...]
    exclude_source_prefixes: tuple[str, ...] = ()
    explicit_symbols: frozenset[str] = frozenset()
    allow_symbols: frozenset[str] = frozenset()


@dataclass(frozen=True, slots=True)
class LayerImportRule:
    rule_id: str
    source_prefixes: tuple[str, ...]
    forbidden_imports: frozenset[str]
    exclude_files: frozenset[str] = frozenset()
    exclude_prefixes: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class PatternRule:
    rule_id: str
    regex: re.Pattern[str]
    label: str
    source_prefixes: tuple[str, ...] = ()
    exclude_files: frozenset[str] = frozenset()
    skip_selfcheck: bool = True


# 所有前缀与豁免文件均按归一化路径（无 ../ 前缀）匹配，避免 Trama/Muse 重复维护。
UPPER_UI_PREFIXES = ("Features/", "App/", "Shared/Features/")
CORE_PREFIXES = ("Core/", "Shared/Core/", "Packages/TramaCore/Sources/")
SHARED_CORE_PREFIXES = ("Shared/Core/",)
SHARED_LLM_PREFIXES = ("Shared/Core/LLM/",)
DESIGN_PREFIXES = ("Core/Design/", "Shared/Core/Design/")
NARRATIVE_LEDGER_PREFIXES = ("Core/Narrative/Ledger/", "Packages/TramaCore/Sources/CoreNarrativeKit/Ledger/")
NARRATIVE_SYNC_PREFIXES = ("Core/Narrative/Sync/", "Packages/TramaCore/Sources/CoreNarrativeKit/Sync/")
NARRATIVE_CONTEXT_PREFIXES = ("Core/Narrative/Context/", "Packages/TramaCore/Sources/CoreNarrativeKit/Context/")
NARRATIVE_TOOLS_PREFIXES = ("Core/Narrative/Tools/", "Packages/TramaCore/Sources/CoreNarrativeKit/Tools/")
NARRATIVE_ALL_PREFIXES = ("Core/Narrative/", "Packages/TramaCore/Sources/CoreNarrativeKit/")

LAYER_SYMBOL_RULES: tuple[LayerSymbolRule, ...] = (
    LayerSymbolRule("core-references-ui", CORE_PREFIXES, UPPER_UI_PREFIXES),
    LayerSymbolRule(
        "llm-references-prompts",
        SHARED_LLM_PREFIXES,
        NARRATIVE_CONTEXT_PREFIXES,
        explicit_symbols=frozenset({"PromptLibrary", "PromptComposer"}),
    ),
    LayerSymbolRule("ledger-depends-on-sync", NARRATIVE_LEDGER_PREFIXES, NARRATIVE_SYNC_PREFIXES),
    LayerSymbolRule("ledger-depends-on-context", NARRATIVE_LEDGER_PREFIXES, NARRATIVE_CONTEXT_PREFIXES),
    LayerSymbolRule("ledger-depends-on-tools", NARRATIVE_LEDGER_PREFIXES, NARRATIVE_TOOLS_PREFIXES),
    LayerSymbolRule("tools-depends-on-sync", NARRATIVE_TOOLS_PREFIXES, NARRATIVE_SYNC_PREFIXES),
    LayerSymbolRule("tools-depends-on-context", NARRATIVE_TOOLS_PREFIXES, NARRATIVE_CONTEXT_PREFIXES),
    LayerSymbolRule(
        "shared-core-depends-on-app",
        SHARED_CORE_PREFIXES,
        ("Core/", "App/"),
        exclude_source_prefixes=DESIGN_PREFIXES,
    ),
    LayerSymbolRule(
        "shared-features-depends-on-app",
        ("Shared/Features/",),
        ("App/",),
        allow_symbols=frozenset({"LaunchArguments", "Attribution"}),
    ),
)

LAYER_IMPORT_RULES: tuple[LayerImportRule, ...] = (
    LayerImportRule("narrative-imports-ui", NARRATIVE_ALL_PREFIXES, frozenset({"UIKit", "SwiftUI"})),
    LayerImportRule("llm-imports-ui", SHARED_LLM_PREFIXES, frozenset({"UIKit", "SwiftUI"})),
    LayerImportRule(
        "core-imports-ui",
        CORE_PREFIXES,
        frozenset({"UIKit", "SwiftUI"}),
        exclude_prefixes=DESIGN_PREFIXES,
        exclude_files=frozenset({"Shared/Core/Store/UIKitBackgroundExecution.swift"}),
    ),
)

PATTERN_RULES: tuple[PatternRule, ...] = (
    PatternRule("no-force-try-or-cast", re.compile(r"\b(?:try|as)!(?!\w)"), "force try!/as!"),
    PatternRule(
        "no-json-serialization",
        re.compile(r"\bJSONSerialization\b|\[\s*String\s*:\s*Any\s*\]"),
        "JSONSerialization or [String: Any]",
        exclude_files=frozenset({"Shared/Core/Store/Keychain.swift"}),
    ),
    PatternRule(
        "no-core-userdefaults",
        re.compile(r"\bUserDefaults\.standard\b"),
        "direct UserDefaults.standard outside PreferencesStore",
        exclude_files=frozenset({"Shared/Core/Store/PreferencesStore.swift"}),
    ),
    PatternRule(
        "no-unchecked-sendable",
        re.compile(r"@unchecked\s+Sendable\b"),
        "@unchecked Sendable outside allowlisted foundation wrappers",
        exclude_files=frozenset({
            "Shared/Core/Store/PreferencesStore.swift",
            "Shared/Core/LLM/URLSessionLLMHTTPExecutor.swift",
            "Shared/Core/Design/WriterTypography.swift",
            "Shared/Features/Reader/ReaderModel.swift",
        }),
    ),
    PatternRule(
        "no-task-detached",
        re.compile(r"\bTask\.detached\b"),
        "Task.detached outside allowlisted background I/O sites",
        exclude_files=frozenset({
            "Core/Store/AppStore.swift",
            "Shared/Core/Store/ManuscriptDocument.swift",
            "Shared/Core/Store/TextFileCodec.swift",
        }),
    ),
    PatternRule(
        "ui-calls-sync-parser",
        re.compile(r"\b(?:EntityExtractor|DeltaExtractor)\.parse[A-Za-z0-9_]*\b"),
        "UI references Narrative Sync parsing internal",
        source_prefixes=UPPER_UI_PREFIXES,
    ),
    PatternRule(
        "ui-calls-json-extract",
        re.compile(r"\bJSONExtract\b"),
        "UI references JSONExtract directly",
        source_prefixes=UPPER_UI_PREFIXES,
    ),
    PatternRule(
        "ui-direct-llm-client",
        re.compile(
            r"\b(?:OpenAICompatibleClient|OpenAIResponsesClient|AnthropicClient|GeminiClient|LLMClient|FileStore)\s*\("
            r"|\bstore\.makeClient\s*\("
        ),
        "UI view directly instantiates LLMClient/FileStore outside controller/workflow/viewmodel",
        source_prefixes=("Features/", "Shared/Features/"),
        exclude_files=frozenset({
            "Shared/Features/Settings/ProviderEditorViewModel.swift",
            "Shared/Features/Writer/WriterModelSheetViewModel.swift",
            "Shared/Features/Settings/ArchiveImportController.swift",
            "Features/Writer/WriterController.swift",
            "Features/Writer/WriterStreaming.swift",
            "Features/World/MemoryAuditWorkflow.swift",
        }),
    ),
)


def extract_brace_block(text: str, start_brace: int) -> str:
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


def detect_duplicate_imports(masked: str) -> Iterator[str]:
    """检测同一条件编译分支内的重复 import（多 #elseif 分支互不干扰）。"""
    stack: list[tuple[int, int]] = []
    next_block_id = 0
    seen: dict[tuple[str, tuple[tuple[int, int], ...]], int] = {}

    for lineno, line in enumerate(masked.splitlines(), start=1):
        if cm := COND_DIRECTIVE_RE.match(line):
            match cm.group(1):
                case "if":
                    stack.append((next_block_id, 0))
                    next_block_id += 1
                case "elseif" | "else" if stack:
                    block_id, branch_idx = stack[-1]
                    stack[-1] = (block_id, branch_idx + 1)
                case "endif" if stack:
                    stack.pop()
            continue

        if im := DUP_IMPORT_RE.match(line):
            module = im.group(1)
            key = (module, tuple(stack))
            if prev := seen.get(key):
                yield f"duplicate import {module} (lines {prev}, {lineno})"
            else:
                seen[key] = lineno


def detect_synthesized_codable_defaults(masked: str) -> Iterator[str]:
    """检测依赖合成 init(from:) 且声明非可选默认值的 Codable 结构体。"""
    for m in CODABLE_STRUCT_RE.finditer(masked):
        name, conform = m.group(1), m.group(2)
        if not CODABLE_CONFORM_RE.search(conform):
            continue
        body = extract_brace_block(masked, m.end() - 1)
        if INIT_FROM_RE.search(body):
            continue
        depth = 0
        for line in body.splitlines():
            stripped = line.strip()
            if depth == 0 and not stripped.startswith(("static ", "private var _")):
                if pm := CODABLE_PROP_RE.match(line):
                    attrs, pname, ptype = pm.group("attrs"), pm.group("name"), pm.group("type").strip()
                    if (
                        pname != "CodingKeys"
                        and not CODABLE_WRAPPER_RE.search(attrs)
                        and not ptype.endswith(("?", "!"))
                    ):
                        yield f"struct {name}.{pname}: {ptype} has inline default without init(from:)"
            depth += line.count("{") - line.count("}")


def collect_declarations(
    sources: list[SourceFile],
) -> tuple[dict[str, list[str]], dict[str, tuple[str, str]], list[tuple[str, str]]]:
    top_level: dict[str, list[str]] = defaultdict(list)
    accessible: dict[str, tuple[str, str]] = {}
    shared_protocols: list[tuple[str, str]] = []

    for src in sources:
        for m in DECL_RE.finditer(src.masked):
            head, kind, name = m.group("head"), m.group("kind"), m.group("name")
            if head.startswith((" ", "\t")) or kind == "extension":
                continue
            top_level[name].append(src.rel)
            if not PRIVATE_RE.search(head):
                accessible[name] = (src.norm_rel, kind)
                if kind == "protocol" and src.norm_rel.startswith("Shared/"):
                    shared_protocols.append((src.norm_rel, name))
    return top_level, accessible, shared_protocols


def check_duplicate_types(
    top_level: dict[str, list[str]],
    *,
    exclude_shared: bool,
) -> Iterator[Finding]:
    for name, files in sorted(top_level.items()):
        unique = sorted(set(files))
        if len(unique) <= 1:
            continue
        if exclude_shared and all(is_shared_or_package(f) for f in unique):
            continue
        yield Finding("duplicate-type", normalize_rel_path(unique[0]), f"{name} declared in {unique}")


def check_file_hygiene(src: SourceFile) -> Iterator[Finding]:
    if VIEW_DECL_RE.search(src.masked) and "import SwiftUI" not in src.masked:
        yield Finding("view-missing-swiftui", src.norm_rel, "declares View without import SwiftUI")
    for detail in detect_duplicate_imports(src.masked):
        yield Finding("no-duplicate-import", src.norm_rel, detail)
    if not src.is_selfcheck:
        for detail in detect_synthesized_codable_defaults(src.masked):
            yield Finding("synthesized-codable-non-optional-default", src.norm_rel, detail)


def check_layer_imports(src: SourceFile) -> Iterator[Finding]:
    imports = set(IMPORT_RE.findall(src.masked))
    for rule in LAYER_IMPORT_RULES:
        if not src.norm_rel.startswith(rule.source_prefixes):
            continue
        if rule.exclude_prefixes and src.norm_rel.startswith(rule.exclude_prefixes):
            continue
        if src.norm_rel in rule.exclude_files:
            continue
        for bad in sorted(imports & rule.forbidden_imports):
            yield Finding(rule.rule_id, src.norm_rel, f"imports {bad}")


def check_layer_symbols(
    src: SourceFile,
    accessible: dict[str, tuple[str, str]],
) -> Iterator[Finding]:
    if src.is_selfcheck:
        return
    refs = set(TYPE_REF_RE.findall(src.masked))
    for rule in LAYER_SYMBOL_RULES:
        if not src.norm_rel.startswith(rule.source_prefixes):
            continue
        if rule.exclude_source_prefixes and src.norm_rel.startswith(rule.exclude_source_prefixes):
            continue
        matched: set[str] = set()
        for sym in refs - rule.allow_symbols:
            if sym in rule.explicit_symbols:
                matched.add(sym)
                continue
            target = accessible.get(sym)
            if target and target[0].startswith(rule.forbidden_target_prefixes):
                matched.add(sym)
        for sym in sorted(matched):
            yield Finding(rule.rule_id, src.norm_rel, f"references {sym}")


def check_patterns(src: SourceFile) -> Iterator[Finding]:
    for rule in PATTERN_RULES:
        if rule.skip_selfcheck and src.is_selfcheck:
            continue
        if rule.source_prefixes and not src.norm_rel.startswith(rule.source_prefixes):
            continue
        if src.norm_rel in rule.exclude_files:
            continue
        if rule.regex.search(src.masked):
            yield Finding(rule.rule_id, src.norm_rel, rule.label)


def check_facade_protocols(
    sources: list[SourceFile],
    shared_protocols: list[tuple[str, str]],
) -> Iterator[Finding]:
    """检测 Shared/ 下没有任何多态消费方或外部扩展的空壳协议。"""
    non_test_sources = [(s.norm_rel, s.masked) for s in sources if not s.is_selfcheck]
    for decl_rel, proto in shared_protocols:
        escaped = re.escape(proto)
        ext_re = re.compile(rf"\bextension\s+{escaped}\b")
        use_re = re.compile(
            rf"(?:\b(?:any|some)\s+{escaped}\b)"
            rf"|(?:\bwhere\s+[A-Za-z0-9_.\s,]*:\s*{escaped}\b)"
            rf"|(?:<[A-Za-z0-9_,\s]*:\s*{escaped}\b)"
            rf"|(?:\b(?:var|let)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*\(?[A-Za-z0-9_.\[\]?\s]*\b{escaped}\b)"
            rf"|(?:->\s*(?:any\s+|some\s+)?{escaped}\b)"
            rf"|(?:\([^)]*:\s*(?:any\s+|some\s+)?{escaped}\b)"
        )
        has_use = any(
            (rel != decl_rel and ext_re.search(masked)) or use_re.search(masked)
            for rel, masked in non_test_sources
        )
        if not has_use:
            yield Finding(
                "no-facade-protocol",
                decl_rel,
                f"protocol {proto} has no polymorphic consumer or external extension",
            )


def analyze(
    sources: list[SourceFile],
    *,
    exclude_shared: bool = False,
) -> tuple[int, list[Finding]]:
    top_level, accessible, shared_protocols = collect_declarations(sources)
    checked_sources = [s for s in sources if not (exclude_shared and is_shared_or_package(s.norm_rel))]

    stream = itertools.chain(
        check_duplicate_types(top_level, exclude_shared=exclude_shared),
        *(check_file_hygiene(s) for s in checked_sources),
        *(check_layer_imports(s) for s in checked_sources),
        *(check_layer_symbols(s, accessible) for s in checked_sources),
        *(check_patterns(s) for s in checked_sources),
        () if exclude_shared else check_facade_protocols(sources, shared_protocols),
    )
    unique = sorted({f.key: f for f in stream}.values(), key=lambda f: f.key)
    return len(top_level), unique


def _make_source(rel: str, code: str) -> SourceFile:
    return SourceFile(
        rel=rel,
        norm_rel=normalize_rel_path(rel),
        masked=mask_comments_and_strings(code),
        is_selfcheck=rel.startswith("SelfCheck/") or "/Tests/" in rel,
    )


def run_selftest() -> int:
    # 1) 多 #elseif 分支合法 import 不得误报，同分支重复 import 必须检出
    cond_code = (
        "#if os(iOS)\nimport Foundation\n"
        "#elseif os(macOS)\nimport Foundation\n"
        "#elseif os(Linux)\nimport Foundation\nimport Foundation\n"
        "#endif\n"
    )
    dups = list(detect_duplicate_imports(mask_comments_and_strings(cond_code)))
    assert len(dups) == 1 and "lines 6, 7" in dups[0], dups

    # 2) 综合规则：重复类型、Codable 非可选默认值、跨层依赖、UI 直构现役 LLM 客户端、空壳协议
    fixtures = [
        _make_source("Features/Writer/BadView.swift", "import SwiftUI\nstruct BadView: View { let c = OpenAICompatibleClient(); let r = OpenAIResponsesClient(); var body: some View { EmptyView() } }\n"),
        _make_source("Core/Models/BadModel.swift", "import Foundation\nstruct BadModel: Codable { var flag: Bool = false }\n"),
        _make_source("Core/Models/Dup.swift", "struct Dup {}\n"),
        _make_source("Core/Store/Dup.swift", "struct Dup {}\n"),
        _make_source("Core/Store/RefUI.swift", "import Foundation\nstruct RefUI { let v = BadView() }\n"),
        _make_source("Shared/Core/Store/DeadProto.swift", "protocol DeadFacade { func ping() }\n"),
        _make_source("../Shared/Core/LLM/BadLLM.swift", "import Foundation\nlet _ = PromptLibrary.self\n"),
    ]
    _, hits = analyze(fixtures)
    hit_rules = {f.rule for f in hits}
    assert {
        "duplicate-type",
        "synthesized-codable-non-optional-default",
        "core-references-ui",
        "ui-direct-llm-client",
        "no-facade-protocol",
        "llm-references-prompts",
    } <= hit_rules, hit_rules

    # 3) --exclude-shared 仍索引 Shared/ 符号用于跨边界校验，但跳过 Shared/ 自身单文件违规
    _, muse_hits = analyze(fixtures, exclude_shared=True)
    muse_rules = {f.rule for f in muse_hits}
    assert "llm-references-prompts" not in muse_rules and "no-facade-protocol" not in muse_rules, muse_rules
    assert "core-references-ui" in muse_rules and "ui-direct-llm-client" in muse_rules, muse_rules

    print("swift_check selftest passed")
    return 0


def target_key(root: Path) -> str:
    return "trama" if (root.resolve() / "Muse").is_dir() else "muse"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama & Muse 架构与卫生门禁")
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument(
        "--exclude-shared",
        action="store_true",
        help="跳过 Shared/ 与 Packages/ 的单文件报告（仍建立符号索引以检查跨边界引用）",
    )
    parser.add_argument("--selftest", action="store_true", help="运行内置规则自检")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    root = Path(args.root)
    paths = iter_project_files(root, suffixes={".swift"}, skip_dirs=SKIP_DIRS)
    if not paths:
        print("no swift files")
        return 1

    sources = [
        _make_source(rel, p.read_text(encoding="utf-8", errors="replace"))
        for rel, p in paths
    ]

    type_count, findings = analyze(sources, exclude_shared=args.exclude_shared)
    tgt = target_key(root)
    checked_count = (
        sum(1 for s in sources if not is_shared_or_package(s.norm_rel))
        if args.exclude_shared
        else len(sources)
    )

    print(f"[{tgt}] checked {checked_count} files, {type_count} top-level types (violations={len(findings)})")
    if not findings:
        print(f"[{tgt}] architecture gate passed")
        return 0

    print(f"\n[ARCHITECTURE VIOLATIONS] {len(findings)}:")
    for f in findings:
        print(f"  {f.rule}: {f.file} — {f.detail}")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
