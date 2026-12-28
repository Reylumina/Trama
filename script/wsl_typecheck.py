"""Swift 6 syntax parse, package test & Core type-check runner for Trama & Muse.

Runs natively on Linux CI (e.g. `swift:noble`) or through WSL2 Ubuntu on Windows.

1. `parse <.|Muse|both>` runs Swift 6 `swiftc -parse` across Swift source files
   (`both` parses `Shared/` and `Packages/TramaCore/` once).
2. Runs `swift test -Xswiftc -warnings-as-errors` on Packages/TramaCore using
   native Linux `/tmp/trama-wsl-check` scratch path so it is fast and never dirties the repo.
3. Builds tiny Apple-framework typecheck stubs (`os`, `CryptoKit`, `Security`,
   `UniformTypeIdentifiers`, plus URLSession.AsyncBytes) once in `/tmp`.
4. Runs real `swiftc -typecheck` on ALL non-UI Core + SelfCheck Swift files for
   Trama and Muse, preserving exact repo file paths & line numbers via `#sourceLocation`.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
WSL_DISTRO = os.environ.get("TRAMA_WSL_DISTRO", "Ubuntu")


def _to_wsl_path(path: pathlib.Path) -> str:
    resolved = path.resolve()
    if sys.platform != "linux" and resolved.drive:
        drive = resolved.drive.rstrip(":").lower()
        rest = resolved.as_posix().split(":", 1)[1].lstrip("/")
        return f"/mnt/{drive}/{rest}"
    return resolved.as_posix()


WSL_REPO = _to_wsl_path(ROOT)
SCRATCH_ROOT = "/tmp/trama-wsl-check"

STUB_MODULES: dict[str, str] = {
    "Security": """
import Foundation

public typealias OSStatus = Int32
public typealias CFDictionary = NSDictionary
public typealias CFTypeRef = AnyObject

public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let errSecInteractionNotAllowed: OSStatus = -25308
public let errSecAuthFailed: OSStatus = -25293
public let errSecDuplicateItem: OSStatus = -25299
public let errSecDecode: OSStatus = -26275

public let kSecClass: String = "class"
public let kSecClassGenericPassword: String = "genp"
public let kSecAttrService: String = "svce"
public let kSecAttrAccount: String = "acct"
public let kSecValueData: String = "v_Data"
public let kSecAttrAccessible: String = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock: String = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: String = "dku"
public let kSecReturnData: String = "r_Data"
public let kSecMatchLimit: String = "m_Limit"
public let kSecMatchLimitOne: String = "m_LimitOne"

public func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus { 0 }
public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { 0 }
public func SecItemDelete(_ query: CFDictionary) -> OSStatus { 0 }
public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { 0 }
""",
    "os": """
import Foundation

public struct OSLogPrivacy: Sendable {
    public static let `public` = OSLogPrivacy()
    public static let `private` = OSLogPrivacy()
    public static let auto = OSLogPrivacy()
    public static let sensitive = OSLogPrivacy()
}

public struct OSLogMessage: ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    public struct StringInterpolation: StringInterpolationProtocol {
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) {}
        public mutating func appendInterpolation<T>(_ value: T, privacy: OSLogPrivacy = .auto) {}
    }
    public init(stringLiteral value: String) {}
    public init(stringInterpolation: StringInterpolation) {}
}

public struct Logger: Sendable {
    public init(subsystem: String, category: String) {}
    public init() {}
    public func log(_ message: OSLogMessage) {}
    public func trace(_ message: OSLogMessage) {}
    public func debug(_ message: OSLogMessage) {}
    public func info(_ message: OSLogMessage) {}
    public func notice(_ message: OSLogMessage) {}
    public func warning(_ message: OSLogMessage) {}
    public func error(_ message: OSLogMessage) {}
    public func fault(_ message: OSLogMessage) {}
    public func critical(_ message: OSLogMessage) {}
}

public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private var state: State
    public init(initialState: State) { self.state = initialState }
    @discardableResult
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        try body(&state)
    }
    @discardableResult
    public func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R {
        try body(&state)
    }
}
""",
    "CryptoKit": """
import Foundation
@_exported import Security

