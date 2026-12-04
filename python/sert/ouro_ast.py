"""Batched Ouro Luau 0.748 AST worker bridge, .pyz asset materializer, and content-hashed cache."""

from __future__ import annotations

import hashlib
import importlib.resources as importlib_resources
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from typing import Any, Literal
import uuid

from sert import fetch
from sert.util import SertError, write_atomic

TaskName = Literal["mutate", "fuzz", "analyze"]

SCHEMA_VERSION = 2
SENTINEL = "__SERT_AST_JSON__:"
MAX_BATCH_BYTES = 4 * 1024 * 1024
WORKER_TIMEOUT_SEC = 120.0
_MEM_CACHE_MAX = 4096

_ASSET_LOCK = threading.Lock()
_CACHED_ASSETS: tuple[Path, Path, str] | None = None
_MEM_LOCK = threading.Lock()
_MEM_CACHE: dict[str, dict[str, Any]] = {}

_OURO_FILES: tuple[str, ...] = (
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
    "Token.luau",
    "TypeParser.luau",
    "Types.luau",
    "UPSTREAM.json",
)

_AST_FILES: tuple[str, ...] = (
    "audit_extract.luau",
    "fuzz_extract.luau",
    "graph_extract.luau",
    "json.luau",
    "mutate_extract.luau",
    "stage_extract.luau",
    "util.luau",
    "worker.luau",
)


def _read_pkg_bytes(subdir: str, filename: str) -> bytes:
    pkg_dir = Path(__file__).resolve().parent
    direct = pkg_dir / subdir / filename
    if direct.is_file():
        return direct.read_bytes()
    return (importlib_resources.files("sert") / subdir / filename).read_bytes()


def _compute_bundle_digest() -> str:
    h = hashlib.sha256()
    h.update(f"schema:{SCHEMA_VERSION}\0".encode("utf-8"))
    for subdir, names in (("_ouro", _OURO_FILES), ("_ast", _AST_FILES)):
        for name in names:
            h.update(f"{subdir}/{name}\0".encode("utf-8"))
            h.update(_read_pkg_bytes(subdir, name))
            h.update(b"\0")
    return h.hexdigest()


def ensure_runtime_assets() -> tuple[Path, Path, str]:
    """Return `(ouro_dir, ast_dir, bundle_digest)` on disk, extracting from `.pyz` when needed."""
    global _CACHED_ASSETS
    with _ASSET_LOCK:
        if _CACHED_ASSETS is not None:
            ouro_dir, ast_dir, digest = _CACHED_ASSETS
            if (ouro_dir / "Parser.luau").is_file() and (ast_dir / "worker.luau").is_file():
                return _CACHED_ASSETS

        digest = _compute_bundle_digest()
        pkg_dir = Path(__file__).resolve().parent
        direct_ouro = pkg_dir / "_ouro"
        direct_ast = pkg_dir / "_ast"
        if (direct_ouro / "Parser.luau").is_file() and (direct_ast / "worker.luau").is_file():
            _CACHED_ASSETS = (direct_ouro, direct_ast, digest)
            return _CACHED_ASSETS

        dest_root = fetch.cache_dir() / "ouro-worker" / digest[:16]
        stamp = dest_root / ".stamp"
        if stamp.is_file() and stamp.read_text(encoding="utf-8").strip() == digest:
            _CACHED_ASSETS = (dest_root / "_ouro", dest_root / "_ast", digest)
            return _CACHED_ASSETS

        dest_root.parent.mkdir(parents=True, exist_ok=True)
        staging = dest_root.parent / f".tmp-{digest[:16]}-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        try:
            for subdir, names in (("_ouro", _OURO_FILES), ("_ast", _AST_FILES)):
                out_sub = staging / subdir
                out_sub.mkdir(parents=True, exist_ok=True)
                for name in names:
                    (out_sub / name).write_bytes(_read_pkg_bytes(subdir, name))
            (staging / ".stamp").write_text(digest + "\n", encoding="utf-8")
            if dest_root.exists():
                shutil.rmtree(staging, ignore_errors=True)
            else:
                try:
                    os.replace(staging, dest_root)
                except OSError:
                    if not dest_root.exists():
                        raise
                    shutil.rmtree(staging, ignore_errors=True)
        except Exception:
            shutil.rmtree(staging, ignore_errors=True)
            raise

        _CACHED_ASSETS = (dest_root / "_ouro", dest_root / "_ast", digest)
        return _CACHED_ASSETS


def _detect_runner_kind(binary: str, runner: str) -> str:
    stem = Path(binary).stem.lower()
    if stem == "lute" or (runner == "lute" and stem not in ("luau", "lune")):
        return "lute"
    if stem == "lune" or (runner == "lune" and stem not in ("luau", "lute")):
        return "lune"
    return "luau"


