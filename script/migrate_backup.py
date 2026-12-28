#!/usr/bin/env python3
"""将早期 Android 备份（v1）离线迁移为 Trama JSON 存档（v2）。"""

from __future__ import annotations

import argparse
import base64
import binascii
import datetime as dt
import gzip
import hashlib
import io
import json
import re
import sys
import unicodedata
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

# 与 Core/Archive/Archive.swift、Core/Models/Project.swift、Core/Models/Settings.swift 对齐
ARCHIVE_ENVELOPE_VERSION = 2
ARCHIVE_PAYLOAD_VERSION = 2
NARRATIVE_SCHEMA_VERSION = 1
MAX_DECOMPRESSED_BYTES = 314_572_800
MAX_PROJECT_ID_LENGTH = 128
GZIP_CHUNK_BYTES = 1024 * 1024

DEFAULT_BODY_PROMPT_TAIL_CODE_POINTS = 4_000
DEFAULT_INPUT_BUDGET_TOKENS = 32_768
DEFAULT_OUTPUT_BUDGET_TOKENS = 30_000
DEFAULT_REFOLD_STRIDE = 4
DEFAULT_UNTITLED_TITLE = "未命名书项目"
DEFAULT_CORPUS_LIBRARY_NAME = "默认语料库"
AUTHOR_DIRECTIVE_RANK = 3
EPOCH_ISO = "1970-01-01T00:00:00Z"

CHAT_ROLES = frozenset({"user", "assistant", "system"})
CONTEXT_MODES = frozenset({"normal", "summaryOnly", "excluded"})
ARCHIVE_FORMATS = frozenset({"trama-project-backup", "trama-full-backup"})

NARRATIVE_REQUIRED_KEYS = frozenset({
    "schemaVersion",
    "storyGraph",
    "entityPages",
    "ledger",
    "pyramid",
    "anchorIndex",
    "reFoldBoundary",
    "preservedStyle",
    "hasLiveLedgers",
    "pendingSyncNodeIDs",
    "syncedManuscriptUTF16Offset",
    "revision",
})
LEDGER_REQUIRED_KEYS = frozenset({
    "headNodeID",
    "activeFacts",
    "epistemicBeliefs",
    "threads",
    "episodicEvents",
    "conflictWarnings",
})
PLOT_NODE_DELTA_KEYS = frozenset({
    "entityPageUpserts",
    "entityPageReplacements",
    "deletedEntityIDs",
    "allowLockedEntityOverwrite",
    "entityMerges",
    "factEvents",
    "epistemicBeliefs",
    "threadEvents",
    "episodicEvents",
    "removedEpisodicEventIDs",
    "pyramidPatch",
})

_BOOL_LITERALS = {
    "true": True,
    "1": True,
    "yes": True,
    "false": False,
    "0": False,
    "no": False,
}
_ISO_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
_COMMA_SEP_RE = re.compile(r"[,，、]")
_KEYWORD_SEP_RE = re.compile(r"[,，\n]")


class MigrationError(ValueError):
    """备份结构损坏或不符合 Trama v2 存档约束。"""


@dataclass(frozen=True, slots=True)
class _VersionRecord:
    version_id: str
    content: str
    reasoning: str
    model: str
    created_at: str | None


# ── 基础解析与规范化 ────────────────────────────────────────────────────────────


def stable_id(prefix: str, seed: str) -> str:
    digest = hashlib.sha256(seed.encode("utf-8")).hexdigest()[:12]
    return f"{prefix}_{digest}"


def resolve_id(raw_id: Any, prefix: str, seed: str) -> str:
    text = "" if raw_id is None else str(raw_id).strip()
    return text or stable_id(prefix, seed)


def is_safe_project_id(project_id: Any) -> bool:
    """与 Shared/Core/Archive/ArchiveCodec.swift 的 isSafeProjectID 保持一致。"""
    if (
        not isinstance(project_id, str)
        or not project_id
        or len(project_id) > MAX_PROJECT_ID_LENGTH
        or project_id.startswith(".")
    ):
        return False
    for ch in project_id:
        if ch in ("/", "\\", "\0") or unicodedata.category(ch) in ("Cc", "Cf"):
            return False
    return True


def first_present(*values: Any) -> Any:
    return next((v for v in values if v is not None), None)


def as_dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def as_list(value: Any) -> list[Any]:
    return value if isinstance(value, list) else []


def as_str(value: Any, *, strip: bool = False) -> str:
    if value is None:
        return ""
    text = str(value)
    return text.strip() if strip else text


def as_str_list(value: Any) -> list[str]:
    return [str(item) for item in as_list(value) if item is not None]


def as_int(value: Any, default: int) -> int:
    if isinstance(value, bool) or value is None:
        return default
    if isinstance(value, (int, float)):
        try:
            return int(value)
        except (OverflowError, ValueError):
            return default
    if isinstance(value, str) and (stripped := value.strip()):
        try:
            return int(stripped)
        except ValueError:
            return default
    return default


