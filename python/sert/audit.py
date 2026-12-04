"""Anti-reward-hacking quality audit and uncovered export radar for sert."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import io
import math
import os
from pathlib import Path
import re
import sys

from sert import agent
from sert import config as config_mod
from sert import coverage as coverage_mod
from sert import graph as graph_mod
from sert import markers as markers_mod
from sert import ouro_ast
from sert import run as run_mod
from sert import util

_REMOTE_EVENT_TOKENS = frozenset({"fuzzRemote", "remotePayload", "FireServer", "OnServerEvent"})
_REMOTE_INVOKE_TOKENS = frozenset({"fuzzRemote", "remotePayload", "InvokeServer", "OnServerInvoke"})
_REMOTE_COVER_TOKENS = _REMOTE_EVENT_TOKENS | _REMOTE_INVOKE_TOKENS
_GENERIC_NAMES = frozenset({"remote", "event", "func", "function", "rf", "re", "self", "script", "remotes"})
_EXPORT_LINE_RE = re.compile(r"^(.*?)(?::L\d+-L\d+)?$")


@dataclass(slots=True)
class ExportSpan:
    """Source span of an exported Luau module function."""

    name: str
    file: str
    start_line: int
    end_line: int

    @property
    def span(self) -> str:
        return f"{self.file}:L{self.start_line}-L{self.end_line}"

    def to_dict(self) -> dict[str, object]:
        return {
            "name": self.name,
            "file": self.file,
            "start_line": self.start_line,
            "end_line": self.end_line,
            "span": self.span,
        }


def _to_path(item: Path | str, root: Path) -> Path:
    p = item if isinstance(item, Path) else Path(item)
    return p if p.is_absolute() else (root / p)


def _slice_utf8(raw: bytes, start: int, finish: int) -> str:
    return raw[start:finish].decode("utf-8", errors="replace").strip()


def scan_spec_tautologies(spec_files: list[Path | str], root: Path) -> list[dict]:
    """Statically scan spec files for tautological assertions using Ouro AST."""
    sources: dict[str, str] = {}
    raw_by_rel: dict[str, bytes] = {}
    ordered_rels: list[str] = []
    for raw in spec_files:
        path = _to_path(raw, root)
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        rel = util.posix(path, root)
        if rel not in sources:
            sources[rel] = text
            raw_by_rel[rel] = text.encode("utf-8")
            ordered_rels.append(rel)

    if not sources:
        return []

    ast_by_rel = ouro_ast.analyze_batch(sources)
    findings: list[dict] = []
    for rel in ordered_rels:
        raw_bytes = raw_by_rel[rel]
        ast_data = ast_by_rel[rel]
        for item in ast_data.get("tautologies") or ():
            kind = str(item.get("kind", ""))
            line = int(item.get("line", 0))
            call_label = str(item.get("call", "assert"))
            if kind == "tautology-eq":
                lhs = _slice_utf8(raw_bytes, int(item["lhsStart"]), int(item["lhsFinish"]))
                rhs = _slice_utf8(raw_bytes, int(item["rhsStart"]), int(item["rhsFinish"]))
                msg = f"tautological {call_label}({lhs}, {rhs}) compares equivalent values"
            elif kind == "tautology-ok":
                lit = _slice_utf8(raw_bytes, int(item["lhsStart"]), int(item["lhsFinish"]))
                msg = f"tautological {call_label}({lit}) always passes"
            elif kind == "tautology-does-not-throw":
                msg = f"tautological {call_label}(function() end) has an empty body"
            elif kind == "tautology-ne-nil":
                lhs = _slice_utf8(raw_bytes, int(item["lhsStart"]), int(item["lhsFinish"]))
                rhs = _slice_utf8(raw_bytes, int(item["rhsStart"]), int(item["rhsFinish"]))
                msg = f"tautological {call_label}({lhs}, {rhs}) checks literal non-nil against nil"
            else:
                continue
            findings.append({"file": rel, "line": line, "kind": kind, "message": msg})
    return findings


def _collect_source_files(root: Path, cfg, *, diff_files: set[str] | None = None) -> list[Path]:
    cov_table = config_mod.section_table(cfg, "coverage")
    spec_set = {_to_path(p, root).resolve() for p in graph_mod.discover_specs(root, cfg)}
    include_dirs = list(util.as_list(cov_table.get("include")) or ["src"])
    exclude = list(util.as_list(cov_table.get("exclude")))

    found: list[Path] = []
    seen: set[Path] = set()
    for pat in include_dirs:
        base = root / pat
        candidates = [base] if base.is_file() else sorted(base.rglob("*.luau")) if base.is_dir() else sorted(root.glob(pat))
        for path in candidates:
            if path.suffix != ".luau" or not path.is_file():
                continue
            resolved = path.resolve()
            if resolved in seen or resolved in spec_set:
                continue
            rel = util.posix(path, root)
            if exclude and not coverage_mod.chosen_files({rel: {}}, include_dirs, exclude):
                continue
            if diff_files is not None and rel not in diff_files:
                continue
            seen.add(resolved)
            found.append(path)
    return found


def _spec_coverage_index(root: Path, cfg) -> list[dict]:
    index: list[dict] = []
    spec_files: list[Path] = [_to_path(p, root) for p in graph_mod.discover_specs(root, cfg)]
    studio_cfg = cfg.get("studio") if hasattr(cfg, "get") else (cfg.get("studio") if isinstance(cfg, dict) else None)
    if isinstance(studio_cfg, dict) and studio_cfg.get("specs"):
        for raw_pat in util.as_list(studio_cfg["specs"]):
            for path in util.expand_globs(root, [raw_pat]):
                resolved = _to_path(path, root)
                if resolved.is_file() and resolved not in spec_files:
                    spec_files.append(resolved)

    sources: dict[str, str] = {}
    ordered_paths: list[tuple[Path, str]] = []
    for path in spec_files:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        rel = util.posix(path, root)
        if rel not in sources:
            sources[rel] = text
            ordered_paths.append((path, rel))

    if not sources:
        return []

    ast_by_rel = ouro_ast.analyze_batch(sources)
    for path, rel in ordered_paths:
        spec_meta = ast_by_rel[rel].get("specIndex") or {}
        idents = {str(x) for x in (spec_meta.get("idents") or ())}
        strings = {str(x) for x in (spec_meta.get("strings") or ())}
        req_stems = {str(x) for x in (spec_meta.get("reqStems") or ())}
        has_fuzz = ("fuzzRemote" in idents) or ("remotePayload" in idents)
        has_event_api = has_fuzz or bool(idents & _REMOTE_EVENT_TOKENS)
        has_invoke_api = has_fuzz or bool(idents & _REMOTE_INVOKE_TOKENS)
        has_remote_api = has_event_api or has_invoke_api
        index.append(
            {
                "path": path,
                "stem": path.stem.removesuffix(".spec").lower(),
                "idents": idents,
                "idents_lower": {s.lower() for s in idents},
                "strings_lower": {s.lower() for s in strings},
                "has_fuzz": has_fuzz,
                "has_event_api": has_event_api,
                "has_invoke_api": has_invoke_api,
                "has_remote_api": has_remote_api,
                "req_stems": req_stems,
            }
        )
    return index


def _is_remote_covered(binding: dict, spec_index: list[dict], src_stem: str, *, handler_count: int = 1) -> bool:
    remote_low = binding["remote"].lower()
    handler_low = binding["handler"].lower()
    src_low = src_stem.lower()
    candidates: list[str] = []
    if remote_low and remote_low not in _GENERIC_NAMES:
        candidates.append(remote_low)
    if handler_low and handler_low not in _GENERIC_NAMES:
        candidates.append(handler_low)

    kind_flag = "has_event_api" if binding.get("kind") == "OnServerEvent" else "has_invoke_api"
    for spec in spec_index:
        if not spec.get(kind_flag, spec["has_remote_api"]):
            continue
        if candidates and any(c in spec["idents_lower"] or any(c in s for s in spec["strings_lower"]) for c in candidates):
            return True
        if (handler_count <= 1 or not candidates) and (
            src_low in spec["req_stems"] or src_low == spec["stem"] or src_low in spec["idents_lower"]
        ):
            return True
    return False


def scan_remote_handlers(root: Path, cfg, *, diff_files: set[str] | None = None) -> list[dict]:
    """Find `.OnServerEvent:Connect` / `.OnServerInvoke` handlers without fuzz/test coverage."""
    src_files = _collect_source_files(root, cfg, diff_files=diff_files)
    spec_index = _spec_coverage_index(root, cfg)
    sources: dict[str, str] = {}
    ordered: list[tuple[Path, str]] = []
    for path in src_files:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        rel = util.posix(path, root)
        if rel not in sources:
            sources[rel] = text
            ordered.append((path, rel))
    if not sources:
        return []

    ast_by_rel = ouro_ast.analyze_batch(sources)
    findings: list[dict] = []
    for path, rel in ordered:
        raw_remotes = ast_by_rel[rel].get("remotes") or ()
        bindings = [
            {
                "file": rel,
                "line": int(item.get("line", 0)),
                "kind": str(item.get("kind", "")),
                "remote": str(item.get("remote", "")),
                "handler": str(item.get("handler", "")),
            }
            for item in raw_remotes
            if isinstance(item, dict)
        ]
        for binding in bindings:
            if not _is_remote_covered(binding, spec_index, path.stem, handler_count=len(bindings)):
                label = binding["remote"] or binding["kind"]
                findings.append(
                    {
                        "file": rel,
                        "line": binding["line"],
                        "kind": "unfuzzed-remote",
                        "remote": binding["remote"],
                        "handler": binding["handler"],
                        "message": (
                            f"unfuzzed {binding['kind']} handler for '{label}' "
                            "(add sert.roblox.fuzzRemote / sert.gen.remotePayload coverage or pass --allow-unfuzzed-remotes)"
                        ),
                    }
                )
    return findings


def _extract_module_exports(
    source: str,
    rel_path: str,
    *,
    ast_data: dict[str, object] | None = None,
) -> list[ExportSpan]:
    """Identify exported `M.foo` / `return { foo = ... }` functions and their Lx-Ly line spans via Ouro AST."""
    data = ast_data if ast_data is not None else ouro_ast.analyze_one(source, file_path=rel_path)
    raw_exports = data.get("exports")
    if not isinstance(raw_exports, list):
        return []
    exports: list[ExportSpan] = []
    for item in raw_exports:
        if isinstance(item, dict):
            exports.append(
                ExportSpan(
                    str(item["name"]),
                    rel_path,
                    int(item["startLine"]),
                    int(item["endLine"]),
                )
            )
    return exports


def find_uncovered_exports(
    root: Path,
    cfg,
    coverage_files: dict[str, dict[int, bool]] | None,
    *,
    diff_files: set[str] | None = None,
    fn_hits: dict[str, dict[int, bool]] | None = None,
) -> list[ExportSpan]:
    """Return exported `src/` functions with zero covered body hits in `coverage_files`."""
    if coverage_files is None:
        return []
    src_files = _collect_source_files(root, cfg, diff_files=diff_files)
    sources: dict[str, str] = {}
    ordered: list[str] = []
    for path in src_files:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        rel = util.posix(path, root)
        if rel not in sources:
            sources[rel] = text
            ordered.append(rel)
    if not sources:
        return []

    ast_by_rel = ouro_ast.analyze_batch(sources)
    uncovered: list[ExportSpan] = []
    for rel in ordered:
        exports = _extract_module_exports(sources[rel], rel, ast_data=ast_by_rel[rel])
        if not exports:
            continue
        hits_map = coverage_files.get(rel)
        fn_map = fn_hits.get(rel) if fn_hits is not None else None
        if hits_map is None:
            uncovered.extend(exports)
            continue
        for exp in exports:
            if exp.start_line == exp.end_line and fn_map is not None and exp.start_line in fn_map:
                if not fn_map[exp.start_line]:
                    uncovered.append(exp)
                continue
            interior = [ln for ln in hits_map if exp.start_line < ln < exp.end_line]
            span_lines = interior if interior else [ln for ln in hits_map if exp.start_line <= ln <= exp.end_line]
            if not span_lines:
                # No lines inside an empty function: only treat as uncovered if no lines at all hit
                start_hit = hits_map.get(exp.start_line)
                if start_hit is False:
                    uncovered.append(exp)
                continue
            if not any(bool(hits_map[ln]) for ln in span_lines):
                uncovered.append(exp)
    return uncovered


def _load_recent_telemetry(root: Path) -> dict | None:
    path = root / run_mod.LAST_TELEMETRY_REL
    if not path.is_file():
        return None
    data = util.load_json(path)
    return data if isinstance(data, dict) else None


def _resolve_telemetry(
    root: Path,
    cfg,
    *,
    specs: list[Path] | None,
    run_output: str | None,
    run_result,
    parsed_list: list[markers_mod.Parsed] | None,
    skip_run: bool,
) -> tuple[dict, str | None]:
    if run_output is not None:
        parsed = markers_mod.parse(run_output)
        res = run_mod.RunResult(status=0, entries=[], tests=parsed.tests)
        return run_mod._collect_telemetry(res, [parsed]), None

    if parsed_list is not None:
        res = run_result if run_result is not None else run_mod.RunResult(status=0, entries=[], tests=[])
        return run_mod._collect_telemetry(res, parsed_list), None

    if skip_run:
        recent = _load_recent_telemetry(root)
        if recent is not None:
            return recent, None
        return {
            "skippedByReason": {reason: 0 for reason in markers_mod.SKIP_REASONS},
            "zeroAssertionTests": [],
            "tautologies": [],
            "vacuousProperties": [],
        }, None

    spec_arg = [str(p) for p in specs] if specs is not None else []
    run_args = run_mod.make_run_args(specs=spec_arg, coverage=True, root=str(root))
    out_buf, err_buf = io.StringIO(), io.StringIO()
    try:
        exit_code, result, parsed = run_mod.execute_run(run_args, root, cfg, out=out_buf, err=err_buf)
    except util.SertError as err:
        recent = _load_recent_telemetry(root)
        if recent is not None:
            return recent, None
        return {
            "skippedByReason": {reason: 0 for reason in markers_mod.SKIP_REASONS},
            "zeroAssertionTests": [],
            "tautologies": [],
            "vacuousProperties": [],
        }, str(err)

    telemetry = run_mod._collect_telemetry(result, parsed)
    run_err = None
    if exit_code != 0 and not (parsed and any(p.done or p.verdicts for p in parsed)):
        detail = (err_buf.getvalue() or out_buf.getvalue()).strip()
        run_err = detail or f"headless spec run exited with status {exit_code}"
    return telemetry, run_err


def run_audit(
    root: Path | None = None,
    cfg=None,
    *,
    diff: str | None = None,
    allow_unfuzzed_remotes: bool = False,
    strict: bool = False,
    run_output: str | None = None,
    run_result=None,
    parsed_list: list[markers_mod.Parsed] | None = None,
    coverage_file: str | Path | None = None,
    specs: list[Path] | None = None,
    skip_run: bool = False,
    diff_lines: dict[str, set[int]] | None = None,
    cov_files: dict[str, dict[int, int]] | None = None,
    dep_graph=None,
) -> tuple[int, dict]:
    """Execute static and runtime reward-hacking checks and return `(exit_code, report)`."""
    if root is None:
        root = getattr(cfg, "root", None) if cfg is not None else config_mod.find_root(None)
    root = Path(root)
    if cfg is None:
        cfg = config_mod.load(root)

    resolved_diff_lines: dict[str, set[int]] | None = None
    diff_files: set[str] | None = None
    if diff is not None:
        resolved_diff_lines = coverage_mod.git_diff_lines(root, diff) if diff_lines is None else diff_lines
        diff_files = set(resolved_diff_lines)

    all_specs: list[Path] = [_to_path(p, root) for p in (specs if specs is not None else graph_mod.discover_specs(root, cfg))]
    if diff_files is not None:
        all_spec_rels = [util.posix(p, root) for p in all_specs]
        if specs is not None:
            impacted_set = set(all_spec_rels) | diff_files
        else:
            impacted_rels = graph_mod.affected_specs_for_files(
                root,
                cfg,
                diff_files,
                diff_lines=resolved_diff_lines,
                all_specs=all_spec_rels,
                dep_graph=dep_graph,
            )
            impacted_set = set(impacted_rels) | diff_files
        target_specs = [p for p in all_specs if util.posix(p, root) in impacted_set]
    else:
        target_specs = all_specs

    static_tautologies = scan_spec_tautologies(target_specs, root)
    unfuzzed_remotes = [] if allow_unfuzzed_remotes else scan_remote_handlers(root, cfg, diff_files=diff_files)

    telemetry, run_error = _resolve_telemetry(
        root,
        cfg,
        specs=target_specs if diff is not None and target_specs else (specs if specs is not None else None),
        run_output=run_output,
        run_result=run_result,
        parsed_list=parsed_list,
        skip_run=skip_run,
    )

    cov_path = coverage_mod.output_path(cfg, root, coverage_file)
    resolved_cov = cov_files if cov_files is not None else (coverage_mod.parse(cov_path, root=root) if cov_path.is_file() else None)
    resolved_fn_hits = coverage_mod.parse_function_hits(cov_path, root=root) if cov_path.is_file() else None
    uncovered_exports = find_uncovered_exports(
        root, cfg, resolved_cov, diff_files=diff_files, fn_hits=resolved_fn_hits
    )

    zero_assertions = list(telemetry.get("zeroAssertionTests") or [])
    runtime_tautologies = list(telemetry.get("tautologies") or [])
    vacuous_props = list(telemetry.get("vacuousProperties") or [])
    skipped_by_reason = dict(telemetry.get("skippedByReason") or {})

    combined_tautologies = list(static_tautologies)
    seen_taut = {(str(t.get("file", "")), t.get("line"), str(t.get("message", ""))) for t in combined_tautologies}
    for rt in runtime_tautologies:
        entry = {
            "file": str(rt.get("file", "")),
            "line": rt.get("line", 0),
            "kind": str(rt.get("kind", "runtime-tautology")),
            "message": str(rt.get("message") or f"runtime tautology ({rt.get('kind', 'assertion')}) in {rt.get('test', '?')}"),
        }
        key = (entry["file"], entry["line"], entry["message"])
        if key not in seen_taut:
            seen_taut.add(key)
            combined_tautologies.append(entry)

    issues: list[dict] = []
    for vp in vacuous_props:
        issues.append(
            {
                "file": str(vp.get("file", "")),
                "line": vp.get("line") or 0,
                "kind": "vacuous-property",
                "message": f"vacuous property '{vp.get('name', '?')}': {vp.get('message', 'discarded cases')}",
            }
        )
    for rem in unfuzzed_remotes:
        issues.append(rem)
    if run_error:
        issues.append({"file": "", "line": 0, "kind": "runner-error", "message": run_error})
    explicit_skips = int(skipped_by_reason.get("explicit", 0) or 0) if strict else 0
    if strict:
        for exp in uncovered_exports:
            issues.append(
                {
                    "file": exp.file,
                    "line": exp.start_line,
                    "kind": "uncovered-export",
                    "message": f"uncovered export {exp.name} ({exp.span})",
                }
            )
        if explicit_skips > 0:
            issues.append(
                {
                    "file": "",
                    "line": 0,
                    "kind": "explicit-skip",
                    "message": f"{explicit_skips} explicit skipped test(s) (sert.test.skip) under --strict",
                }
            )

    reward_hack_count = len(zero_assertions) + len(combined_tautologies) + len(vacuous_props) + len(unfuzzed_remotes)
    fail_count = (
        reward_hack_count
        + (len(uncovered_exports) if strict else 0)
        + (1 if explicit_skips > 0 else 0)
        + (1 if run_error else 0)
    )
    exit_code = 1 if fail_count > 0 else 0

    report = {
        "zero_assertion_tests": zero_assertions,
        "tautologies": combined_tautologies,
        "vacuous_properties": vacuous_props,
        "unfuzzed_remotes": unfuzzed_remotes,
        "uncovered_exports": [exp.to_dict() for exp in uncovered_exports],
        "stale_snapshots": [],
        "issues": issues,
        "skipped_by_reason": skipped_by_reason,
        "strict": strict,
        "diff": diff,
    }
    return exit_code, report


def _render_audit_human(report: dict, exit_code: int) -> str:
    lines: list[str] = []
    for name in report.get("zero_assertion_tests", ()):
        lines.append(f"FAIL zero-assertion test (missing {{ smoke = true }}): {name}")
    for taut in report.get("tautologies", ()):
        lines.append(f"FAIL tautology {taut.get('file', '?')}:{taut.get('line', 0)}: {taut.get('message', '')}")
    for vp in report.get("vacuous_properties", ()):
        lines.append(f"FAIL vacuous property {vp.get('name', '?')}: {vp.get('message', '')}")
    for rem in report.get("unfuzzed_remotes", ()):
        lines.append(f"FAIL unfuzzed remote {rem.get('file', '?')}:{rem.get('line', 0)}: {rem.get('message', '')}")
    for exp in report.get("uncovered_exports", ()):
        lines.append(f"UNCOVERED_EXPORT {exp.get('span', '?')}: {exp.get('name', '?')}")
    if exit_code == 0 and not lines:
        lines.append("audit: ok (0 issues)")
    elif exit_code == 0:
        lines.append(f"audit: ok ({len(report.get('uncovered_exports', ()))} uncovered export warning(s))")
    return "\n".join(lines)


def _format_audit_output(fmt: str, exit_code: int, report: dict, *, root: Path | None = None) -> str:
    if fmt == "json":
        summary = {
            "zero_assertion": len(report.get("zero_assertion_tests", ())),
            "tautologies": len(report.get("tautologies", ())),
            "vacuous_properties": len(report.get("vacuous_properties", ())),
            "unfuzzed_remotes": len(report.get("unfuzzed_remotes", ())),
            "uncovered_exports": len(report.get("uncovered_exports", ())),
        }
        errors: list[str] = []
        for name in report.get("zero_assertion_tests", ()):
            errors.append(f"zero-assertion test: {name}")
        for taut in report.get("tautologies", ()):
            errors.append(f"tautology {taut.get('file', '?')}:{taut.get('line', 0)}: {taut.get('message', '')}")
        for issue in report.get("issues", ()):
            errors.append(f"{issue.get('file', '?')}:{issue.get('line', 0)}: {issue.get('message', '')}")
        return agent.json_dumps_compact(
            agent.json_envelope("audit", exit_code, summary=summary, errors=errors, data=report)
        )
    if fmt == "agent":
        text = agent.format_audit_agent(report, root=root)
        exports = report.get("uncovered_exports") or []
        if exports and not report.get("strict"):
            extra = [f"UNCOVERED_EXPORT {exp['span']} {exp['name']}" for exp in exports[:20]]
            text = f"{text}\n" + "\n".join(extra)
        return text
    return _render_audit_human(report, exit_code)


def add_parser(subparsers) -> argparse.ArgumentParser:
    parser = subparsers.add_parser(
        "audit",
        help="run static and runtime anti-reward-hacking checks and uncovered export radar",
    )
    parser.add_argument(
        "--diff",
        nargs="?",
        const="HEAD",
        default=None,
        metavar="REV",
        help="restrict static and export radar checks to files modified vs REV (default HEAD)",
    )
    parser.add_argument(
        "--allow-unfuzzed-remotes",
        action="store_true",
        help="waive missing fuzzRemote/remotePayload coverage on .OnServerEvent/.OnServerInvoke handlers",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="also fail exit 1 on uncovered public exports",
    )
    parser.add_argument("--no-run", action="store_true", help="use existing .sert/last-telemetry.json without executing specs")
    parser.add_argument("--run-output", default=None, help="inspect markers from a captured run output file")
    parser.add_argument("--coverage-file", default=None, help="override path to coverage.out")
    parser.add_argument("--agent", action="store_true", help="compact AI-agent-friendly audit output")
    parser.add_argument("--format", choices=("human", "agent", "json"), default=None, help="output format")
    parser.set_defaults(func=cmd_audit)
    return parser


def cmd_audit(args, root: Path | None = None, cfg=None) -> int:
    if cfg is None:
        cfg = config_mod.from_args(args)
    if root is None:
        root = getattr(cfg, "root", None) or config_mod.find_root(getattr(args, "root", None))

    run_output = None
    raw_out_path = getattr(args, "run_output", None)
    if raw_out_path:
        p = Path(raw_out_path)
        if not p.is_absolute():
            p = root / p
        if not p.is_file():
            raise util.SertError(f"audit: run output file not found: {p}")
        run_output = p.read_text(encoding="utf-8", errors="replace")

    exit_code, report = run_audit(
        root,
        cfg,
        diff=getattr(args, "diff", None),
        allow_unfuzzed_remotes=bool(getattr(args, "allow_unfuzzed_remotes", False)),
        strict=bool(getattr(args, "strict", False)),
        run_output=run_output,
        coverage_file=getattr(args, "coverage_file", None),
        skip_run=bool(getattr(args, "no_run", False)),
    )
    fmt = agent.output_format(args)
    rendered = _format_audit_output(fmt, exit_code, report, root=root)
    if rendered:
        sys.stdout.write(rendered + "\n")
        sys.stdout.flush()
    if fmt == "human" and util.on_github_actions():
        emitted = 0
        for name in report.get("zero_assertion_tests", ()):
            if emitted >= 25:
                break
            util.annotate("error", f"zero-assertion test (missing {{ smoke = true }}): {name}", title="sert audit")
            emitted += 1
        for taut in report.get("tautologies", ()):
            if emitted >= 25:
                break
            util.annotate(
                "error",
                str(taut.get("message") or "tautological assertion"),
                file=taut.get("file") or None,
                line=taut.get("line") or None,
                title="sert audit",
            )
            emitted += 1
        for vp in report.get("vacuous_properties", ()):
            if emitted >= 25:
                break
            util.annotate(
                "error",
                f"vacuous property '{vp.get('name', '?')}': {vp.get('message', '')}",
                file=vp.get("file") or None,
                line=vp.get("line") or None,
                title="sert audit",
            )
            emitted += 1
        for rem in report.get("unfuzzed_remotes", ()):
            if emitted >= 25:
                break
            util.annotate(
                "error",
                str(rem.get("message") or "unfuzzed remote handler"),
                file=rem.get("file") or None,
                line=rem.get("line") or None,
                title="sert audit",
            )
            emitted += 1
        strict_flag = bool(report.get("strict"))
        for exp in report.get("uncovered_exports", ()):
            if emitted >= 25:
                break
            util.annotate(
                "error" if strict_flag else "warning",
                f"uncovered export {exp.get('name', '?')} ({exp.get('span', '?')})",
                file=exp.get("file") or None,
                line=exp.get("start_line") or None,
                title="sert audit",
            )
            emitted += 1
    return exit_code
