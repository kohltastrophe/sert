#!/usr/bin/env python3
"""Build reproducible sert release archives (sert-<ver>.zip, sert-<ver>.pyz, SHA256SUMS)."""

from __future__ import annotations

import argparse
import hashlib
import io
import os
from pathlib import Path
import re
import sys
import zipfile

ZIP_TIME = (1980, 1, 1, 0, 0, 0)
REGULAR_ATTR = 0o100644 << 16
STUB_ENTRY = "sert/_stub/sert.py"
SKIP_NAMES = {"__pycache__", ".DS_Store", "Thumbs.db"}
SKIP_SUFFIXES = (".pyc", ".pyo")


def read_version(root: Path) -> str:
    init_py = root / "python/sert/__init__.py"
    m = re.search(r'^VERSION\s*=\s*"([^"]+)"', init_py.read_text(encoding="utf-8"), re.MULTILINE)
    if not m:
        raise RuntimeError(f"could not find VERSION in {init_py}")
    version = m.group(1)
    if (env_ver := os.environ.get("VERSION", "").strip()) and env_ver != version:
        raise RuntimeError(f"VERSION={env_ver!r} does not match python/sert/__init__.py ({version!r})")
    return version


def _collect_tree(directory: Path, rel_base: Path) -> dict[str, bytes]:
    if not directory.is_dir():
        raise RuntimeError(f"missing directory: {directory}")
    out: dict[str, bytes] = {}
    for cur, dirs, files in os.walk(directory):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_NAMES and not d.startswith("."))
        for name in sorted(files):
            if name not in SKIP_NAMES and not name.startswith(".") and not name.endswith(SKIP_SUFFIXES):
                p = Path(cur) / name
                if p.is_file() and not p.is_symlink():
                    out[p.relative_to(rel_base).as_posix()] = p.read_bytes()
    return out


def _write_deterministic_zip(entries: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for arc in sorted(entries):
            info = zipfile.ZipInfo(filename=arc, date_time=ZIP_TIME)
            info.compress_type, info.create_system, info.external_attr = zipfile.ZIP_DEFLATED, 3, REGULAR_ATTR
            zf.writestr(info, entries[arc], compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    return buf.getvalue()


def build_luau_zip(root: Path) -> bytes:
    entries = _collect_tree(root / "src", root)
    for top in ("LICENSE.txt", "default.project.json"):
        if not (src := root / top).is_file():
            raise RuntimeError(f"missing required package file: {src}")
        entries[top] = src.read_bytes()
    if (wally := root / "wally.toml").is_file():
        entries["wally.toml"] = wally.read_bytes()
    return _write_deterministic_zip(entries)


def build_pyz(root: Path) -> bytes:
    entries = _collect_tree(root / "python/sert", root / "python")
    if not (stub := root / "tools/sert.py").is_file():
        raise RuntimeError(f"missing bootstrapper stub: {stub}")
    entries[STUB_ENTRY] = stub.read_bytes()
    if (lic := root / "LICENSE.txt").is_file():
        entries["sert/LICENSE.txt"] = lic.read_bytes()
    entries["__main__.py"] = b"from sert.cli import main\nraise SystemExit(main())\n"
    return b"#!/usr/bin/env python3\n" + _write_deterministic_zip(entries)


def build(root: Path, out: Path) -> dict[str, str]:
    version = read_version(root)
    out.mkdir(parents=True, exist_ok=True)
    zip_name, pyz_name = f"sert-{version}.zip", f"sert-{version}.pyz"
    zip_bytes, pyz_bytes = build_luau_zip(root), build_pyz(root)
    (out / zip_name).write_bytes(zip_bytes)
    pyz_path = out / pyz_name
    pyz_path.write_bytes(pyz_bytes)
    os.chmod(pyz_path, 0o755)
    digests = {pyz_name: hashlib.sha256(pyz_bytes).hexdigest(), zip_name: hashlib.sha256(zip_bytes).hexdigest()}
    (out / "SHA256SUMS").write_text("".join(f"{digests[n]}  {n}\n" for n in sorted(digests)), encoding="utf-8", newline="\n")
    return digests


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Build reproducible sert release artifacts.")
    p.add_argument("--out", default="dist", help="Output directory (default: dist)")
    p.add_argument("--root", default=str(Path(__file__).resolve().parents[1]), help="Repository root directory")
    args = p.parse_args(argv)
    try:
        digests = build(Path(args.root).resolve(), Path(args.out).resolve())
    except Exception as exc:
        print(f"pack: error: {exc}", file=sys.stderr)
        return 2
    for n in sorted(digests):
        print(f"{digests[n]}  {n}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