public struct SymmetricKeySize: Sendable {
    public let bitCount: Int
    public static let bits128 = SymmetricKeySize(bitCount: 128)
    public static let bits192 = SymmetricKeySize(bitCount: 192)
    public static let bits256 = SymmetricKeySize(bitCount: 256)
}

public struct SymmetricKey: Sendable {
    public init(size: SymmetricKeySize) {}
    public init<D: ContiguousBytes>(data: D) {}
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try Data().withUnsafeBytes(body)
    }
}

public struct SHA256Digest: Sequence, Hashable, Sendable {
    public func makeIterator() -> IndexingIterator<[UInt8]> { [].makeIterator() }
}

public enum SHA256 {
    public static func hash<D: DataProtocol>(data: D) -> SHA256Digest { SHA256Digest() }
}

public enum AES {
    public enum GCM {
        public struct SealedBox: Sendable {
            public var combined: Data? { Data() }
            public init<D: DataProtocol>(combined: D) throws {}
        }
        public static func seal<Plaintext: DataProtocol>(
            _ message: Plaintext,
            using key: SymmetricKey
        ) throws -> SealedBox {
            try SealedBox(combined: Data())
        }
        public static func open(
            _ sealedBox: SealedBox,
            using key: SymmetricKey
        ) throws -> Data {
            Data()
        }
    }
}
""",
    "UniformTypeIdentifiers": """
import Foundation

public struct UTType: Hashable, Sendable {
    public let identifier: String
    public init?(_ identifier: String) { self.identifier = identifier }
    public init?(filenameExtension: String, conformingTo supertype: UTType = .data) {
        self.identifier = filenameExtension
    }
    public static let data = UTType("public.data")!
    public static let text = UTType("public.text")!
    public static let plainText = UTType("public.plain-text")!
    public static let utf8PlainText = UTType("public.utf8-plain-text")!
    public static let json = UTType("public.json")!
}
""",
}

LINUX_APPLE_SHIM = """
import CoreModelKit
import Foundation
import FoundationNetworking

extension URLSession {
    public struct AsyncBytes: AsyncSequence, Sendable {
        public typealias Element = UInt8
        public struct AsyncIterator: AsyncIteratorProtocol {
            public mutating func next() async throws -> UInt8? { nil }
        }
        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator() }
        public var lines: AsyncLineSequence<AsyncBytes> { AsyncLineSequence() }
    }

    public func bytes(for request: URLRequest) async throws -> (AsyncBytes, URLResponse) {
        fatalError("typecheck stub")
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        fatalError("typecheck stub")
    }
}

public struct AsyncLineSequence<Base: AsyncSequence>: AsyncSequence, Sendable {
    public typealias Element = String
    public struct AsyncIterator: AsyncIteratorProtocol {
        public mutating func next() async throws -> String? { nil }
    }
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator() }
}

public typealias CFStringEncoding = UInt32
public enum CFStringEncodings: Int {
    case GB_18030_2000 = 0x0632
}
public func CFStringConvertEncodingToNSStringEncoding(_ encoding: CFStringEncoding) -> UInt { 0 }

public final class NSFileCoordinator {
    public struct ReadingOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let withoutChanges = ReadingOptions(rawValue: 1 << 0)
    }
    public init() {}
    public func coordinate(
        readingItemAt url: URL,
        options: ReadingOptions = [],
        error outError: UnsafeMutablePointer<NSError?>?,
        byAccessor reader: (URL) -> Void
    ) {
        reader(url)
    }
}

extension ProcessInfo {
    public enum ThermalState: Int, Sendable {
        case nominal, fair, serious, critical
    }
    public var isLowPowerModeEnabled: Bool { false }
    public var thermalState: ThermalState { .nominal }
}

struct EditorialPalette: Hashable, Sendable {
    let pageLight: UInt32
    static func palette(for theme: LightPaperTheme) -> EditorialPalette {
        EditorialPalette(pageLight: 0)
    }
}
"""

TRAMA_ONLY_SHIM = """
import CoreContextKit
import CoreNarrativeKit
import Foundation

