"""Cryptographic lockfile (`sert.lock`) and SHA256SUMS supply-chain verification."""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import tomllib

from sert.util import SertError, write_atomic

LOCK_FILE, LOCK_SCHEMA, DEFAULT_LSP_VERSION = "sert.lock", 1, "1.70.0"
_SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}\Z")
_SUMS_LINE_RE = re.compile(r"^([0-9a-fA-F]{64})\s+\*?([^\r\n]+)$")
_TOML_ESC = str.maketrans({
    "\\": "\\\\", '"': '\\"', "\b": "\\b", "\f": "\\f", "\n": "\\n", "\r": "\\r", "\t": "\\t",
    **{chr(c): f"\\u{c:04x}" for c in (*range(0, 8), 11, *range(14, 32), 127)},
})


def is_sha256(value: object) -> bool:
    return isinstance(value, str) and _SHA256_RE.fullmatch(value.strip()) is not None


def normalize_sha256(value: object, label: str = "sha256") -> str:
    if not isinstance(value, str) or not is_sha256(value):
        raise SertError(f"invalid SHA-256 digest for {label}: {value!r}")
    return value.strip().lower()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    try:
        with open(path, "rb") as handle:
            while chunk := handle.read(1 << 20):
                h.update(chunk)
    except OSError as err:
        raise SertError(f"cannot hash {path}: {err}") from err
    return h.hexdigest()


def parse_sha256sums(text: str, source: str = "SHA256SUMS") -> dict[str, str]:
    digests: dict[str, str] = {}
    for lineno, raw_line in enumerate(text.splitlines(), 1):
        if not (line := raw_line.strip()) or line.startswith("#"):
            continue
        if not (m := _SUMS_LINE_RE.match(line)):
            raise SertError(f"{source}:{lineno}: malformed SHA256SUMS line: {raw_line!r}")
        sha, name = m.group(1).lower(), Path(m.group(2).strip()).name
        if name in digests and digests[name] != sha:
            raise SertError(f"{source}:{lineno}: conflicting SHA-256 entries for {name}")
        digests[name] = sha
    if not digests:
        raise SertError(f"{source}: empty SHA256SUMS")
    return digests


def verify_bytes(label: str, data: bytes, expected_sha256: str) -> str:
    exp, act = normalize_sha256(expected_sha256, label), sha256_bytes(data)
    if act != exp:
        raise SertError(f"SHA-256 verification failed for {label}: expected {exp}, got {act} (refusing tampered or corrupted download)")
    return act


def verify_file(label: str, path: Path, expected_sha256: str) -> str:
    exp, act = normalize_sha256(expected_sha256, label), sha256_file(path)
    if act != exp:
        raise SertError(f"SHA-256 verification failed for {label} ({path}): expected {exp}, got {act} (refusing tampered or corrupted file)")
    return act


def read_rokit_lsp_version(root: Path, default: str = DEFAULT_LSP_VERSION) -> str:
    rp = root / "rokit.toml"
    if not rp.is_file():
        return default
    try:
        data = tomllib.loads(rp.read_text(encoding="utf-8-sig"))
    except (OSError, tomllib.TOMLDecodeError, UnicodeDecodeError):
        return default
    if isinstance(tools := data.get("tools"), dict):
        for k, spec in tools.items():
            if str(k).lower().replace("_", "-") == "luau-lsp" and isinstance(spec, str) and "@" in spec and (ver := spec.rsplit("@", 1)[1].strip()):
                return ver.lstrip("v")
    return default


def _toml_quote(text: str) -> str:
    return f'"{text.translate(_TOML_ESC)}"'


def load_lock(root: Path) -> dict | None:
    path = root / LOCK_FILE
    if not path.is_file():
        return None
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, tomllib.TOMLDecodeError, UnicodeDecodeError) as err:
        raise SertError(f"{LOCK_FILE}: {err}") from err
    if not isinstance(data, dict):
        raise SertError(f"{LOCK_FILE}: expected a TOML table")
    if "schema" in data and (isinstance(data["schema"], bool) or data["schema"] != LOCK_SCHEMA):
        raise SertError(f"{LOCK_FILE}: unsupported schema {data['schema']!r} (expected {LOCK_SCHEMA})")
    if not isinstance(version := data.get("version"), str) or not version.strip():
        raise SertError(f"{LOCK_FILE}: missing `version` string")
    if not isinstance(assets := data.get("assets"), dict):
        raise SertError(f"{LOCK_FILE}: missing `[assets]` table")
    norm_assets: dict[str, dict[str, str]] = {}
    for key, entry in assets.items():
        if not isinstance(entry, dict):
            raise SertError(f"{LOCK_FILE}: [assets.{key!r}] must be a table")
        sha = normalize_sha256(entry.get("sha256"), f"{LOCK_FILE} [assets.{key!r}].sha256")
        if not isinstance(url := entry.get("url"), str) or not url.strip():
            raise SertError(f"{LOCK_FILE}: [assets.{key!r}].url must be a non-empty string")
        norm_assets[str(key)] = {"url": url.strip(), "sha256": sha, **{o: v.strip() for o in ("name", "lsp_version") if isinstance(v := entry.get(o), str) and v.strip()}}
    return {"version": version.strip(), "assets": norm_assets, **({"repo": repo.strip()} if isinstance(repo := data.get("repo"), str) and repo.strip() else {})}


def format_lock(version: str, repo: str, assets: dict[str, dict[str, str]]) -> str:
    lines = ["# Generated by sert; commit this file for cryptographic supply-chain verification.", f"schema = {LOCK_SCHEMA}", f"version = {_toml_quote(version)}", f"repo = {_toml_quote(repo)}"]
    order = ("sert.pyz", "sert.zip", "globalTypes.d.luau")
    for key in [k for k in order if k in assets] + sorted(k for k in assets if k not in order):
        e = assets[key]
        sha = normalize_sha256(e.get("sha256"), f"assets[{key!r}]")
        if not (url := str(e.get("url", "")).strip()):
            raise SertError(f"cannot write {LOCK_FILE}: missing URL for {key}")
        lines += ["", f"[assets.{_toml_quote(key)}]", *([f"name = {_toml_quote(str(e['name']))}"] if e.get("name") else []), f"url = {_toml_quote(url)}", f"sha256 = {_toml_quote(sha)}", *([f"lsp_version = {_toml_quote(str(e['lsp_version']))}"] if e.get("lsp_version") else [])]
    return "\n".join(lines) + "\n"


def write_lock(root: Path, version: str, repo: str, assets: dict[str, dict[str, str]]) -> Path:
    path = root / LOCK_FILE
    write_atomic(path, format_lock(version, repo, assets).encode("utf-8"))
    return path
