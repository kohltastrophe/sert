"""Declarative Luau code-standard rules (`[lint.rules]`, `[[lint.rule]]`) and Rojo project drift (`[[lint.rojo_drift]]`)."""

from __future__ import annotations

import json
from pathlib import Path
import re
from typing import Any

from . import config as config_mod, coverage as coverage_mod, ouro_ast
from .util import SertError, as_list, expand_globs, posix

_VALID_MODES = frozenset({"code", "code_and_strings", "raw"})


def is_configured(cfg: config_mod.Config) -> bool:
    rules_tbl = cfg.get("lint.rules")
    custom_rules = cfg.get("lint.rule")
    drift_rules = cfg.get("lint.rojo_drift")
    has_builtin = isinstance(rules_tbl, dict) and any(
        bool(rules_tbl.get(k)) for k in ("strict_header", "annotate_functions", "prefer_const", "legacy_globals")
    )
    return has_builtin or bool(custom_rules) or bool(drift_rules)


def _strip_dot_slash(path: str) -> str:
    norm = path.replace("\\", "/")
    while norm.startswith("./"):
        norm = norm[2:]
    return norm


def _match_any(rel: str, patterns: list[str]) -> bool:
    norm_rel = _strip_dot_slash(rel)
    for pat in patterns:
        norm = _strip_dot_slash(pat)
        if not norm:
            continue
        if coverage_mod._matches_pattern(norm_rel, norm):
            return True
    return False


def _gather_luau_files(root: Path, globs: list[str], ignores: list[str], scope_files: list[str] | None) -> list[str]:
    out: list[str] = []
    if scope_files is not None:
        for raw_item in scope_files:
            rel = _strip_dot_slash(raw_item)
            p = root / rel
            if p.is_file() and p.suffix == ".luau":
                out.append(posix(p, root))
            elif p.is_dir():
                out.extend(posix(c, root) for c in sorted(p.rglob("*.luau")))
    else:
        raw = [posix(p, root) for p in expand_globs(root, globs)]
        for rel in raw:
            p = root / rel
            if p.is_file() and p.suffix == ".luau":
                out.append(rel)
            elif p.is_dir():
                out.extend(posix(c, root) for c in sorted(p.rglob("*.luau")))
    filtered: list[str] = []
    for rel in sorted(dict.fromkeys(out)):
        if ignores and _match_any(rel, ignores):
            continue
        filtered.append(rel)
    return filtered


def _compile_rule(root: Path, entry: dict[str, Any], index: int) -> dict[str, Any]:
    name = str(entry.get("name") or f"rule-{index}")
    mode = str(entry.get("mode") or "code")
    if mode not in _VALID_MODES:
        raise SertError(f"[lint.rule #{index}] ({name}): unknown mode {mode!r} (expected code, code_and_strings, or raw)")
    raw_pat = entry.get("pattern")
    pat_file = entry.get("patterns_file")
    if raw_pat and pat_file:
        raise SertError(f"[lint.rule #{index}] ({name}): set either `pattern` or `patterns_file`, not both")
    if pat_file:
        fp = root / str(pat_file)
        if not fp.is_file():
            raise SertError(f"[lint.rule #{index}] ({name}): patterns_file not found: {pat_file}")
        tokens = [
            ln.strip()
            for ln in fp.read_text(encoding="utf-8", errors="replace").splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        ]
        if not tokens:
            regex = None
        else:
            joined = "|".join(re.escape(t) for t in tokens)
            if entry.get("member_access", True):
                regex = re.compile(rf"(?:[.:]\s*(?:{joined})\b|\b(?:{joined})\s*=(?!=))")
            else:
                regex = re.compile(rf"\b(?:{joined})\b")
    elif raw_pat:
        try:
            regex = re.compile(str(raw_pat))
        except re.error as err:
            raise SertError(f"[lint.rule #{index}] ({name}): invalid regex {raw_pat!r}: {err}") from err
    else:
        raise SertError(f"[lint.rule #{index}] ({name}): missing `pattern` or `patterns_file`")
    exempt = None
    if raw_ex := entry.get("exempt_line"):
        try:
            exempt = re.compile(str(raw_ex))
        except re.error as err:
            raise SertError(f"[lint.rule #{index}] ({name}): invalid exempt_line regex {raw_ex!r}: {err}") from err
    return {
        "name": name,
        "mode": mode,
        "regex": regex,
        "exempt": exempt,
        "message": str(entry.get("message") or f"disallowed pattern matched ({name})"),
        "paths": [str(p) for p in as_list(entry.get("paths"))],
        "exclude": [str(p) for p in as_list(entry.get("exclude"))],
        "allow_in": [str(p) for p in as_list(entry.get("allow_in"))],
    }


