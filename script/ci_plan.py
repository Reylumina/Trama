"""Trama 与 Muse 共用的 CI / Release / pre-push 目标矩阵与变更路由单一真相源。"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

TARGETS: dict[str, dict[str, str]] = {
    "trama": {
        "key": "trama",
        "name": "Trama",
        "project": "Trama.xcodeproj",
        "scheme": "Trama",
        "app": "Trama.app",
        "bundle_id": "com.reylumina.trama",
        "ipa": "Trama-unsigned.ipa",
        "artifact": "Trama-unsigned-ipa",
    },
    "muse": {
        "key": "muse",
        "name": "Muse",
        "project": "Muse/Muse.xcodeproj",
        "scheme": "Muse",
        "app": "Muse.app",
        "bundle_id": "com.muse.app",
        "ipa": "Muse-unsigned.ipa",
        "artifact": "Muse-unsigned-ipa",
    },
}


def matrix_for(target: str) -> list[dict[str, str]]:
    if target in TARGETS:
        return [TARGETS[target]]
    return [TARGETS["trama"], TARGETS["muse"]]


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


def classify_paths(paths: list[str]) -> dict[str, bool]:
    flags = {
        "trama_swift": False,
        "muse_swift": False,
        "shared_swift": False,
        "package_swift": False,
        "trama_core": False,
        "muse_core": False,
        "scripts": False,
        "ci_config": False,
        "has_code": False,
    }
    for path in paths:
        if path.startswith("script/"):
            flags["scripts"] = True
            flags["has_code"] = True
        elif path.startswith(".github/"):
            flags["ci_config"] = True
            flags["has_code"] = True
        elif path.startswith("Packages/TramaCore/"):
            flags["package_swift"] = True
            flags["has_code"] = True
        elif path.startswith("Shared/Core/"):
            flags["shared_swift"] = True
            flags["trama_core"] = True
            flags["muse_core"] = True
            flags["has_code"] = True
        elif path.startswith("Shared/"):
            flags["shared_swift"] = True
            flags["has_code"] = True
        elif path.startswith("Muse/"):
            if path.endswith((".swift", ".pbxproj", ".plist")):
                flags["has_code"] = True
            if path.endswith(".swift"):
                flags["muse_swift"] = True
                if path.startswith(("Muse/Core/", "Muse/SelfCheck/")):
                    flags["muse_core"] = True
        elif path.startswith(("App/", "Core/", "Features/", "SelfCheck/", "Trama.xcodeproj/")) or path == "Info.plist":
            flags["has_code"] = True
            if path.endswith(".swift"):
                flags["trama_swift"] = True
                if path.startswith(("Core/", "SelfCheck/")):
                    flags["trama_core"] = True
        elif path.endswith(".swift"):
            flags["trama_swift"] = True
            flags["has_code"] = True
    return flags


def resolve_ci_plan(
    requested_target: str,
    requested_scope: str,
    base_ref: str,
) -> dict[str, object]:
    target = requested_target
    run_packages = True
    run_ios = True

    if requested_target == "auto":
        diff_range = f"{base_ref}..HEAD" if base_ref else "HEAD~1..HEAD"
        changed = git_changed_paths(diff_range)
        flags = classify_paths(changed)
        if changed and not flags["has_code"]:
            target = "all"
            run_packages = False
            run_ios = False
        elif (
            not changed
            or flags["shared_swift"]
            or flags["package_swift"]
            or flags["scripts"]
            or flags["ci_config"]
            or (flags["trama_swift"] and flags["muse_swift"])
        ):
            target = "all"
        elif flags["muse_swift"]:
            target = "muse"
        else:
            target = "trama"

    if requested_scope == "fast":
        run_ios = False
    elif requested_scope == "ios-only":
        run_packages = False

    return {
        "target": target,
        "run_packages": run_packages,
        "run_ios": run_ios,
        "matrix": matrix_for(target),
    }


def cmd_github(args: argparse.Namespace) -> int:
    plan = resolve_ci_plan(args.target, args.scope, args.base_ref)
    matrix_json = json.dumps(plan["matrix"], separators=(",", ":"))
    outputs = {
        "target": str(plan["target"]),
        "run_packages": "true" if plan["run_packages"] else "false",
        "run_ios": "true" if plan["run_ios"] else "false",
        "matrix": matrix_json,
    }
    gh_output = os.environ.get("GITHUB_OUTPUT")
    if gh_output:
        with Path(gh_output).open("a", encoding="utf-8") as fh:
            for key, value in outputs.items():
                fh.write(f"{key}={value}\n")
    else:
        print(json.dumps(outputs, ensure_ascii=False))

    gh_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if gh_summary:
        with Path(gh_summary).open("a", encoding="utf-8") as fh:
            fh.write("### CI Plan\n")
            fh.write(f"- target: `{outputs['target']}` (requested: `{args.target}`)\n")
            fh.write(
                f"- packages: `{outputs['run_packages']}` | ios-selfcheck: `{outputs['run_ios']}`\n"
            )
    return 0


def cmd_matrix(args: argparse.Namespace) -> int:
    matrix_json = json.dumps(matrix_for(args.target), separators=(",", ":"))
    gh_output = os.environ.get("GITHUB_OUTPUT")
    if gh_output:
        with Path(gh_output).open("a", encoding="utf-8") as fh:
            fh.write(f"matrix={matrix_json}\n")
    else:
        print(matrix_json)
    return 0


def cmd_hook(args: argparse.Namespace) -> int:
    changed = git_changed_paths(args.range)
    flags = classify_paths(changed)
    shared_or_pkg = flags["scripts"] or flags["shared_swift"] or flags["package_swift"]
    check_trama = shared_or_pkg or flags["trama_swift"]
    check_muse = shared_or_pkg or flags["muse_swift"]

    if not changed:
        mode = "skip"
    elif not check_trama and not check_muse:
        mode = "prose-only"
    elif flags["scripts"] or (flags["trama_core"] and flags["muse_core"]):
        mode = "core-both"
    elif flags["trama_core"]:
        mode = "core-trama"
    elif flags["muse_core"]:
        mode = "core-muse"
    elif flags["package_swift"]:
        mode = "packages"
    else:
        mode = "ui-only"

    print(f"CHECK_TRAMA={'1' if check_trama else '0'}")
    print(f"CHECK_MUSE={'1' if check_muse else '0'}")
    print(f"HOOK_MODE={mode}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Trama/Muse CI 与 pre-push 路由规划")
    sub = parser.add_subparsers(dest="command", required=True)

    p_gh = sub.add_parser("github")
    p_gh.add_argument("--target", default="auto", choices=["auto", "trama", "muse", "all"])
    p_gh.add_argument("--scope", default="full", choices=["full", "fast", "ios-only"])
    p_gh.add_argument("--base-ref", default="")
    p_gh.set_defaults(func=cmd_github)

    p_mat = sub.add_parser("matrix")
    p_mat.add_argument("--target", default="all", choices=["trama", "muse", "all"])
    p_mat.set_defaults(func=cmd_matrix)

    p_hook = sub.add_parser("hook")
    p_hook.add_argument("--range", required=True)
    p_hook.set_defaults(func=cmd_hook)

    parsed = parser.parse_args(argv)
    return parsed.func(parsed)


if __name__ == "__main__":
    raise SystemExit(main())