struct PlotTimelineLayout {
    struct Row: Identifiable {
        let id: String
        let node: PlotNode
        let isHead: Bool
        let isFirst: Bool
        let isLast: Bool
        let parentSummary: String?
    }
    let rows: [Row]
    let totalNodeCount: Int
    static func build(graph: StoryGraph) -> PlotTimelineLayout {
        PlotTimelineLayout(rows: [], totalNodeCount: graph.nodes.count)
    }
}

enum MarkdownDocumentView {
    enum Block: Identifiable, Equatable, Sendable {
        case heading(id: Int, level: Int, content: AttributedString)
        case bullet(id: Int, content: AttributedString)
        case numbered(id: Int, marker: String, content: AttributedString)
        case quote(id: Int, paragraphs: [AttributedString])
        case codeBlock(id: Int, code: String)
        case divider(id: Int)
        case paragraph(id: Int, content: AttributedString)

        var id: Int {
            switch self {
            case .heading(let id, _, _), .bullet(let id, _), .numbered(let id, _, _),
                 .quote(let id, _), .codeBlock(let id, _), .divider(let id), .paragraph(let id, _):
                return id
            }
        }
    }
    static func parseBlocks(from text: String) -> [Block] { [] }
}

enum WorldAuditTools {
    static func canSyncLatestFact(
        for finding: MemoryFinding,
        workspace: NarrativeState,
        depthByNodeID: [String: Int]? = nil
    ) -> Bool {
        false
    }
}

