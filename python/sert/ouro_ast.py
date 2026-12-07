"""Batched Ouro Luau AST worker bridge, .pyz asset materializer, and content-hashed cache."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
import hashlib
import importlib.resources as importlib_resources
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
from typing import Any, Literal
import uuid

from sert import fetch
from sert.util import SertError, write_atomic

TaskName = Literal["mutate", "fuzz", "analyze", "rules"]
SCHEMA_VERSION = 4
SENTINEL = "__SERT_AST_JSON__:"
MAX_BATCH_BYTES = 4 * 1024 * 1024
CODEGEN_MIN_BYTES = 64 * 1024
PARALLEL_MIN_BYTES = 128 * 1024
WORKER_TIMEOUT_SEC = 120.0
_MEM_CACHE_MAX = 4096

_ASSET_LOCK, _CACHED_ASSETS = threading.Lock(), None
_MEM_LOCK, _MEM_CACHE = threading.Lock(), {}
_OURO_FILES = (
    "Arena.luau", "CallerError.luau", "Confusables.luau", "Declarations.luau", "Diagnostics.luau", "Grammar.luau",
    "Lexer.luau", "Parser.luau", "Profiles.luau", "RuntimeParser.luau", "Schema.luau", "State.luau",
    "Suggest.luau", "Token.luau", "TypeParser.luau", "Types.luau", "UPSTREAM.json",
)
_AST_FILES = ("audit_extract.luau", "fuzz_extract.luau", "graph_extract.luau", "json.luau", "mutate_extract.luau", "rules_extract.luau", "stage_extract.luau", "util.luau", "worker.luau")
_CTRL_OR_CR_RE = re.compile(rb"[\x00-\x08\x0b-\x1f\x7f]")
_LUAU_ESC_TABLE = str.maketrans({
    "\\": "\\\\", '"': '\\"', "\n": "\\n", "\r": "\\r", "\t": "\\t",
    **{chr(c): f"\\{c:03d}" for c in (*range(0, 9), 11, 12, *range(14, 32), 127)},
})


def _read_pkg_bytes(subdir: str, filename: str) -> bytes:
    direct = Path(__file__).resolve().parent / subdir / filename
    return direct.read_bytes() if direct.is_file() else (importlib_resources.files("sert") / subdir / filename).read_bytes()


def _compute_bundle_digest() -> str:
    h = hashlib.sha256(f"schema:{SCHEMA_VERSION}\0".encode("utf-8"))
    for subdir, names in (("_ouro", _OURO_FILES), ("_ast", _AST_FILES)):
        for name in names:
            h.update(f"{subdir}/{name}\0".encode("utf-8"))
            h.update(_read_pkg_bytes(subdir, name) + b"\0")
    return h.hexdigest()


def ensure_runtime_assets() -> tuple[Path, Path, str]:
    global _CACHED_ASSETS
    with _ASSET_LOCK:
        if _CACHED_ASSETS is not None and (_CACHED_ASSETS[0] / "Parser.luau").is_file() and (_CACHED_ASSETS[1] / "worker.luau").is_file():
            return _CACHED_ASSETS
        digest, pkg_dir = _compute_bundle_digest(), Path(__file__).resolve().parent
        if (pkg_dir / "_ouro/Parser.luau").is_file() and (pkg_dir / "_ast/worker.luau").is_file():
            _CACHED_ASSETS = (pkg_dir / "_ouro", pkg_dir / "_ast", digest)
            return _CACHED_ASSETS
        dest = fetch.cache_dir() / "ouro-worker" / digest[:16]
        stamp = dest / ".stamp"
        if stamp.is_file() and stamp.read_text(encoding="utf-8").strip() == digest:
            _CACHED_ASSETS = (dest / "_ouro", dest / "_ast", digest)
            return _CACHED_ASSETS
        dest.parent.mkdir(parents=True, exist_ok=True)
        staging = dest.parent / f".tmp-{digest[:16]}-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        try:
            for subdir, names in (("_ouro", _OURO_FILES), ("_ast", _AST_FILES)):
                out_sub = staging / subdir
                out_sub.mkdir(parents=True, exist_ok=True)
                for name in names:
                    (out_sub / name).write_bytes(_read_pkg_bytes(subdir, name))
            (staging / ".stamp").write_text(digest + "\n", encoding="utf-8")
            if dest.exists():
                shutil.rmtree(staging, ignore_errors=True)
            else:
                try:
                    os.replace(staging, dest)
                except OSError:
                    if not dest.exists():
                        raise
                    shutil.rmtree(staging, ignore_errors=True)
        except Exception:
            shutil.rmtree(staging, ignore_errors=True)
            raise
        _CACHED_ASSETS = (dest / "_ouro", dest / "_ast", digest)
        return _CACHED_ASSETS


def _detect_runner_kind(binary: str, runner: str) -> str:
    stem = Path(binary).stem.lower()
    if stem == "lute" or (runner == "lute" and stem not in ("luau", "lune")):
        return "lute"
    if stem == "lune" or (runner == "lune" and stem not in ("luau", "lute")):
        return "lune"
    return "luau"


def resolve_luau_runtime(luau_bin: str | None = None, runner: str = "luau") -> tuple[str, str]:
    if luau_bin:
        return str(luau_bin), _detect_runner_kind(str(luau_bin), runner)
    with suppress(Exception):
        from sert import run as run_mod
        cand = run_mod.luau_command(Path.cwd(), runner=runner)
        if cand and (Path(cand).is_file() or shutil.which(cand)):
            return cand, _detect_runner_kind(cand, runner)
    ext, rokit_bin = (".exe" if os.name == "nt" else ""), Path.home() / ".rokit" / "bin"
    for name in ("luau", "lute", "lune"):
        if found := shutil.which(name):
            return found, name
        if (rc := rokit_bin / f"{name}{ext}").is_file():
            return str(rc), name
    raise SertError("ouro_ast: could not locate a `luau`, `lute`, or `lune` runtime to parse Luau sources; install Luau on PATH or run `sert fetch`")


def _luau_quoted_bytes(raw: bytes) -> str:
    text = raw.decode("utf-8")
    if not _CTRL_OR_CR_RE.search(raw):
        eq = ""
        while f"]{eq}]" in text or text.endswith(f"]{eq}"):
            eq += "="
        return f"[{eq}[\n{text}]{eq}]"
    return '"' + text.translate(_LUAU_ESC_TABLE) + '"'


def _cache_dir() -> Path:
    return fetch.cache_dir() / "ouro-ast"


def _cache_key(bundle_digest: str, task: TaskName, source_bytes: bytes) -> str:
    return hashlib.sha256(f"{bundle_digest}:{task}\0".encode("utf-8") + source_bytes).hexdigest()


def _cache_path(key: str) -> Path:
    return _cache_dir() / key[:2] / f"{key}.json"


def _store_mem_json(key: str, raw_json: str) -> None:
    with _MEM_LOCK:
        if len(_MEM_CACHE) >= _MEM_CACHE_MAX:
            _MEM_CACHE.clear()
        _MEM_CACHE[key] = raw_json


def clear_memory_cache() -> None:
    with _MEM_LOCK:
        _MEM_CACHE.clear()


def _load_cache_json(key: str) -> str | None:
    with _MEM_LOCK:
        if (mem := _MEM_CACHE.get(key)) is not None:
            return mem
    path = _cache_path(key)
    if path.is_file():
        with suppress(OSError):
            if (raw := path.read_text(encoding="utf-8")).lstrip().startswith("{"):
                _store_mem_json(key, raw)
                return raw
    return None


def _save_cache(key: str, payload: dict[str, Any]) -> str:
    raw = json.dumps({k: v for k, v in payload.items() if k != "key"}, separators=(",", ":"))
    _store_mem_json(key, raw)
    with suppress(OSError):
        p = _cache_path(key)
        p.parent.mkdir(parents=True, exist_ok=True)
        write_atomic(p, (raw + "\n").encode("utf-8"))
    return raw


def _run_worker_batch(task: TaskName, batch: list[tuple[str, bytes]], ast_dir: Path, binary: str, runner_kind: str) -> dict[str, dict[str, Any]]:
    total_bytes = sum(len(raw) for _, raw in batch)
    with tempfile.TemporaryDirectory(prefix="sert-ouro-ast-") as tmp:
        td = Path(tmp)
        (td / ".luaurc").write_text(json.dumps({"aliases": {"sert_ast": ast_dir.as_posix()}}), encoding="utf-8")
        items = [f"\t{{ key = {_luau_quoted_bytes(k.encode('utf-8'))}, source = {_luau_quoted_bytes(raw)} }},\n" for k, raw in batch]
        (td / "manifest.luau").write_text(f'return {{\n\ttask = "{task}",\n\tfiles = {{\n{"".join(items)}\t}},\n}}\n', encoding="utf-8")
        entry = td / "entry.luau"
        entry.write_text('require("@sert_ast/worker").run(require("./manifest"))\n', encoding="utf-8")

        def _invoke(use_codegen: bool) -> subprocess.CompletedProcess[str]:
            cmd = [binary, "run", str(entry)] if runner_kind in ("lute", "lune") else [binary, *(["--codegen", "-O2"] if use_codegen else ["-O1"]), str(entry)]
            return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=WORKER_TIMEOUT_SEC, check=False)

        want_cg = runner_kind == "luau" and total_bytes >= CODEGEN_MIN_BYTES
        cp = _invoke(want_cg)
        if cp.returncode != 0 and want_cg and "--codegen" in cp.stderr:
            cp = _invoke(False)
        if cp.returncode != 0:
            raise SertError(f"ouro_ast: worker failed (exit {cp.returncode}): {(cp.stderr or cp.stdout or '').strip()[:600]}")

        results: dict[str, dict[str, Any]] = {}
        for line in cp.stdout.split("\n"):
            if (ln := line.removesuffix("\r")).startswith(SENTINEL):
                payload = json.loads(ln[len(SENTINEL) :])
                if isinstance(key := payload.get("key"), str):
                    results[key] = payload
        if missing := [k for k, _ in batch if k not in results]:
            raise SertError(f"ouro_ast: worker omitted {len(missing)} file(s): {', '.join(missing[:3])}")
        return results


def format_diagnostics(file_path: str, payload: dict[str, Any]) -> str:
    diags = payload.get("diagnostics") or []
    if not diags:
        return f"{file_path}: parse failed ({payload.get('status', 'syntaxError')})"
    first = diags[0]
    return f"{file_path}:{first.get('line', 1)}:{first.get('col', 1)}: {first.get('message', 'syntax error')}" + (f" (+{len(diags) - 1} more)" if len(diags) > 1 else "")


def _materialize(raw_json: str, rel_key: str) -> dict[str, Any]:
    out: dict[str, Any] = json.loads(raw_json)
    out["key"] = rel_key
    return out


def extract_batch(task: TaskName, sources: dict[str, str], *, luau_bin: str | None = None, runner: str = "luau", use_cache: bool = True) -> dict[str, dict[str, Any]]:
    if not sources:
        return {}
    _, ast_dir, digest = ensure_runtime_assets()
    results, misses, seen_ckey, ckey_to_paths = {}, [], set(), {}
    for rel_key, src in sources.items():
        raw = src.encode("utf-8")
        ckey = _cache_key(digest, task, raw)
        if use_cache and (cached := _load_cache_json(ckey)) is not None:
            results[rel_key] = _materialize(cached, rel_key)
            continue
        ckey_to_paths.setdefault(ckey, []).append(rel_key)
        if ckey not in seen_ckey:
            seen_ckey.add(ckey); misses.append((rel_key, raw, ckey))
    if not misses:
        return results
    binary, runner_kind = resolve_luau_runtime(luau_bin=luau_bin, runner=runner)
    total_bytes = sum(len(raw) for _, raw, _ in misses)
    n_workers = min(len(misses), max(1, min(os.cpu_count() or 4, 4))) if total_bytes >= PARALLEL_MIN_BYTES and len(misses) >= 4 else 1
    limit = min(MAX_BATCH_BYTES, max(CODEGEN_MIN_BYTES, (total_bytes + n_workers - 1) // n_workers)) if n_workers > 1 else MAX_BATCH_BYTES
    chunks, cur, cur_b = [], [], 0
    for item in misses:
        if cur and cur_b + len(item[1]) > limit:
            chunks.append(cur); cur, cur_b = [], 0
        cur.append(item); cur_b += len(item[1])
    if cur:
        chunks.append(cur)
    run_ch = lambda ch: _run_worker_batch(task, [(k, raw) for k, raw, _ in ch], ast_dir, binary, runner_kind)
    if len(chunks) > 1 and n_workers > 1:
        with ThreadPoolExecutor(max_workers=n_workers) as pool:
            chunk_outs = list(pool.map(run_ch, chunks))
    else:
        chunk_outs = [run_ch(ch) for ch in chunks]
    for ch, batch_out in zip(chunks, chunk_outs):
        for rep_key, _, ckey in ch:
            payload = batch_out[rep_key]
            raw_json = _save_cache(ckey, payload) if use_cache else json.dumps(payload, separators=(",", ":"))
            paths = ckey_to_paths[ckey]
            if len(paths) == 1:
                payload["key"] = paths[0]; results[paths[0]] = payload
            else:
                for rk in paths:
                    results[rk] = _materialize(raw_json, rk)
    return results


def extract_one(task: TaskName, source: str, *, file_path: str = "<input>", luau_bin: str | None = None, runner: str = "luau", use_cache: bool = True) -> dict[str, Any]:
    return extract_batch(task, {file_path: source}, luau_bin=luau_bin, runner=runner, use_cache=use_cache)[file_path]


def analyze_batch(sources: dict[str, str], *, luau_bin: str | None = None, runner: str = "luau", use_cache: bool = True) -> dict[str, dict[str, Any]]:
    return extract_batch("analyze", sources, luau_bin=luau_bin, runner=runner, use_cache=use_cache)


def analyze_one(source: str, *, file_path: str = "<input>", luau_bin: str | None = None, runner: str = "luau", use_cache: bool = True) -> dict[str, Any]:
    return extract_one("analyze", source, file_path=file_path, luau_bin=luau_bin, runner=runner, use_cache=use_cache)
