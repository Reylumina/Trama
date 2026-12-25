#!/usr/bin/env python3
"""Convert Android Frthink / Chapleap backups to Trama JSON archives."""

from __future__ import annotations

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
from pathlib import Path
from typing import Any, NamedTuple

ARCHIVE_ENVELOPE_VERSION = 2
ARCHIVE_PAYLOAD_VERSION = 2
NARRATIVE_SCHEMA_VERSION = 1
MAX_DECOMPRESSED_BYTES = 314_572_800
DEFAULT_REFOLD_STRIDE = 4
EPOCH_ISO = "1970-01-01T00:00:00Z"
DEFAULT_BODY_PROMPT_TAIL_CODE_POINTS = 5_000
DEFAULT_INPUT_BUDGET_TOKENS = 24_000
DEFAULT_OUTPUT_BUDGET_TOKENS = 4_096
DEFAULT_CORPUS_LIBRARY_NAME = "默认语料库"
CHAT_ROLES = ("user", "assistant", "system")
CONTEXT_MODES = ("normal", "summaryOnly", "excluded")
GZIP_CHUNK_BYTES = 1024 * 1024
PLOT_NODE_DELTA_KEYS = (
    "entityPageUpserts",
    "entityPageReplacements", "allowLockedEntityOverwrite", "entityMerges",
    "factEvents", "epistemicBeliefs", "threadEvents", "episodicEvents",
    "removedEpisodicEventIDs", "pyramidPatch",
)
_BOOL_VALUES = {
    "true": True, "1": True, "yes": True,
    "false": False, "0": False, "no": False,
}
_ISO_FORMAT = "%Y-%m-%dT%H:%M:%SZ"


class ConversionError(ValueError):
    pass


class _VersionRecord(NamedTuple):
    version_id: str
    content: str
    reasoning: str
    model: str
    created_at: str | None


def stable_id(prefix: str, seed: str) -> str:
    digest = hashlib.sha256(seed.encode("utf-8")).hexdigest()[:12]
    return f"{prefix}_{digest}"


def resolve_id(raw_id: Any, prefix: str, seed: str) -> str:
    return ("" if raw_id is None else str(raw_id).strip()) or stable_id(prefix, seed)


def int_or_default(value: Any, default: int) -> int:
    if isinstance(value, bool) or value is None:
        return default
    if isinstance(value, (int, float)):
        try:
            return int(value)
        except (OverflowError, ValueError):
            return default
    if isinstance(value, str) and value.strip():
        try:
            return int(value.strip())
        except ValueError:
            return default
    return default