def _load_rojo_json(path: Path, rel: str, label: str, diags: list[dict[str, Any]]) -> dict[str, Any] | None:
    if not path.is_file():
        diags.append({"check": "rules", "file": rel, "line": None, "severity": "error", "code": "rojo_drift", "message": f"rojo_drift ({label}): missing project file {rel}"})
        return None
    try:
        doc = json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, json.JSONDecodeError) as err:
        diags.append({"check": "rules", "file": rel, "line": None, "severity": "error", "code": "rojo_drift", "message": f"rojo_drift ({label}): invalid JSON in {rel}: {err}"})
        return None
    if not isinstance(doc, dict):
        diags.append({"check": "rules", "file": rel, "line": None, "severity": "error", "code": "rojo_drift", "message": f"rojo_drift ({label}): project root in {rel} must be a JSON object"})
        return None
    return doc


def _check_rojo_drift(root: Path, entries: list[dict[str, Any]]) -> list[dict[str, Any]]:
    diags: list[dict[str, Any]] = []
    for idx, entry in enumerate(entries, 1):
        base_rel = str(entry.get("base") or "")
        target_rel = str(entry.get("target") or "")
        label = str(entry.get("name") or f"{base_rel} vs {target_rel}")
        ignore_keys = set(str(k) for k in as_list(entry.get("ignore_keys")))
        if not base_rel or not target_rel:
            raise SertError(f"[lint.rojo_drift #{idx}]: both `base` and `target` are required")
        base_doc = _load_rojo_json(root / base_rel, base_rel, label, diags)
        target_doc = _load_rojo_json(root / target_rel, target_rel, label, diags)
        if base_doc is None or target_doc is None:
            continue
        for key, bval in base_doc.items():
            if key in ("name", "tree") or key in ignore_keys:
                continue
            if target_doc.get(key) != bval:
                diags.append({
                    "check": "rules",
                    "file": target_rel,
                    "line": None,
                    "severity": "error",
                    "code": "rojo_drift",
                    "message": f"rojo_drift ({label}): top-level key {key!r} differs from {base_rel}",
                })

        def walk(bnode: Any, tnode: Any, path: str) -> None:
            if not isinstance(bnode, dict):
                return
            if not isinstance(tnode, dict):
                diags.append({
                    "check": "rules",
                    "file": target_rel,
                    "line": None,
                    "severity": "error",
                    "code": "rojo_drift",
                    "message": f"rojo_drift ({label}): node {path or 'tree'} in {target_rel} must be an object matching {base_rel}",
                })
                return
            for k, bv in bnode.items():
                if k.startswith("$"):
                    if k in ignore_keys:
                        continue
                    if tnode.get(k) != bv:
                        diags.append({
                            "check": "rules",
                            "file": target_rel,
                            "line": None,
                            "severity": "error",
                            "code": "rojo_drift",
                            "message": f"rojo_drift ({label}): node {path or 'tree'} key {k!r} differs from {base_rel} (expected {bv!r}, got {tnode.get(k)!r})",
                        })
                elif isinstance(bv, dict):
                    sub = f"{path}.{k}" if path else k
                    if k not in tnode:
                        diags.append({
                            "check": "rules",
                            "file": target_rel,
                            "line": None,
                            "severity": "error",
                            "code": "rojo_drift",
                            "message": f"rojo_drift ({label}): node {sub} present in {base_rel} is missing from {target_rel}",
                        })
                    else:
                        walk(bv, tnode[k], sub)

        walk(base_doc.get("tree"), target_doc.get("tree"), "")
    return diags


