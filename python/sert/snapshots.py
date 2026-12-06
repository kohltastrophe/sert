"""Inline and `.snap` file snapshot readers and source-patching updaters."""

from __future__ import annotations

from contextlib import suppress
from pathlib import Path
import re

from sert import coverage as coverage_mod, ouro_ast
from sert.util import luau_string, posix, warn, write_atomic

_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
_SPEC_SUFFIX_RE = re.compile(r"(?:\.spec)?\.luau?$|\.spec$", re.IGNORECASE)
_SIMPLE_ESCAPES = {"a": b"\a", "b": b"\b", "f": b"\f", "n": b"\n", "r": b"\r", "t": b"\t", "v": b"\v", "\\": b"\\", '"': b'"', "'": b"'", "\n": b"\n"}
_SNAP_TOK_RE = re.compile(
    r"""--\[(=*)\[[\s\S]*?\]\1\]|--[^\n]*"""
    r"""|(?P<STR>"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|\[(?P<EQ>=*)\[[\s\S]*?\](?P=EQ)\])"""
    r"""|(?P<ID>[A-Za-z_][A-Za-z0-9_]*)|(?P<OP>[\[\]=])"""
)


def format_luau_snapshot_literal(actual: str) -> str:
    if "\r" in actual or "\n" not in actual or _CONTROL_RE.search(actual):
        return luau_string(actual)
    eq = 0
    while f"]{'=' * eq}]" in (actual + f"]{'=' * eq}"):
        eq += 1
    return f"[{'=' * eq}[\n{actual}]{'=' * eq}]"


def _unquote_luau_string(raw: str) -> str | None:
    if len(raw) < 2:
        return None
    if raw[0] == "[":
        m = re.match(r"^\[(=*)\[", raw)
        closer = f"]{m.group(1)}]" if m else ""
        if not m or not raw.endswith(closer):
            return None
        body = raw[m.end() : -len(closer)]
        body = body[2:] if body.startswith("\r\n") else (body[1:] if body.startswith("\n") else body)
        return body.replace("\r\n", "\n")
    if raw[0] not in ('"', "'") or raw[-1] != raw[0]:
        return None
    out, i, end = bytearray(), 1, len(raw) - 1
    while i < end:
        if raw[i] != "\\":
            out.extend(raw[i].encode("utf-8")); i += 1
            continue
        i += 1
        if i >= end:
            return None
        esc = raw[i]
        if esc in _SIMPLE_ESCAPES:
            out.extend(_SIMPLE_ESCAPES[esc]); i += 1
        elif esc == "\r":
            out.append(10); i += 2 if i + 1 < end and raw[i + 1] == "\n" else 1
        elif esc == "z":
            i += 1
            while i < end and raw[i] in " \t\r\n\f\v":
                i += 1
        elif esc == "x" and i + 2 < end:
            try:
                out.append(int(raw[i + 1 : i + 3], 16))
            except ValueError:
                return None
            i += 3
        elif esc == "u" and i + 1 < end and raw[i + 1] == "{":
            if (close := raw.find("}", i + 2, end)) == -1:
                return None
            try:
                out.extend(chr(int(raw[i + 2 : close], 16)).encode("utf-8"))
            except ValueError:
                return None
            i = close + 1
        elif esc.isdigit():
            j = i
            while j < end and j < i + 3 and raw[j].isdigit():
                j += 1
            if (code := int(raw[i:j])) > 255:
                return None
            out.append(code); i = j
        else:
            out.extend(esc.encode("utf-8")); i += 1
    return out.decode("utf-8", errors="replace")


def _decode_luau_string_token(raw: str) -> str:
    return raw if (decoded := _unquote_luau_string(raw)) is None else decoded


def _clean_path(raw: str) -> str:
    text = str(raw).strip().replace("\\", "/").lstrip("@=")
    for prefix in ("./", "../", ".sert/fuzz/overlay/", "stage/lexical/", "stage/files/", "stage/specs/", "self/lexical/", "self/files/"):
        while text.startswith(prefix):
            text = text[len(prefix) :]
    return text