def optional_int(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return int(value) if value.is_integer() else None
    if isinstance(value, str) and value.strip():
        try:
            return int(value.strip())
        except ValueError:
            return None
    return None


def bool_or_default(value: Any, default: bool) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return _BOOL_VALUES.get(value.strip().lower(), default)
    return default


def _first(*values: Any) -> Any:
    return next((value for value in values if value is not None), None)


def _as_list(value: Any) -> list[Any]:
    return value if isinstance(value, list) else []


def millis_to_iso(ms: Any) -> str | None:
    if isinstance(ms, bool) or not isinstance(ms, (int, float)) or ms <= 0:
        return None
    try:
        moment = dt.datetime.fromtimestamp(ms / 1000.0, dt.timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None
    return moment.strftime(_ISO_FORMAT)


def timestamp_to_iso(value: Any) -> str | None:
    iso = millis_to_iso(value)
    if iso or not isinstance(value, str) or not value.strip():
        return iso
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc).strftime(_ISO_FORMAT)


def _string_list(value: Any) -> list[str]:
    if not isinstance(value, list):
        return []
    return [str(item) for item in value if item is not None]


def _dedupe_strings(values: list[str]) -> list[str]:
    return list(dict.fromkeys(value for value in values if value))


def _valid_legacy_format(fmt: str) -> bool:
    if not fmt or any(char.isspace() for char in fmt):
        return False
    if fmt == "writing-workspace-backup":
        return True
    return any(
        fmt.endswith(suffix) and len(fmt) > len(suffix)
        for suffix in ("-project-backup", "-full-backup")
    )


def decode_legacy_envelope(raw: dict[str, Any]) -> tuple[str, int, dict[str, Any]]:
    if not isinstance(raw, dict):
        raise ConversionError("输入文件顶层必须为 JSON 对象")
    raw_format = raw.get("format")
    fmt = raw_format.strip() if isinstance(raw_format, str) else ""
    if not fmt:
        raise ConversionError("旧版备份缺少有效的 format 字段")
    if not _valid_legacy_format(fmt):
        raise ConversionError(f"不支持的旧版备份格式：{fmt}")
    version = raw.get("version")
    if isinstance(version, bool) or not isinstance(version, int) or version != 1:
        raise ConversionError(f"不支持的旧版备份版本：{version!r}（仅支持 version 1）")
    created_at = max(0, int_or_default(raw.get("createdAt"), 0))
    compression = raw.get("compression")
    if compression not in ("gzip+base64", "none"):
        raise ConversionError(f"不支持的旧版备份压缩格式：{compression!r}")
    payload = raw.get("payload")
    if compression == "none":
        if not isinstance(payload, dict):
            raise ConversionError("未压缩旧版备份的 payload 必须为 JSON 对象")
        return fmt, created_at, payload
    if not isinstance(payload, str) or not payload.strip():
        raise ConversionError("gzip+base64 载荷必须为非空 Base64 字符串")
    try:
        compressed = base64.b64decode("".join(payload.split()), validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ConversionError("旧版备份的 Base64 载荷无效") from exc
    chunks: list[bytes] = []
    total, limit = 0, MAX_DECOMPRESSED_BYTES
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(compressed), mode="rb") as archive:
            while chunk := archive.read(GZIP_CHUNK_BYTES):
                total += len(chunk)
                if total > limit:
                    raise ConversionError(f"解压后的备份超过安全上限（{limit} 字节）")
                chunks.append(chunk)
    except ConversionError:
        raise
    except (OSError, EOFError, zlib.error) as exc:
        raise ConversionError("旧版备份解压失败：gzip 数据已损坏") from exc
    try:
        text = b"".join(chunks).decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ConversionError("旧版备份载荷不是有效的 UTF-8 文本") from exc
    try:
        inner = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ConversionError(
            f"旧版备份载荷不是有效的 JSON（第 {exc.lineno} 行第 {exc.colno} 列）"
        ) from exc
    if not isinstance(inner, dict):
        raise ConversionError("旧版备份载荷必须为 JSON 对象")
    return fmt, created_at, inner


def _variant_reasoning(raw: dict[str, Any]) -> str:
    value = _first(raw.get("reasoning"), raw.get("reasoningContent"))
    return "" if value is None else str(value)


def _normalize_chat_role(raw: dict[str, Any]) -> str:
    kind = raw.get("kind")
    if isinstance(kind, str) and kind.strip():
        normalized = kind.strip().upper()
        if normalized in ("USER", "ASSISTANT", "SYSTEM"):
            return normalized.lower()
        if normalized == "DRAFT":
            return "user"
    role = raw.get("role")
    normalized_role = role.strip().lower() if isinstance(role, str) else ""
    return normalized_role if normalized_role in CHAT_ROLES else "user"


def _selected_index(raw: dict[str, Any], count: int) -> int:
    value = _first(raw.get("selectedVariantIndex"), raw.get("selectedVariant"))
    return max(0, min(int_or_default(value, 0), count - 1))


def _collect_version_records(raw: dict[str, Any]) -> list[_VersionRecord]:
    records: list[_VersionRecord] = []
    for version in _as_list(raw.get("versions")):
        if isinstance(version, dict):
            content = version.get("content")
            if content is not None:
                records.append(_VersionRecord(
                    version_id=str(version.get("id") or "").strip(),
                    content=str(content), reasoning=_variant_reasoning(version),
                    model=str(version.get("model") or "").strip(),
                    created_at=timestamp_to_iso(version.get("createdAt")),
                ))
        elif version is not None:
            records.append(_VersionRecord("", str(version), "", "", None))
    return records


def convert_messages(
    raw_messages: list[dict[str, Any]],
    deleted_ids: set[str],
    project_id: str = "",
    base_iso: str = EPOCH_ISO,
) -> list[dict[str, Any]]:
    """Convert legacy messages to the Swift `ChatMessage` Codable shape."""
    out: list[dict[str, Any]] = []
    for index, raw in enumerate(_as_list(raw_messages)):
        if not isinstance(raw, dict):
            continue
        role_hint = raw.get("kind") or raw.get("role") or "user"
        preview = str(raw.get("content") or "")[:48]
        message_id = resolve_id(
            raw.get("id"), "msg", f"{project_id}:{index}:{role_hint}:{preview}"
        )
        if message_id in deleted_ids:
            continue
        kind = raw.get("kind")
        is_draft = isinstance(kind, str) and kind.strip().upper() == "DRAFT"
        records = _collect_version_records(raw)
        variants: list[str] = []
        reasonings: list[str] = []
        selected = 0
        active_created: str | None = None
        earliest_created: str | None = None
        resolved_model = ""
        if records:
            variants = [record.content for record in records]
            reasonings = [record.reasoning for record in records]
            active_id = str(raw.get("activeVersionId") or "").strip()
            selected = next(
                (
                    version_index
                    for version_index, record in enumerate(records)
                    if active_id and record.version_id == active_id
                ),
                -1,
            )
            if selected < 0:
                selected = _selected_index(raw, len(variants))
            else:
                active_record = records[selected]
                active_created = active_record.created_at
                resolved_model = active_record.model
            times = [record.created_at for record in records if record.created_at]
            earliest_created = min(times) if times else None
        else:
            for variant in _as_list(raw.get("variants")):
                if isinstance(variant, dict):
                    content = variant.get("content")
                    reasoning = _variant_reasoning(variant)
                else:
                    content, reasoning = variant, ""
                if content is None:
                    continue
                variants.append(str(content))
                reasonings.append(reasoning)
            if variants:
                selected = _selected_index(raw, len(variants))
        if not variants:
            variants = [str(raw.get("content") or "")]
            reasonings = [_variant_reasoning(raw)]
        if is_draft and not any(content.strip() for content in variants):
            continue
        resolved_model = resolved_model or str(raw.get("model") or "").strip()
        context_mode = raw.get("contextMode")
        if not isinstance(context_mode, str) or context_mode not in CONTEXT_MODES:
            context_mode = "normal"
        created_at = (
            active_created or earliest_created
            or timestamp_to_iso(raw.get("createdAt")) or base_iso
        )
        out.append({
            "id": message_id, "role": _normalize_chat_role(raw),
            "variants": variants, "selectedVariant": selected,
            "model": resolved_model or None, "createdAt": created_at,
            "variantReasonings": reasonings if any(reasonings) else None,
            "contextMode": context_mode,
            "prunedSummary": str(raw.get("prunedSummary") or ""),
        })
    return out


def _convert_llm_message(raw: dict[str, Any], seed: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "role": str(raw.get("role") or "user"),
        "content": str(raw.get("content") or ""),
    }
    reasoning = _first(raw.get("reasoningContent"), raw.get("reasoning"))
    if isinstance(reasoning, str) and reasoning:
        out["reasoningContent"] = reasoning
    raw_calls = _first(raw.get("toolCalls"), raw.get("tool_calls"))
    calls: list[dict[str, Any]] = []
    for index, raw_call in enumerate(_as_list(raw_calls)):
        if not isinstance(raw_call, dict):
            continue
        function = raw_call.get("function")
        if not isinstance(function, dict):
            function = {}
        arguments = _first(raw_call.get("arguments"), function.get("arguments", ""))
        if not isinstance(arguments, str):
            arguments = json.dumps(arguments, ensure_ascii=False, sort_keys=True)
        calls.append({
            "id": resolve_id(raw_call.get("id"), "toolcall", f"{seed}:{index}"),
            "functionName": str(
                raw_call.get("functionName") or function.get("name") or ""
            ),
            "arguments": arguments,
        })
    if calls:
        out["toolCalls"] = calls
    call_id = _first(raw.get("toolCallID"), raw.get("tool_call_id"))
    if isinstance(call_id, str) and call_id:
        out["toolCallID"] = call_id
    return out


def convert_request_snapshots(
    raw_snapshots: Any, project_id: str, base_iso: str
) -> list[dict[str, Any]]:
    if not isinstance(raw_snapshots, list):
        return []
    out: list[dict[str, Any]] = []
    for index, raw in enumerate(raw_snapshots):
        if not isinstance(raw, dict):
            continue
        snapshot_id = resolve_id(
            raw.get("id"),
            "request",
            f"{project_id}:{index}:{raw.get('createdAt')}:{raw.get('modelId') or ''}",
        )
        messages: list[dict[str, Any]] = []
        for message_index, message in enumerate(_as_list(raw.get("messages"))):
            if isinstance(message, dict):
                messages.append(_convert_llm_message(
                    message, f"{snapshot_id}:{message_index}"
                ))
        source_ids = raw.get("sourceIds")
        out.append({
            "id": snapshot_id,
            "createdAt": timestamp_to_iso(raw.get("createdAt")) or base_iso,
            "modelId": str(raw.get("modelId") or ""), "messages": messages,
            "sourceIds": _string_list(source_ids),
            "estimatedInputTokens": int_or_default(raw.get("estimatedInputTokens"), 0),
            "inputBudgetTokens": int_or_default(raw.get("inputBudgetTokens"), 0),
            "modelContextWindowTokens": int_or_default(
                raw.get("modelContextWindowTokens"), 0
            ),
            "outputReserveTokens": int_or_default(raw.get("outputReserveTokens"), 0),
            "omittedHistoryMessages": int_or_default(
                raw.get("omittedHistoryMessages"), 0
            ),
        })
    return out


def _convert_universe_entry(
    raw: dict[str, Any], title: str, seed: str, base_iso: str
) -> dict[str, Any]:
    return {
        "id": resolve_id(raw.get("id"), "universe", seed),
        "title": title,
        "body": str(raw.get("content") or raw.get("body") or ""),
        "kind": "worldbook",
        "enabled": bool_or_default(raw.get("enabled"), True),
        "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
    }


def _convert_corpus_entries(
    raw_entries: Any, seed_prefix: str, base_iso: str
) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    for index, raw in enumerate(_as_list(raw_entries)):
        if not isinstance(raw, dict):
            continue
        title = str(raw.get("title") or "")
        text = str(raw.get("text") or raw.get("content") or "")
        entries.append({
            "id": resolve_id(
                raw.get("id"), "corpus_entry",
                f"{seed_prefix}:{index}:{title}:{text[:32]}",
            ),
            "source": str(raw.get("source") or "legacy"),
            "title": title, "text": text,
            "tags": _string_list(raw.get("tags")),
            "category": str(raw.get("category") or ""),
            "createdAt": timestamp_to_iso(raw.get("createdAt")) or base_iso,
        })
    return entries


def _build_corpus_library(
    raw: dict[str, Any], name: str, library_id: str,
    seed_prefix: str, base_iso: str,
) -> dict[str, Any]:
    return {
        "id": library_id, "name": name,
        "enabled": bool_or_default(raw.get("enabled"), True),
        "entries": _convert_corpus_entries(raw.get("entries"), seed_prefix, base_iso),
        "createdAt": timestamp_to_iso(raw.get("createdAt")) or base_iso,
        "rules": str(raw.get("rules") or ""),
        "deletedTextKeys": _string_list(raw.get("deletedTextKeys")),
        "projectID": None,
    }


def _collect_corpus_libraries(raw_corpus: Any, base_iso: str) -> list[dict[str, Any]]:
    if not isinstance(raw_corpus, dict):
        return []
    libraries: list[dict[str, Any]] = []
    root_entries = raw_corpus.get("entries")
    root_rules = str(raw_corpus.get("rules") or "").strip()
    if (isinstance(root_entries, list) and root_entries) or root_rules:
        name = (
            str(raw_corpus.get("name") or "").strip()
            or DEFAULT_CORPUS_LIBRARY_NAME
        )
        library_id = resolve_id(raw_corpus.get("id"), "corpus", f"root:{name}")
        libraries.append(_build_corpus_library(
            raw_corpus, name, library_id, library_id, base_iso
        ))

    def walk(collections: Any, parents: list[str]) -> None:
        for index, raw in enumerate(_as_list(collections)):
            if not isinstance(raw, dict):
                continue
            segment = str(raw.get("name") or "").strip() or "语料库"
            path = parents + [segment]
            library_id = resolve_id(
                raw.get("id"), "corpus", f"{'/'.join(path)}:{index}"
            )
            libraries.append(_build_corpus_library(
                raw, " / ".join(path), library_id,
                f"{library_id}:{index}", base_iso,
            ))
            walk(raw.get("collections"), path)

    walk(raw_corpus.get("collections"), [])
    return libraries


def convert_settings(
    raw_settings: dict[str, Any] | None,
    raw_corpus: Any,
    base_iso: str = EPOCH_ISO,
) -> dict[str, Any]:
    settings = raw_settings if isinstance(raw_settings, dict) else {}
    skills: list[dict[str, Any]] = []
    for index, raw in enumerate(_as_list(settings.get("skills"))):
        if not isinstance(raw, dict):
            continue
        skills.append({
            "id": resolve_id(
                raw.get("id"), "skill",
                f"settings:{index}:{raw.get('name') or ''}",
            ),
            "name": str(raw.get("name") or ""),
            "content": str(raw.get("prompt") or raw.get("content") or ""),
            "enabled": bool_or_default(raw.get("enabled"), True),
        })
    entries: list[dict[str, Any]] = []
    for index, raw in enumerate(_as_list(settings.get("worldbooks"))):
        if not isinstance(raw, dict):
            continue
        title = str(raw.get("title") or raw.get("name") or "")
        entries.append(_convert_universe_entry(
            raw, title, f"settings:{index}:{title}", base_iso
        ))
    libraries = _collect_corpus_libraries(raw_corpus, base_iso)
    if isinstance(raw_corpus, dict) and "enabled" in raw_corpus:
        corpus_enabled = bool_or_default(raw_corpus.get("enabled"), False)
    else:
        corpus_enabled = bool(libraries)
    output_budget = _first(
        settings.get("outputBudgetTokens"), settings.get("reservedOutputTokens")
    )
    result: dict[str, Any] = {
        "globalPreset": str(settings.get("globalPreset") or ""),
        "aiFlavorRules": str(settings.get("aiFlavorRules") or ""),
        "skills": skills, "universeEntries": entries,
        "corpusLibraries": libraries, "corpusEnabled": corpus_enabled,
        "inputBudgetTokens": int_or_default(
            settings.get("inputBudgetTokens"), DEFAULT_INPUT_BUDGET_TOKENS
        ),
        "reservedOutputTokens": int_or_default(
            output_budget, DEFAULT_OUTPUT_BUDGET_TOKENS
        ),
    }
    stream_key = next(
        (
            key
            for key in ("streamByDefault", "streamingResponses")
            if key in settings and settings[key] is not None
        ),
        None,
    )
    if stream_key is not None:
        result["streamByDefault"] = bool_or_default(settings[stream_key], True)
    raw_enabled = _first(
        settings.get("enabledUniverseEntryIDs"), settings.get("enabledUniverseEntryIds")
    )
    if raw_enabled is not None:
        result["enabledUniverseEntryIDs"] = _string_list(raw_enabled)
    return result


def _format_extension_value(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value.strip()
    if isinstance(value, list):
        return "\n".join(part for part in map(_format_extension_value, value) if part)
    if isinstance(value, dict):
        structural_keys = ("name", "title", "content", "text", "summary", "evidence")
        if any(key in value for key in structural_keys):
            return _format_extension_dict(value)
        return json.dumps(value, ensure_ascii=False, sort_keys=True)
    return str(value).strip()


def _format_extension_dict(raw: dict[str, Any]) -> str:
    name = str(raw.get("name") or raw.get("title") or "").strip()
    content = _first(raw.get("content"), raw.get("text"), raw.get("summary"))
    detail = _format_extension_value(content) if content is not None else ""
    result = f"{name}：{detail}" if name and detail else detail or name
    evidence = str(raw.get("evidence") or "").strip()
    if not evidence:
        return result
    return f"{result}（依据：{evidence}）" if result else f"依据：{evidence}"


def _format_custom_entries(value: Any) -> list[str]:
    if not isinstance(value, list):
        formatted = _format_extension_value(value)
        return [formatted] if formatted else []
    lines: list[str] = []
    for item in value:
        if not isinstance(item, dict):
            text = _format_extension_value(item)
            if text:
                lines.append(text)
            continue
        name = str(item.get("name") or item.get("title") or "").strip()
        content = _first(item.get("content"), item.get("text"))
        detail = _format_extension_value(content) if content is not None else ""
        if name and detail:
            lines.append(f"【{name}】{detail}")
        elif detail or name:
            lines.append(detail or f"【{name}】")
    return lines


def _build_character_summary(card: dict[str, Any]) -> str:
    parts = [
        str(card.get(key) or "").strip()
        for key in ("personality", "goals", "background", "notes", "summary")
    ]
    base = "；".join(part for part in parts if part)
    lines = _format_custom_entries(card.get("customEntries"))
    for key, label in (("personalMemory", "个人记忆"), ("relationshipAttitudes", "关系态度")):
        value = _format_extension_value(card.get(key))
        if value:
            lines.append(f"【{label}】{value}")
    memories = card.get("memories")
    if isinstance(memories, list):
        memory_items = memories
    else:
        memory_items = [memories] if memories else []
    for memory in memory_items:
        value = _format_extension_value(memory)
        if value:
            lines.append(f"【记忆】{value}")
    extended = "\n".join(lines)
    return f"{base}\n{extended}" if base and extended else extended or base


def _split_items(value: Any, pattern: str) -> list[str]:
    if isinstance(value, str):
        items = [part.strip() for part in re.split(pattern, value)]
    elif isinstance(value, list):
        items = [str(item).strip() for item in value if item is not None]
    else:
        items = []
    return _dedupe_strings(items)


def _lines(value: Any) -> list[str]:
    if isinstance(value, list):
        lines = [str(item).strip() for item in value]
        return [line for line in lines if line]
    return [line.strip() for line in str(value or "").splitlines() if line.strip()]


def _parse_character_cards(
    snapshot: dict[str, Any], world: dict[str, Any]
) -> list[dict[str, Any]]:
    raw_cards = snapshot.get("characterCards")
    if isinstance(raw_cards, list) and raw_cards:
        return [card for card in raw_cards if isinstance(card, dict)]
    cards: list[dict[str, Any]] = []
    for raw in _as_list(world.get("characters")):
        if isinstance(raw, dict):
            cards.append(raw)
        elif isinstance(raw, str) and raw.strip():
            name, separator, identity = raw.strip().partition("·")
            if separator:
                cards.append({"name": name.strip(), "identity": identity.strip()})
            else:
                cards.append({"name": raw.strip()})
    return cards


def _build_event(
    project_id: str, index: int, raw: Any,
    names: dict[str, str], base_iso: str,
) -> tuple[str, dict[str, Any]] | None:
    if isinstance(raw, str):
        title = raw.strip()
        if not title:
            return None
        entity_id = stable_id("evt", f"{project_id}:{index}:{title}")
        return entity_id, {
            "id": entity_id, "title": title, "arcTitle": "", "scene": "",
            "participantEntityIDs": [], "cause": "", "development": "",
            "outcome": "", "status": "resolved", "authority": 3,
            "quoteAnchor": None, "firstSeenUTF16Offset": index,
            "nodeID": "root", "updatedAt": base_iso,
        }
    if not isinstance(raw, dict):
        return None
    title = str(raw.get("title") or raw.get("name") or "").strip()
    if not title:
        return None
    entity_id = resolve_id(raw.get("id"), "evt", f"{project_id}:{index}:{title}")
    outcome = str(raw.get("consequence") or raw.get("outcome") or "").strip()
    participants = _dedupe_strings(
        [names.get(name, "") for name in _split_items(raw.get("characters"), r"[,，、]")]
    )
    return entity_id, {
        "id": entity_id, "title": title,
        "arcTitle": str(raw.get("arcTitle") or "").strip(),
        "scene": str(raw.get("scene") or "").strip(),
        "participantEntityIDs": participants,
        "cause": str(raw.get("cause") or "").strip(),
        "development": str(raw.get("development") or raw.get("summary") or "").strip(),
        "outcome": outcome,
        "status": "resolved" if outcome else "ongoing", "authority": 3,
        "quoteAnchor": None, "firstSeenUTF16Offset": index,
        "nodeID": "root",
        "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
    }


def build_narrative_state(
    project_id: str,
    snapshot: dict[str, Any],
    world: dict[str, Any],
    base_iso: str = EPOCH_ISO,
) -> dict[str, Any]:
    snapshot = snapshot if isinstance(snapshot, dict) else {}
    world = world if isinstance(world, dict) else {}
    pages: dict[str, dict[str, Any]] = {}
    events: dict[str, dict[str, Any]] = {}
    names: dict[str, str] = {}
    for index, card in enumerate(_parse_character_cards(snapshot, world)):
        name = str(card.get("name") or "").strip()
        if not name:
            continue
        entity_id = resolve_id(
            card.get("id"), "char", f"{project_id}:{index}:{name}"
        )
        aliases = [
            alias for alias in _split_items(card.get("aliases"), r"[,，、]")
            if alias != name
        ]
        names.setdefault(name, entity_id)
        for alias in aliases:
            names.setdefault(alias, entity_id)
        pages[entity_id] = {
            "id": entity_id, "kind": "character", "name": name,
            "aliases": aliases, "triggerKeywords": [],
            "activationMode": "mentioned",
            "summary": _build_character_summary(card),
            "identity": str(card.get("identity") or "").strip(),
            "voiceProfile": str(card.get("voice") or "").strip(),
            "hardBoundaries": _lines(card.get("boundaries")),
            "currentFactIDs": [], "conflictWarnings": [],
            "enabled": bool_or_default(card.get("enabled"), True),
            "isLocked": False,
            "updatedAt": timestamp_to_iso(card.get("updatedAt")) or base_iso,
        }
    raw_books = snapshot.get("worldbooks")
    for index, raw in enumerate(
        raw_books if isinstance(raw_books, list) else []
    ):
        if not isinstance(raw, dict):
            continue
        title = str(raw.get("title") or raw.get("name") or "").strip()
        content = _first(raw.get("content"), raw.get("body"))
        body = "" if content is None else str(content)
        if not title and not body.strip():
            continue
        entity_id = resolve_id(
            raw.get("id"),
            "lore",
            f"{project_id}:{index}:{title or body.strip()[:24]}",
        )
        always_active = (
            raw.get("dynamic") is False
            or bool_or_default(raw.get("alwaysActive"), False)
            or bool_or_default(raw.get("isAlwaysOn"), False)
        )
        pages[entity_id] = {
            "id": entity_id, "kind": "lore", "name": title or "世界观词条",
            "aliases": [],
            "triggerKeywords": _split_items(raw.get("keywords"), r"[,，\n]"),
            "activationMode": "always" if always_active else "mentioned",
            "summary": (
                body if body.strip() else str(raw.get("summary") or "").strip()
            ),
            "identity": str(raw.get("category") or "").strip(),
            "voiceProfile": "", "hardBoundaries": [],
            "currentFactIDs": [], "conflictWarnings": [],
            "enabled": bool_or_default(raw.get("enabled"), True),
            "isLocked": False,
            "updatedAt": timestamp_to_iso(raw.get("updatedAt")) or base_iso,
        }
    raw_events = world.get("plotEvents")
    if not isinstance(raw_events, list) or not raw_events:
        raw_events = world.get("events")
    for index, raw in enumerate(
        raw_events if isinstance(raw_events, list) else []
    ):
        built_event = _build_event(project_id, index, raw, names, base_iso)
        if built_event is not None:
            entity_id, event = built_event
            events[entity_id] = event
    raw_outline = world.get("plotOutline")
    outline = (
        _dedupe_strings(_lines(raw_outline))
        if isinstance(raw_outline, str) else []
    )
    pyramid = {
        "volumeOneLiners": outline, "closedPlotlines": [],
        "recentSceneCards": [], "anchorIndexVersion": 0,
    }
    pyramid_patch = {
        "addedVolumeOneLiners": outline, "addedClosedPlotlines": [],
        "addedRecentSceneCards": [], "consumedRecentSceneCardsCount": 0,
        "consumedClosedPlotlinesCount": 0, "anchorIndexVersion": None,
    }
    delta = {
        "entityPageUpserts": [pages[key] for key in sorted(pages)],
        "entityPageReplacements": [], "allowLockedEntityOverwrite": False,
        "entityMerges": [], "factEvents": [], "epistemicBeliefs": [],
        "threadEvents": [],
        "episodicEvents": [events[key] for key in sorted(events)],
        "removedEpisodicEventIDs": [], "pyramidPatch": pyramid_patch,
    }
    return {
        "schemaVersion": NARRATIVE_SCHEMA_VERSION,
        "storyGraph": {
            "rootNodeID": "root", "headNodeID": "root",
            "nodes": {
                "root": {
                    "id": "root", "parentID": None,
                    "summary": "开篇", "manuscriptAnchor": None,
                    "sourceMessageID": None, "delta": delta,
                    "amendments": [], "createdAt": base_iso,
                }
            },
        },
        "entityPages": pages, "activeFacts": {}, "epistemicBeliefs": {},
        "threads": {}, "episodicEvents": events, "conflictWarnings": [],
        "pyramid": pyramid,
        "anchorIndex": {"version": 0, "anchors": [], "indexedUTF16Length": 0},
        "reFoldBoundary": {
            "boundaryTurnIndex": 0, "stride": DEFAULT_REFOLD_STRIDE,
            "foldedStepNotes": {}, "deduplicatedStubs": {},
        },
        "preservedStyle": {
            "styleTemplate": str(world.get("imitationTemplate") or "").strip(),
            "styleNotes": "", "centroidExemplar": None,
            "exemplars": [], "baselineDialogueRatio": None,
        },
        "latestStyleLint": None,
        "hasLiveLedgers": True, "pendingSyncNodeIDs": [],
        "syncedManuscriptUTF16Offset": 0, "activePOVCharacterID": None,
    }


def convert_project(
    raw_project: dict[str, Any],
    project_index: int = 0,
    base_iso: str = EPOCH_ISO,
) -> dict[str, Any]:
    if not isinstance(raw_project, dict):
        raise ConversionError("项目条目必须为 JSON 对象")
    project_id = resolve_id(
        raw_project.get("projectId"),
        "project",
        (
            f"{project_index}:{raw_project.get('title') or ''}:"
            f"{raw_project.get('createdAt') or 0}"
        ),
    )
    snapshot = raw_project.get("snapshot")
    snapshot = snapshot if isinstance(snapshot, dict) else {}
    world = snapshot.get("world")
    world = world if isinstance(world, dict) else {}
    manuscript = str(snapshot.get("authoritativeBody") or "")
    created_iso = timestamp_to_iso(raw_project.get("createdAt")) or base_iso
    universe_entries: list[dict[str, Any]] = []
    raw_entries = raw_project.get("universeEntries")
    for index, raw in enumerate(
        raw_entries if isinstance(raw_entries, list) else []
    ):
        if not isinstance(raw, dict):
            continue
        entry_title = str(raw.get("title") or raw.get("name") or "")
        universe_entries.append(
            _convert_universe_entry(
                raw, entry_title,
                f"{project_id}:{index}:{entry_title}", base_iso,
            )
        )
    deleted_ids = _string_list(snapshot.get("deletedChatMessageIds"))
    raw_messages = snapshot.get("messages")
    messages = convert_messages(
        raw_messages if isinstance(raw_messages, list) else [],
        set(deleted_ids), project_id, base_iso,
    )
    project = {
        "id": project_id,
        "title": str(raw_project.get("title") or "未命名书项目"),
        "synopsis": str(raw_project.get("synopsis") or ""),
        "updatedAt": timestamp_to_iso(raw_project.get("updatedAt")) or created_iso,
        "revision": int_or_default(snapshot.get("projectRevision"), 0),
        "coverImagePayload": str(raw_project.get("coverImageBase64") or "") or None,
        "branchRootId": str(raw_project.get("branchRootId") or project_id),
        "branchOrder": int_or_default(raw_project.get("branchOrder"), 0),
        "trashedAt": timestamp_to_iso(raw_project.get("trashedAt")),
        "bodyCharacterCount": len(manuscript),
        "bodyUTF16Length": len(manuscript.encode("utf-16-le")) // 2,
    }
    enabled_ids = _first(
        snapshot.get("enabledUniverseEntryIds"),
        snapshot.get("enabledUniverseEntryIDs"),
    )
    payload = {
        "manuscript": manuscript, "chapters": [],
        "messages": messages,
        "continuationAnchor": optional_int(snapshot.get("continuationAnchorOffset")),
        "sceneBoundaryOffset": optional_int(snapshot.get("sceneBoundaryOffset")),
        "bodyPromptSendWhole": bool_or_default(
            snapshot.get("bodyPromptSendWhole"), False
        ),
        "bodyPromptTailCodePoints": int_or_default(
            snapshot.get("bodyPromptTailCodePoints"),
            DEFAULT_BODY_PROMPT_TAIL_CODE_POINTS,
        ),
        "readerOffset": int_or_default(snapshot.get("readerOffset"), 0),
        "readerBookmarkOffset": int_or_default(
            snapshot.get("readerBookmarkOffset"), 0
        ),
        "enabledUniverseEntryIDs": _string_list(enabled_ids),
        "composerDraft": str(snapshot.get("composerDraft") or ""),
        "requestSnapshots": convert_request_snapshots(
            snapshot.get("requestSnapshots"), project_id, base_iso
        ),
        "bodyAppendReceipts": [], "lastBodyAppendUndo": None,
        "generatingMessageID": None, "interruptedMessageIDs": None,
    }
    return {
        "project": project, "payload": payload,
        "universeEntries": universe_entries,
        "narrative": build_narrative_state(
            project_id, snapshot, world, base_iso
        ),
    }


def _is_safe_project_id(project_id: Any) -> bool:
    if (
        not isinstance(project_id, str) or not project_id
        or len(project_id) > 128 or project_id in (".", "..")
    ):
        return False
    for char in project_id:
        if char in ("/", "\\", "\0"):
            return False
        if unicodedata.category(char) in ("Cc", "Cf"):
            return False
    return True


def _need(condition: bool, message: str) -> None:
    if not condition:
        raise ConversionError(message)


def _obj(value: Any, path: str) -> dict[str, Any]:
    _need(isinstance(value, dict), f"{path} 必须为对象")
    return value


def validate_trama_archive(doc: dict[str, Any]) -> None:
    """Validate archive envelope and hard-boundary payload invariants."""
    archive = _obj(doc, "存档")
    fmt = archive.get("format")
    _need(fmt in ("trama-project-backup", "trama-full-backup"), f"不支持的存档格式：{fmt!r}")
    version = archive.get("version")
    _need(
        not isinstance(version, bool) and version == ARCHIVE_ENVELOPE_VERSION,
        "存档 version 不合法",
    )
    _need(archive.get("compression") == "none", "存档 compression 必须为 none")
    payload = _obj(archive.get("payload"), "存档.payload")
    format_version = payload.get("formatVersion")
    _need(
        not isinstance(format_version, bool)
        and format_version == ARCHIVE_PAYLOAD_VERSION,
        "存档 formatVersion 不合法",
    )
    projects = payload.get("projects")
    _need(isinstance(projects, list), "存档 projects 必须为数组")
    if fmt == "trama-project-backup":
        _need(bool(projects), "书项目存档为空")
    else:
        _need(isinstance(payload.get("settings"), dict), "全量备份缺少 settings 字典")

    seen_projects: set[str] = set()
    for project_index, backup in enumerate(projects):
        path = f"存档.payload.projects[{project_index}]"
        backup = _obj(backup, path)
        project = _obj(backup.get("project"), f"{path}.project")
        project_id = project.get("id")
        _need(_is_safe_project_id(project_id), f"非法项目 ID：{project_id!r}")
        _need(project_id not in seen_projects, f"存档包含重复项目 ID：{project_id}")
        seen_projects.add(project_id)
        messages = _obj(backup.get("payload"), f"{path}.payload").get("messages")
        _need(isinstance(messages, list), f"{path}.payload.messages 必须为数组")
        for message_index, message in enumerate(messages):
            message_path = f"{path}.payload.messages[{message_index}]"
            message = _obj(message, message_path)
            _need("content" not in message, f"{message_path} 不得存储 content")
            _need(message.get("role") in CHAT_ROLES, f"{message_path}.role 不合法")
            variants = message.get("variants")
            selected = message.get("selectedVariant")
            _need(isinstance(variants, list), f"{message_path}.variants 必须为数组")
            _need(
                not isinstance(selected, bool) and isinstance(selected, int)
                and 0 <= selected < len(variants),
                f"{message_path}.selectedVariant 超出范围",
            )
        narrative = backup.get("narrative")
        if narrative is None:
            continue
        narrative_obj = _obj(narrative, f"{path}.narrative")
        graph = _obj(narrative_obj.get("storyGraph"), f"{path}.narrative.storyGraph")
        root_id, nodes = graph.get("rootNodeID"), graph.get("nodes")
        _need(
            isinstance(root_id, str) and isinstance(nodes, dict),
            f"{path}.narrative.storyGraph 缺少节点映射",
        )
        root_path = f"{path}.narrative.storyGraph.nodes[{root_id}]"
        root = _obj(nodes.get(root_id), root_path)
        _need(isinstance(root.get("amendments"), list), "plot node 缺少 amendments 数组")
        delta = _obj(root.get("delta"), f"{root_path}.delta")
        missing = set(PLOT_NODE_DELTA_KEYS).difference(delta)
        _need(not missing, f"plot node delta 缺少字段：{', '.join(sorted(missing))}")
        re_fold = _obj(
            narrative_obj.get("reFoldBoundary"), f"{path}.narrative.reFoldBoundary"
        )
        stride = re_fold.get("stride")
        _need(
            not isinstance(stride, bool) and isinstance(stride, int) and stride >= 1,
            "reFoldBoundary.stride 必须大于 0",
        )


def convert_archive(raw: dict[str, Any]) -> dict[str, Any]:
    fmt, created_at, inner = decode_legacy_envelope(raw)
    base_iso = millis_to_iso(created_at) or EPOCH_ISO
    raw_projects = inner.get("projects")
    raw_projects = [] if raw_projects is None else raw_projects
    if not isinstance(raw_projects, list):
        raise ConversionError("旧版备份的 projects 字段必须为数组")
    projects: list[dict[str, Any]] = []
    for index, raw_project in enumerate(raw_projects):
        if not isinstance(raw_project, dict):
            raise ConversionError("旧版备份的 projects 中存在非对象条目")
        projects.append(convert_project(raw_project, index, base_iso))
    if "settings" in inner or fmt.endswith("-full-backup"):
        out_format = "trama-full-backup"
        raw_settings = inner.get("settings")
        out_payload: dict[str, Any] = {
            "formatVersion": ARCHIVE_PAYLOAD_VERSION,
            "createdAt": created_at,
            "settings": convert_settings(
                raw_settings if isinstance(raw_settings, dict) else {},
                inner.get("corpusLibrary"), base_iso,
            ),
            "projects": projects,
            "activeProjectId": str(inner.get("activeProjectId") or ""),
        }
    else:
        out_format = "trama-project-backup"
        out_payload = {
            "formatVersion": ARCHIVE_PAYLOAD_VERSION,
            "createdAt": created_at,
            "projects": projects,
        }
    doc = {
        "format": out_format, "version": ARCHIVE_ENVELOPE_VERSION,
        "compression": "none", "createdAt": created_at,
        "payload": out_payload,
    }
    validate_trama_archive(doc)
    return doc


def main(argv: list[str]) -> int:
    if len(argv) < 2 or len(argv) > 3:
        print("用法：frthink_to_trama.py <输入.json> [输出.json]", file=sys.stderr)
        return 2
    src = Path(argv[1])
    dst = (
        Path(argv[2]) if len(argv) == 3
        else src.with_name(f"{src.stem}.trama.json")
    )
    try:
        raw = json.loads(src.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            raise ConversionError("输入文件顶层必须为 JSON 对象")
        converted = convert_archive(raw)
        dst.write_bytes(
            json.dumps(converted, ensure_ascii=False, indent=2).encode("utf-8")
        )
    except ConversionError as exc:
        print(f"转换失败：{exc}", file=sys.stderr)
        return 1
    except json.JSONDecodeError as exc:
        print(
            f"转换失败：输入文件不是有效的 JSON（第 {exc.lineno} 行第 {exc.colno} 列）",
            file=sys.stderr,
        )
        return 1
    except UnicodeDecodeError:
        print("转换失败：输入文件不是有效的 UTF-8 文本", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"转换失败：无法读写文件（{exc.strerror or exc}）", file=sys.stderr)
        return 1
    count = len(converted["payload"]["projects"])
    print(
        f"Converted & validated {src.name} -> {dst} "
        f"({converted['format']}, {count} project(s))"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