def run_rules(cfg: config_mod.Config, *, scope_files: list[str] | None = None, default_ignores: list[str] | None = None) -> list[dict[str, Any]]:
    diags: list[dict[str, Any]] = []
    root = cfg.root

    drift_entries = [e for e in as_list(cfg.get("lint.rojo_drift")) if isinstance(e, dict)]
    if drift_entries:
        diags.extend(_check_rojo_drift(root, drift_entries))

    rules_tbl = cfg.get("lint.rules") if isinstance(cfg.get("lint.rules"), dict) else {}
    raw_custom = [e for e in as_list(cfg.get("lint.rule")) if isinstance(e, dict)]
    compiled_custom = [_compile_rule(root, e, i) for i, e in enumerate(raw_custom, 1)]

    builtin_any = any(bool(rules_tbl.get(k)) for k in ("strict_header", "annotate_functions", "prefer_const", "legacy_globals"))
    if not builtin_any and not compiled_custom:
        return diags

    default_lint_paths = [str(p) for p in as_list(cfg.get("lint.paths"))] or [d for d in ("src", "test", "tests") if (root / d).exists()]
    builtin_paths = [str(p) for p in as_list(rules_tbl.get("paths"))] or default_lint_paths
    builtin_excl = [str(p) for p in as_list(rules_tbl.get("exclude"))]

    all_globs = list(dict.fromkeys([*(builtin_paths if builtin_any else ()), *(p for r in compiled_custom for p in (r["paths"] or default_lint_paths))]))
    base_ignores = list(dict.fromkeys(default_ignores or [".sert/**"]))
    files = _gather_luau_files(root, all_globs, base_ignores, scope_files)
    if not files:
        return diags

    sources = {rel: (root / rel).read_text(encoding="utf-8", errors="replace") for rel in files}
    ast_by_file = ouro_ast.extract_batch("rules", sources)

    for rel in files:
        info = ast_by_file.get(rel) or {}
        raw_src = sources[rel]
        parsed_ok = info.get("ok") is not False
        if not parsed_ok:
            first_line = None
            raw_diags = info.get("diagnostics") or []
            if raw_diags and isinstance(raw_diags[0], dict) and isinstance(raw_diags[0].get("line"), int):
                first_line = int(raw_diags[0]["line"])
            diags.append({
                "check": "rules",
                "file": rel,
                "line": first_line,
                "severity": "error",
                "code": "parse_error",
                "message": ouro_ast.format_diagnostics(rel, info),
            })

        in_builtin_scope = builtin_any and (scope_files is not None or _match_any(rel, builtin_paths)) and not (builtin_excl and _match_any(rel, builtin_excl))
        if parsed_ok and in_builtin_scope:
            if rules_tbl.get("strict_header"):
                if info.get("headerMode") != "strict":
                    diags.append({"check": "rules", "file": rel, "line": 1, "severity": "error", "code": "strict_header", "message": "file must start with `--!strict`"})
                for ld in info.get("looseDirectives") or []:
                    diags.append({"check": "rules", "file": rel, "line": int(ld["line"]), "severity": "error", "code": "strict_header", "message": f"disallowed directive `--!{ld['mode']}`"})
            if rules_tbl.get("annotate_functions"):
                for fn in info.get("unannotatedFns") or []:
                    missing = ", ".join(str(m) for m in (fn.get("missing") or []))
                    diags.append({"check": "rules", "file": rel, "line": int(fn["line"]), "severity": "error", "code": "annotate_functions", "message": f"function `{fn['name']}` missing type annotation(s): {missing}"})
            if rules_tbl.get("prefer_const"):
                for item in info.get("preferConst") or []:
                    diags.append({"check": "rules", "file": rel, "line": int(item["line"]), "severity": "error", "code": "prefer_const", "message": f"`local {item['name']}` is never reassigned; use `const`"})
            if rules_tbl.get("legacy_globals"):
                for item in info.get("legacyGlobals") or []:
                    diags.append({"check": "rules", "file": rel, "line": int(item["line"]), "severity": "error", "code": "legacy_globals", "message": f"legacy global `{item['name']}()` is disallowed; use `task.*` / `os.clock()` / `DateTime`"})

        raw_lines = raw_src.splitlines()
        no_comments = info.get("noComments")
        no_comments_or_strings = info.get("noCommentsOrStrings")
        views: dict[str, list[str] | None] = {
            "raw": raw_lines,
            "code_and_strings": str(no_comments).splitlines() if (parsed_ok and no_comments is not None) else None,
            "code": str(no_comments_or_strings).splitlines() if (parsed_ok and no_comments_or_strings is not None) else None,
        }
        for rule in compiled_custom:
            if rule["regex"] is None:
                continue
            rule_paths = rule["paths"] or ([] if scope_files is not None else default_lint_paths)
            if rule_paths and not _match_any(rel, rule_paths):
                continue
            if rule["exclude"] and _match_any(rel, rule["exclude"]):
                continue
            if rule["allow_in"] and _match_any(rel, rule["allow_in"]):
                continue
            lines = views[rule["mode"]]
            if lines is None:
                continue
            for lineno, line_text in enumerate(lines, 1):
                if m := rule["regex"].search(line_text):
                    raw_line = raw_lines[lineno - 1] if lineno - 1 < len(raw_lines) else line_text
                    if rule["exempt"] is not None and rule["exempt"].search(raw_line):
                        continue
                    diags.append({
                        "check": "rules",
                        "file": rel,
                        "line": lineno,
                        "severity": "error",
                        "code": rule["name"],
                        "message": f"{rule['message']} ({m.group(0).strip()})",
                    })
    return diags
