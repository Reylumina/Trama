"""Trama 与 Muse 共用的 Linux / WSL Swift 6 语法解析、核心包单测与非 UI 类型检查运行器。

在 Linux CI（`swift:noble`）原生执行，在 Windows 通过 WSL2 Ubuntu 调用：
1. `parse <.|Muse|both>`：对全量 Swift 源码跑 `swiftc -parse`（`both` 仅解析 `Shared/` 与 `Packages/TramaCore/` 一次）。
2. `packages` / `trama` / `muse` / `all`：在 `/tmp/trama-wsl-check` 下构建并运行 `Packages/TramaCore` 单元测试
   （`-warnings-as-errors`），再结合 `script/linux_stubs/` 下的轻量 Apple 框架桩，对全部非 UI 源码执行
   `swiftc -typecheck`（经 `#sourceLocation` 保留原始仓库路径与行号）。
"""
from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path

from check_common import mask_comments_and_strings

ROOT = Path(__file__).resolve().parent.parent
STUBS_DIR = Path(__file__).resolve().parent / "linux_stubs"
WSL_DISTRO = os.environ.get("TRAMA_WSL_DISTRO", "Ubuntu")
SCRATCH_ROOT = "/tmp/trama-wsl-check"

STUB_MODULES: tuple[str, ...] = ("Security", "os", "CryptoKit", "UniformTypeIdentifiers")
IOS_ONLY_FILES = frozenset({"ArchiveImportController.swift"})
UI_IMPORT_RE = re.compile(r"^\s*import\s+(?:SwiftUI|UIKit|PhotosUI)\b", re.MULTILINE)
NETWORKING_RE = re.compile(r"\b(?:URLSession|URLRequest|URLResponse|HTTPURLResponse|URLError|URLCache)\b")


class Command(StrEnum):
    ALL = "all"
    PACKAGES = "packages"
    TRAMA = "trama"
    MUSE = "muse"
    PARSE = "parse"


@dataclass(frozen=True, slots=True)
class AppSpec:
    key: str
    module_name: str
    app_dirs: tuple[Path, ...]
    extra_shims: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class SourceEntry:
    path: Path
    rel: str
    needs_networking: bool


APP_SPECS: dict[str, AppSpec] = {
    "trama": AppSpec(
        key="trama",
        module_name="Trama",
        app_dirs=(ROOT / "App", ROOT / "Core", ROOT / "Features", ROOT / "SelfCheck"),
        extra_shims=("_TramaOnlyShim.swift",),
    ),
    "muse": AppSpec(
        key="muse",
        module_name="Muse",
        app_dirs=(
            ROOT / "Muse/App",
            ROOT / "Muse/Core",
            ROOT / "Muse/Features",
            ROOT / "Muse/SelfCheck",
        ),
    ),
}


def to_linux_path(path: Path) -> str:
    resolved = path.resolve()
    if sys.platform != "linux" and resolved.drive:
        drive = resolved.drive.rstrip(":").lower()
        rest = resolved.as_posix().split(":", 1)[1].lstrip("/")
        return f"/mnt/{drive}/{rest}"
    return resolved.as_posix()


WSL_REPO = to_linux_path(ROOT)
WSL_STUBS = to_linux_path(STUBS_DIR)
SWIFTLY_INIT = "[ -f /root/.local/share/swiftly/env.sh ] && . /root/.local/share/swiftly/env.sh || true"


def _swift_files_under(roots: Sequence[Path]) -> list[Path]:
    return [p for root in roots if root.is_dir() for p in sorted(root.rglob("*.swift"))]


def collect_target_entries(spec: AppSpec) -> list[SourceEntry]:
    """单遍读取筛选非 UI Swift 文件，跳过注释中的 `import SwiftUI` 干扰并记录网络依赖。"""
    entries: list[SourceEntry] = []
    for path in _swift_files_under((*spec.app_dirs, ROOT / "Shared")):
        if path.name in IOS_ONLY_FILES:
            continue
        masked = mask_comments_and_strings(path.read_text(encoding="utf-8", errors="replace"))
        if UI_IMPORT_RE.search(masked):
            continue
        entries.append(
            SourceEntry(
                path=path,
                rel=path.relative_to(ROOT).as_posix(),
                needs_networking=bool(NETWORKING_RE.search(masked)),
            )
        )
    return entries


