"""Anti-reward-hacking quality audit and uncovered export radar for sert."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import io
from pathlib import Path
import sys

from sert import agent, config as config_mod, coverage as coverage_mod, graph as graph_mod, markers as markers_mod, ouro_ast, run as run_mod, util

_REMOTE_EVENT_TOKENS = frozenset({"fuzzRemote", "remotePayload", "FireServer", "OnServerEvent"})
_REMOTE_INVOKE_TOKENS = frozenset({"fuzzRemote", "remotePayload", "InvokeServer", "OnServerInvoke"})
_GENERIC_NAMES = frozenset({"remote", "event", "func", "function", "rf", "re", "self", "script", "remotes"})


@dataclass(slots=True)
class ExportSpan:
    name: str
    file: str
    start_line: int
    end_line: int

    @property
    def span(self) -> str:
        return f"{self.file}:L{self.start_line}-L{self.end_line}"

    def to_dict(self) -> dict[str, object]:
        return {"name": self.name, "file": self.file, "start_line": self.start_line, "end_line": self.end_line, "span": self.span}


def _to_path(item: Path | str, root: Path) -> Path:
    p = item if isinstance(item, Path) else Path(item)
    return p if p.is_absolute() else (root / p)


def _read_sources(paths: list[Path | str], root: Path) -> tuple[dict[str, str], list[tuple[Path, str]]]:
    sources, ordered = {}, []
    for raw in paths:
        p = _to_path(raw, root)
        try:
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        rel = util.posix(p, root)
        if rel not in sources:
            sources[rel] = text; ordered.append((p, rel))
    return sources, ordered


def _analyze_cached(sources: dict[str, str], cache: dict[str, dict] | None) -> dict[str, dict]:
    if not sources:
        return {}
    if cache is None:
        return ouro_ast.analyze_batch(sources)
    if missing := {k: v for k, v in sources.items() if k not in cache}:
        cache.update(ouro_ast.analyze_batch(missing))
    return {k: cache[k] for k in sources}


def scan_spec_tautologies(spec_files: list[Path | str], root: Path, *, _ast_cache: dict[str, dict] | None = None) -> list[dict]:
    sources, ordered = _read_sources(spec_files, root)
    if not sources:
        return []
    ast_by_rel, findings = _analyze_cached(sources, _ast_cache), []
    for _, rel in ordered:
        raw = sources[rel].encode("utf-8")
        sl = lambda a, b: raw[int(a) : int(b)].decode("utf-8", errors="replace").strip()
        for it in ast_by_rel[rel].get("tautologies") or ():
            kind, line, call = str(it.get("kind", "")), int(it.get("line", 0)), str(it.get("call", "assert"))
            msgs = {
                "tautology-eq": lambda: f"tautological {call}({sl(it['lhsStart'], it['lhsFinish'])}, {sl(it['rhsStart'], it['rhsFinish'])}) compares equivalent values",
                "tautology-ok": lambda: f"tautological {call}({sl(it['lhsStart'], it['lhsFinish'])}) always passes",
                "tautology-does-not-throw": lambda: f"tautological {call}(function() end) has an empty body",
                "tautology-ne-nil": lambda: f"tautological {call}({sl(it['lhsStart'], it['lhsFinish'])}, {sl(it['rhsStart'], it['rhsFinish'])}) checks literal non-nil against nil",
            }
            if fn := msgs.get(kind):
                findings.append({"file": rel, "line": line, "kind": kind, "message": fn()})
    return findings


def _collect_source_files(root: Path, cfg, *, diff_files: set[str] | None = None) -> list[Path]:
    cov_t = config_mod.section_table(cfg, "coverage")
    spec_set = {_to_path(p, root).resolve() for p in graph_mod.discover_specs(root, cfg)}
    exc = [coverage_mod.norm(str(e)).rstrip("/") for e in util.as_list(cov_t.get("exclude"))]
    found, seen = [], set()
    for pat in (util.as_list(cov_t.get("include")) or ["src"]):
        base = root / pat
        cands = [base] if base.is_file() else (sorted(base.rglob("*.luau")) if base.is_dir() else sorted(root.glob(pat)))
        for p in cands:
            if p.suffix == ".luau" and p.is_file() and (res := p.resolve()) not in seen and res not in spec_set:
                rel = util.posix(p, root)
                if not (exc and coverage_mod.included(rel, exc)) and (diff_files is None or rel in diff_files):
                    seen.add(res); found.append(p)
    return found


def _all_spec_paths(root: Path, cfg) -> list[Path]:
    specs = [_to_path(p, root) for p in graph_mod.discover_specs(root, cfg)]
    sc = cfg.get("studio") if hasattr(cfg, "get") else (cfg.get("studio") if isinstance(cfg, dict) else None)
    if isinstance(sc, dict) and sc.get("specs"):
        for rp in util.as_list(sc["specs"]):
            for p in util.expand_globs(root, [rp]):
                if (res := _to_path(p, root)).is_file() and res not in specs:
                    specs.append(res)
    return specs


def _spec_coverage_index(root: Path, cfg, *, _ast_cache: dict[str, dict] | None = None) -> list[dict]:
    sources, ordered = _read_sources(_all_spec_paths(root, cfg), root)
    if not sources:
        return []
    ast_by_rel, index = _analyze_cached(sources, _ast_cache), []
    for path, rel in ordered:
        meta = ast_by_rel[rel].get("specIndex") or {}
        idents = {str(x) for x in (meta.get("idents") or ())}
        hf = ("fuzzRemote" in idents) or ("remotePayload" in idents)
        he, hi = hf or bool(idents & _REMOTE_EVENT_TOKENS), hf or bool(idents & _REMOTE_INVOKE_TOKENS)
        index.append({"path": path, "stem": path.stem.removesuffix(".spec").lower(), "idents_lower": {s.lower() for s in idents}, "strings_lower": {str(s).lower() for s in (meta.get("strings") or ())}, "has_event_api": he, "has_invoke_api": hi, "has_remote_api": he or hi, "req_stems": {str(x) for x in (meta.get("reqStems") or ())}})
    return index


def _is_remote_covered(binding: dict, spec_index: list[dict], src_stem: str, *, handler_count: int = 1) -> bool:
    cands, src_low = [v for v in (binding["remote"].lower(), binding["handler"].lower()) if v and v not in _GENERIC_NAMES], src_stem.lower()
    kflag = "has_event_api" if binding.get("kind") == "OnServerEvent" else "has_invoke_api"
    for sp in spec_index:
        if not sp.get(kflag, sp["has_remote_api"]):
            continue
        if cands and any(c in sp["idents_lower"] or any(c in s for s in sp["strings_lower"]) for c in cands):
            return True
        if (handler_count <= 1 or not cands) and (src_low in sp["req_stems"] or src_low == sp["stem"] or src_low in sp["idents_lower"]):
            return True
    return False


def scan_remote_handlers(root: Path, cfg, *, diff_files: set[str] | None = None, _ast_cache: dict[str, dict] | None = None) -> list[dict]:
    sources, ordered = _read_sources(_collect_source_files(root, cfg, diff_files=diff_files), root)
    if not sources:
        return []
    spec_index, ast_by_rel, findings = _spec_coverage_index(root, cfg, _ast_cache=_ast_cache), _analyze_cached(sources, _ast_cache), []
    for path, rel in ordered:
        bindings = [{"file": rel, "line": int(it.get("line", 0)), "kind": str(it.get("kind", "")), "remote": str(it.get("remote", "")), "handler": str(it.get("handler", ""))} for it in (ast_by_rel[rel].get("remotes") or ()) if isinstance(it, dict)]
        for b in bindings:
            if not _is_remote_covered(b, spec_index, path.stem, handler_count=len(bindings)):
                findings.append({**b, "kind": "unfuzzed-remote", "message": f"unfuzzed {b['kind']} handler for '{b['remote'] or b['kind']}' (add sert.roblox.fuzzRemote / sert.gen.remotePayload coverage or pass --allow-unfuzzed-remotes)"})
    return findings


def _extract_module_exports(source: str, rel_path: str, *, ast_data: dict[str, object] | None = None) -> list[ExportSpan]:
    data = ast_data if ast_data is not None else ouro_ast.analyze_one(source, file_path=rel_path)
    return [ExportSpan(str(it["name"]), rel_path, int(it["startLine"]), int(it["endLine"])) for it in (data.get("exports") or ()) if isinstance(it, dict)]


def find_uncovered_exports(root: Path, cfg, coverage_files: dict[str, dict[int, bool]] | None, *, diff_files: set[str] | None = None, fn_hits: dict[str, dict[int, bool]] | None = None, _ast_cache: dict[str, dict] | None = None) -> list[ExportSpan]:
    if coverage_files is None:
        return []
    sources, ordered = _read_sources(_collect_source_files(root, cfg, diff_files=diff_files), root)
    if not sources:
        return []
    ast_by_rel, uncovered = _analyze_cached(sources, _ast_cache), []
    for _, rel in ordered:
        if not (exports := _extract_module_exports(sources[rel], rel, ast_data=ast_by_rel[rel])):
            continue
        hits_map, fn_map = coverage_files.get(rel), (fn_hits.get(rel) if fn_hits is not None else None)
        if hits_map is None:
            uncovered.extend(exports); continue
        for exp in exports:
            if exp.start_line == exp.end_line and fn_map is not None and exp.start_line in fn_map:
                if not fn_map[exp.start_line]:
                    uncovered.append(exp)
                continue
            span_lns = [ln for ln in hits_map if exp.start_line < ln < exp.end_line] or [ln for ln in hits_map if exp.start_line <= ln <= exp.end_line]
            if (not span_lns and hits_map.get(exp.start_line) is False) or (span_lns and not any(bool(hits_map[ln]) for ln in span_lns)):
                uncovered.append(exp)
    return uncovered


def _resolve_telemetry(root: Path, cfg, *, specs: list[Path] | None, run_output: str | None, run_result, parsed_list: list[markers_mod.Parsed] | None, skip_run: bool) -> tuple[dict, str | None]:
    empty = {"skippedByReason": {r: 0 for r in markers_mod.SKIP_REASONS}, "zeroAssertionTests": [], "tautologies": [], "vacuousProperties": []}
    recent = lambda: d if (p := root / run_mod.LAST_TELEMETRY_REL).is_file() and isinstance(d := util.load_json(p), dict) else None
    if run_output is not None:
        p = markers_mod.parse(run_output)
        return run_mod._collect_telemetry(run_mod.RunResult(status=0, entries=[], tests=p.tests), [p]), None
    if parsed_list is not None:
        return run_mod._collect_telemetry(run_result or run_mod.RunResult(status=0, entries=[], tests=[]), parsed_list), None
    if skip_run:
        return (recent() or empty), None
    out_b, err_b = io.StringIO(), io.StringIO()
    try:
        code, res, parsed = run_mod.execute_run(run_mod.make_run_args(specs=[str(p) for p in specs] if specs is not None else [], coverage=True, root=str(root)), root, cfg, out=out_b, err=err_b)
    except util.SertError as err:
        r = recent()
        return (r or empty), (None if r is not None else str(err))
    return run_mod._collect_telemetry(res, parsed), (((err_b.getvalue() or out_b.getvalue()).strip() or f"headless spec run exited with status {code}") if code != 0 and not (parsed and any(p.done or p.verdicts for p in parsed)) else None)


def run_audit(root: Path | None = None, cfg=None, *, diff: str | None = None, allow_unfuzzed_remotes: bool = False, strict: bool = False, run_output: str | None = None, run_result=None, parsed_list: list[markers_mod.Parsed] | None = None, coverage_file: str | Path | None = None, specs: list[Path] | None = None, skip_run: bool = False, diff_lines: dict[str, set[int]] | None = None, cov_files: dict[str, dict[int, int]] | None = None, dep_graph=None) -> tuple[int, dict]:
    root = Path(root if root is not None else (getattr(cfg, "root", None) if cfg is not None else config_mod.find_root(None)))
    cfg = config_mod.load(root) if cfg is None else cfg
    resolved_diff = (coverage_mod.git_diff_lines(root, diff) if diff_lines is None else diff_lines) if diff is not None else None
    diff_files = set(resolved_diff) if resolved_diff is not None else None
    all_specs = [_to_path(p, root) for p in (specs if specs is not None else graph_mod.discover_specs(root, cfg))]
    if diff_files is not None:
        all_rels = [util.posix(p, root) for p in all_specs]
        impacted = (set(all_rels) | diff_files) if specs is not None else (set(graph_mod.affected_specs_for_files(root, cfg, diff_files, diff_lines=resolved_diff, all_specs=all_rels, dep_graph=dep_graph)) | diff_files)
        target_specs = [p for p in all_specs if util.posix(p, root) in impacted]
    else:
        target_specs = all_specs
    ast_cache: dict[str, dict] = {}
    preload_srcs, _ = _read_sources([*target_specs, *_collect_source_files(root, cfg, diff_files=diff_files), *([] if allow_unfuzzed_remotes else _all_spec_paths(root, cfg))], root)
    if preload_srcs:
        ast_cache.update(ouro_ast.analyze_batch(preload_srcs))
    static_tauts = scan_spec_tautologies(target_specs, root, _ast_cache=ast_cache)
    unfuzzed_remotes = [] if allow_unfuzzed_remotes else scan_remote_handlers(root, cfg, diff_files=diff_files, _ast_cache=ast_cache)
    telemetry, run_err = _resolve_telemetry(root, cfg, specs=target_specs if diff is not None and target_specs else (specs if specs is not None else None), run_output=run_output, run_result=run_result, parsed_list=parsed_list, skip_run=skip_run)
    cov_path = coverage_mod.output_path(cfg, root, coverage_file)
    if cov_path.is_file():
        pl, rfh = coverage_mod.parse_all(cov_path, root=root)
        rcov = cov_files if cov_files is not None else pl
    else:
        rcov, rfh = cov_files, None
    uncov_exp = find_uncovered_exports(root, cfg, rcov, diff_files=diff_files, fn_hits=rfh, _ast_cache=ast_cache)
    zero_a, vac, skips = list(telemetry.get("zeroAssertionTests") or ()), list(telemetry.get("vacuousProperties") or ()), dict(telemetry.get("skippedByReason") or {})
    tauts = list(static_tauts)
    seen_t = {(str(t.get("file", "")), t.get("line"), str(t.get("message", ""))) for t in tauts}
    for rt in telemetry.get("tautologies") or ():
        e = {"file": str(rt.get("file", "")), "line": rt.get("line", 0), "kind": str(rt.get("kind", "runtime-tautology")), "message": str(rt.get("message") or f"runtime tautology ({rt.get('kind', 'assertion')}) in {rt.get('test', '?')}")}
        if (k := (e["file"], e["line"], e["message"])) not in seen_t:
            seen_t.add(k); tauts.append(e)
    issues = [{"file": str(v.get("file", "")), "line": v.get("line") or 0, "kind": "vacuous-property", "message": f"vacuous property '{v.get('name', '?')}': {v.get('message', 'discarded cases')}"} for v in vac] + list(unfuzzed_remotes)
    if run_err:
        issues.append({"file": "", "line": 0, "kind": "runner-error", "message": run_err})
    exp_skips = int(skips.get("explicit", 0) or 0) if strict else 0
    if strict:
        issues.extend({"file": e.file, "line": e.start_line, "kind": "uncovered-export", "message": f"uncovered export {e.name} ({e.span})"} for e in uncov_exp)
        if exp_skips > 0:
            issues.append({"file": "", "line": 0, "kind": "explicit-skip", "message": f"{exp_skips} explicit skipped test(s) (sert.test.skip) under --strict"})
    fail_n = len(zero_a) + len(tauts) + len(vac) + len(unfuzzed_remotes) + (len(uncov_exp) if strict else 0) + int(exp_skips > 0) + int(bool(run_err))
    return (1 if fail_n > 0 else 0), {"zero_assertion_tests": zero_a, "tautologies": tauts, "vacuous_properties": vac, "unfuzzed_remotes": unfuzzed_remotes, "uncovered_exports": [e.to_dict() for e in uncov_exp], "stale_snapshots": [], "issues": issues, "skipped_by_reason": skips, "strict": strict, "diff": diff}


def _format_audit_output(fmt: str, exit_code: int, report: dict, *, root: Path | None = None) -> str:
    if fmt == "json":
        summary = {k: len(report.get(rk, ())) for k, rk in (("zero_assertion", "zero_assertion_tests"), ("tautologies", "tautologies"), ("vacuous_properties", "vacuous_properties"), ("unfuzzed_remotes", "unfuzzed_remotes"), ("uncovered_exports", "uncovered_exports"))}
        errors = [*(f"zero-assertion test: {n}" for n in report.get("zero_assertion_tests", ())), *(f"tautology {t.get('file', '?')}:{t.get('line', 0)}: {t.get('message', '')}" for t in report.get("tautologies", ())), *(f"{i.get('file', '?')}:{i.get('line', 0)}: {i.get('message', '')}" for i in report.get("issues", ()))]
        return agent.json_dumps_compact(agent.json_envelope("audit", exit_code, summary=summary, errors=errors, data=report))
    if fmt == "agent":
        text = agent.format_audit_agent(report, root=root)
        return text + ("\n" + "\n".join(f"UNCOVERED_EXPORT {e['span']} {e['name']}" for e in exp[:20]) if (exp := report.get("uncovered_exports") or []) and not report.get("strict") else "")
    lines = [
        *(f"FAIL zero-assertion test (missing {{ smoke = true }}): {n}" for n in report.get("zero_assertion_tests", ())),
        *(f"FAIL tautology {t.get('file', '?')}:{t.get('line', 0)}: {t.get('message', '')}" for t in report.get("tautologies", ())),
        *(f"FAIL vacuous property {v.get('name', '?')}: {v.get('message', '')}" for v in report.get("vacuous_properties", ())),
        *(f"FAIL unfuzzed remote {r.get('file', '?')}:{r.get('line', 0)}: {r.get('message', '')}" for r in report.get("unfuzzed_remotes", ())),
        *(f"UNCOVERED_EXPORT {e.get('span', '?')}: {e.get('name', '?')}" for e in report.get("uncovered_exports", ())),
    ]
    if exit_code == 0:
        lines.append("audit: ok (0 issues)" if not lines else f"audit: ok ({len(report.get('uncovered_exports', ()))} uncovered export warning(s))")
    return "\n".join(lines)


def add_parser(subparsers) -> argparse.ArgumentParser:
    p = subparsers.add_parser("audit", help="run static and runtime anti-reward-hacking checks and uncovered export radar")
    p.add_argument("--diff", nargs="?", const="HEAD", default=None, metavar="REV", help="restrict static and export radar checks to files modified vs REV (default HEAD)")
    p.add_argument("--allow-unfuzzed-remotes", action="store_true", help="waive missing fuzzRemote/remotePayload coverage on .OnServerEvent/.OnServerInvoke handlers")
    p.add_argument("--strict", action="store_true", help="also fail exit 1 on uncovered public exports")
    p.add_argument("--no-run", action="store_true", help="use existing .sert/last-telemetry.json without executing specs")
    p.add_argument("--run-output", default=None, help="inspect markers from a captured run output file")
    p.add_argument("--coverage-file", default=None, help="override path to coverage.out")
    util.add_format_args(p, agent_help="compact AI-agent-friendly audit output")
    p.set_defaults(func=cmd_audit)
    return p


def cmd_audit(args, root: Path | None = None, cfg=None) -> int:
    cfg = config_mod.from_args(args) if cfg is None else cfg
    root = root or getattr(cfg, "root", None) or config_mod.find_root(getattr(args, "root", None))
    run_output = None
    if raw_out := getattr(args, "run_output", None):
        p = Path(raw_out) if Path(raw_out).is_absolute() else (root / raw_out)
        if not p.is_file():
            raise util.SertError(f"audit: run output file not found: {p}")
        run_output = p.read_text(encoding="utf-8", errors="replace")
    code, report = run_audit(root, cfg, diff=getattr(args, "diff", None), allow_unfuzzed_remotes=bool(getattr(args, "allow_unfuzzed_remotes", False)), strict=bool(getattr(args, "strict", False)), run_output=run_output, coverage_file=getattr(args, "coverage_file", None), skip_run=bool(getattr(args, "no_run", False)))
    fmt = agent.output_format(args)
    if rendered := _format_audit_output(fmt, code, report, root=root):
        sys.stdout.write(rendered + "\n"); sys.stdout.flush()
    if fmt == "human" and util.on_github_actions():
        annots = [
            *[("error", f"zero-assertion test (missing {{ smoke = true }}): {n}", None, None) for n in report.get("zero_assertion_tests", ())],
            *[("error", str(t.get("message") or "tautological assertion"), t.get("file") or None, t.get("line") or None) for t in report.get("tautologies", ())],
            *[("error", f"vacuous property '{v.get('name', '?')}': {v.get('message', '')}", v.get("file") or None, v.get("line") or None) for v in report.get("vacuous_properties", ())],
            *[("error", str(r.get("message") or "unfuzzed remote handler"), r.get("file") or None, r.get("line") or None) for r in report.get("unfuzzed_remotes", ())],
            *[("error" if report.get("strict") else "warning", f"uncovered export {e.get('name', '?')} ({e.get('span', '?')})", e.get("file") or None, e.get("start_line") or None) for e in report.get("uncovered_exports", ())],
        ]
        for k, msg, f, ln in annots[:25]:
            util.annotate(k, msg, file=f, line=ln, title="sert audit")
    return code
