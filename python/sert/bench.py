"""Benchmark runner, baseline comparison, and regression detection for `sert bench`."""

from __future__ import annotations

import argparse
from collections.abc import Mapping
import io
import json
from pathlib import Path
import re
import sys

from sert import agent, config as config_mod, markers as markers_mod, run as run_mod, util

BENCH_DIR_REL = ".sert/bench"
DEFAULT_FAIL_REGRESSION_PCT = 20.0
_SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\Z")


def _baseline_path(root: Path, name: str) -> Path:
    if not _SAFE_NAME_RE.match(name) or ".." in name:
        raise util.SertError(f"bench: invalid baseline name '{name}' (use letters, digits, '.', '_', '-')")
    return root / BENCH_DIR_REL / f"{name}.json"


def load_baseline(root: Path, name: str) -> list[dict]:
    path = _baseline_path(root, name)
    if not path.is_file():
        raise util.SertError(f"bench: baseline '{name}' not found at {util.posix(path, root)}")
    data = util.load_json(path)
    rows = data.get("benchmarks") if isinstance(data, dict) else data
    if isinstance(rows, list):
        return [dict(r) for r in rows if isinstance(r, dict)]
    raise util.SertError(f"bench: invalid baseline format in {util.posix(path, root)}")


def save_baseline(root: Path, name: str, benchmarks: list[dict]) -> Path:
    path = _baseline_path(root, name)
    util.write_atomic(path, (json.dumps({"name": name, "benchmarks": benchmarks}, indent=2) + "\n").encode("utf-8"))
    return path


def _baseline_index(baseline: list[dict] | Mapping[str, Mapping] | None) -> dict[str, dict]:
    if baseline is None:
        return {}
    if isinstance(baseline, Mapping):
        return {str(k): dict(v) for k, v in baseline.items() if isinstance(v, Mapping)}
    index: dict[str, dict] = {}
    for row in baseline:
        if isinstance(row, Mapping) and row.get("name"):
            name = str(row["name"])
            if row.get("file"):
                index[f"{row['file']}::{name}"] = dict(row)
            index.setdefault(name, dict(row))
    return index


def _is_num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def evaluate_regressions(benchmarks: list[dict], baseline: list[dict] | Mapping[str, Mapping] | None, *, fail_regression_pct: float = DEFAULT_FAIL_REGRESSION_PCT) -> list[dict]:
    if baseline is None:
        return []
    threshold = max(0.0, float(fail_regression_pct)) / 100.0
    base_map = _baseline_index(baseline)
    findings: list[dict] = []
    for row in benchmarks:
        name, fname = str(row.get("name", "(bench)")), str(row.get("file", ""))
        prev = (base_map.get(f"{fname}::{name}") if fname else None) or base_map.get(name)
        if prev is None:
            continue
        metrics: list[dict] = []
        for key in ("medianNs", "allocKb"):
            cur_v, prev_v = row.get(key), prev.get(key)
            if _is_num(cur_v) and _is_num(prev_v):
                if prev_v > 0 and (ratio := (float(cur_v) - float(prev_v)) / float(prev_v)) > threshold:
                    metrics.append({"metric": key, "baseline": float(prev_v), "current": float(cur_v), "pct": ratio * 100.0})
                elif key == "allocKb" and prev_v == 0 and float(cur_v) > 0:
                    metrics.append({"metric": "allocKb", "baseline": 0.0, "current": float(cur_v), "pct": 100.0, "fromZero": True})
        if metrics:
            findings.append({"name": name, "file": fname, "metrics": metrics})
    return findings


def _format_reg_metric(m: Mapping) -> str:
    return f"{m['metric']} 0.0->{float(m['current']):.1f}KB (+100.0%)" if m.get("fromZero") else f"{m['metric']} +{m['pct']:.1f}%"


