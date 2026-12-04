"""Inline and `.snap` file snapshot readers and source-patching updaters."""

from __future__ import annotations

from pathlib import Path
import re

from sert import coverage as coverage_mod
from sert import ouro_ast
from sert.util import luau_string, posix, warn, write_atomic

_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
_SPEC_SUFFIX_RE = re.compile(r"(?:\.spec)?\.luau?$|\.spec$", re.IGNORECASE)


def format_luau_snapshot_literal(actual: str) -> str:
    """Serialize *actual* as a valid Luau string literal that round-trips losslessly.

    Multi-line strings (and strings starting with ``\\n``) without ``\\r`` or
    control characters use ``[=[\\n...]=]`` with the minimum ``k >= 0`` equal
    signs so ``]={k}]`` cannot close prematurely, prepending ``\\n`` because
    Luau's lexer discards a single leading newline immediately after ``[=[``.
    """
    if "\r" in actual or _CONTROL_RE.search(actual):
        return luau_string(actual)
    if "\n" not in actual:
        return luau_string(actual)

    eq_count = 0
    while True:
        eqs = "=" * eq_count
        closer = f"]{eqs}]"
        # Adding closer[:-1] catches both internal `]={k}]` and trailing `]={k}`.
        if closer not in (actual + closer[:-1]):
            return f"[{eqs}[\n{actual}{closer}"
        eq_count += 1


_SIMPLE_ESCAPES = {
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
    "\\": "\\",
    '"': '"',
    "'": "'",
    "\n": "\n",
}


def _match_long_open(text: str, pos: int) -> int | None:
    n = len(text)
    if pos >= n or text[pos] != "[":
        return None
    j = pos + 1
    while j < n and text[j] == "=":
        j += 1
    if j < n and text[j] == "[":
        return j - pos - 1
    return None