def _resolve_root_file(root: Path, raw_file: str, *, glob_tail: bool = True) -> Path | None:
    cleaned = _clean_path(raw_file)
    if not cleaned:
        return None
    root_res = root.resolve()

    def _safe(cand: Path) -> Path | None:
        try:
            r = cand.resolve()
        except OSError:
            return None
        return r if r.is_relative_to(root_res) and r.is_file() else None

    if (raw_p := Path(cleaned)).is_absolute():
        if hit := _safe(raw_p):
            return hit
        try:
            cleaned = posix(raw_p.resolve(), root_res)
        except ValueError:
            return None
    normed = coverage_mod.norm(cleaned, root_res)
    for rel in dict.fromkeys(x for x in (normed, cleaned) if x):
        for var in (rel, f"{rel}.luau", f"{rel}.lua", f"{rel}.spec.luau", f"test/{rel}", f"test/{rel}.luau", f"test/{rel}.spec.luau"):
            if hit := _safe(root_res / var):
                return hit
    if glob_tail and normed:
        tail = normed.rsplit("/", 1)[-1]
        for suf in ("", ".luau", ".lua", ".spec.luau"):
            matches = [m for m in sorted(root_res.glob(f"**/{tail}{suf}")) if ".sert/" not in posix(m, root_res)]
            if len(matches) == 1 and (hit := _safe(matches[0])):
                return hit
    return None


def apply_inline_updates(root: Path, events: list[dict]) -> list[dict]:
    root, grouped = Path(root), {}
    for ev in events:
        if isinstance(ev, dict) and ev.get("kind") == "inline" and "actual" in ev:
            rf, ln, ord_n = ev.get("file"), ev.get("line"), ev.get("ordinal", 1)
            if isinstance(rf, str) and isinstance(ln, int) and isinstance(ord_n, int) and ln > 0 and ord_n > 0 and (target := _resolve_root_file(root, rf)) is not None:
                grouped.setdefault(target, {})[(ln, ord_n)] = ev
    if not grouped:
        return []
    root_res, paths_ordered, raw_by_path, sources_by_key = root.resolve(), sorted(grouped), {}, {}
    for path in paths_ordered:
        rel = posix(path, root_res)
        src = path.read_bytes().decode("utf-8", errors="replace")
        raw_by_path[path], sources_by_key[rel] = (rel, src.encode("utf-8")), src
    ast_by_key, records = ouro_ast.analyze_batch(sources_by_key), []
    for path in paths_ordered:
        rel, raw_bytes = raw_by_path[path]
        ast_data = ast_by_key[rel]
        if not ast_data.get("ok", True):
            warn(f"snapshots: skipping inline update ({ouro_ast.format_diagnostics(rel, ast_data)})")
            continue
        calls_by_line: dict[int, list[dict]] = {}
        for call in ast_data.get("inlineSnapshots") or ():
            if isinstance(call, dict) and isinstance(call.get("line"), int) and isinstance(call.get("args"), list):
                calls_by_line.setdefault(call["line"], []).append(call)
        edits: list[tuple[int, int, bytes, dict]] = []
        for (line, ordinal), ev in grouped[path].items():
            lcalls = calls_by_line.get(line)
            if not lcalls or ordinal > len(lcalls) or not (args := lcalls[ordinal - 1]["args"]):
                continue
            actual, prev, lit = str(ev["actual"]), ev.get("previous"), format_luau_snapshot_literal(str(ev["actual"]))
            if len(args) == 1:
                s0, e0 = int(args[0]["start"]), int(args[0]["finish"])
                span, repl = ((s0, e0), b"(" + raw_bytes[s0:e0] + f", {lit})".encode("utf-8")) if not lcalls[ordinal - 1].get("hasParens", True) else ((e0, e0), f", {lit}".encode("utf-8"))
                action = "created"
            else:
                a2 = args[1]
                span, repl, action = (int(a2["start"]), int(a2["finish"])), lit.encode("utf-8"), ("created" if prev is None or bool(a2.get("isNil", False)) else "updated")
            edits.append((span[0], span[1], repl, {"kind": "inline", "file": rel, "line": line, "key_or_ordinal": ordinal, "previous": prev, "actual": actual, "action": action}))
        if not edits:
            continue
        patched, last_start = raw_bytes, len(raw_bytes) + 1
        for start, end, repl, rec in sorted(edits, key=lambda it: (it[0], it[1]), reverse=True):
            if end <= last_start:
                patched, last_start = patched[:start] + repl + patched[end:], start
                records.append(rec)
        if patched != raw_bytes:
            write_atomic(path, patched)
    records.sort(key=lambda r: (r["file"], r["line"], r["key_or_ordinal"]))
    return records


