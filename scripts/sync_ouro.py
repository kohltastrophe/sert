#!/usr/bin/env python3
"""Sync and verify Ouro's parser-only Luau subset vendored under python/sert/_ouro/."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

PARSER_FILES: tuple[str, ...] = (
    "Arena.luau",
    "CallerError.luau",
    "Confusables.luau",
    "Declarations.luau",
    "Diagnostics.luau",
    "Grammar.luau",
    "Lexer.luau",
    "Parser.luau",
    "Profiles.luau",
    "RuntimeParser.luau",
    "Schema.luau",
    "State.luau",
    "Suggest.luau",
    "Token.luau",
    "TypeParser.luau",
    "Types.luau",
)

FORBIDDEN_REQUIRES = ("Compiler", "Bytecode", "VM")
REQUIRE_RE = re.compile(r'require\(\s*"\./([^"]+)"\s*\)')


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _git_head(repo: Path) -> str:
    try:
        cp = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            timeout=5.0,
            check=False,
        )
        if cp.returncode == 0:
            return cp.stdout.strip()
    except OSError:
        pass
    return "unknown"


def _verify_closure(dest: Path) -> list[str]:
    allowed = {Path(name).stem for name in PARSER_FILES}
    errors: list[str] = []
    for name in PARSER_FILES:
        path = dest / name
        if not path.is_file():
            errors.append(f"missing vendored file: {name}")
            continue
        text = path.read_text(encoding="utf-8")
        # Strip block/line comments before checking requires (docstrings contain example `require("./ouro")`).
        stripped = re.sub(r"--\[(=*)\[.*?\]\1\]", "", text, flags=re.DOTALL)
        stripped = re.sub(r"--[^\n]*", "", stripped)
        for match in REQUIRE_RE.finditer(stripped):
            target = match.group(1)
            if any(target.startswith(bad) for bad in FORBIDDEN_REQUIRES):
                errors.append(f"{name}: forbidden require('./{target}')")
            elif target not in allowed:
                errors.append(f"{name}: require('./{target}') is outside the parser-only closure")
    return errors


def _build_manifest(ouro_dir: Path, file_digests: dict[str, str]) -> dict[str, object]:
    upstream_file = ouro_dir / "UPSTREAM.json"
    luau_version = "unknown"
    luau_commit = "unknown"
    if upstream_file.is_file():
        upstream = json.loads(upstream_file.read_text(encoding="utf-8"))
        luau_version = str(upstream.get("version", luau_version))
        luau_commit = str(upstream.get("commit", luau_commit))
    return {
        "source": "https://github.com/kohltastrophe/ouro",
        "ouro_commit": _git_head(ouro_dir),
        "luau_version": luau_version,
        "luau_commit": luau_commit,
        "files": file_digests,
    }


def sync(ouro_dir: Path, dest: Path, *, check: bool = False) -> int:
    src_dir = ouro_dir / "src"
    if not src_dir.is_dir():
        print(f"sync_ouro: Ouro src directory not found at {src_dir}", file=sys.stderr)
        return 2

    expected_bytes: dict[str, bytes] = {}
    file_digests: dict[str, str] = {}
    for name in PARSER_FILES:
        src = src_dir / name
        if not src.is_file():
            print(f"sync_ouro: missing source file {src}", file=sys.stderr)
            return 2
        data = src.read_bytes()
        expected_bytes[name] = data
        file_digests[name] = _sha256(data)

    license_src = ouro_dir / "LICENSE.md"
    if license_src.is_file():
        expected_bytes["LICENSE.md"] = license_src.read_bytes()

    manifest = _build_manifest(ouro_dir, file_digests)
    expected_bytes["UPSTREAM.json"] = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")

    if check:
        drift: list[str] = []
        for name, data in expected_bytes.items():
            cur = dest / name
            if not cur.is_file():
                drift.append(f"missing: {name}")
            elif cur.read_bytes() != data:
                drift.append(f"out of sync: {name}")
        if dest.is_dir():
            for existing in sorted(dest.iterdir()):
                if existing.is_file() and existing.name not in expected_bytes:
                    drift.append(f"unexpected file: {existing.name}")
        closure_errs = _verify_closure(dest)
        if drift or closure_errs:
            for item in [*drift, *closure_errs]:
                print(f"sync_ouro: {item}", file=sys.stderr)
            return 1
        print(f"sync_ouro: ok ({len(PARSER_FILES)} parser files match Ouro {manifest['ouro_commit'][:12]})")
        return 0

    dest.mkdir(parents=True, exist_ok=True)
    # Remove any stale .luau files no longer in PARSER_FILES.
    keep = set(expected_bytes)
    for existing in list(dest.iterdir()):
        if existing.is_file() and existing.name not in keep:
            existing.unlink()

    for name, data in expected_bytes.items():
        (dest / name).write_bytes(data)

    closure_errs = _verify_closure(dest)
    if closure_errs:
        for err in closure_errs:
            print(f"sync_ouro: {err}", file=sys.stderr)
        return 1

    print(f"sync_ouro: vendored {len(PARSER_FILES)} files into {dest} (Ouro {manifest['ouro_commit'][:12]})")
    return 0


def main(argv: list[str] | None = None) -> int:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--ouro-dir",
        type=Path,
        default=root.parent / "ouro",
        help="Path to local Ouro checkout (default: ../ouro)",
    )
    parser.add_argument(
        "--dest",
        type=Path,
        default=root / "python" / "sert" / "_ouro",
        help="Destination directory (default: python/sert/_ouro)",
    )
    parser.add_argument("--check", action="store_true", help="Verify vendored files match --ouro-dir without writing")
    args = parser.parse_args(argv)
    return sync(args.ouro_dir.resolve(), args.dest.resolve(), check=args.check)


if __name__ == "__main__":
    raise SystemExit(main())