def as_optional_int(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return int(value) if value.is_integer() else None
    if isinstance(value, str) and (stripped := value.strip()):
        try:
            return int(stripped)
        except ValueError:
            return None
    return None


def as_bool(value: Any, default: bool) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return _BOOL_LITERALS.get(value.strip().lower(), default)
    return default


def dedupe(values: list[str]) -> list[str]:
    return list(dict.fromkeys(v for v in values if v))


def split_items(value: Any, pattern: re.Pattern[str]) -> list[str]:
    if isinstance(value, str):
        items = [part.strip() for part in pattern.split(value)]
    elif isinstance(value, list):
        items = [str(item).strip() for item in value if item is not None]
    else:
        items = []
    return dedupe(items)


def split_lines(value: Any) -> list[str]:
    if isinstance(value, list):
        return [s for item in value if (s := str(item).strip())]
    return [s for line in as_str(value).splitlines() if (s := line.strip())]


def millis_to_iso(ms: Any) -> str | None:
    if isinstance(ms, bool) or not isinstance(ms, (int, float)) or ms <= 0:
        return None
    try:
        moment = dt.datetime.fromtimestamp(ms / 1000.0, dt.timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None
    return moment.strftime(_ISO_FORMAT)


def timestamp_to_iso(value: Any) -> str | None:
    if iso := millis_to_iso(value):
        return iso
    if not isinstance(value, str) or not (stripped := value.strip()):
        return None
    try:
        parsed = dt.datetime.fromisoformat(stripped.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc).strftime(_ISO_FORMAT)


def utf16_length(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


# ── 旧版 v1 信封解包 ────────────────────────────────────────────────────────────


def _is_valid_legacy_format(fmt: str) -> bool:
    if not fmt or any(ch.isspace() for ch in fmt):
        return False
    if fmt == "writing-workspace-backup":
        return True
    return any(
        fmt.endswith(suffix) and len(fmt) > len(suffix)
        for suffix in ("-project-backup", "-full-backup")
    )


def _decompress_gzip_base64(payload: Any) -> dict[str, Any]:
    if not isinstance(payload, str) or not payload.strip():
        raise MigrationError("gzip+base64 载荷必须为非空 Base64 字符串")
    try:
        compressed = base64.b64decode("".join(payload.split()), validate=True)
    except (binascii.Error, ValueError) as exc:
        raise MigrationError("旧版备份的 Base64 载荷无效") from exc

    chunks: list[bytes] = []
    total = 0
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(compressed), mode="rb") as stream:
            while chunk := stream.read(GZIP_CHUNK_BYTES):
                total += len(chunk)
                if total > MAX_DECOMPRESSED_BYTES:
                    raise MigrationError(
                        f"解压后的备份超过安全上限（{MAX_DECOMPRESSED_BYTES} 字节）"
                    )
                chunks.append(chunk)
    except MigrationError:
        raise
    except (OSError, EOFError, zlib.error) as exc:
        raise MigrationError("旧版备份解压失败：gzip 数据已损坏") from exc

    try:
        text = b"".join(chunks).decode("utf-8")
    except UnicodeDecodeError as exc:
        raise MigrationError("旧版备份载荷不是有效的 UTF-8 文本") from exc
    try:
        inner = json.loads(text)
    except json.JSONDecodeError as exc:
        raise MigrationError(
            f"旧版备份载荷不是有效的 JSON（第 {exc.lineno} 行第 {exc.colno} 列）"
        ) from exc
    if not isinstance(inner, dict):
        raise MigrationError("旧版备份载荷必须为 JSON 对象")
    return inner


def decode_legacy_envelope(raw: dict[str, Any]) -> tuple[str, int, dict[str, Any]]:
    if not isinstance(raw, dict):
        raise MigrationError("输入文件顶层必须为 JSON 对象")
    raw_format = raw.get("format")
    fmt = raw_format.strip() if isinstance(raw_format, str) else ""
    if not fmt:
        raise MigrationError("旧版备份缺少有效的 format 字段")
    if not _is_valid_legacy_format(fmt):
        raise MigrationError(f"不支持的旧版备份格式：{fmt}")

    version = raw.get("version")
    if isinstance(version, bool) or not isinstance(version, int) or version != 1:
        raise MigrationError(f"不支持的旧版备份版本：{version!r}（仅支持 version 1）")

    created_at = max(0, as_int(raw.get("createdAt"), 0))
    compression = raw.get("compression")
    if compression == "none":
        payload = raw.get("payload")
        if not isinstance(payload, dict):
            raise MigrationError("未压缩旧版备份的 payload 必须为 JSON 对象")
        return fmt, created_at, payload
    if compression == "gzip+base64":
        return fmt, created_at, _decompress_gzip_base64(raw.get("payload"))
    raise MigrationError(f"不支持的旧版备份压缩格式：{compression!r}")


# ── 对话消息转换（ChatMessage） ────────────────────────────────────────────────


def _variant_reasoning(raw: dict[str, Any]) -> str:
    return as_str(first_present(raw.get("reasoning"), raw.get("reasoningContent")))


def _normalize_chat_role(raw: dict[str, Any]) -> str:
    if isinstance(kind := raw.get("kind"), str) and (normalized := kind.strip().upper()):
        if normalized in ("USER", "ASSISTANT", "SYSTEM"):
            return normalized.lower()
        if normalized == "DRAFT":
            return "user"
    role = as_str(raw.get("role"), strip=True).lower()
    return role if role in CHAT_ROLES else "user"


def _clamped_index(raw: dict[str, Any], count: int) -> int:
    idx = as_int(first_present(raw.get("selectedVariantIndex"), raw.get("selectedVariant")), 0)
    return max(0, min(idx, count - 1))


def _collect_version_records(raw: dict[str, Any]) -> list[_VersionRecord]:
    records: list[_VersionRecord] = []
    for item in as_list(raw.get("versions")):
        if isinstance(item, dict):
            if (content := item.get("content")) is None:
                continue
            records.append(_VersionRecord(
                version_id=as_str(item.get("id"), strip=True),
                content=str(content),
                reasoning=_variant_reasoning(item),
                model=as_str(item.get("model"), strip=True),
                created_at=timestamp_to_iso(item.get("createdAt")),
            ))
        elif item is not None:
            records.append(_VersionRecord("", str(item), "", "", None))
    return records


def _extract_variants(
    raw: dict[str, Any],
) -> tuple[list[str], list[str], int, str | None, str]:
    if records := _collect_version_records(raw):
        variants = [r.content for r in records]
        reasonings = [r.reasoning for r in records]
        active_id = as_str(raw.get("activeVersionId"), strip=True)
        matched = next((i for i, r in enumerate(records) if active_id and r.version_id == active_id), -1)
        if matched >= 0:
            selected = matched
            created_at = records[matched].created_at
            model = records[matched].model
        else:
            selected = _clamped_index(raw, len(variants))
            created_at = None
            model = ""
        if created_at is None:
            times = [r.created_at for r in records if r.created_at]
            created_at = min(times) if times else None
        return variants, reasonings, selected, created_at, model

    variants: list[str] = []
    reasonings: list[str] = []
    for item in as_list(raw.get("variants")):
        if isinstance(item, dict):
            content = item.get("content")
            reasoning = _variant_reasoning(item)
        else:
            content, reasoning = item, ""
        if content is not None:
            variants.append(str(content))
            reasonings.append(reasoning)

    if variants:
        return variants, reasonings, _clamped_index(raw, len(variants)), None, ""
    return [as_str(raw.get("content"))], [_variant_reasoning(raw)], 0, None, ""


def convert_messages(
    raw_messages: Any,
    deleted_ids: set[str],
    project_id: str,
    base_iso: str,
) -> list[dict[str, Any]]:
    messages: list[dict[str, Any]] = []
    for index, raw in enumerate(as_list(raw_messages)):
        if not isinstance(raw, dict):
            continue
        role_hint = raw.get("kind") or raw.get("role") or "user"
        preview = as_str(raw.get("content"))[:48]
        message_id = resolve_id(raw.get("id"), "msg", f"{project_id}:{index}:{role_hint}:{preview}")
        if message_id in deleted_ids:
            continue

        variants, reasonings, selected, version_time, version_model = _extract_variants(raw)
        is_draft = isinstance(raw.get("kind"), str) and raw["kind"].strip().upper() == "DRAFT"
        if is_draft and not any(v.strip() for v in variants):
            continue

        model = version_model or as_str(raw.get("model"), strip=True)
        context_mode = raw.get("contextMode")
        if not isinstance(context_mode, str) or context_mode not in CONTEXT_MODES:
            context_mode = "normal"

        messages.append({
            "id": message_id,
            "role": _normalize_chat_role(raw),
            "variants": variants,
            "selectedVariant": selected,
            "createdAt": version_time or timestamp_to_iso(raw.get("createdAt")) or base_iso,
            "model": model or None,
            "variantReasonings": reasonings if any(reasonings) else None,
            "contextMode": context_mode,
            "prunedSummary": as_str(raw.get("prunedSummary")),
        })
    return messages


# ── 全局设置、宇宙条目与语料库（AppSettings / UniverseEntry / CorpusLibrary） ──


def convert_universe_entry(
    raw: dict[str, Any],
    seed: str,
    base_iso: str,
) -> dict[str, Any]:
    title = as_str(first_present(raw.get("title"), raw.get("name")))
    body = as_str(first_present(raw.get("content"), raw.get("body")))
    return {
        "id": resolve_id(raw.get("id"), "universe", f"{seed}:{title}"),
        "title": title,
        "body": body,
        "kind": "worldbook",
        "enabled": as_bool(raw.get("enabled"), True),
        "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
    }


def _convert_corpus_entries(raw_entries: Any, seed_prefix: str, base_iso: str) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    for index, raw in enumerate(as_list(raw_entries)):
        if not isinstance(raw, dict):
            continue
        title = as_str(raw.get("title"))
        text = as_str(first_present(raw.get("text"), raw.get("content")))
        entries.append({
            "id": resolve_id(raw.get("id"), "corpus_entry", f"{seed_prefix}:{index}:{title}:{text[:32]}"),
            "source": as_str(raw.get("source")) or "legacy",
            "title": title,
            "text": text,
            "category": as_str(raw.get("category")),
            "tags": as_str_list(raw.get("tags")),
            "createdAt": timestamp_to_iso(raw.get("createdAt")) or base_iso,
        })
    return entries


def _build_corpus_library(
    raw: dict[str, Any],
    name: str,
    library_id: str,
    seed_prefix: str,
    base_iso: str,
) -> dict[str, Any]:
    return {
        "id": library_id,
        "name": name,
        "entries": _convert_corpus_entries(raw.get("entries"), seed_prefix, base_iso),
        "enabled": as_bool(raw.get("enabled"), True),
        "createdAt": timestamp_to_iso(raw.get("createdAt")) or base_iso,
        "rules": as_str(raw.get("rules")),
        "deletedTextKeys": as_str_list(raw.get("deletedTextKeys")),
    }


def collect_corpus_libraries(raw_corpus: Any, base_iso: str) -> list[dict[str, Any]]:
    if not isinstance(raw_corpus, dict):
        return []
    libraries: list[dict[str, Any]] = []

    root_entries = as_list(raw_corpus.get("entries"))
    root_rules = as_str(raw_corpus.get("rules"), strip=True)
    if root_entries or root_rules:
        name = as_str(raw_corpus.get("name"), strip=True) or DEFAULT_CORPUS_LIBRARY_NAME
        library_id = resolve_id(raw_corpus.get("id"), "corpus", f"root:{name}")
        libraries.append(_build_corpus_library(raw_corpus, name, library_id, library_id, base_iso))

    def walk(collections: Any, parents: list[str]) -> None:
        for index, raw in enumerate(as_list(collections)):
            if not isinstance(raw, dict):
                continue
            segment = as_str(raw.get("name"), strip=True) or "语料库"
            path = [*parents, segment]
            library_id = resolve_id(raw.get("id"), "corpus", f"{'/'.join(path)}:{index}")
            libraries.append(
                _build_corpus_library(raw, " / ".join(path), library_id, f"{library_id}:{index}", base_iso)
            )
            walk(raw.get("collections"), path)

    walk(raw_corpus.get("collections"), [])
    return libraries


def convert_settings(
    raw_settings: Any,
    raw_corpus: Any,
    base_iso: str,
) -> dict[str, Any]:
    settings = as_dict(raw_settings)
    universe_entries = [
        convert_universe_entry(raw, f"settings:{index}", base_iso)
        for index, raw in enumerate(as_list(settings.get("worldbooks")))
        if isinstance(raw, dict)
    ]
    libraries = collect_corpus_libraries(raw_corpus, base_iso)
    corpus_enabled = (
        as_bool(raw_corpus.get("enabled"), False)
        if isinstance(raw_corpus, dict) and "enabled" in raw_corpus
        else bool(libraries)
    )
    output_budget = first_present(
        settings.get("outputBudgetTokens"),
        settings.get("reservedOutputTokens"),
    )

    result: dict[str, Any] = {
        "globalPreset": as_str(settings.get("globalPreset")),
        "universeEntries": universe_entries,
        "corpusLibraries": libraries,
        "corpusEnabled": corpus_enabled,
        "inputBudgetTokens": as_int(settings.get("inputBudgetTokens"), DEFAULT_INPUT_BUDGET_TOKENS),
        "reservedOutputTokens": as_int(output_budget, DEFAULT_OUTPUT_BUDGET_TOKENS),
    }

    # 旧备份显式带有这些字段时才写出，缺失时留给 Trama 的 @Default 回填出厂默认值
    if "aiFlavorRules" in settings and settings["aiFlavorRules"] is not None:
        result["aiFlavorRules"] = as_str(settings["aiFlavorRules"])
    if isinstance(raw_skills := settings.get("skills"), list):
        result["skills"] = [
            {
                "id": resolve_id(raw.get("id"), "skill", f"settings:{index}:{as_str(raw.get('name'))}"),
                "name": as_str(raw.get("name")),
                "content": as_str(first_present(raw.get("prompt"), raw.get("content"))),
                "enabled": as_bool(raw.get("enabled"), True),
            }
            for index, raw in enumerate(raw_skills)
            if isinstance(raw, dict)
        ]

    stream_value = first_present(settings.get("streamByDefault"), settings.get("streamingResponses"))
    if stream_value is not None:
        result["streamByDefault"] = as_bool(stream_value, True)

    raw_enabled = first_present(
        settings.get("enabledUniverseEntryIDs"),
        settings.get("enabledUniverseEntryIds"),
    )
    if raw_enabled is not None:
        result["enabledUniverseEntryIDs"] = as_str_list(raw_enabled)

    return result


# ── 叙事状态转换（NarrativeState / NarrativeLedger / StoryGraph） ───────────────


def _format_extension_value(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value.strip()
    if isinstance(value, list):
        return "\n".join(part for item in value if (part := _format_extension_value(item)))
    if isinstance(value, dict):
        if any(key in value for key in ("name", "title", "content", "text", "summary", "evidence")):
            name = as_str(first_present(value.get("name"), value.get("title")), strip=True)
            content = first_present(value.get("content"), value.get("text"), value.get("summary"))
            detail = _format_extension_value(content)
            body = f"{name}：{detail}" if name and detail else detail or name
            evidence = as_str(value.get("evidence"), strip=True)
            if not evidence:
                return body
            return f"{body}（依据：{evidence}）" if body else f"依据：{evidence}"
        return json.dumps(value, ensure_ascii=False, sort_keys=True)
    return str(value).strip()


def _format_custom_entries(value: Any) -> list[str]:
    if not isinstance(value, list):
        formatted = _format_extension_value(value)
        return [formatted] if formatted else []
    lines: list[str] = []
    for item in value:
        if not isinstance(item, dict):
            if text := _format_extension_value(item):
                lines.append(text)
            continue
        name = as_str(first_present(item.get("name"), item.get("title")), strip=True)
        detail = _format_extension_value(first_present(item.get("content"), item.get("text")))
        if name and detail:
            lines.append(f"【{name}】{detail}")
        elif detail:
            lines.append(detail)
        elif name:
            lines.append(f"【{name}】")
    return lines


def _build_character_summary(card: dict[str, Any]) -> str:
    base = "；".join(
        part
        for key in ("personality", "goals", "background", "notes", "summary")
        if (part := as_str(card.get(key), strip=True))
    )
    lines = _format_custom_entries(card.get("customEntries"))
    for key, label in (("personalMemory", "个人记忆"), ("relationshipAttitudes", "关系态度")):
        if value := _format_extension_value(card.get(key)):
            lines.append(f"【{label}】{value}")
    memories = card.get("memories")
    memory_items = memories if isinstance(memories, list) else ([memories] if memories else [])
    for memory in memory_items:
        if value := _format_extension_value(memory):
            lines.append(f"【记忆】{value}")
    extended = "\n".join(lines)
    return f"{base}\n{extended}" if base and extended else extended or base


def _parse_character_cards(snapshot: dict[str, Any], world: dict[str, Any]) -> list[dict[str, Any]]:
    raw_cards = snapshot.get("characterCards")
    if isinstance(raw_cards, list) and raw_cards:
        return [card for card in raw_cards if isinstance(card, dict)]
    cards: list[dict[str, Any]] = []
    for raw in as_list(world.get("characters")):
        if isinstance(raw, dict):
            cards.append(raw)
        elif isinstance(raw, str) and (text := raw.strip()):
            name, sep, identity = text.partition("·")
            cards.append({"name": name.strip(), "identity": identity.strip()} if sep else {"name": text})
    return cards


def _build_character_pages(
    project_id: str,
    snapshot: dict[str, Any],
    world: dict[str, Any],
    base_iso: str,
) -> tuple[dict[str, dict[str, Any]], dict[str, str]]:
    pages: dict[str, dict[str, Any]] = {}
    name_to_id: dict[str, str] = {}
    for index, card in enumerate(_parse_character_cards(snapshot, world)):
        name = as_str(card.get("name"), strip=True)
        if not name:
            continue
        entity_id = resolve_id(card.get("id"), "char", f"{project_id}:{index}:{name}")
        aliases = [a for a in split_items(card.get("aliases"), _COMMA_SEP_RE) if a != name]
        name_to_id.setdefault(name, entity_id)
        for alias in aliases:
            name_to_id.setdefault(alias, entity_id)
        pages[entity_id] = {
            "id": entity_id,
            "kind": "character",
            "name": name,
            "aliases": aliases,
            "triggerKeywords": [],
            "activationMode": "mentioned",
            "summary": _build_character_summary(card),
            "identity": as_str(card.get("identity"), strip=True),
            "voiceProfile": as_str(card.get("voice"), strip=True),
            "hardBoundaries": split_lines(card.get("boundaries")),
            "currentFactIDs": [],
            "conflictWarnings": [],
            "enabled": as_bool(card.get("enabled"), True),
            "isLocked": False,
            "updatedAt": timestamp_to_iso(card.get("updatedAt")) or base_iso,
        }
    return pages, name_to_id


def _build_lore_pages(
    project_id: str,
    snapshot: dict[str, Any],
    base_iso: str,
) -> dict[str, dict[str, Any]]:
    pages: dict[str, dict[str, Any]] = {}
    for index, raw in enumerate(as_list(snapshot.get("worldbooks"))):
        if not isinstance(raw, dict):
            continue
        title = as_str(first_present(raw.get("title"), raw.get("name")), strip=True)
        body = as_str(first_present(raw.get("content"), raw.get("body")))
        if not title and not body.strip():
            continue
        entity_id = resolve_id(raw.get("id"), "lore", f"{project_id}:{index}:{title or body.strip()[:24]}")
        always_active = (
            raw.get("dynamic") is False
            or as_bool(raw.get("alwaysActive"), False)
            or as_bool(raw.get("isAlwaysOn"), False)
        )
        pages[entity_id] = {
            "id": entity_id,
            "kind": "lore",
            "name": title or "世界观词条",
            "aliases": [],
            "triggerKeywords": split_items(raw.get("keywords"), _KEYWORD_SEP_RE),
            "activationMode": "always" if always_active else "mentioned",
            "summary": body if body.strip() else as_str(raw.get("summary"), strip=True),
            "identity": as_str(raw.get("category"), strip=True),
            "voiceProfile": "",
            "hardBoundaries": [],
            "currentFactIDs": [],
            "conflictWarnings": [],
            "enabled": as_bool(raw.get("enabled"), True),
            "isLocked": False,
            "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
        }
    return pages


def _build_episodic_events(
    project_id: str,
    world: dict[str, Any],
    name_to_id: dict[str, str],
    base_iso: str,
) -> dict[str, dict[str, Any]]:
    raw_events = world.get("plotEvents")
    if not isinstance(raw_events, list) or not raw_events:
        raw_events = world.get("events")

    events: dict[str, dict[str, Any]] = {}
    for index, raw in enumerate(as_list(raw_events)):
        if isinstance(raw, str):
            title = raw.strip()
            if not title:
                continue
            event_id = stable_id("evt", f"{project_id}:{index}:{title}")
            events[event_id] = {
                "id": event_id,
                "title": title,
                "arcTitle": "",
                "scene": "",
                "participantEntityIDs": [],
                "cause": "",
                "development": "",
                "outcome": "",
                "status": "resolved",
                "authority": AUTHOR_DIRECTIVE_RANK,
                "quoteAnchor": None,
                "firstSeenUTF16Offset": index,
                "nodeID": "root",
                "updatedAt": base_iso,
            }
            continue

        if not isinstance(raw, dict):
            continue
        title = as_str(first_present(raw.get("title"), raw.get("name")), strip=True)
        if not title:
            continue
        event_id = resolve_id(raw.get("id"), "evt", f"{project_id}:{index}:{title}")
        outcome = as_str(first_present(raw.get("consequence"), raw.get("outcome")), strip=True)
        participants = dedupe(
            [name_to_id.get(name, "") for name in split_items(raw.get("characters"), _COMMA_SEP_RE)]
        )
        events[event_id] = {
            "id": event_id,
            "title": title,
            "arcTitle": as_str(raw.get("arcTitle"), strip=True),
            "scene": as_str(raw.get("scene"), strip=True),
            "participantEntityIDs": participants,
            "cause": as_str(raw.get("cause"), strip=True),
            "development": as_str(first_present(raw.get("development"), raw.get("summary")), strip=True),
            "outcome": outcome,
            "status": "resolved" if outcome else "ongoing",
            "authority": AUTHOR_DIRECTIVE_RANK,
            "quoteAnchor": None,
            "firstSeenUTF16Offset": index,
            "nodeID": "root",
            "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
        }
    return events


def build_narrative_state(
    project_id: str,
    snapshot: dict[str, Any],
    world: dict[str, Any],
    base_iso: str,
) -> dict[str, Any]:
    pages, name_to_id = _build_character_pages(project_id, snapshot, world, base_iso)
    pages.update(_build_lore_pages(project_id, snapshot, base_iso))
    events = _build_episodic_events(project_id, world, name_to_id, base_iso)

    raw_outline = world.get("plotOutline")
    outline = dedupe(split_lines(raw_outline)) if isinstance(raw_outline, str) else []
    pyramid = {
        "volumeOneLiners": outline,
        "closedPlotlines": [],
        "recentSceneCards": [],
        "anchorIndexVersion": 0,
    }
    pyramid_patch = {
        "addedVolumeOneLiners": outline,
        "addedClosedPlotlines": [],
        "addedRecentSceneCards": [],
        "consumedRecentSceneCardsCount": 0,
        "consumedClosedPlotlinesCount": 0,
        "anchorIndexVersion": None,
    }
    root_delta = {
        "entityPageUpserts": [pages[key] for key in sorted(pages)],
        "entityPageReplacements": [],
        "deletedEntityIDs": [],
        "allowLockedEntityOverwrite": False,
        "entityMerges": [],
        "factEvents": [],
        "epistemicBeliefs": [],
        "threadEvents": [],
        "episodicEvents": [events[key] for key in sorted(events)],
        "removedEpisodicEventIDs": [],
        "pyramidPatch": pyramid_patch,
    }
    return {
        "schemaVersion": NARRATIVE_SCHEMA_VERSION,
        "storyGraph": {
            "rootNodeID": "root",
            "headNodeID": "root",
            "nodes": {
                "root": {
                    "id": "root",
                    "parentID": None,
                    "origin": "root",
                    "summary": "开篇",
                    "manuscriptAnchor": None,
                    "sourceMessageID": None,
                    "delta": root_delta,
                    "amendments": [],
                    "createdAt": base_iso,
                }
            },
        },
        "entityPages": pages,
        "ledger": {
            "headNodeID": "root",
            "activeFacts": {},
            "epistemicBeliefs": {},
            "threads": {},
            "episodicEvents": events,
            "conflictWarnings": [],
        },
        "pyramid": pyramid,
        "anchorIndex": {
            "version": 0,
            "anchors": [],
            "indexedUTF16Length": 0,
        },
        "reFoldBoundary": {
            "boundaryTurnIndex": 0,
            "stride": DEFAULT_REFOLD_STRIDE,
            "foldedStepNotes": {},
            "deduplicatedStubs": {},
        },
        "preservedStyle": {
            "styleTemplate": as_str(world.get("imitationTemplate"), strip=True),
            "styleNotes": "",
            "centroidExemplar": None,
            "exemplars": [],
            "baselineDialogueRatio": None,
        },
        "hasLiveLedgers": True,
        "pendingSyncNodeIDs": [],
        "syncedManuscriptUTF16Offset": 0,
        "activePOVCharacterID": None,
        "revision": 0,
    }


# ── 单书与整包转换（ProjectBackup / Archive） ──────────────────────────────────


def convert_project(
    raw_project: dict[str, Any],
    project_index: int,
    base_iso: str,
) -> dict[str, Any]:
    if not isinstance(raw_project, dict):
        raise MigrationError("项目条目必须为 JSON 对象")

    project_id = resolve_id(
        raw_project.get("projectId"),
        "project",
        f"{project_index}:{as_str(raw_project.get('title'))}:{raw_project.get('createdAt') or 0}",
    )
    snapshot = as_dict(raw_project.get("snapshot"))
    world = as_dict(snapshot.get("world"))
    manuscript = as_str(snapshot.get("authoritativeBody"))
    created_iso = timestamp_to_iso(raw_project.get("createdAt")) or base_iso

    universe_entries = [
        convert_universe_entry(raw, f"{project_id}:{index}", base_iso)
        for index, raw in enumerate(as_list(raw_project.get("universeEntries")))
        if isinstance(raw, dict)
    ]
    deleted_ids = set(as_str_list(snapshot.get("deletedChatMessageIds")))
    messages = convert_messages(snapshot.get("messages"), deleted_ids, project_id, base_iso)

    project = {
        "id": project_id,
        "title": as_str(raw_project.get("title")) or DEFAULT_UNTITLED_TITLE,
        "synopsis": as_str(raw_project.get("synopsis")),
        "updatedAt": timestamp_to_iso(raw_project.get("updatedAt")) or created_iso,
        "revision": as_int(snapshot.get("projectRevision"), 0),
        "coverImagePayload": as_str(raw_project.get("coverImageBase64")) or None,
        "branchRootId": as_str(raw_project.get("branchRootId")) or project_id,
        "branchOrder": as_int(raw_project.get("branchOrder"), 0),
        "trashedAt": timestamp_to_iso(raw_project.get("trashedAt")),
        "bodyCharacterCount": len(manuscript),
        "bodyUTF16Length": utf16_length(manuscript),
    }

    enabled_ids = first_present(
        snapshot.get("enabledUniverseEntryIds"),
        snapshot.get("enabledUniverseEntryIDs"),
    )
    payload = {
        "manuscript": manuscript,
        "chapters": [],
        "messages": messages,
        "continuationAnchor": as_optional_int(snapshot.get("continuationAnchorOffset")),
        "sceneBoundaryOffset": as_optional_int(snapshot.get("sceneBoundaryOffset")),
        "bodyPromptSendWhole": as_bool(snapshot.get("bodyPromptSendWhole"), False),
        "bodyPromptTailCodePoints": as_int(
            snapshot.get("bodyPromptTailCodePoints"),
            DEFAULT_BODY_PROMPT_TAIL_CODE_POINTS,
        ),
        "enabledUniverseEntryIDs": as_str_list(enabled_ids),
        "composerDraft": as_str(snapshot.get("composerDraft")),
        "bodyAppendReceipts": [],
        "generatingMessageID": None,
        "interruptedMessageIDs": None,
    }

    return {
        "project": project,
        "payload": payload,
        "universeEntries": universe_entries,
        "narrative": build_narrative_state(project_id, snapshot, world, base_iso),
    }


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise MigrationError(message)


def _require_dict(value: Any, path: str) -> dict[str, Any]:
    _require(isinstance(value, dict), f"{path} 必须为对象")
    return value


def _validate_messages(messages: Any, base_path: str) -> None:
    _require(isinstance(messages, list), f"{base_path} 必须为数组")
    for idx, raw in enumerate(messages):
        path = f"{base_path}[{idx}]"
        msg = _require_dict(raw, path)
        _require("content" not in msg, f"{path} 不得存储 content")
        _require(msg.get("role") in CHAT_ROLES, f"{path}.role 不合法")
        variants = msg.get("variants")
        selected = msg.get("selectedVariant")
        _require(isinstance(variants, list) and bool(variants), f"{path}.variants 必须为非空数组")
        _require(
            not isinstance(selected, bool) and isinstance(selected, int) and 0 <= selected < len(variants),
            f"{path}.selectedVariant 超出范围",
        )


def _validate_narrative(narrative: Any, path: str) -> None:
    state = _require_dict(narrative, path)
    missing_state = NARRATIVE_REQUIRED_KEYS.difference(state)
    _require(not missing_state, f"{path} 缺少必填字段：{', '.join(sorted(missing_state))}")

    ledger = _require_dict(state.get("ledger"), f"{path}.ledger")
    missing_ledger = LEDGER_REQUIRED_KEYS.difference(ledger)
    _require(not missing_ledger, f"{path}.ledger 缺少必填字段：{', '.join(sorted(missing_ledger))}")

    revision = state.get("revision")
    _require(
        not isinstance(revision, bool) and isinstance(revision, int) and revision >= 0,
        f"{path}.revision 必须为非负整数",
    )

    graph = _require_dict(state.get("storyGraph"), f"{path}.storyGraph")
    root_id, nodes = graph.get("rootNodeID"), graph.get("nodes")
    _require(isinstance(root_id, str) and isinstance(nodes, dict), f"{path}.storyGraph 缺少节点映射")
    root_path = f"{path}.storyGraph.nodes[{root_id}]"
    root = _require_dict(nodes.get(root_id), root_path)
    _require(isinstance(root.get("origin"), str), f"{root_path} 缺少 origin")
    _require(isinstance(root.get("amendments"), list), f"{root_path} 缺少 amendments 数组")

    delta = _require_dict(root.get("delta"), f"{root_path}.delta")
    missing_delta = PLOT_NODE_DELTA_KEYS.difference(delta)
    _require(not missing_delta, f"{root_path}.delta 缺少字段：{', '.join(sorted(missing_delta))}")

    re_fold = _require_dict(state.get("reFoldBoundary"), f"{path}.reFoldBoundary")
    stride = re_fold.get("stride")
    _require(
        not isinstance(stride, bool) and isinstance(stride, int) and stride >= 1,
        f"{path}.reFoldBoundary.stride 必须大于 0",
    )


def validate_archive(doc: dict[str, Any]) -> None:
    """校验输出文档满足 Trama v2 存档编解码与语义边界约束。"""
    archive = _require_dict(doc, "存档")
    fmt = archive.get("format")
    _require(fmt in ARCHIVE_FORMATS, f"不支持的存档格式：{fmt!r}")
    version = archive.get("version")
    _require(
        not isinstance(version, bool) and version == ARCHIVE_ENVELOPE_VERSION,
        "存档 version 不合法",
    )
    _require(archive.get("compression") == "none", "存档 compression 必须为 none")

    payload = _require_dict(archive.get("payload"), "存档.payload")
    format_version = payload.get("formatVersion")
    _require(
        not isinstance(format_version, bool) and format_version == ARCHIVE_PAYLOAD_VERSION,
        "存档 formatVersion 不合法",
    )
    projects = payload.get("projects")
    _require(isinstance(projects, list), "存档 projects 必须为数组")
    if fmt == "trama-project-backup":
        _require(bool(projects), "书项目存档为空")
    else:
        _require(isinstance(payload.get("settings"), dict), "全量备份缺少 settings 字典")
        _require(isinstance(payload.get("activeProjectId"), str), "全量备份缺少 activeProjectId")

    seen_ids: set[str] = set()
    for idx, raw_backup in enumerate(projects):
        path = f"存档.payload.projects[{idx}]"
        backup = _require_dict(raw_backup, path)
        project = _require_dict(backup.get("project"), f"{path}.project")
        project_id = project.get("id")
        _require(is_safe_project_id(project_id), f"非法项目 ID：{project_id!r}")
        _require(project_id not in seen_ids, f"存档包含重复项目 ID：{project_id}")
        seen_ids.add(project_id)

        proj_payload = _require_dict(backup.get("payload"), f"{path}.payload")
        _validate_messages(proj_payload.get("messages"), f"{path}.payload.messages")
        if (narrative := backup.get("narrative")) is not None:
            _validate_narrative(narrative, f"{path}.narrative")


def convert_archive(raw: dict[str, Any]) -> dict[str, Any]:
    fmt, created_at, inner = decode_legacy_envelope(raw)
    base_iso = millis_to_iso(created_at) or EPOCH_ISO

    raw_projects = inner.get("projects")
    if raw_projects is None:
        raw_projects = []
    if not isinstance(raw_projects, list):
        raise MigrationError("旧版备份的 projects 字段必须为数组")
    projects = [convert_project(item, index, base_iso) for index, item in enumerate(raw_projects)]

    if inner.get("settings") is not None or fmt.endswith("-full-backup"):
        out_format = "trama-full-backup"
        out_payload: dict[str, Any] = {
            "formatVersion": ARCHIVE_PAYLOAD_VERSION,
            "createdAt": created_at,
            "settings": convert_settings(inner.get("settings"), inner.get("corpusLibrary"), base_iso),
            "projects": projects,
            "activeProjectId": as_str(inner.get("activeProjectId")),
        }
    else:
        out_format = "trama-project-backup"
        out_payload = {
            "formatVersion": ARCHIVE_PAYLOAD_VERSION,
            "createdAt": created_at,
            "projects": projects,
        }

    doc = {
        "format": out_format,
        "version": ARCHIVE_ENVELOPE_VERSION,
        "compression": "none",
        "createdAt": created_at,
        "payload": out_payload,
    }
    validate_archive(doc)
    return doc


# ── CLI ────────────────────────────────────────────────────────────────────────


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="将早期 Android 备份（v1）离线转换为 Trama JSON 存档（v2）。",
    )
    parser.add_argument("input", type=Path, help="旧版备份 JSON 文件路径")
    parser.add_argument(
        "output",
        nargs="?",
        type=Path,
        default=None,
        help="输出路径（默认同目录生成 <原文件名>.trama.json）",
    )
    parser.add_argument(
        "--compact",
        action="store_true",
        help="输出紧凑 JSON（默认缩进 2 空格）",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    src: Path = args.input
    dst: Path = args.output or src.with_name(f"{src.stem}.trama.json")
    try:
        raw = json.loads(src.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            raise MigrationError("输入文件顶层必须为 JSON 对象")
        converted = convert_archive(raw)
        serialized = (
            json.dumps(converted, ensure_ascii=False, separators=(",", ":"))
            if args.compact
            else json.dumps(converted, ensure_ascii=False, indent=2)
        )
        dst.write_bytes(serialized.encode("utf-8"))
    except MigrationError as exc:
        print(f"转换失败：{exc}", file=sys.stderr)
        return 1
    except json.JSONDecodeError as exc:
        print(f"转换失败：输入文件不是有效的 JSON（第 {exc.lineno} 行第 {exc.colno} 列）", file=sys.stderr)
        return 1
    except UnicodeDecodeError:
        print("转换失败：输入文件不是有效的 UTF-8 文本", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"转换失败：无法读写文件（{exc.strerror or exc}）", file=sys.stderr)
        return 1

    count = len(converted["payload"]["projects"])
    print(f"Converted & validated {src.name} -> {dst} ({converted['format']}, {count} project(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