def resolve_luau_runtime(luau_bin: str | None = None, runner: str = "luau") -> tuple[str, str]:
    """Resolve `(binary_path, runner_kind)` for running the Ouro AST worker (`luau`, `lute`, or `lune`)."""
    if luau_bin:
        return str(luau_bin), _detect_runner_kind(str(luau_bin), runner)

    # 1. Workspace-fetched runner binary (`.sert/bin/<runner>`, PATH, rokit, aftman, mise)
    try:
        from sert import run as run_mod

        cand = run_mod.luau_command(Path.cwd(), runner=runner)
        if cand and (Path(cand).is_file() or shutil.which(cand)):
            return cand, _detect_runner_kind(cand, runner)
    except Exception:
        pass

    # 2. PATH + Rokit fallback order: `luau`, then `lute`, then `lune`
    exe_suffix = ".exe" if os.name == "nt" else ""
    rokit_bin = Path.home() / ".rokit" / "bin"
    for name in ("luau", "lute", "lune"):
        if found := shutil.which(name):
            return found, name
        rokit_cand = rokit_bin / f"{name}{exe_suffix}"
        if rokit_cand.is_file():
            return str(rokit_cand), name

    raise SertError(
        "ouro_ast: could not locate a `luau`, `lute`, or `lune` runtime to parse Luau sources; "
        "install Luau on PATH or run `sert fetch`"
    )


def _luau_quoted_bytes(raw: bytes) -> str:
    """Encode raw UTF-8 bytes as a double-quoted Luau string literal preserving every byte 1:1 (including CRLF)."""
    text = raw.decode("utf-8")
    out: list[str] = ['"']
    for ch in text:
        code = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif code < 0x20 or code == 0x7F:
            out.append(f"\\{code:03d}")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def _cache_dir() -> Path:
    return fetch.cache_dir() / "ouro-ast"


def _cache_key(bundle_digest: str, task: TaskName, source_bytes: bytes) -> str:
    h = hashlib.sha256()
    h.update(f"{bundle_digest}:{task}\0".encode("utf-8"))
    h.update(source_bytes)
    return h.hexdigest()


def _cache_path(key: str) -> Path:
    return _cache_dir() / key[:2] / f"{key}.json"


def _load_mem_cache(key: str) -> dict[str, Any] | None:
    with _MEM_LOCK:
        return _MEM_CACHE.get(key)


def _store_mem_cache(key: str, payload: dict[str, Any]) -> None:
    to_store = {k: v for k, v in payload.items() if k != "key"}
    with _MEM_LOCK:
        if len(_MEM_CACHE) >= _MEM_CACHE_MAX:
            _MEM_CACHE.clear()
        _MEM_CACHE[key] = to_store


def clear_memory_cache() -> None:
    with _MEM_LOCK:
        _MEM_CACHE.clear()


def _load_cache(key: str) -> dict[str, Any] | None:
    mem = _load_mem_cache(key)
    if mem is not None:
        return mem
    path = _cache_path(key)
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            _store_mem_cache(key, data)
            return data
        return None
    except (OSError, ValueError):
        return None


def _save_cache(key: str, payload: dict[str, Any]) -> None:
    _store_mem_cache(key, payload)
    path = _cache_path(key)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        # Store payload without file-specific `key` so identical content across paths shares one cache entry.
        to_store = {k: v for k, v in payload.items() if k != "key"}
        write_atomic(path, (json.dumps(to_store, separators=(",", ":")) + "\n").encode("utf-8"))
    except OSError:
        pass


def _run_worker_batch(
    task: TaskName,
    batch: list[tuple[str, bytes]],
    ast_dir: Path,
    binary: str,
    runner_kind: str,
) -> dict[str, dict[str, Any]]:
    with tempfile.TemporaryDirectory(prefix="sert-ouro-ast-") as tmp:
        td = Path(tmp)
        (td / ".luaurc").write_text(
            json.dumps({"aliases": {"sert_ast": ast_dir.as_posix()}}),
            encoding="utf-8",
        )
        items_lua: list[str] = []
        for file_key, raw in batch:
            items_lua.append(
                f"\t{{ key = {_luau_quoted_bytes(file_key.encode('utf-8'))}, source = {_luau_quoted_bytes(raw)} }},\n"
            )
        (td / "manifest.luau").write_text(
            "return {\n"
            f'\ttask = "{task}",\n'
            "\tfiles = {\n"
            + "".join(items_lua)
            + "\t},\n"
            "}\n",
            encoding="utf-8",
        )
        entry = td / "entry.luau"
        entry.write_text(
            'local Worker = require("@sert_ast/worker")\n'
            'local manifest = require("./manifest")\n'
            "Worker.run(manifest)\n",
            encoding="utf-8",
        )

        def _invoke(use_codegen: bool) -> subprocess.CompletedProcess[str]:
            if runner_kind in ("lute", "lune"):
                cmd = [binary, "run", str(entry)]
            else:
                flags = ["--codegen", "-O2"] if use_codegen else ["-O2"]
                cmd = [binary, *flags, str(entry)]
            return subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=WORKER_TIMEOUT_SEC,
                check=False,
            )

        cp = _invoke(use_codegen=True)
        if cp.returncode != 0 and runner_kind == "luau" and "--codegen" in cp.stderr:
            cp = _invoke(use_codegen=False)
        if cp.returncode != 0:
            detail = (cp.stderr or cp.stdout or "").strip()
            raise SertError(f"ouro_ast: worker failed (exit {cp.returncode}): {detail[:600]}")

        results: dict[str, dict[str, Any]] = {}
        for line in cp.stdout.splitlines():
            if not line.startswith(SENTINEL):
                continue
            payload = json.loads(line[len(SENTINEL) :])
            key = payload.get("key")
            if isinstance(key, str):
                results[key] = payload

        missing = [file_key for file_key, _ in batch if file_key not in results]
        if missing:
            raise SertError(f"ouro_ast: worker omitted {len(missing)} file(s): {', '.join(missing[:3])}")
        return results