enum StyleTemplateDraftSync: Equatable {
    case adoptExternal, keepDraft
    static func decision(draft: String, baseline: String) -> Self { .adoptExternal }
}
"""

UI_EXCLUDED_IMPORTS = ("import SwiftUI", "import UIKit", "import PhotosUI")
IOS_ONLY_FILES = ("ArchiveImportController.swift",)


def run_wsl_bash(script: str) -> int:
    payload = script.replace("\r\n", "\n").encode("utf-8")
    if sys.platform == "linux":
        proc = subprocess.run(["bash", "-s"], input=payload)
        return proc.returncode
    env = os.environ.copy()
    env["WSL_UTF8"] = "1"
    proc = subprocess.run(
        ["wsl", "-d", WSL_DISTRO, "-u", "root", "--", "bash", "-s"],
        input=payload,
        env=env,
    )
    return proc.returncode


def collect_target_files(target: str) -> list[pathlib.Path]:
    if target == "trama":
        roots = [
            ROOT / "App",
            ROOT / "Core",
            ROOT / "Features",
            ROOT / "SelfCheck",
            ROOT / "Shared",
        ]
    elif target == "muse":
        roots = [
            ROOT / "Muse" / "App",
            ROOT / "Muse" / "Core",
            ROOT / "Muse" / "Features",
            ROOT / "Muse" / "SelfCheck",
            ROOT / "Shared",
        ]
    else:
        raise ValueError(f"Unknown target: {target}")

    files: list[pathlib.Path] = []
    for root in roots:
        if not root.exists():
            continue
        for p in sorted(root.rglob("*.swift")):
            if p.name in IOS_ONLY_FILES:
                continue
            txt = p.read_text(encoding="utf-8", errors="replace")
            if any(marker in txt for marker in UI_EXCLUDED_IMPORTS):
                continue
            files.append(p)
    return files


def needs_foundation_networking(text: str) -> bool:
    tokens = ("URLSession", "URLRequest", "URLResponse", "HTTPURLResponse", "URLError", "URLCache")
    return any(tok in text for tok in tokens)


def collect_parse_groups(target_dir: str) -> list[tuple[str, list[pathlib.Path]]]:
    norm = target_dir.strip().rstrip("/\\")
    groups: list[tuple[str, list[pathlib.Path]]] = []
    if norm == "both":
        trama_roots = [ROOT / "App", ROOT / "Core", ROOT / "Features", ROOT / "SelfCheck"]
        muse_roots = [
            ROOT / "Muse" / "App",
            ROOT / "Muse" / "Core",
            ROOT / "Muse" / "Features",
            ROOT / "Muse" / "SelfCheck",
        ]
        shared_root = ROOT / "Shared"
        groups.append(("Trama", [p for r in trama_roots if r.exists() for p in sorted(r.rglob("*.swift"))]))
        groups.append(("Muse", [p for r in muse_roots if r.exists() for p in sorted(r.rglob("*.swift"))]))
        if shared_root.exists():
            groups.append(("Shared", sorted(shared_root.rglob("*.swift"))))
    elif norm == "Muse":
        app_roots = [
            ROOT / "Muse" / "App",
            ROOT / "Muse" / "Core",
            ROOT / "Muse" / "Features",
            ROOT / "Muse" / "SelfCheck",
            ROOT / "Shared",
        ]
        groups.append(("Muse", [p for r in app_roots if r.exists() for p in sorted(r.rglob("*.swift"))]))
    else:
        app_roots = [
            ROOT / "App",
            ROOT / "Core",
            ROOT / "Features",
            ROOT / "SelfCheck",
            ROOT / "Shared",
        ]
        groups.append(("Trama", [p for r in app_roots if r.exists() for p in sorted(r.rglob("*.swift"))]))

    pkg_sources = ROOT / "Packages" / "TramaCore" / "Sources"
    if pkg_sources.exists():
        for mod_dir in sorted(p for p in pkg_sources.iterdir() if p.is_dir()):
            mod_files = sorted(mod_dir.rglob("*.swift"))
            if mod_files:
                groups.append((mod_dir.name, mod_files))

    if norm != "Muse":
        pkg_tests = ROOT / "Packages" / "TramaCore" / "Tests"
        if pkg_tests.exists():
            test_files = sorted(pkg_tests.rglob("*.swift"))
            if test_files:
                groups.append(("TramaCoreTests", test_files))

    return [(name, files) for name, files in groups if files]


def build_parse_script(target_dir: str) -> str:
    norm = target_dir.strip().rstrip("/\\")
    groups = collect_parse_groups(norm)
    if not groups:
        raise ValueError(f"No Swift files found for parse target: {target_dir}")
    label = "Trama+Muse" if norm == "both" else ("Muse" if norm == "Muse" else "Trama")
    total = sum(len(files) for _, files in groups)
    lines = [
        "set -euo pipefail",
        "[ -f /root/.local/share/swiftly/env.sh ] && . /root/.local/share/swiftly/env.sh || true",
    ]
    for _name, files in groups:
        args = " ".join(f"'{WSL_REPO}/{f.relative_to(ROOT).as_posix()}'" for f in files)
        lines.append(f"swiftc -parse {args}")
    lines.append(f"echo 'swiftc -parse ({label}): {total} files OK'")
    return "\n".join(lines) + "\n"


def build_check_script(run_tests: bool, targets: list[str]) -> str:
    lines = [
        "set -euo pipefail",
        "[ -f /root/.local/share/swiftly/env.sh ] && . /root/.local/share/swiftly/env.sh || true",
        f"mkdir -p {SCRATCH_ROOT}/stubs {SCRATCH_ROOT}/src",
    ]

    if run_tests:
        lines.append(
            "echo '==> [WSL Swift 6] Building & testing Packages/TramaCore (-warnings-as-errors)...'"
        )
        lines.append(
            f"swift test --package-path {WSL_REPO}/Packages/TramaCore "
            f"--scratch-path {SCRATCH_ROOT}/pkg-build -Xswiftc -warnings-as-errors"
        )
    else:
        lines.append(
            f"swift build --package-path {WSL_REPO}/Packages/TramaCore "
            f"--scratch-path {SCRATCH_ROOT}/pkg-build -Xswiftc -warnings-as-errors"
        )

    if not targets:
        return "\n".join(lines) + "\n"

    lines.append(
        f"BIN_DIR=$(swift build --package-path {WSL_REPO}/Packages/TramaCore --scratch-path {SCRATCH_ROOT}/pkg-build --show-bin-path)"
    )
    for mod, src in STUB_MODULES.items():
        stub_src = f"{SCRATCH_ROOT}/stubs/{mod}.swift"
        stub_mod = f"{SCRATCH_ROOT}/stubs/{mod}.swiftmodule"
        lines.append(f"cat <<'__EOF_{mod}__' > {stub_src}.new")
        lines.append(src.strip())
        lines.append(f"__EOF_{mod}__")
        lines.append(
            f"if ! cmp -s {stub_src}.new {stub_src} 2>/dev/null || [ ! -f {stub_mod} ]; then "
            f"mv {stub_src}.new {stub_src}; "
            f"swiftc -emit-module -module-name {mod} -parse-as-library -I {SCRATCH_ROOT}/stubs "
            f"-emit-module-path {stub_mod} {stub_src}; "
            f"else rm -f {stub_src}.new; fi"
        )

    shim_file = f"{SCRATCH_ROOT}/stubs/_LinuxAppleShim.swift"
    lines.append(f"cat <<'__EOF_SHIM__' > {shim_file}")
    lines.append(LINUX_APPLE_SHIM.strip())
    lines.append("__EOF_SHIM__")

    trama_shim_file = f"{SCRATCH_ROOT}/stubs/_TramaOnlyShim.swift"
    lines.append(f"cat <<'__EOF_TRAMA_SHIM__' > {trama_shim_file}")
    lines.append(TRAMA_ONLY_SHIM.strip())
    lines.append("__EOF_TRAMA_SHIM__")

    for target in targets:
        files = collect_target_files(target)
        staged_dir = f"{SCRATCH_ROOT}/src/{target}"
        lines.append(f"rm -rf {staged_dir} && mkdir -p {staged_dir}")
        compile_args: list[str] = [shim_file]
        if target == "trama":
            compile_args.append(trama_shim_file)
        for idx, f in enumerate(files):
            rel = f.relative_to(ROOT).as_posix()
            wsl_path = f"{WSL_REPO}/{rel}"
            txt = f.read_text(encoding="utf-8", errors="replace")
            if needs_foundation_networking(txt):
                staged_path = f"{staged_dir}/{idx:03d}_{f.name}"
                # Prepend FoundationNetworking + #sourceLocation so errors cite exact repo path & line.
                lines.append(
                    f"printf 'import FoundationNetworking\\n#sourceLocation(file: \"%s\", line: 1)\\n' '{rel}' > '{staged_path}'"
                )
                lines.append(f"cat '{wsl_path}' >> '{staged_path}'")
                compile_args.append(staged_path)
            else:
                compile_args.append(wsl_path)

        module_name = "Trama" if target == "trama" else "Muse"
        lines.append(
            f"echo '==> [WSL Swift 6] Type-checking {module_name} Core + SelfCheck ({len(files)} files)...'"
        )
        arg_str = " ".join(f"'{a}'" for a in compile_args)
        lines.append(
            f"swiftc -typecheck -DDEBUG -swift-version 6 -module-name {module_name} "
            f"-I \"$BIN_DIR/Modules\" "
            f"-I \"$BIN_DIR\" "
            f"-I {SCRATCH_ROOT}/stubs "
            f"{arg_str}"
        )
        lines.append(f"echo '==> [WSL Swift 6] {module_name} Core + SelfCheck typecheck OK ({len(files)} files)'")

    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run WSL Swift 6 syntax parse, package tests, and Core type-checks."
    )
    parser.add_argument(
        "target",
        nargs="?",
        default="all",
        choices=["all", "packages", "trama", "muse", "parse"],
        help="What to check (default: all)",
    )
    parser.add_argument(
        "parse_dir",
        nargs="?",
        default=".",
        help="Target directory for `parse` (`.`, `Muse`, or `both`; default: `.`)",
    )
    parser.add_argument(
        "--skip-tests",
        action="store_true",
        help="Build Packages/TramaCore without running `swift test` before type-checking",
    )
    args = parser.parse_args()

    run_tests = not args.skip_tests
    if args.target == "parse":
        script = build_parse_script(args.parse_dir)
    elif args.target == "packages":
        script = build_check_script(run_tests=True, targets=[])
    elif args.target == "trama":
        script = build_check_script(run_tests=run_tests, targets=["trama"])
    elif args.target == "muse":
        script = build_check_script(run_tests=run_tests, targets=["muse"])
    else:
        script = build_check_script(run_tests=run_tests, targets=["trama", "muse"])

    return run_wsl_bash(script)


if __name__ == "__main__":
    raise SystemExit(main())