def spec_stem(file_path: str, root: Path | None = None) -> str:
    cleaned = _clean_path(file_path)
    if root is not None:
        with suppress(OSError, ValueError):
            if (p := Path(cleaned)).is_absolute():
                cleaned = posix(p.resolve(), Path(root).resolve())
    normed = _clean_path(coverage_mod.norm(cleaned, root) or cleaned)
    for prefix in ("test/", "tests/"):
        if normed.startswith(prefix):
            normed = normed[len(prefix) :]
            break
    parts = [pt for pt in _SPEC_SUFFIX_RE.sub("", normed).split("/") if pt and pt not in (".", "..")]
    return "/".join(parts) if parts else "default"


def snapshot_path_for(root: Path, file_path: str) -> Path:
    return Path(root) / "test" / "__snapshots__" / f"{spec_stem(file_path, root)}.snap"


def _parse_snap_file(path: Path) -> dict[str, str]:
    tokens = [(m.lastgroup, m.group(0)) for m in _SNAP_TOK_RE.finditer(path.read_bytes().decode("utf-8", errors="replace")) if m.lastgroup]
    entries, i, n = {}, 0, len(tokens)
    while i < n:
        k, v = tokens[i]
        if k == "ID" and v == "exports" and i + 5 < n and tokens[i + 1] == ("OP", "[") and tokens[i + 2][0] == "STR" and tokens[i + 3] == ("OP", "]") and tokens[i + 4] == ("OP", "=") and tokens[i + 5][0] == "STR":
            entries[_decode_luau_string_token(tokens[i + 2][1])] = _decode_luau_string_token(tokens[i + 5][1]); i += 6
        elif k == "ID" and v == "snapshot" and i + 3 < n and tokens[i + 1][0] == "STR" and tokens[i + 2] == ("OP", "=") and tokens[i + 3][0] == "STR":
            entries[_decode_luau_string_token(tokens[i + 1][1])] = _decode_luau_string_token(tokens[i + 3][1]); i += 4
        else:
            i += 1
    return entries


def _render_snap_file(entries: dict[str, str]) -> str:
    return "\n".join(["-- sert snapshot v1", "", *(x for k in sorted(entries) for x in (f"exports[{luau_string(k)}] = {format_luau_snapshot_literal(entries[k])}", ""))]).rstrip() + "\n"


def load_file_snapshots(root: Path) -> dict[str, dict[str, str]]:
    snap_root = Path(root) / "test" / "__snapshots__"
    return {posix(sf, snap_root).removesuffix(".snap"): _parse_snap_file(sf) for sf in sorted(snap_root.rglob("*.snap")) if sf.is_file()} if snap_root.is_dir() else {}


def apply_file_updates(root: Path, events: list[dict], prune: set[tuple[str, str]] | None = None) -> list[dict]:
    root, updated, records, touched = Path(root), {s: dict(e) for s, e in load_file_snapshots(root).items()}, [], set()
    for ev in events:
        if isinstance(ev, dict) and ev.get("kind") == "file" and "actual" in ev and isinstance(rf := ev.get("file"), str) and isinstance(key := ev.get("key"), str):
            stem = spec_stem(rf, root)
            bucket = updated.setdefault(stem, {})
            actual, prev = str(ev["actual"]), bucket.get(key, ev.get("previous"))
            action = "created" if key not in bucket and ev.get("previous") is None else "updated"
            bucket[key] = actual; touched.add(stem)
            records.append({"kind": "file", "file": stem, "line": ev.get("line", 0), "key_or_ordinal": key, "previous": prev, "actual": actual, "action": action})
    if prune:
        norm_prune = {(s, k) for rs, k in prune for s in (rs, spec_stem(rs, root))}
        for stem in sorted(updated):
            for sk in sorted(list(updated[stem])):
                if (stem, sk) in norm_prune:
                    prev_val = updated[stem].pop(sk); touched.add(stem)
                    records.append({"kind": "file", "file": stem, "line": 0, "key_or_ordinal": sk, "previous": prev_val, "actual": None, "action": "pruned"})
    snap_root = root / "test" / "__snapshots__"
    for stem in sorted(touched):
        sf, bucket = snap_root / f"{stem}.snap", updated.get(stem, {})
        if not bucket:
            sf.unlink(missing_ok=True)
        else:
            write_atomic(sf, _render_snap_file(bucket).encode("utf-8"))
    return records