def format_diagnostics(file_path: str, payload: dict[str, Any]) -> str:
    diags = payload.get("diagnostics") or []
    if not diags:
        status = payload.get("status", "syntaxError")
        return f"{file_path}: parse failed ({status})"
    first = diags[0]
    line = first.get("line", 1)
    col = first.get("col", 1)
    msg = first.get("message", "syntax error")
    extra = f" (+{len(diags) - 1} more)" if len(diags) > 1 else ""
    return f"{file_path}:{line}:{col}: {msg}{extra}"


def extract_batch(
    task: TaskName,
    sources: dict[str, str],
    *,
    luau_bin: str | None = None,
    runner: str = "luau",
    use_cache: bool = True,
) -> dict[str, dict[str, Any]]:
    """Parse and extract `task` sites for all `{key: source}` files in a single batched worker run."""
    if not sources:
        return {}

    _ouro_dir, ast_dir, bundle_digest = ensure_runtime_assets()
    results: dict[str, dict[str, Any]] = {}
    misses: list[tuple[str, bytes, str]] = []
    # Deduplicate identical source contents within the same batch.
    miss_by_ckey: dict[str, tuple[str, bytes]] = {}
    ckey_to_paths: dict[str, list[str]] = {}

    for rel_key, source_text in sources.items():
        raw = source_text.encode("utf-8")
        ckey = _cache_key(bundle_digest, task, raw)
        if use_cache:
            cached = _load_cache(ckey)
            if cached is not None:
                results[rel_key] = {**cached, "key": rel_key}
                continue
        ckey_to_paths.setdefault(ckey, []).append(rel_key)
        if ckey not in miss_by_ckey:
            miss_by_ckey[ckey] = (rel_key, raw)
            misses.append((rel_key, raw, ckey))

    if not misses:
        return results

    binary, runner_kind = resolve_luau_runtime(luau_bin=luau_bin, runner=runner)

    # Chunk into bounded batches so giant monorepos never exceed single-chunk string limits.
    chunks: list[list[tuple[str, bytes, str]]] = []
    cur: list[tuple[str, bytes, str]] = []
    cur_bytes = 0
    for item in misses:
        sz = len(item[1])
        if cur and cur_bytes + sz > MAX_BATCH_BYTES:
            chunks.append(cur)
            cur = []
            cur_bytes = 0
        cur.append(item)
        cur_bytes += sz
    if cur:
        chunks.append(cur)

    for chunk in chunks:
        batch_input = [(rel_key, raw) for rel_key, raw, _ in chunk]
        batch_out = _run_worker_batch(task, batch_input, ast_dir, binary, runner_kind)
        for rep_key, _raw, ckey in chunk:
            payload = batch_out[rep_key]
            if use_cache:
                _save_cache(ckey, payload)
            for rel_key in ckey_to_paths[ckey]:
                results[rel_key] = {**payload, "key": rel_key}

    return results


def extract_one(
    task: TaskName,
    source: str,
    *,
    file_path: str = "<input>",
    luau_bin: str | None = None,
    runner: str = "luau",
    use_cache: bool = True,
) -> dict[str, Any]:
    return extract_batch(task, {file_path: source}, luau_bin=luau_bin, runner=runner, use_cache=use_cache)[file_path]


def analyze_batch(
    sources: dict[str, str],
    *,
    luau_bin: str | None = None,
    runner: str = "luau",
    use_cache: bool = True,
) -> dict[str, dict[str, Any]]:
    return extract_batch("analyze", sources, luau_bin=luau_bin, runner=runner, use_cache=use_cache)


def analyze_one(
    source: str,
    *,
    file_path: str = "<input>",
    luau_bin: str | None = None,
    runner: str = "luau",
    use_cache: bool = True,
) -> dict[str, Any]:
    return extract_one("analyze", source, file_path=file_path, luau_bin=luau_bin, runner=runner, use_cache=use_cache)