def _format_bench_human(benchmarks: list[dict], baseline: list[dict] | None, regressions: list[dict], saved_path: Path | None, root: Path) -> str:
    if not benchmarks:
        return "bench: no benchmarks executed"
    base_map = _baseline_index(baseline)
    reg_by_key = {(r["file"], r["name"]): r["metrics"] for r in regressions}
    lines: list[str] = []
    for row in benchmarks:
        name, fname = str(row.get("name", "(bench)")), str(row.get("file", ""))
        median_ns, iqr_ns, ops, alloc_kb = (float(row.get(k, 0) or 0) for k in ("medianNs", "iqrNs", "opsPerSec", "allocKb"))
        iters, samples = int(row.get("iterations", 0) or 0), int(row.get("samples", 0) or 0)
        suffix: list[str] = []
        prev = (base_map.get(f"{fname}::{name}") if fname else None) or base_map.get(name)
        if prev is not None and _is_num(prev.get("medianNs")) and prev["medianNs"] > 0:
            suffix.append(f"time {100.0 * (median_ns - float(prev['medianNs'])) / float(prev['medianNs']):+.1f}%")
        if prev is not None and _is_num(prev.get("allocKb")):
            if prev["allocKb"] > 0:
                suffix.append(f"alloc {100.0 * (alloc_kb - float(prev['allocKb'])) / float(prev['allocKb']):+.1f}%")
            elif prev["allocKb"] == 0 and alloc_kb > 0:
                suffix.append(f"alloc 0.0->{alloc_kb:.1f}KB")
        if m_list := reg_by_key.get((fname, name)):
            suffix.append(f"REGRESSION({', '.join(_format_reg_metric(m) for m in m_list)})")
        extra = f" [{' | '.join(suffix)}]" if suffix else ""
        lines.append(f"{name}: median={agent._format_ns(median_ns)} iqr={agent._format_ns(iqr_ns)} ops={ops:.0f}/s alloc={alloc_kb:.1f}KB iters={iters}x{samples}{extra}")
    if saved_path is not None:
        lines.append(f"saved benchmark baseline to {util.posix(saved_path, root)}")
    return "\n".join(lines)


def _extract_benchmarks(result: run_mod.RunResult, parsed_list: list[markers_mod.Parsed], root: Path) -> list[dict]:
    rows: list[dict] = []
    for idx, parsed in enumerate(parsed_list):
        default_file = ""
        if idx < len(result.entries):
            ep = Path(result.entries[idx].entry)
            default_file = util.posix(ep if ep.is_absolute() else (root / ep), root)
        for item in parsed.benchmarks:
            row = dict(item)
            if not row.get("file") and default_file:
                row["file"] = default_file
            rows.append(row)
    return rows