def _unquote_luau_string(raw: str) -> str | None:
    if len(raw) < 2:
        return None
    if raw[0] == "[":
        eq = _match_long_open(raw, 0)
        if eq is None:
            return None
        closer = "]" + ("=" * eq) + "]"
        if not raw.endswith(closer):
            return None
        body = raw[eq + 2 : -len(closer)]
        if body.startswith("\r\n"):
            body = body[2:]
        elif body.startswith("\n"):
            body = body[1:]
        return body.replace("\r\n", "\n")
    quote = raw[0]
    if quote not in ('"', "'") or raw[-1] != quote:
        return None
    out: list[str] = []
    i = 1
    end = len(raw) - 1
    while i < end:
        ch = raw[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        i += 1
        if i >= end:
            return None
        esc = raw[i]
        if esc in _SIMPLE_ESCAPES:
            out.append(_SIMPLE_ESCAPES[esc])
            i += 1
        elif esc == "\r":
            out.append("\n")
            i += 2 if i + 1 < end and raw[i + 1] == "\n" else 1
        elif esc == "z":
            i += 1
            while i < end and raw[i] in " \t\r\n\f\v":
                i += 1
        elif esc == "x" and i + 2 < end:
            try:
                out.append(chr(int(raw[i + 1 : i + 3], 16)))
            except ValueError:
                return None
            i += 3
        elif esc == "u" and i + 1 < end and raw[i + 1] == "{":
            close = raw.find("}", i + 2, end)
            if close == -1:
                return None
            try:
                out.append(chr(int(raw[i + 2 : close], 16)))
            except ValueError:
                return None
            i = close + 1
        elif esc.isdigit():
            j = i
            while j < end and j < i + 3 and raw[j].isdigit():
                j += 1
            code = int(raw[i:j])
            if code > 255:
                return None
            out.append(chr(code))
            i = j
        else:
            out.append(esc)
            i += 1
    return "".join(out)


def _decode_luau_string_token(raw: str) -> str:
    decoded = _unquote_luau_string(raw)
    return raw if decoded is None else decoded


def _clean_path(raw: str) -> str:
    text = str(raw).strip().replace("\\", "/")
    while text.startswith(("@", "=")):
        text = text[1:]
    for prefix in ("./", "../", ".sert/fuzz/overlay/", "stage/lexical/", "stage/files/", "stage/specs/", "self/lexical/", "self/files/"):
        while text.startswith(prefix):
            text = text[len(prefix) :]
    return text


def _resolve_root_file(root: Path, raw_file: str, *, glob_tail: bool = True) -> Path | None:
    cleaned = _clean_path(raw_file)
    if not cleaned:
        return None
    root_resolved = root.resolve()

    def _safe(candidate: Path) -> Path | None:
        try:
            resolved = candidate.resolve()
        except OSError:
            return None
        if not resolved.is_relative_to(root_resolved):
            return None
        return resolved if resolved.is_file() else None

    raw_path = Path(cleaned)
    if raw_path.is_absolute():
        hit = _safe(raw_path)
        if hit is not None:
            return hit
        try:
            cleaned = posix(raw_path.resolve(), root_resolved)
        except ValueError:
            return None

    normed = coverage_mod.norm(cleaned, root_resolved)
    candidates = [normed] if normed else []
    if cleaned and cleaned not in candidates:
        candidates.append(cleaned)

    for rel in candidates:
        for variant in (
            rel,
            f"{rel}.luau",
            f"{rel}.lua",
            f"{rel}.spec.luau",
            f"test/{rel}",
            f"test/{rel}.luau",
            f"test/{rel}.spec.luau",
        ):
            hit = _safe(root_resolved / variant)
            if hit is not None:
                return hit

    if glob_tail and normed:
        tail = normed.rsplit("/", 1)[-1]
        for suffix in ("", ".luau", ".lua", ".spec.luau"):
            pattern = f"**/{tail}{suffix}"
            matches = [m for m in sorted(root_resolved.glob(pattern)) if ".sert/" not in posix(m, root_resolved)]
            if len(matches) == 1 and (hit := _safe(matches[0])) is not None:
                return hit
    return None


def apply_inline_updates(root: Path, events: list[dict]) -> list[dict]:
    """Patch ``inlineSnapshot(...)`` calls in source files from runner snapshot events.

    Edits are deduplicated on ``(resolved_path, line, ordinal)`` and applied in
    descending byte-offset order per file so earlier edits stay aligned.
    """
    root = Path(root)
    grouped: dict[Path, dict[tuple[int, int], dict]] = {}
    for ev in events:
        if not isinstance(ev, dict) or ev.get("kind") != "inline":
            continue
        raw_file = ev.get("file")
        line = ev.get("line")
        ordinal = ev.get("ordinal", 1)
        if not isinstance(raw_file, str) or not isinstance(line, int) or not isinstance(ordinal, int):
            continue
        if line <= 0 or ordinal <= 0 or "actual" not in ev:
            continue
        target = _resolve_root_file(root, raw_file)
        if target is None:
            continue
        grouped.setdefault(target, {})[(line, ordinal)] = ev

    if not grouped:
        return []

    root_resolved = root.resolve()
    paths_ordered = sorted(grouped)
    sources_by_key: dict[str, str] = {}
    raw_by_path: dict[Path, tuple[str, bytes, str]] = {}
    for path in paths_ordered:
        rel_file = posix(path, root_resolved)
        source = path.read_bytes().decode("utf-8", errors="replace")
        raw_bytes = source.encode("utf-8")
        raw_by_path[path] = (rel_file, raw_bytes, source)
        sources_by_key[rel_file] = source

    ast_by_key = ouro_ast.analyze_batch(sources_by_key)

    records: list[dict] = []
    for path in paths_ordered:
        rel_file, raw_bytes, source = raw_by_path[path]
        ast_data = ast_by_key[rel_file]
        if not ast_data.get("ok", True):
            warn(f"snapshots: skipping inline update ({ouro_ast.format_diagnostics(rel_file, ast_data)})")
            continue

        calls_by_line: dict[int, list[list[dict]]] = {}
        for call in ast_data.get("inlineSnapshots") or ():
            if isinstance(call, dict) and isinstance(call.get("line"), int) and isinstance(call.get("args"), list):
                calls_by_line.setdefault(call["line"], []).append(call["args"])

        edits: list[tuple[int, int, bytes, dict]] = []
        for (line, ordinal), ev in grouped[path].items():
            line_calls = calls_by_line.get(line)
            if not line_calls or ordinal > len(line_calls):
                continue
            args = line_calls[ordinal - 1]
            if not args:
                continue

            actual = str(ev["actual"])
            previous = ev.get("previous")
            literal = format_luau_snapshot_literal(actual)

            if len(args) == 1:
                insert_at = int(args[0]["finish"])
                span = (insert_at, insert_at)
                replacement = f", {literal}".encode("utf-8")
                action = "created"
            else:
                arg2 = args[1]
                arg2_start = int(arg2["start"])
                arg2_end = int(arg2["finish"])
                span = (arg2_start, arg2_end)
                replacement = literal.encode("utf-8")
                arg2_is_nil = bool(arg2.get("isNil", False))
                action = "created" if previous is None or arg2_is_nil else "updated"

            record = {
                "kind": "inline",
                "file": rel_file,
                "line": line,
                "key_or_ordinal": ordinal,
                "previous": previous,
                "actual": actual,
                "action": action,
            }
            edits.append((span[0], span[1], replacement, record))

        if not edits:
            continue

        # Sort descending by (start, end) so earlier byte offsets remain untouched.
        edits.sort(key=lambda item: (item[0], item[1]), reverse=True)
        patched = raw_bytes
        last_start = len(patched) + 1
        for start, end, replacement, record in edits:
            if end > last_start:
                continue
            patched = patched[:start] + replacement + patched[end:]
            last_start = start
            records.append(record)

        if patched != raw_bytes:
            write_atomic(path, patched)

    records.sort(key=lambda r: (r["file"], r["line"], r["key_or_ordinal"]))
    return records


def spec_stem(file_path: str, root: Path | None = None) -> str:
    """Normalize a spec path to a safe, deterministic stem under ``test/__snapshots__/``."""
    cleaned = _clean_path(file_path)
    if root is not None:
        resolved_root = Path(root).resolve()
        try:
            p = Path(cleaned)
            if p.is_absolute():
                cleaned = posix(p.resolve(), resolved_root)
        except (OSError, ValueError):
            pass
    normed = coverage_mod.norm(cleaned, root) or cleaned
    normed = _clean_path(normed)
    for prefix in ("test/", "tests/"):
        if normed.startswith(prefix):
            normed = normed[len(prefix) :]
            break
    normed = _SPEC_SUFFIX_RE.sub("", normed)
    parts = [part for part in normed.split("/") if part and part not in (".", "..")]
    return "/".join(parts) if parts else "default"


def snapshot_path_for(root: Path, file_path: str) -> Path:
    stem = spec_stem(file_path, root)
    return Path(root) / "test" / "__snapshots__" / f"{stem}.snap"


def _scan_snap_tokens(text: str) -> list[tuple[str, str]]:
    """Minimal scanner for `.snap` files (`exports["k"] = <lit>` and legacy `snapshot "k" = <lit>`)."""
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in " \t\r\n\f\v":
            i += 1
            continue
        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            eq = _match_long_open(text, i + 2)
            if eq is not None:
                closer = "]" + ("=" * eq) + "]"
                end = text.find(closer, i + 2 + eq + 2)
                i = n if end == -1 else end + len(closer)
            else:
                nl = text.find("\n", i + 2)
                i = n if nl == -1 else nl + 1
            continue
        if ch in ('"', "'"):
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                elif text[j] == ch:
                    j += 1
                    break
                else:
                    j += 1
            tokens.append(("STRING", text[i:j]))
            i = j
            continue
        if ch == "[":
            eq = _match_long_open(text, i)
            if eq is not None:
                closer = "]" + ("=" * eq) + "]"
                end = text.find(closer, i + eq + 2)
                j = n if end == -1 else end + len(closer)
                tokens.append(("STRING", text[i:j]))
                i = j
                continue
            tokens.append(("OP", "["))
            i += 1
            continue
        if ch in ("]", "="):
            tokens.append(("OP", ch))
            i += 1
            continue
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            tokens.append(("IDENT", text[i:j]))
            i = j
            continue
        i += 1
    return tokens


def _parse_snap_file(path: Path) -> dict[str, str]:
    text = path.read_bytes().decode("utf-8", errors="replace")
    tokens = _scan_snap_tokens(text)
    entries: dict[str, str] = {}
    i = 0
    n = len(tokens)
    while i < n:
        kind, val = tokens[i]
        # `exports["key"] = <literal>` or `snapshot "key" = <literal>`
        if (
            kind == "IDENT"
            and val == "exports"
            and i + 5 < n
            and tokens[i + 1] == ("OP", "[")
            and tokens[i + 2][0] == "STRING"
            and tokens[i + 3] == ("OP", "]")
            and tokens[i + 4] == ("OP", "=")
            and tokens[i + 5][0] == "STRING"
        ):
            entries[_decode_luau_string_token(tokens[i + 2][1])] = _decode_luau_string_token(tokens[i + 5][1])
            i += 6
            continue
        if (
            kind == "IDENT"
            and val == "snapshot"
            and i + 3 < n
            and tokens[i + 1][0] == "STRING"
            and tokens[i + 2] == ("OP", "=")
            and tokens[i + 3][0] == "STRING"
        ):
            entries[_decode_luau_string_token(tokens[i + 1][1])] = _decode_luau_string_token(tokens[i + 3][1])
            i += 4
            continue
        i += 1
    return entries


def _render_snap_file(entries: dict[str, str]) -> str:
    lines = ["-- sert snapshot v1", ""]
    for key in sorted(entries):
        key_lit = luau_string(key)
        val_lit = format_luau_snapshot_literal(entries[key])
        lines.append(f"exports[{key_lit}] = {val_lit}")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def load_file_snapshots(root: Path) -> dict[str, dict[str, str]]:
    """Load all ``test/__snapshots__/**/*.snap`` files keyed by spec stem."""
    root = Path(root)
    snap_root = root / "test" / "__snapshots__"
    if not snap_root.is_dir():
        return {}
    result: dict[str, dict[str, str]] = {}
    for snap_file in sorted(snap_root.rglob("*.snap")):
        if not snap_file.is_file():
            continue
        rel = posix(snap_file, snap_root)
        stem = rel[:-5] if rel.endswith(".snap") else rel
        result[stem] = _parse_snap_file(snap_file)
    return result


def apply_file_updates(
    root: Path,
    events: list[dict],
    prune: set[tuple[str, str]] | None = None,
) -> list[dict]:
    """Create, update, or prune ``test/__snapshots__/<spec_stem>.snap`` entries."""
    root = Path(root)
    existing = load_file_snapshots(root)
    updated: dict[str, dict[str, str]] = {stem: dict(entries) for stem, entries in existing.items()}
    records: list[dict] = []
    touched_stems: set[str] = set()

    for ev in events:
        if not isinstance(ev, dict) or ev.get("kind") != "file":
            continue
        raw_file = ev.get("file")
        key = ev.get("key")
        if not isinstance(raw_file, str) or not isinstance(key, str) or "actual" not in ev:
            continue
        stem = spec_stem(raw_file, root)
        bucket = updated.setdefault(stem, {})
        actual = str(ev["actual"])
        previous = bucket.get(key, ev.get("previous"))
        action = "created" if key not in bucket and ev.get("previous") is None else "updated"
        bucket[key] = actual
        touched_stems.add(stem)
        records.append(
            {
                "kind": "file",
                "file": stem,
                "line": ev.get("line", 0),
                "key_or_ordinal": key,
                "previous": previous,
                "actual": actual,
                "action": action,
            }
        )

    if prune:
        normalized_prune: set[tuple[str, str]] = set()
        for raw_spec, snap_key in prune:
            normalized_prune.add((raw_spec, snap_key))
            normalized_prune.add((spec_stem(raw_spec, root), snap_key))
        for stem in sorted(updated):
            bucket = updated[stem]
            for snap_key in sorted(list(bucket)):
                if (stem, snap_key) in normalized_prune:
                    prev_val = bucket.pop(snap_key)
                    touched_stems.add(stem)
                    records.append(
                        {
                            "kind": "file",
                            "file": stem,
                            "line": 0,
                            "key_or_ordinal": snap_key,
                            "previous": prev_val,
                            "actual": None,
                            "action": "pruned",
                        }
                    )

    snap_root = root / "test" / "__snapshots__"
    for stem in sorted(touched_stems):
        snap_file = snap_root / f"{stem}.snap"
        bucket = updated.get(stem, {})
        if not bucket:
            if snap_file.exists():
                snap_file.unlink()
            continue
        write_atomic(snap_file, _render_snap_file(bucket).encode("utf-8"))

    return records