def collect_parse_groups(target_dir: str) -> list[tuple[str, list[Path]]]:
    norm = target_dir.strip().rstrip("/\\")
    groups: list[tuple[str, list[Path]]] = []
    shared_dir = ROOT / "Shared"

    match norm:
        case "both":
            groups.append(("Trama", _swift_files_under(APP_SPECS["trama"].app_dirs)))
            groups.append(("Muse", _swift_files_under(APP_SPECS["muse"].app_dirs)))
            groups.append(("Shared", _swift_files_under((shared_dir,))))
        case "Muse":
            groups.append(("Muse", _swift_files_under((*APP_SPECS["muse"].app_dirs, shared_dir))))
        case _:
            groups.append(("Trama", _swift_files_under((*APP_SPECS["trama"].app_dirs, shared_dir))))

    pkg_sources = ROOT / "Packages/TramaCore/Sources"
    if pkg_sources.is_dir():
        for mod_dir in sorted(p for p in pkg_sources.iterdir() if p.is_dir()):
            groups.append((mod_dir.name, _swift_files_under((mod_dir,))))

    if norm != "Muse":
        groups.append(("TramaCoreTests", _swift_files_under((ROOT / "Packages/TramaCore/Tests",))))

    return [(name, files) for name, files in groups if files]


def build_parse_script(target_dir: str) -> str:
    norm = target_dir.strip().rstrip("/\\")
    groups = collect_parse_groups(norm)
    if not groups:
        raise ValueError(f"No Swift files found for parse target: {target_dir}")
    label = {"both": "Trama+Muse", "Muse": "Muse"}.get(norm, "Trama")
    total = sum(len(files) for _, files in groups)

    lines = ["set -euo pipefail", SWIFTLY_INIT]
    for _, files in groups:
        quoted = " ".join(shlex.quote(f"{WSL_REPO}/{f.relative_to(ROOT).as_posix()}") for f in files)
        lines.append(f"swiftc -parse {quoted}")
    lines.append(f"echo {shlex.quote(f'swiftc -parse ({label}): {total} files OK')}")
    return "\n".join(lines) + "\n"


def _stub_compile_lines() -> list[str]:
    lines: list[str] = []
    for mod in STUB_MODULES:
        src = f"{WSL_STUBS}/{mod}.swift"
        cached = f"{SCRATCH_ROOT}/stubs/{mod}.swift"
        out_mod = f"{SCRATCH_ROOT}/stubs/{mod}.swiftmodule"
        lines.append(
            f"if ! cmp -s {shlex.quote(src)} {shlex.quote(cached)} 2>/dev/null || [ ! -f {shlex.quote(out_mod)} ]; then "
            f"cp {shlex.quote(src)} {shlex.quote(cached)}; "
            f"swiftc -emit-module -module-name {mod} -parse-as-library -I {SCRATCH_ROOT}/stubs "
            f"-emit-module-path {shlex.quote(out_mod)} {shlex.quote(cached)}; fi"
        )
    return lines


def _target_typecheck_lines(spec: AppSpec) -> list[str]:
    entries = collect_target_entries(spec)
    staged_dir = f"{SCRATCH_ROOT}/src/{spec.key}"
    lines = [f"rm -rf {shlex.quote(staged_dir)} && mkdir -p {shlex.quote(staged_dir)}"]

    compile_args = [f"{WSL_STUBS}/_LinuxAppleShim.swift", *(f"{WSL_STUBS}/{s}" for s in spec.extra_shims)]
    for idx, entry in enumerate(entries):
        wsl_path = f"{WSL_REPO}/{entry.rel}"
        if entry.needs_networking:
            staged = f"{staged_dir}/{idx:03d}_{entry.path.name}"
            header = f'import FoundationNetworking\n#sourceLocation(file: "{entry.rel}", line: 1)\n'
            lines.append(f"printf %s {shlex.quote(header)} > {shlex.quote(staged)} && cat {shlex.quote(wsl_path)} >> {shlex.quote(staged)}")
            compile_args.append(staged)
        else:
            compile_args.append(wsl_path)

    arg_str = " ".join(shlex.quote(a) for a in compile_args)
    lines.append(f"echo '==> [WSL Swift 6] Type-checking {spec.module_name} Core + SelfCheck ({len(entries)} files)...'")
    lines.append(
        f"swiftc -typecheck -DDEBUG -swift-version 6 -module-name {spec.module_name} "
        f'-I "$BIN_DIR/Modules" -I "$BIN_DIR" -I {SCRATCH_ROOT}/stubs {arg_str}'
    )
    lines.append(f"echo '==> [WSL Swift 6] {spec.module_name} Core + SelfCheck typecheck OK ({len(entries)} files)'")
    return lines