def run_bench(args, root: Path | None = None, cfg=None, *, out=None, err=None) -> tuple[int, list[dict], list[dict]]:
    cfg = config_mod.from_args(args) if cfg is None else cfg
    root = Path(root or getattr(cfg, "root", None) or config_mod.find_root(getattr(args, "root", None)))
    compare_name, save_name = getattr(args, "compare", None), getattr(args, "save", None)
    fail_pct = DEFAULT_FAIL_REGRESSION_PCT if (fp := getattr(args, "fail_regression", DEFAULT_FAIL_REGRESSION_PCT)) is None else float(fp)
    baseline = load_baseline(root, compare_name) if compare_name else None
    if save_name:
        _baseline_path(root, save_name)

    bench_args = run_mod.make_run_args(
        specs=list(getattr(args, "specs", None) or []), filter=getattr(args, "filter", None),
        grep=list(getattr(args, "grep", None) or []), file=list(getattr(args, "file", None) or []),
        timeout=getattr(args, "timeout", None), jobs=getattr(args, "jobs", None),
        codegen=True, bench=True, ci=bool(getattr(args, "ci", False)), root=str(root),
        format="human", program_args=list(getattr(args, "program_args", None) or []),
    )
    cap_out, cap_err = io.StringIO(), io.StringIO()
    run_code, result, parsed_list = run_mod.execute_run(bench_args, root, cfg, out=cap_out, err=cap_err)
    benchmarks = _extract_benchmarks(result, parsed_list, root)
    regressions = evaluate_regressions(benchmarks, baseline, fail_regression_pct=fail_pct)
    saved_path = save_baseline(root, save_name, benchmarks) if (save_name and run_code == 0) else None
    exit_code = run_code if run_code != 0 else (1 if regressions else 0)
    fmt = agent.output_format(args)
    out_stream, err_stream = sys.stdout if out is None else out, sys.stderr if err is None else err

    err_txt = cap_err.getvalue()
    if run_code != 0 and err_txt and fmt == "human" and not (not benchmarks and "no test ran" in err_txt.lower()):
        err_stream.write(err_txt)

    if fmt == "json":
        errors = ([((err_txt or cap_out.getvalue() or f"benchmark run exited {run_code}").strip())] if run_code != 0 else []) + [
            f"regression in {r['name']}: {', '.join(_format_reg_metric(m) for m in r['metrics'])}" for r in regressions
        ]
        out_stream.write(agent.json_dumps_compact(agent.json_envelope(
            "bench", exit_code,
            summary={"benches": len(benchmarks), "regressions": len(regressions), "fail_regression_pct": fail_pct},
            errors=errors,
            data={"benchmarks": benchmarks, "baseline": compare_name, "saved": util.posix(saved_path, root) if saved_path else None, "regressions": regressions},
        )) + "\n")
    elif fmt == "agent":
        text = agent.format_bench_agent(benchmarks, baseline=baseline, regression_threshold=max(0.0, fail_pct) / 100.0)
        if run_code != 0 and not benchmarks:
            detail = (err_txt or cap_out.getvalue()).strip()
            text = f"FAIL benches=0\n{detail}" if detail else "FAIL benches=0"
        out_stream.write(text + "\n")
    else:
        if run_code != 0 and cap_out.getvalue():
            out_stream.write(cap_out.getvalue())
        if text := _format_bench_human(benchmarks, baseline, regressions, saved_path, root):
            out_stream.write(text + "\n")
    out_stream.flush()
    return exit_code, benchmarks, regressions


def add_parser(subparsers) -> argparse.ArgumentParser:
    p = subparsers.add_parser("bench", help="execute benchmarks with luau --codegen and compare baselines")
    p.add_argument("specs", nargs="*", help="optional benchmark spec files or directories")
    p.add_argument("--filter", default=None, help="only run tests matching substring/pattern")
    p.add_argument("-g", "--grep", action="append", default=[], metavar="PATTERN", help="Luau pattern filter on full test name (repeatable)")
    p.add_argument("--file", action="append", default=[], metavar="FILE", help="restrict benchmarks to matching spec file (repeatable)")
    p.add_argument("--save", metavar="NAME", default=None, help="save benchmark results under .sert/bench/NAME.json")
    p.add_argument("--compare", metavar="NAME", default=None, help="compare against .sert/bench/NAME.json")
    p.add_argument("--fail-regression", type=float, default=DEFAULT_FAIL_REGRESSION_PCT, metavar="PCT", help="fail exit 1 when medianNs or allocKb regresses by more than PCT percent (default: 20)")
    p.add_argument("--timeout", type=float, default=None, help="per-entry timeout in seconds")
    p.add_argument("-j", "--jobs", type=int, default=None, help="max parallel entries")
    p.add_argument("--ci", action="store_true", help="enable strict CI checks")
    util.add_format_args(p, agent_help="compact AI-agent-friendly benchmark output")
    p.add_argument("-a", dest="program_args", nargs=argparse.REMAINDER, default=[], help="extra flags forwarded to every entry")
    p.set_defaults(func=cmd_bench)
    return p


def cmd_bench(args, root: Path | None = None, cfg=None) -> int:
    return run_bench(args, root, cfg)[0]
