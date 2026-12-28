"""Trama 与 Muse 共用的 CI、Release 与 pre-push 目标矩阵与变更路由。"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
from dataclasses import asdict, dataclass
from enum import StrEnum
from pathlib import Path


class TargetName(StrEnum):
    AUTO = "auto"
    TRAMA = "trama"
    MUSE = "muse"
    ALL = "all"


class ScopeName(StrEnum):
    FULL = "full"
    FAST = "fast"
    IOS_ONLY = "ios-only"


class HookMode(StrEnum):
    SKIP = "skip"
    PROSE_ONLY = "prose-only"
    CI_CONFIG = "ci-config"
    CORE_BOTH = "core-both"
    CORE_TRAMA = "core-trama"
    CORE_MUSE = "core-muse"
    UI_ONLY = "ui-only"


@dataclass(frozen=True, slots=True)
class TargetSpec:
    key: str
    name: str
    project: str
    scheme: str
    app: str
    bundle_id: str
    ipa: str
    artifact: str


APP_RESOURCE_SUFFIXES = frozenset({
    ".swift",
    ".pbxproj",
    ".plist",
    ".xcassets",
    ".strings",
    ".stringsdict",
    ".entitlements",
})
APP_RESOURCE_CONTAINERS = (".xcassets", ".lproj", ".xcodeproj")
SHARED_UI_CORE_FILES = frozenset({
    ("Shared", "Core", "Store", "UIKitBackgroundExecution.swift"),
})
STANDALONE_SCRIPTS = frozenset({
    ("script", "frthink_to_trama.py"),
})


@dataclass(frozen=True, slots=True)
class ChangeSummary:
    trama_swift: bool = False
    muse_swift: bool = False
    trama_touched: bool = False
    muse_touched: bool = False
    shared_swift: bool = False
    package_swift: bool = False
    package_tests: bool = False
    trama_core: bool = False
    muse_core: bool = False
    scripts: bool = False
    ci_config: bool = False
    has_code: bool = False

    @property
    def affects_both(self) -> bool:
        return (
            self.shared_swift
            or self.package_swift
            or self.package_tests
            or self.scripts
            or self.ci_config
            or (self.trama_touched and self.muse_touched)
        )

    @property
    def package_tests_only(self) -> bool:
        return self.package_tests and not (
            self.package_swift
            or self.trama_touched
            or self.muse_touched
            or self.shared_swift
            or self.scripts
            or self.ci_config
        )


@dataclass(frozen=True, slots=True)
class CIPlan:
    target: TargetName
    run_packages: bool
    run_ios: bool
    matrix: tuple[TargetSpec, ...]


@dataclass(frozen=True, slots=True)
class HookPlan:
    check_trama: bool
    check_muse: bool
    mode: HookMode


TARGETS: dict[TargetName, TargetSpec] = {
    TargetName.TRAMA: TargetSpec(
        key="trama",
        name="Trama",
        project="Trama.xcodeproj",
        scheme="Trama",
        app="Trama.app",
        bundle_id="com.reylumina.trama",
        ipa="Trama-unsigned.ipa",
        artifact="Trama-unsigned-ipa",
    ),
    TargetName.MUSE: TargetSpec(
        key="muse",
        name="Muse",
        project="Muse/Muse.xcodeproj",
        scheme="Muse",
        app="Muse.app",
        bundle_id="com.muse.app",
        ipa="Muse-unsigned.ipa",
        artifact="Muse-unsigned-ipa",
    ),
}


def matrix_for(target: TargetName) -> tuple[TargetSpec, ...]:
    match target:
        case TargetName.TRAMA:
            return (TARGETS[TargetName.TRAMA],)
        case TargetName.MUSE:
            return (TARGETS[TargetName.MUSE],)
        case _:
            return (TARGETS[TargetName.TRAMA], TARGETS[TargetName.MUSE])


def git_changed_paths(diff_range: str) -> list[str]:
    result = subprocess.run(
        ["git", "diff", "--name-only", diff_range],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        return []
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def _is_app_code_or_resource(parts: tuple[str, ...], suffix: str) -> bool:
    if suffix in APP_RESOURCE_SUFFIXES:
        return True
    return any(p.endswith(APP_RESOURCE_CONTAINERS) for p in parts[:-1])


def _is_shared_core_non_ui(parts: tuple[str, ...], suffix: str) -> bool:
    if suffix != ".swift":
        return False
    if parts in SHARED_UI_CORE_FILES:
        return False
    return not (len(parts) >= 3 and parts[:3] == ("Shared", "Core", "Design"))


def classify_paths(paths: list[str]) -> ChangeSummary:
    trama_swift = muse_swift = shared_swift = package_swift = package_tests = False
    trama_touched = muse_touched = False
    trama_core = muse_core = scripts = ci_config = has_code = False

    for raw in paths:
        parts = Path(raw).parts
        suffix = Path(raw).suffix.lower()
        match parts:
            case _ if parts in STANDALONE_SCRIPTS:
                continue
            case ("script", *_):
                scripts = has_code = True
            case (".github", *_):
                ci_config = has_code = True
            case ("Packages", "TramaCore", "Tests", *_):
                if suffix == ".swift":
                    package_tests = has_code = True
            case ("Packages", "TramaCore", *_):
                if suffix == ".swift" or parts[-1] == "Package.swift":
                    package_swift = has_code = True
            case ("Shared", "Core", *_):
                if _is_app_code_or_resource(parts, suffix):
                    shared_swift = has_code = True
                    if _is_shared_core_non_ui(parts, suffix):
                        trama_core = muse_core = True
            case ("Shared", *_):
                if _is_app_code_or_resource(parts, suffix):
                    shared_swift = has_code = True
            case ("Muse", *rest):
                if _is_app_code_or_resource(parts, suffix):
                    muse_touched = has_code = True
                    if suffix == ".swift":
                        muse_swift = True
                        if rest and rest[0] in {"Core", "SelfCheck"}:
                            muse_core = True
            case ("App" | "Core" | "Features" | "SelfCheck" | "Trama.xcodeproj", *_):
                if _is_app_code_or_resource(parts, suffix):
                    trama_touched = has_code = True
                    if suffix == ".swift":
                        trama_swift = True
                        if parts[0] in {"Core", "SelfCheck"}:
                            trama_core = True
            case ("Info.plist",):
                trama_touched = has_code = True
            case _ if suffix == ".swift":
                trama_swift = trama_touched = has_code = True

    return ChangeSummary(
        trama_swift=trama_swift,
        muse_swift=muse_swift,
        trama_touched=trama_touched,
        muse_touched=muse_touched,
        shared_swift=shared_swift,
        package_swift=package_swift,
        package_tests=package_tests,
        trama_core=trama_core,
        muse_core=muse_core,
        scripts=scripts,
        ci_config=ci_config,
        has_code=has_code,
    )


def resolve_ci_plan(
    requested_target: TargetName,
    requested_scope: ScopeName,
    changed: list[str],
) -> CIPlan:
    target = requested_target
    run_packages = True
    run_ios = True

    if requested_target is TargetName.AUTO:
        summary = classify_paths(changed)
        if changed and not summary.has_code:
            target = TargetName.ALL
            run_packages = False
            run_ios = False
        elif summary.package_tests_only:
            target = TargetName.ALL
            run_packages = True
            run_ios = False
        elif not changed or summary.affects_both:
            target = TargetName.ALL
        elif summary.muse_touched:
            target = TargetName.MUSE
        else:
            target = TargetName.TRAMA

    match requested_scope:
        case ScopeName.FAST:
            run_ios = False
        case ScopeName.IOS_ONLY:
            run_packages = False
        case ScopeName.FULL:
            pass

    return CIPlan(
        target=target,
        run_packages=run_packages,
        run_ios=run_ios,
        matrix=matrix_for(target),
    )


def resolve_hook_plan(changed: list[str]) -> HookPlan:
    if not changed:
        return HookPlan(check_trama=False, check_muse=False, mode=HookMode.SKIP)

    summary = classify_paths(changed)
    shared_or_pkg = (
        summary.scripts or summary.shared_swift or summary.package_swift or summary.package_tests
    )
    check_trama = shared_or_pkg or summary.trama_swift
    check_muse = shared_or_pkg or summary.muse_swift

    if not check_trama and not check_muse:
        mode = HookMode.CI_CONFIG if summary.ci_config else HookMode.PROSE_ONLY
    elif (
        summary.scripts
        or summary.package_swift
        or summary.package_tests
        or (summary.trama_core and summary.muse_core)
    ):
        mode = HookMode.CORE_BOTH
    elif summary.trama_core:
        mode = HookMode.CORE_TRAMA
    elif summary.muse_core:
        mode = HookMode.CORE_MUSE
    else:
        mode = HookMode.UI_ONLY

    return HookPlan(check_trama=check_trama, check_muse=check_muse, mode=mode)


def encode_matrix(specs: tuple[TargetSpec, ...]) -> str:
    return json.dumps([asdict(spec) for spec in specs], separators=(",", ":"))


def cmd_github(args: argparse.Namespace) -> int:
    diff_range = f"{args.base_ref}..HEAD" if args.base_ref else "HEAD~1..HEAD"
    changed = git_changed_paths(diff_range) if args.target is TargetName.AUTO else []
    plan = resolve_ci_plan(args.target, args.scope, changed)
    outputs = {
        "target": plan.target.value,
        "run_packages": str(plan.run_packages).lower(),
        "run_ios": str(plan.run_ios).lower(),
        "matrix": encode_matrix(plan.matrix),
    }

    if gh_output := os.environ.get("GITHUB_OUTPUT"):
        with Path(gh_output).open("a", encoding="utf-8") as fh:
            for key, value in outputs.items():
                fh.write(f"{key}={value}\n")
    else:
        print(json.dumps(outputs, ensure_ascii=False))

    if gh_summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(gh_summary).open("a", encoding="utf-8") as fh:
            fh.write("### CI Plan\n")
            fh.write(f"- target: `{outputs['target']}` (requested: `{args.target.value}`)\n")
            fh.write(
                f"- packages: `{outputs['run_packages']}` | ios-selfcheck: `{outputs['run_ios']}`\n"
            )
    return 0


def cmd_matrix(args: argparse.Namespace) -> int:
    matrix_json = encode_matrix(matrix_for(args.target))
    if gh_output := os.environ.get("GITHUB_OUTPUT"):
        with Path(gh_output).open("a", encoding="utf-8") as fh:
            fh.write(f"matrix={matrix_json}\n")
    else:
        print(matrix_json)
    return 0


def cmd_hook(args: argparse.Namespace) -> int:
    plan = resolve_hook_plan(git_changed_paths(args.range))
    print(f"CHECK_TRAMA={int(plan.check_trama)}")
    print(f"CHECK_MUSE={int(plan.check_muse)}")
    print(f"HOOK_MODE={plan.mode.value}")
    return 0


def cmd_summarize_log(args: argparse.Namespace) -> int:
    log_path = Path(args.log)
    if not log_path.is_file():
        return 0
    errors = sorted({
        line
        for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines()
        if " error: " in line
    })
    block = [f"### {args.title}", "```", *errors[: args.max_lines], "```", ""]
    text = "\n".join(block)
    if gh_summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(gh_summary).open("a", encoding="utf-8") as fh:
            fh.write(text)
    else:
        print(text, end="")
    return 0


def cmd_selftest(_: argparse.Namespace) -> int:
    docs = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["README.md", "docs/DESIGN.md"])
    assert docs.target is TargetName.ALL and not docs.run_packages and not docs.run_ios

    # Muse 与 Trama 对非代码文档路由对称
    for doc_path in ("Features/Writer/NOTES.md", "Core/README.md", "Muse/README.md", "Shared/NOTES.md"):
        doc_plan = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, [doc_path])
        assert not doc_plan.run_packages and not doc_plan.run_ios, (doc_path, doc_plan)
        doc_hook = resolve_hook_plan([doc_path])
        assert doc_hook.mode is HookMode.PROSE_ONLY, (doc_path, doc_hook)

    # 独立离线工具脚本不触发双端 iOS 构建
    standalone = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["script/frthink_to_trama.py"])
    assert not standalone.run_packages and not standalone.run_ios, standalone
    assert resolve_hook_plan(["script/frthink_to_trama.py"]).mode is HookMode.PROSE_ONLY

    # TramaCore 纯包测试只跑 Linux 包测试，不触发 iOS 构建
    pkg_test = resolve_ci_plan(
        TargetName.AUTO,
        ScopeName.FULL,
        ["Packages/TramaCore/Tests/CoreNarrativeKitTests/GraphTests.swift"],
    )
    assert pkg_test.run_packages and not pkg_test.run_ios, pkg_test

    trama = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["Features/Writer/WriterPane.swift"])
    assert trama.target is TargetName.TRAMA and [s.key for s in trama.matrix] == ["trama"]

    muse = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["Muse/Features/Writer/WriterPane.swift"])
    assert muse.target is TargetName.MUSE and [s.key for s in muse.matrix] == ["muse"]

    muse_proj = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["Muse/Muse.xcodeproj/project.pbxproj"])
    assert muse_proj.target is TargetName.MUSE and [s.key for s in muse_proj.matrix] == ["muse"]

    muse_plist = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["Muse/Info.plist"])
    assert muse_plist.target is TargetName.MUSE and [s.key for s in muse_plist.matrix] == ["muse"]

    # 资源文件对称
    muse_res = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["Muse/Assets.xcassets/AccentColor.colorset/Contents.json"])
    assert muse_res.target is TargetName.MUSE and muse_res.run_ios
    trama_res = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, ["App/zh-Hans.lproj/Localizable.strings"])
    assert trama_res.target is TargetName.TRAMA and trama_res.run_ios

    both_proj = resolve_ci_plan(
        TargetName.AUTO,
        ScopeName.FULL,
        ["Muse/Muse.xcodeproj/project.pbxproj", "Trama.xcodeproj/project.pbxproj"],
    )
    assert both_proj.target is TargetName.ALL and [s.key for s in both_proj.matrix] == ["trama", "muse"]

    for path in (
        "Shared/Features/Writer/WriterContextMenu.swift",
        "Shared/Core/Design/EditorialPalette.swift",
        "Packages/TramaCore/Sources/CoreLLMKit/AnthropicClient.swift",
        "script/swift_check.py",
        ".github/workflows/ci.yml",
    ):
        both = resolve_ci_plan(TargetName.AUTO, ScopeName.FULL, [path])
        assert both.target is TargetName.ALL and [s.key for s in both.matrix] == ["trama", "muse"], path

    assert not resolve_ci_plan(TargetName.TRAMA, ScopeName.FAST, []).run_ios
    assert not resolve_ci_plan(TargetName.ALL, ScopeName.IOS_ONLY, []).run_packages

    hook_cases = (
        ([], False, False, HookMode.SKIP),
        (["README.md"], False, False, HookMode.PROSE_ONLY),
        (["Features/Writer/WriterPane.swift"], True, False, HookMode.UI_ONLY),
        (["Muse/Features/Writer/WriterPane.swift"], False, True, HookMode.UI_ONLY),
        (["Shared/Features/Writer/WriterContextMenu.swift"], True, True, HookMode.UI_ONLY),
        (["Shared/Core/Design/EditorialPalette.swift"], True, True, HookMode.UI_ONLY),
        (["Shared/Core/Store/UIKitBackgroundExecution.swift"], True, True, HookMode.UI_ONLY),
        (["Core/Store/AppStore.swift"], True, False, HookMode.CORE_TRAMA),
        (["Muse/Core/Store/AppStore.swift"], False, True, HookMode.CORE_MUSE),
        (["Shared/Core/Store/FileStore.swift"], True, True, HookMode.CORE_BOTH),
        (["Packages/TramaCore/Sources/CoreTextKit/BM25FEngine.swift"], True, True, HookMode.CORE_BOTH),
        (["Packages/TramaCore/Tests/CoreNarrativeKitTests/GraphTests.swift"], True, True, HookMode.CORE_BOTH),
        ([".github/workflows/ci.yml"], False, False, HookMode.CI_CONFIG),
        (["script/ci_plan.py"], True, True, HookMode.CORE_BOTH),
    )
    for paths, exp_trama, exp_muse, exp_mode in hook_cases:
        hp = resolve_hook_plan(paths)
        assert (hp.check_trama, hp.check_muse, hp.mode) == (exp_trama, exp_muse, exp_mode), (paths, hp)

    print("ci_plan selftest OK")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama 与 Muse 的 CI 及 pre-push 路由规划")
    sub = parser.add_subparsers(dest="command", required=True)

    p_gh = sub.add_parser("github")
    p_gh.add_argument("--target", type=TargetName, default=TargetName.AUTO)
    p_gh.add_argument("--scope", type=ScopeName, default=ScopeName.FULL)
    p_gh.add_argument("--base-ref", default="")
    p_gh.set_defaults(func=cmd_github)

    p_mat = sub.add_parser("matrix")
    p_mat.add_argument("--target", type=TargetName, default=TargetName.ALL)
    p_mat.set_defaults(func=cmd_matrix)

    p_hook = sub.add_parser("hook")
    p_hook.add_argument("--range", required=True)
    p_hook.set_defaults(func=cmd_hook)

    p_sum = sub.add_parser("summarize-log")
    p_sum.add_argument("--title", required=True)
    p_sum.add_argument("--log", required=True)
    p_sum.add_argument("--max-lines", type=int, default=40)
    p_sum.set_defaults(func=cmd_summarize_log)

    p_self = sub.add_parser("selftest")
    p_self.set_defaults(func=cmd_selftest)

    parsed = parser.parse_args(argv)
    return parsed.func(parsed)


if __name__ == "__main__":
    raise SystemExit(main())