def build_check_script(*, run_tests: bool, target_keys: Sequence[str]) -> str:
    pkg_path = shlex.quote(f"{WSL_REPO}/Packages/TramaCore")
    scratch_pkg = shlex.quote(f"{SCRATCH_ROOT}/pkg-build")
    lines = [
        "set -euo pipefail",
        SWIFTLY_INIT,
        f"mkdir -p {SCRATCH_ROOT}/stubs {SCRATCH_ROOT}/src",
    ]
    if run_tests:
        lines.append("echo '==> [WSL Swift 6] Building & testing Packages/TramaCore (-warnings-as-errors)...'")
        lines.append(f"swift test --package-path {pkg_path} --scratch-path {scratch_pkg} -Xswiftc -warnings-as-errors")
    else:
        lines.append(f"swift build --package-path {pkg_path} --scratch-path {scratch_pkg} -Xswiftc -warnings-as-errors")

    if not target_keys:
        return "\n".join(lines) + "\n"

    lines.append(f"BIN_DIR=$(swift build --package-path {pkg_path} --scratch-path {scratch_pkg} --show-bin-path)")
    lines.extend(_stub_compile_lines())
    for key in target_keys:
        lines.extend(_target_typecheck_lines(APP_SPECS[key]))
    return "\n".join(lines) + "\n"


def run_linux_bash(script: str) -> int:
    payload = script.replace("\r\n", "\n").encode("utf-8")
    if sys.platform == "linux":
        return subprocess.run(["bash", "-s"], input=payload).returncode
    env = os.environ.copy()
    env["WSL_UTF8"] = "1"
    return subprocess.run(["wsl", "-d", WSL_DISTRO, "-u", "root", "--", "bash", "-s"], input=payload, env=env).returncode


def run_selftest() -> int:
    # 1) 所有外置桩文件必须存在
    required = [*(f"{m}.swift" for m in STUB_MODULES), "_LinuxAppleShim.swift", "_TramaOnlyShim.swift"]
    for name in required:
        assert (STUBS_DIR / name).is_file(), f"missing stub: {name}"

    # 2) 注释中出现 import SwiftUI 不得误过滤
    commented = mask_comments_and_strings("// 不依赖 import SwiftUI\nimport Foundation\n")
    assert not UI_IMPORT_RE.search(commented)
    assert UI_IMPORT_RE.search(mask_comments_and_strings("import SwiftUI\n"))

    # 3) parse both 不重复解析 Shared 与 Packages
    both_groups = dict(collect_parse_groups("both"))
    all_both = [p for files in both_groups.values() for p in files]
    assert len(all_both) == len(set(all_both)), "duplicate files in parse both"
    assert {"Trama", "Muse", "Shared", "TramaCoreTests"} <= set(both_groups), both_groups.keys()

    # 4) 脚本生成无语法异常且 --skip-tests 切换为 swift build
    pkg_script = build_check_script(run_tests=True, target_keys=())
    assert "swift test" in pkg_script and "BIN_DIR=" not in pkg_script
    skip_script = build_check_script(run_tests=False, target_keys=("muse",))
    assert "swift build" in skip_script and "_TramaOnlyShim.swift" not in skip_script

    print("wsl_typecheck selftest passed")
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama & Muse Linux/WSL Swift 6 校验运行器")
    parser.add_argument("target", nargs="?", default=Command.ALL, type=Command, choices=tuple(Command))
    parser.add_argument("parse_dir", nargs="?", default=".", help="parse 目标：`.`、`Muse` 或 `both`")
    parser.add_argument("--skip-tests", action="store_true", help="跳过 swift test，仅构建并做类型检查")
    parser.add_argument("--selftest", action="store_true", help="运行脚本内置自检（不调用 Swift）")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    run_tests = not args.skip_tests
    match args.target:
        case Command.PARSE:
            script = build_parse_script(args.parse_dir)
        case Command.PACKAGES:
            script = build_check_script(run_tests=True, target_keys=())
        case Command.TRAMA:
            script = build_check_script(run_tests=run_tests, target_keys=("trama",))
        case Command.MUSE:
            script = build_check_script(run_tests=run_tests, target_keys=("muse",))
        case Command.ALL:
            script = build_check_script(run_tests=run_tests, target_keys=("trama", "muse"))

    return run_linux_bash(script)


if __name__ == "__main__":
    raise SystemExit(main())
