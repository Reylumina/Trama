"""Declarative cross-file architecture, dependency, and hygiene gate for Trama & Muse.

Enforces two tiers of checks:
1. Hard structural invariants (duplicate top-level types, missing SwiftUI imports,
   Core -> UI upward references, Narrative/LLM UI imports) — always fatal.
2. Declarative layer-DAG & hygiene ratchet rules — tracked in
   `script/architecture_debt.json` so existing P1/P2 debt is visible and
   strictly monotonic: any new violation fails immediately, and any resolved
   entry left behind in the manifest also fails until pruned.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from check_common import SWIFT_TOKEN_RE, iter_project_files

SKIP_DIRS = {".build", "DerivedData", ".delta"}
DEBT_MANIFEST_PATH = Path(__file__).resolve().parent / "architecture_debt.json"

DECL_RE = re.compile(
    r"^(?P<head>(?:@\w+(?:\([^)]*\))?\s+|[ \t])*?"
    r"(?:(?:public|internal|private|fileprivate|final|static|indirect)\s+)*)"
    r"(?P<kind>struct|class|enum|protocol|extension|actor)\s+"
    r"(?P<name>[A-Za-z_][A-Za-z0-9_]*)",
    re.MULTILINE,
)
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


@dataclass(frozen=True)
class SourceFile:
    rel: str
    masked: str
    is_selfcheck: bool


@dataclass(frozen=True)
class Finding:
    rule: str
    file: str
    detail: str
    hard: bool = False

    @property
    def key(self) -> str:
        return f"{self.rule}|{self.file}|{self.detail}"


@dataclass(frozen=True)
class LayerSymbolRule:
    rule_id: str
    source_prefixes: tuple[str, ...]
    forbidden_target_prefixes: tuple[str, ...]
    hard: bool = False
    exclude_source_prefixes: tuple[str, ...] = ()
    explicit_symbols: frozenset[str] = frozenset()
    allow_symbols: frozenset[str] = frozenset()


@dataclass(frozen=True)
class LayerImportRule:
    rule_id: str
    source_prefixes: tuple[str, ...]
    forbidden_imports: frozenset[str]
    hard: bool = False
    exclude_files: frozenset[str] = frozenset()
    exclude_prefixes: tuple[str, ...] = ()


@dataclass(frozen=True)
class PatternRule:
    rule_id: str
    regex: re.Pattern[str]
    label: str
    source_prefixes: tuple[str, ...] = ()
    exclude_files: frozenset[str] = frozenset()
    skip_selfcheck: bool = True


UPPER_UI_PREFIXES = ("Features/", "App/", "Shared/Features/", "../Shared/Features/")
CORE_PREFIXES = (
    "Core/",
    "Shared/Core/",
    "../Shared/Core/",
    "Packages/TramaCore/Sources/",
    "../Packages/TramaCore/Sources/",
)
SHARED_CORE_PREFIXES = ("Shared/Core/", "../Shared/Core/")
SHARED_LLM_PREFIXES = ("Shared/Core/LLM/", "../Shared/Core/LLM/")
DESIGN_PREFIXES = ("Core/Design/", "Shared/Core/Design/", "../Shared/Core/Design/")
NARRATIVE_LEDGER_PREFIXES = (
    "Core/Narrative/Ledger/",
    "Packages/TramaCore/Sources/CoreNarrativeKit/Ledger/",
    "../Packages/TramaCore/Sources/CoreNarrativeKit/Ledger/",
)
NARRATIVE_SYNC_PREFIXES = (
    "Core/Narrative/Sync/",
    "Packages/TramaCore/Sources/CoreNarrativeKit/Sync/",
    "../Packages/TramaCore/Sources/CoreNarrativeKit/Sync/",
)
NARRATIVE_CONTEXT_PREFIXES = (
    "Core/Narrative/Context/",
    "Packages/TramaCore/Sources/CoreNarrativeKit/Context/",
    "../Packages/TramaCore/Sources/CoreNarrativeKit/Context/",
)
NARRATIVE_TOOLS_PREFIXES = (
    "Core/Narrative/Tools/",
    "Packages/TramaCore/Sources/CoreNarrativeKit/Tools/",
    "../Packages/TramaCore/Sources/CoreNarrativeKit/Tools/",
)
NARRATIVE_ALL_PREFIXES = (
    "Core/Narrative/",
    "Packages/TramaCore/Sources/CoreNarrativeKit/",
    "../Packages/TramaCore/Sources/CoreNarrativeKit/",
)

LAYER_SYMBOL_RULES: tuple[LayerSymbolRule, ...] = (
    # Hard structural boundaries (never ratcheted)
    LayerSymbolRule(
        rule_id="core-references-ui",
        source_prefixes=CORE_PREFIXES,
        forbidden_target_prefixes=UPPER_UI_PREFIXES,
        hard=True,
    ),
    LayerSymbolRule(
        rule_id="llm-references-prompts",
        source_prefixes=SHARED_LLM_PREFIXES,
        forbidden_target_prefixes=("Core/Prompts/",),
        explicit_symbols=frozenset({"PromptLibrary", "PromptComposer"}),
        hard=True,
    ),
    # Declarative internal DAG rules (ratcheted to zero)
    LayerSymbolRule(
        rule_id="ledger-depends-on-sync",
        source_prefixes=NARRATIVE_LEDGER_PREFIXES,
        forbidden_target_prefixes=NARRATIVE_SYNC_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="ledger-depends-on-context",
        source_prefixes=NARRATIVE_LEDGER_PREFIXES,
        forbidden_target_prefixes=NARRATIVE_CONTEXT_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="ledger-depends-on-tools",
        source_prefixes=NARRATIVE_LEDGER_PREFIXES,
        forbidden_target_prefixes=NARRATIVE_TOOLS_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="tools-depends-on-sync",
        source_prefixes=NARRATIVE_TOOLS_PREFIXES,
        forbidden_target_prefixes=NARRATIVE_SYNC_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="tools-depends-on-context",
        source_prefixes=NARRATIVE_TOOLS_PREFIXES,
        forbidden_target_prefixes=NARRATIVE_CONTEXT_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="shared-core-depends-on-app",
        source_prefixes=SHARED_CORE_PREFIXES,
        forbidden_target_prefixes=("Core/", "App/"),
        exclude_source_prefixes=DESIGN_PREFIXES,
    ),
    LayerSymbolRule(
        rule_id="shared-features-depends-on-app",
        source_prefixes=("Shared/Features/", "../Shared/Features/"),
        forbidden_target_prefixes=("App/",),
        allow_symbols=frozenset({"LaunchArguments", "Attribution"}),
    ),
)

LAYER_IMPORT_RULES: tuple[LayerImportRule, ...] = (
    LayerImportRule(
        rule_id="narrative-imports-ui",
        source_prefixes=NARRATIVE_ALL_PREFIXES,
        forbidden_imports=frozenset({"UIKit", "SwiftUI"}),
        hard=True,
    ),
    LayerImportRule(
        rule_id="llm-imports-ui",
        source_prefixes=SHARED_LLM_PREFIXES,
        forbidden_imports=frozenset({"UIKit", "SwiftUI"}),
        hard=True,
    ),
    LayerImportRule(
        rule_id="core-imports-ui",
        source_prefixes=CORE_PREFIXES,
        forbidden_imports=frozenset({"UIKit", "SwiftUI"}),
        exclude_prefixes=DESIGN_PREFIXES,
        exclude_files=frozenset({
            "Shared/Core/Store/UIKitBackgroundExecution.swift",
            "../Shared/Core/Store/UIKitBackgroundExecution.swift",
        }),
    ),
)

PATTERN_RULES: tuple[PatternRule, ...] = (
    PatternRule(
        rule_id="no-force-try-or-cast",
        regex=re.compile(r"\b(?:try|as)!(?!\w)"),
        label="force try!/as!",
    ),
    PatternRule(
        rule_id="no-json-serialization",
        regex=re.compile(r"\bJSONSerialization\b|\[\s*String\s*:\s*Any\s*\]"),
        label="JSONSerialization or [String: Any]",
        exclude_files=frozenset({
            "Shared/Core/Store/Keychain.swift",
            "../Shared/Core/Store/Keychain.swift",
        }),
    ),
    PatternRule(
        rule_id="no-core-userdefaults",
        regex=re.compile(r"\bUserDefaults\.standard\b"),
        label="direct UserDefaults.standard outside PreferencesStore",
        exclude_files=frozenset({
            "Shared/Core/Store/PreferencesStore.swift",
            "../Shared/Core/Store/PreferencesStore.swift",
        }),
    ),
    PatternRule(
        rule_id="no-unchecked-sendable",
        regex=re.compile(r"@unchecked\s+Sendable\b"),
        label="@unchecked Sendable outside allowlisted foundation wrappers",
        exclude_files=frozenset({
            "Shared/Core/Store/PreferencesStore.swift",
            "../Shared/Core/Store/PreferencesStore.swift",
            "Shared/Core/LLM/URLSessionLLMHTTPExecutor.swift",
            "../Shared/Core/LLM/URLSessionLLMHTTPExecutor.swift",
            "Shared/Core/Design/WriterTypography.swift",
            "../Shared/Core/Design/WriterTypography.swift",
            "Shared/Features/Reader/ReaderModel.swift",
            "../Shared/Features/Reader/ReaderModel.swift",
        }),
    ),
    PatternRule(
        rule_id="no-task-detached",
        regex=re.compile(r"\bTask\.detached\b"),
        label="Task.detached outside allowlisted background I/O sites",
        exclude_files=frozenset({
            "Core/Store/AppStore.swift",
            "Shared/Core/Store/ManuscriptDocument.swift",
            "../Shared/Core/Store/ManuscriptDocument.swift",
            "Shared/Core/Store/TextFileCodec.swift",
            "../Shared/Core/Store/TextFileCodec.swift",
        }),
    ),
    PatternRule(
        rule_id="ui-calls-sync-parser",
        regex=re.compile(r"\b(?:EntityExtractor|DeltaExtractor)\.parse[A-Za-z0-9_]*\b"),
        label="UI references Narrative Sync parsing internal",
        source_prefixes=UPPER_UI_PREFIXES,
    ),
    PatternRule(
        rule_id="ui-calls-json-extract",
        regex=re.compile(r"\bJSONExtract\b"),
        label="UI references JSONExtract directly",
        source_prefixes=UPPER_UI_PREFIXES,
    ),
    PatternRule(
        rule_id="ui-direct-llm-client",
        regex=re.compile(
            r"\b(?:OpenAIClient|AnthropicClient|GeminiClient|LLMClient|FileStore)\s*\("
            r"|\bstore\.makeClient\s*\("
        ),
        label="UI view directly instantiates LLMClient/FileStore outside controller/workflow/viewmodel",
        source_prefixes=("Features/", "Shared/Features/", "../Shared/Features/"),
        exclude_files=frozenset({
            "Shared/Features/Settings/ProviderEditorViewModel.swift",
            "../Shared/Features/Settings/ProviderEditorViewModel.swift",
            "Shared/Features/Writer/WriterModelSheetViewModel.swift",
            "../Shared/Features/Writer/WriterModelSheetViewModel.swift",
            "Shared/Features/Settings/ArchiveImportController.swift",
            "../Shared/Features/Settings/ArchiveImportController.swift",
            "Features/Writer/WriterController.swift",
            "Features/Writer/WriterStreaming.swift",
            "Features/World/MemoryAuditWorkflow.swift",
        }),
    ),
)


def extract_brace_block(text: str, start_brace: int) -> str:
    depth = 0
    for i in range(start_brace, len(text)):
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return text[start_brace + 1 : i]
    return ""


def detect_duplicate_imports(masked: str) -> list[str]:
    """Return duplicate module imports within the same conditional compilation branch."""
    stack: list[str] = []
    seen: dict[tuple[str, tuple[str, ...]], int] = {}
    dups: list[str] = []
    for lineno, line in enumerate(masked.splitlines(), start=1):
        cm = COND_DIRECTIVE_RE.match(line)
        if cm:
            kw = cm.group(1)
            if kw == "if":
                stack.append("if")
            elif kw in ("elseif", "else") and stack:
                stack[-1] = kw
            elif kw == "endif" and stack:
                stack.pop()
            continue
        im = DUP_IMPORT_RE.match(line)
        if im:
            mod = im.group(1)
            key = (mod, tuple(stack))
            if key in seen:
                dups.append(f"duplicate import {mod} (lines {seen[key]}, {lineno})")
            else:
                seen[key] = lineno
    return dups


def detect_synthesized_codable_defaults(masked: str) -> list[str]:
    """Flag Codable/Decodable structs lacking init(from:) that declare non-optional
    stored properties with inline default values and no decoding wrapper."""
    hits: list[str] = []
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
                pm = CODABLE_PROP_RE.match(line)
                if pm:
                    attrs = pm.group("attrs")
                    pname = pm.group("name")
                    ptype = pm.group("type").strip()
                    if (
                        pname != "CodingKeys"
                        and not CODABLE_WRAPPER_RE.search(attrs)
                        and not ptype.endswith(("?", "!"))
                    ):
                        hits.append(f"struct {name}.{pname}: {ptype} has inline default without init(from:)")
            depth += line.count("{") - line.count("}")
    return hits


def mask_comments_and_strings(text: str) -> str:
    def _replace(match: re.Match[str]) -> str:
        newlines = "\n" * match.group(0).count("\n")
        return f'""{newlines}' if match.lastgroup == "string" else newlines

    return SWIFT_TOKEN_RE.sub(_replace, text)


def matches_any_prefix(path: str, prefixes: tuple[str, ...]) -> bool:
    return any(path.startswith(p) for p in prefixes)


def normalize_debt_path(rel: str) -> str:
    """Keep Shared paths consistent whether scanned from repo root or Muse/."""
    return rel[3:] if rel.startswith("../") else rel


def collect_declarations(
    sources: list[SourceFile],
) -> tuple[dict[str, list[str]], dict[str, tuple[str, str]], list[tuple[str, str]]]:
    """Return:
    - top_level_types: name -> [rel paths]
    - accessible_types: name -> (rel path, kind) for non-private top-level declarations
    - shared_protocols: [(rel path, protocol name)] declared under Shared/
    """
    top_level: dict[str, list[str]] = defaultdict(list)
    accessible: dict[str, tuple[str, str]] = {}
    shared_protocols: list[tuple[str, str]] = []

    for src in sources:
        for m in DECL_RE.finditer(src.masked):
            head, kind, name = m.group("head"), m.group("kind"), m.group("name")
            if head.startswith((" ", "\t")) or kind == "extension":
                continue
            top_level[name].append(src.rel)
            if not re.search(r"\b(?:private|fileprivate)\b", head):
                accessible[name] = (src.rel, kind)
                if kind == "protocol" and matches_any_prefix(
                    src.rel, ("Shared/", "../Shared/")
                ):
                    shared_protocols.append((src.rel, name))
    return top_level, accessible, shared_protocols


def detect_facade_protocols(
    sources: list[SourceFile],
    shared_protocols: list[tuple[str, str]],
) -> list[Finding]:
    """Flag Shared/ protocols that have no real polymorphic consumer (no extension on
    the protocol, no `any`/`some` existential, no generic constraint, no parameter or
    property typed as the protocol)."""
    findings: list[Finding] = []
    combined_by_file = [(src.rel, src.masked) for src in sources if not src.is_selfcheck]

    for decl_rel, proto in shared_protocols:
        ext_re = re.compile(rf"\bextension\s+{re.escape(proto)}\b")
        use_re = re.compile(
            rf"(?:\b(?:any|some)\s+{re.escape(proto)}\b)"
            rf"|(?:\bwhere\s+[A-Za-z0-9_.\s,]*:\s*{re.escape(proto)}\b)"
            rf"|(?:<[A-Za-z0-9_,\s]*:\s*{re.escape(proto)}\b)"
            rf"|(?:\b(?:var|let)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*\(?[A-Za-z0-9_.\[\]?\s]*\b{re.escape(proto)}\b)"
            rf"|(?:->\s*(?:any\s+|some\s+)?{re.escape(proto)}\b)"
            rf"|(?:\([^)]*:\s*(?:any\s+|some\s+)?{re.escape(proto)}\b)"
        )
        has_real_use = False
        for rel, masked in combined_by_file:
            if ext_re.search(masked) or use_re.search(masked):
                # Ignore empty default-method-only extensions in the declaring file itself
                # when no external polymorphic usage exists.
                if rel != decl_rel or use_re.search(masked):
                    has_real_use = True
                    break
        if not has_real_use:
            findings.append(
                Finding(
                    rule="no-facade-protocol",
                    file=normalize_debt_path(decl_rel),
                    detail=f"protocol {proto} has no polymorphic consumer or external extension",
                )
            )
    return findings


def analyze(sources: list[SourceFile]) -> tuple[int, list[Finding]]:
    top_level, accessible, shared_protocols = collect_declarations(sources)
    findings: list[Finding] = []

    # 1. Duplicate top-level types (hard)
    for name, files in sorted(top_level.items()):
        unique = sorted(set(files))
        if len(unique) > 1:
            findings.append(
                Finding(
                    rule="duplicate-type",
                    file=normalize_debt_path(unique[0]),
                    detail=f"{name} declared in {unique}",
                    hard=True,
                )
            )

    # 2. Per-file rules
    for src in sources:
        norm_rel = normalize_debt_path(src.rel)

        if VIEW_DECL_RE.search(src.masked) and "import SwiftUI" not in src.masked:
            findings.append(
                Finding(
                    rule="view-missing-swiftui",
                    file=norm_rel,
                    detail="declares View without import SwiftUI",
                    hard=True,
                )
            )

        for detail in detect_duplicate_imports(src.masked):
            findings.append(
                Finding(
                    rule="no-duplicate-import",
                    file=norm_rel,
                    detail=detail,
                    hard=True,
                )
            )

        if not src.is_selfcheck:
            for detail in detect_synthesized_codable_defaults(src.masked):
                findings.append(
                    Finding(
                        rule="synthesized-codable-non-optional-default",
                        file=norm_rel,
                        detail=detail,
                        hard=True,
                    )
                )

        imports = set(IMPORT_RE.findall(src.masked))
        for irule in LAYER_IMPORT_RULES:
            if not matches_any_prefix(src.rel, irule.source_prefixes):
                continue
            if matches_any_prefix(src.rel, irule.exclude_prefixes):
                continue
            if src.rel in irule.exclude_files or norm_rel in irule.exclude_files:
                continue
            for bad in sorted(imports & irule.forbidden_imports):
                findings.append(
                    Finding(
                        rule=irule.rule_id,
                        file=norm_rel,
                        detail=f"imports {bad}",
                        hard=irule.hard,
                    )
                )

        if not src.is_selfcheck:
            refs = set(TYPE_REF_RE.findall(src.masked))
            for srule in LAYER_SYMBOL_RULES:
                if not matches_any_prefix(src.rel, srule.source_prefixes):
                    continue
                if matches_any_prefix(src.rel, srule.exclude_source_prefixes):
                    continue
                matched_syms: set[str] = set()
                for sym in refs:
                    if sym in srule.allow_symbols:
                        continue
                    if sym in srule.explicit_symbols:
                        matched_syms.add(sym)
                        continue
                    target = accessible.get(sym)
                    if target and matches_any_prefix(
                        target[0], srule.forbidden_target_prefixes
                    ):
                        matched_syms.add(sym)
                for sym in sorted(matched_syms):
                    findings.append(
                        Finding(
                            rule=srule.rule_id,
                            file=norm_rel,
                            detail=f"references {sym}",
                            hard=srule.hard,
                        )
                    )

        for prule in PATTERN_RULES:
            if prule.skip_selfcheck and src.is_selfcheck:
                continue
            if prule.source_prefixes and not matches_any_prefix(
                src.rel, prule.source_prefixes
            ):
                continue
            if src.rel in prule.exclude_files or norm_rel in prule.exclude_files:
                continue
            if prule.regex.search(src.masked):
                findings.append(
                    Finding(
                        rule=prule.rule_id,
                        file=norm_rel,
                        detail=prule.label,
                    )
                )

    findings.extend(detect_facade_protocols(sources, shared_protocols))

    # Deduplicate deterministically
    unique_findings = list({f.key: f for f in findings}.values())
    unique_findings.sort(key=lambda f: (not f.hard, f.rule, f.file, f.detail))
    return len(top_level), unique_findings


def target_key(root: Path) -> str:
    return "trama" if (root.resolve() / "Muse").is_dir() else "muse"


def load_debt_manifest() -> dict[str, list[str]]:
    if not DEBT_MANIFEST_PATH.exists():
        return {}
    return json.loads(DEBT_MANIFEST_PATH.read_text(encoding="utf-8"))


def save_debt_manifest(data: dict[str, list[str]]) -> None:
    DEBT_MANIFEST_PATH.write_text(
        json.dumps(data, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama & Muse architecture gate")
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument(
        "--update-debt",
        action="store_true",
        help="Record current non-hard findings into script/architecture_debt.json",
    )
    args = parser.parse_args(argv)

    root = Path(args.root)
    paths = iter_project_files(root, suffixes={".swift"}, skip_dirs=SKIP_DIRS)
    if not paths:
        print("no swift files")
        return 1

    sources = [
        SourceFile(
            rel=rel,
            masked=mask_comments_and_strings(
                p.read_text(encoding="utf-8", errors="replace")
            ),
            is_selfcheck=rel.startswith("SelfCheck/") or "/Tests/" in rel,
        )
        for rel, p in paths
    ]

    type_count, findings = analyze(sources)
    hard_findings = [f for f in findings if f.hard]
    ratchet_findings = [f for f in findings if not f.hard]
    tgt = target_key(root)

    print(
        f"[{tgt}] checked {len(sources)} files, {type_count} top-level types "
        f"(hard={len(hard_findings)}, ratchet={len(ratchet_findings)})"
    )

    if args.update_debt:
        manifest = load_debt_manifest()
        manifest[tgt] = sorted(f.key for f in ratchet_findings)
        save_debt_manifest(manifest)
        print(f"updated {DEBT_MANIFEST_PATH.name} [{tgt}] with {len(manifest[tgt])} debt item(s)")
        return 1 if hard_findings else 0

    manifest = load_debt_manifest()
    allowed = set(manifest.get(tgt, []))
    current = {f.key for f in ratchet_findings}

    new_violations = [f for f in ratchet_findings if f.key not in allowed]
    stale_debt = sorted(allowed - current)

    if not hard_findings and not new_violations and not stale_debt:
        print(f"[{tgt}] architecture gate passed (tracked P1/P2 debt: {len(allowed)})")
        return 0

    if hard_findings:
        print(f"\n[HARD ERRORS] {len(hard_findings)}:")
        for f in hard_findings:
            print(f"  {f.rule}: {f.file} — {f.detail}")

    if new_violations:
        print(f"\n[NEW ARCHITECTURE VIOLATIONS] {len(new_violations)}:")
        for f in new_violations:
            print(f"  {f.rule}: {f.file} — {f.detail}")

    if stale_debt:
        print(f"\n[STALE DEBT — PRUNE FROM architecture_debt.json] {len(stale_debt)}:")
        for key in stale_debt:
            print(f"  {key}")

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
