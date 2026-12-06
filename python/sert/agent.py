"""Token-efficient `--agent` and structured `--format json` output formatters for `sert`."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
import json
import os
from pathlib import Path
import re
from typing import Any

from . import VERSION
from . import markers as markers_mod

_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SCHEMA_VERSION, MAX_DIFF_PATHS, MAX_SNIPPET_LINES, MAX_AGENT_MUTANTS, MAX_AGENT_DIAGNOSTICS, MAX_AGENT_UNCOVERED = "1", 8, 5, 25, 40, 20
_SEVERITY_ORDER = {"error": 0, "warning": 1, "info": 2, "notice": 3}


def strip_ansi(text: str) -> str:
    return _ANSI_RE.sub("", text)


def output_format(args: Any, *, env: Mapping[str, str] | None = None, default: str = "human") -> str:
    if (explicit := getattr(args, "format", None)) in ("human", "agent", "json"):
        return str(explicit)
    src_env = os.environ if env is None else env
    return "agent" if (getattr(args, "agent", False) or str(src_env.get("SERT_AGENT", "")).strip().lower() in ("1", "true", "yes", "on")) else default


def is_agent_mode(args: Any, *, env: Mapping[str, str] | None = None) -> bool:
    return output_format(args, env=env) == "agent"


is_agent = is_agent_mode


def is_json(args: Any, *, env: Mapping[str, str] | None = None) -> bool:
    return output_format(args, env=env) == "json"


def json_dumps_compact(obj: Any) -> str:
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False, sort_keys=True)


def json_envelope(command: str, status_or_code: int | str, *, summary: dict[str, Any] | None = None, data: Any = None, errors: list[str] | None = None, exit_code: int | None = None) -> dict[str, Any]:
    if isinstance(status_or_code, int):
        code, status = int(status_or_code), ("ok" if status_or_code == 0 else ("timeout" if status_or_code == 3 else ("error" if status_or_code == 2 else "failed")))
    else:
        status = str(status_or_code)
        code = int(exit_code) if exit_code is not None else (0 if status == "ok" else (3 if status == "timeout" else (2 if status == "error" else 1)))
    return {
        "version": 1, "schema_version": SCHEMA_VERSION, "sert_version": VERSION, "command": command, "status": status, "exit_code": code,
        **({"summary": summary} if summary is not None else {}), **({"data": data} if data is not None else {}), **({"errors": list(errors)} if errors else {}),
    }


def _rel_path(path_str: str | None, root: Path | None) -> str:
    if not path_str:
        return ""
    s = str(path_str).replace("\\", "/").removeprefix("./")
    if root is not None and (p := Path(path_str)).is_absolute():
        try:
            return p.resolve().relative_to(root.resolve()).as_posix()
        except (OSError, ValueError):
            pass
    return s


def _snippet_for(root: Path | None, file_path: str | None, line: int | None, radius: int = 1) -> list[str]:
    if not root or not file_path or not line or line < 1:
        return []
    p = Path(file_path) if Path(file_path).is_absolute() else root / file_path
    try:
        raw = p.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    s = max(1, line - radius)
    e = min(len(raw), line + radius, s + MAX_SNIPPET_LINES - 1)
    return [f"  {'>' if idx == line else ' '} {idx} | {raw[idx - 1].rstrip()}" for idx in range(s, e + 1)]


def _compact_repr(val: Any, limit: int = 80) -> str:
    t = repr(val) if isinstance(val, str) else json.dumps(val, ensure_ascii=False, sort_keys=True)
    return t if len(t) <= limit else t[: limit - 3] + "..."


def _value_diff(exp: Any, act: Any, path: str = "$", out: list[str] | None = None) -> list[str]:
    out = [] if out is None else out
    if len(out) >= MAX_DIFF_PATHS:
        return out
    if type(exp) is not type(act):
        out.append(f"{path}: -{_compact_repr(exp)} +{_compact_repr(act)}")
    elif isinstance(exp, dict):
        for k in sorted(set(exp) | set(act), key=str):
            if len(out) >= MAX_DIFF_PATHS: break
            kp = f"{path}.{k}" if isinstance(k, str) and k.isidentifier() else f"{path}[{k!r}]"
            if k not in exp: out.append(f"{kp}: +{_compact_repr(act[k])}")
            elif k not in act: out.append(f"{kp}: -{_compact_repr(exp[k])}")
            elif exp[k] != act[k]: _value_diff(exp[k], act[k], kp, out)
    elif isinstance(exp, list):
        for i in range(max(len(exp), len(act))):
            if len(out) >= MAX_DIFF_PATHS: break
            kp = f"{path}[{i + 1}]"
            if i >= len(exp): out.append(f"{kp}: +{_compact_repr(act[i])}")
            elif i >= len(act): out.append(f"{kp}: -{_compact_repr(exp[i])}")
            elif exp[i] != act[i]: _value_diff(exp[i], act[i], kp, out)
    elif exp != act:
        out.append(f"{path}: -{_compact_repr(exp)} +{_compact_repr(act)}")
    return out


def _format_regressions(tokens: Sequence[str]) -> list[str]:
    uniq = list(dict.fromkeys(str(t) for t in tokens if t))
    return [f"  pin: {{ regressions = {{ {', '.join(json.dumps(t) for t in uniq)} }} }}"] if uniq else []


def _format_ns(ns: int | float | None) -> str:
    if not isinstance(ns, (int, float)) or isinstance(ns, bool): return "0ns"
    if ns >= 1_000_000_000: return f"{ns / 1_000_000_000:.2f}s"
    if ns >= 1_000_000: return f"{ns / 1_000_000:.2f}ms"
    if ns >= 1_000: return f"{ns / 1_000:.2f}us"
    return f"{ns:.0f}ns"


def _is_num(val: Any) -> bool:
    return isinstance(val, (int, float)) and not isinstance(val, bool)


def _merge_parsed(parsed: markers_mod.Parsed, skips: dict[str, int], zeros: list[str], tauts: list[dict], regs: list[str], snaps: list[dict]) -> tuple[int, int, int]:
    for r, c in parsed.skipped_by_reason.items():
        if c: skips[r] = skips.get(r, 0) + int(c)
    zeros.extend(parsed.zero_assertion_tests); tauts.extend(parsed.tautologies); snaps.extend(parsed.snapshots)
    regs.extend(str(tok) for reg in parsed.regressions if (tok := (reg.get("token") or reg.get("replay") if isinstance(reg, Mapping) else str(reg))))
    if parsed.results:
        return int(parsed.results.get("passed", 0) or 0), int(parsed.results.get("failed", 0) or 0), int(parsed.results.get("skipped", 0) or 0)
    return (
        sum(1 for t in parsed.tests if t.get("status") in ("pass", "flaky")),
        sum(1 for t in parsed.tests if t.get("status") == "fail"),
        sum(1 for t in parsed.tests if t.get("status") == "skip"),
    )


def _skip_reason_line(skips: Mapping[str, Any]) -> str | None:
    parts = [f"{k}={int(v)}" for k, v in skips.items() if v]
    return ("SKIPPED_TARGETS " + " ".join(parts)) if parts else None


def format_run_agent(result: Any, *, root: Path | None = None, command: str = "run", extra_hints: list[str] | None = None, counts: dict[str, int] | None = None, tests: list[dict[str, Any]] | None = None, duration_ms: float | None = None, skipped_by_reason: dict[str, int] | None = None) -> str:
    skips, zeros, tauts, reg_tokens, snaps = dict(skipped_by_reason or {}), [], [], [], []
    if isinstance(result, Mapping):
        tests_list = list(tests if tests is not None else result.get("tests") or ())
        c = dict(counts if counts is not None else result.get("counts") or {})
        passed, failed, skipped = int(c.get("passed", result.get("passed", 0)) or 0), int(c.get("failed", result.get("failed", 0)) or 0), int(c.get("skipped", result.get("skipped", 0)) or 0)
        dur, status_code = duration_ms if duration_ms is not None else result.get("duration_ms"), int(result.get("status", 1 if failed else 0))
        for k, v in (result.get("skipped_by_reason") or {}).items():
            if v: skips[str(k)] = skips.get(str(k), 0) + int(v)
        zeros.extend(str(x) for x in result.get("zero_assertion_tests") or ()); tauts.extend(result.get("tautologies") or ()); snaps.extend(result.get("snapshots") or ())
        reg_tokens.extend(str(tok) for r in result.get("regressions") or () if (tok := (r.get("token") or r.get("replay") if isinstance(r, Mapping) else str(r))))
    elif isinstance(result, markers_mod.Parsed):
        tests_list = list(tests if tests is not None else result.tests)
        p, f, s = _merge_parsed(result, skips, zeros, tauts, reg_tokens, snaps)
        c = dict(counts or {})
        passed, failed, skipped, dur, status_code = int(c.get("passed", p)), int(c.get("failed", f)), int(c.get("skipped", s)), duration_ms, (1 if failed else 0)
    else:
        entries, tests_list, ep, ef, es = list(getattr(result, "entries", ()) or ()), list(tests if tests is not None else getattr(result, "tests", ()) or ()), 0, 0, 0
        for e in entries:
            if out_txt := getattr(e, "output", "") or "":
                p, f, s = _merge_parsed(markers_mod.parse(out_txt), skips, zeros, tauts, reg_tokens, snaps)
                ep, ef, es = ep + p, ef + f, es + s
        c = dict(counts if counts is not None else getattr(result, "counts", {}) or {})
        passed, failed, skipped = (int(c.get("passed", ep)) if c else ep), (int(c.get("failed", ef)) if c else ef), (int(c.get("skipped", es)) if c else es) or es
        dur = duration_ms if duration_ms is not None else (sum(getattr(e, "seconds", 0.0) for e in entries) * 1000.0 if entries else None)
        status_code = int(getattr(result, "status", 0))
    flaky_tests = [t for t in tests_list if t.get("status") == "flaky" or t.get("flaky")]
    head = " ".join([f"{'OK' if (status_code == 0 and failed == 0) else ('TIMEOUT' if status_code == 3 else 'FAIL')} passed={passed} failed={failed} skipped={skipped}", *([f"flaky={len(flaky_tests)}"] if flaky_tests else []), *([f"duration={int(round(dur))}ms"] if dur is not None else [])])
    lines = [head]
    for t in (t for t in tests_list if t.get("status") in ("fail", "error")):
        rel, ln, name = _rel_path(t.get("file") or t.get("entry"), root), t.get("line"), strip_ansi(str(t.get("name") or "(unnamed)"))
        loc = f"{rel}:{ln}" if (rel and ln) else rel
        lines.append(f"FAIL {name} ({loc})" if loc else f"FAIL {name}")
        if err_msg := strip_ansi(str(t.get("error") or t.get("message") or "")).strip(): lines.append(f"  {err_msg.splitlines()[0]}")
        if "expected" in t and "actual" in t: lines.extend(f"  {dp}" for dp in _value_diff(t["expected"], t["actual"]))
        lines.extend(_snippet_for(root, t.get("file") or t.get("entry"), ln, radius=1))
        if tok := (t.get("replay") or t.get("token")):
            reg_tokens.append(str(tok)); lines.append(f"  replay: sert {command} --filter {json.dumps(name)} --replay {tok}")
        elif t.get("seed") is not None:
            lines.append(f"  replay: sert {command} --filter {json.dumps(name)} --replay {t['seed']}")
    lines.extend(_format_regressions(reg_tokens))
    for ft in flaky_tests:
        lines.append(f"FLAKY {strip_ansi(str(ft.get('name') or ''))} (passed on attempt {ft.get('attempts') or 2})")
        if fe := strip_ansi(str(ft.get("firstError") or "")).strip(): lines.append(f"  first: {fe.splitlines()[0]}")
    loc_of = lambda d: f"{_rel_path(d.get('file'), root)}:{d.get('line')}" if d.get("line") else _rel_path(d.get("file"), root)
    lines.extend(f"SNAPSHOT {loc_of(s)} {s.get('kind', '')}".rstrip() for s in snaps)
    if sl := _skip_reason_line(skips): lines.append(sl)
    if zeros: lines.append(f"ZERO_ASSERTIONS {len(zeros)}: {', '.join(zeros[:8])}")
    lines.extend(f"TAUTOLOGY {loc_of(t)} {t.get('message', '')}".strip() for t in tauts)
    lines.extend(f"HINT {h}" for h in (extra_hints or ()))
    return "\n".join(lines)


def format_lint_agent(diagnostics: Sequence[Any], *, root: Path | None = None, max_items: int = MAX_AGENT_DIAGNOSTICS) -> str:
    norm = lambda d: dict(d) if isinstance(d, Mapping) else ({"file": d[0] if len(d) > 0 else "", "line": d[1] if len(d) > 1 else None, "message": d[2] if len(d) > 2 else "", "severity": d[3] if len(d) > 3 else "error", "code": d[4] if len(d) > 4 else ""} if isinstance(d, (tuple, list)) else {"message": str(d), "severity": "error"})
    items = sorted((norm(d) for d in diagnostics), key=lambda d: (_SEVERITY_ORDER.get(str(d.get("severity", "error")).lower(), 9), str(d.get("file", "")), int(d.get("line") or 0), str(d.get("code") or d.get("check") or "")))
    if not items:
        return "OK lint=0"
    err_n = sum(1 for d in items if str(d.get("severity", "error")).lower() == "error")
    lines = [f"{'FAIL' if err_n else 'OK'} lint={len(items)} errors={err_n} warnings={len(items) - err_n}"]
    for d in items[:max_items]:
        rel, ln, code = _rel_path(d.get("file"), root), d.get("line"), str(d.get("code") or d.get("check") or "").strip()
        loc = f"{rel}:{ln}" if (rel and ln) else (rel or str(d.get("check") or "lint"))
        msg = strip_ansi(str(d.get("message") or "")).strip().splitlines()[0] if d.get("message") else ""
        lines.append(f"{loc}{' [' + code + ']' if code else ''}{' ' + msg if msg else ''}")
        lines.extend(_snippet_for(root, d.get("file"), int(ln) if isinstance(ln, int) else None, radius=0))
    if len(items) > max_items:
        lines.append(f"... +{len(items) - max_items} more")
    return "\n".join(lines)


def _line_ranges(nums: list[int]) -> str:
    if not nums: return ""
    rs, s, p = [], nums[0], nums[0]
    for n in nums[1:]:
        if n == p + 1: p = n
        else: rs.append(f"L{s}-L{p}" if s != p else f"L{s}"); s = p = n
    rs.append(f"L{s}-L{p}" if s != p else f"L{s}")
    return ",".join(rs[:8]) + (",..." if len(rs) > 8 else "")


def format_coverage_agent(files: dict[str, dict[int, Any]], pct: float | None = None, *, minimum: float | None = None, uncovered_ranges_fn=None, root: Path | None = None, max_files: int = MAX_AGENT_UNCOVERED) -> str:
    tot, hit = sum(len(l) for l in files.values()), sum(sum(1 for v in l.values() if v) for l in files.values())
    pct = (100.0 * hit / tot if tot else 100.0) if pct is None else pct
    lines = [f"{'FAIL' if (minimum is not None and pct < minimum) else 'OK'} coverage={pct:.1f}% ({hit}/{tot}){f' min={minimum:.1f}%' if minimum is not None else ''}"]
    missed = sorted(((sum(1 for v in fm.values() if not v), rel, fm) for rel, fm in files.items() if any(not v for v in fm.values())), key=lambda it: (-it[0], it[1]))
    for mc, rel, fm in missed[:max_files]:
        ft = len(fm); fh = ft - mc
        rstr = uncovered_ranges_fn(fm) if uncovered_ranges_fn else _line_ranges(sorted(ln for ln, h in fm.items() if not h))
        lines.append(f"{_rel_path(rel, root)} {(100.0 * fh / ft if ft else 100.0):.1f}% ({fh}/{ft}) uncovered: {rstr}")
    if len(missed) > max_files: lines.append(f"... +{len(missed) - max_files} more files")
    return "\n".join(lines)


def format_mutate_agent(mutants: Sequence[Any], *, root: Path | None = None, max_survivors: int = MAX_AGENT_MUTANTS, minimum: float | None = None) -> str:
    killed = sum(1 for m in mutants if getattr(m, "status", "") == "KILLED")
    survived = [m for m in mutants if getattr(m, "status", "") == "SURVIVED"]
    uncov = sum(1 for m in mutants if getattr(m, "status", "") == "UNCOVERED")
    to = sum(1 for m in mutants if getattr(m, "status", "") == "TIMEOUT")
    scored = killed + len(survived) + uncov
    score = (100.0 * killed / scored) if scored else 100.0
    st = ("FAIL" if score < minimum else "OK") if minimum is not None else ("FAIL" if survived else "OK")
    lines = [f"{st} mutation_score={score:.1f}% killed={killed} survived={len(survived)} uncovered={uncov} timeout={to}"]
    for m in survived[:max_survivors]:
        mid = getattr(m, "id", "")
        lines.append(f"SURVIVED {f'{mid} ' if mid != '' else ''}{_rel_path(getattr(m, 'file', ''), root)}:{getattr(m, 'line', 0)} [{getattr(m, 'op', '')}] `{str(getattr(m, 'original', '')).strip()}` -> `{str(getattr(m, 'mutated', '')).strip()}`")
        if sf := getattr(m, "spec_filter", ""): lines.append(f"  replay: sert run --filter {json.dumps(sf)}")
    if len(survived) > max_survivors: lines.append(f"... +{len(survived) - max_survivors} more survivors")
    return "\n".join(lines)


def format_audit_agent(report: Mapping[str, Any], *, root: Path | None = None) -> str:
    zero, tauts, vac, rems, exps, stale, iss = [list(report.get(k) or ()) for k in ("zero_assertion_tests", "tautologies", "vacuous_properties", "unfuzzed_remotes", "uncovered_exports", "stale_snapshots", "issues")]
    failing = len(zero) + len(tauts) + len(vac) + len(rems) + len(stale) + len(iss) + (len(exps) if report.get("strict") else 0)
    loc = lambda d: f"{_rel_path(d.get('file'), root)}:{d.get('line')}" if d.get("line") else _rel_path(d.get("file"), root)
    lines = [
        f"{'FAIL' if failing else 'OK'} audit_issues={failing} zero_assert={len(zero)} tautologies={len(tauts)} vacuous={len(vac)} unfuzzed_remotes={len(rems)} stale_snapshots={len(stale)} uncovered_exports={len(exps)}",
        *(f"ZERO_ASSERTION {n}" for n in zero),
        *(f"TAUTOLOGY {loc(t)} {t.get('kind', '')} {t.get('message', '')}".strip() for t in tauts),
        *(f"VACUOUS {v.get('name', '')} {v.get('message', '')}".strip() for v in vac),
        *(f"UNFUZZED_REMOTE {loc(r)} {r.get('remote', '')} ({r.get('kind', '')})".strip() for r in rems),
        *(f"STALE_SNAPSHOT {s}" for s in stale),
        *(f"UNCOVERED_EXPORT {e.get('span', '')} {e.get('name', '')}".strip() for e in exps[:MAX_AGENT_UNCOVERED]),
        *([f"... +{len(exps) - MAX_AGENT_UNCOVERED} more uncovered exports"] if len(exps) > MAX_AGENT_UNCOVERED else []),
        *(f"ISSUE {i.get('kind', '')} {i.get('message', '')}".strip() for i in iss),
    ]
    if sl := _skip_reason_line(report.get("skipped_by_reason") or {}): lines.append(sl)
    return "\n".join(lines)


def format_check_agent(stages: Sequence[Mapping[str, Any]], *, exit_code: int) -> str:
    passed = [s["name"] for s in stages if s.get("status") == "ok" or s.get("ok") is True]
    skipped = [s["name"] for s in stages if s.get("status") == "skipped"]
    failed = [s for s in stages if s["name"] not in passed and s["name"] not in skipped]
    lines = [f"{'OK' if exit_code == 0 else ('TIMEOUT' if exit_code == 3 else 'FAIL')} checks={len(stages)} passed={len(passed)} failed={len(failed)}"]
    if passed: lines.append("PASSED: " + ", ".join(passed))
    if skipped: lines.append("SKIPPED: " + ", ".join(skipped))
    for s in failed:
        lines.append(f"--- FAILED {s['name']} ---")
        if body := str(s.get("detail") or s.get("output") or "").strip(): lines.extend(body.splitlines()[:35])
    return "\n".join(lines)


def format_verify_agent(report: Mapping[str, Any]) -> str:
    checks = list(report.get("checks") or ())
    return format_check_agent(checks, exit_code=0 if all(bool(c.get("ok")) for c in checks) else 1)


def format_fuzz_agent(report: Mapping[str, Any], *, root: Path | None = None) -> str:
    iters, passed, failed, seed = int(report.get("iterations", report.get("runs", 0)) or 0), int(report.get("passed", 0) or 0), int(report.get("failed", 0) or 0), report.get("seed")
    failures, tokens = list(report.get("failures") or ()), [str(t) for t in report.get("regressions") or () if t]
    st = "FAIL" if (failed > 0 or failures or int(report.get("exit_code", 0) or 0) != 0) else "OK"
    corp = report.get("corpus_entries")
    lines = [f"{st} fuzz iterations={iters} passed={passed} failed={failed}{f' seed={seed}' if seed is not None else ''}{f' corpus={corp}' if corp is not None else ''}"]
    for fail in failures:
        rel, ln = _rel_path(fail.get("file"), root), fail.get("line")
        loc = f" ({rel}:{ln})" if (rel and ln) else (f" ({rel})" if rel else "")
        lines.append(f"FAIL {fail.get('name') or '(property)'}{loc}")
        lines.extend(_snippet_for(root, fail.get("file"), ln, radius=1))
        if fail.get("counterexample") is not None: lines.append(f"  counterexample={_compact_repr(fail['counterexample'], 180)}")
        if "expected" in fail and "actual" in fail: lines.extend(f"  {dp}" for dp in _value_diff(fail["expected"], fail["actual"]))
        elif msg := (fail.get("message") or fail.get("error")): lines.extend(f"  {ml}" for ml in [x.strip() for x in str(msg).splitlines() if x.strip()][:3])
        if tok := (fail.get("replay") or fail.get("token")): tokens.append(str(tok))
    lines.extend(_format_regressions(tokens))
    return "\n".join(lines)


def format_bench_agent(benchmarks: Sequence[Mapping[str, Any]], *, baseline: Sequence[Mapping[str, Any]] | Mapping[str, Any] | None = None, regression_threshold: float = 0.15) -> str:
    if not benchmarks:
        return "OK benches=0"
    bmap: dict[str, Mapping[str, Any]] = {}
    if isinstance(baseline, Mapping):
        bmap.update({str(k): v for k, v in baseline.items() if isinstance(v, Mapping)})
    elif baseline is not None:
        for row in baseline:
            if isinstance(row, Mapping) and row.get("name"):
                bmap[f"{row.get('file', '')}::{row['name']}" if row.get("file") else str(row["name"])] = row
                bmap.setdefault(str(row["name"]), row)
    regs, rows = 0, []
    for b in benchmarks:
        name, med, iqr, ops, alloc = str(b.get("name", "(bench)")), b.get("medianNs", 0), b.get("iqrNs", 0), b.get("opsPerSec", 0), b.get("allocKb", 0)
        dtag = atag = ""
        hit = False
        if prev := (bmap.get(f"{b.get('file', '')}::{name}" if b.get("file") else name) or bmap.get(name)):
            if _is_num(pm := prev.get("medianNs")) and pm > 0 and _is_num(med):
                r = (float(med) - float(pm)) / float(pm)
                hit, dtag = (True, f" REGRESSION +{r * 100.0:.1f}%") if r > regression_threshold else ((False, f" FASTER {r * 100.0:.1f}%") if r < -regression_threshold else (False, f" {r * 100.0:+.1f}%"))
            if _is_num(pa := prev.get("allocKb")) and _is_num(alloc):
                if pa > 0 and (ar := (float(alloc) - float(pa)) / float(pa)) > regression_threshold:
                    hit, atag = True, f" ALLOC_REGRESSION +{ar * 100.0:.1f}%"
                elif pa == 0 and float(alloc) > 0:
                    hit, atag = True, f" ALLOC_REGRESSION +100.0% (0.0->{float(alloc):.1f}KB)"
        regs += int(hit)
        rows.append(f"  {name}: median={_format_ns(med)} iqr={_format_ns(iqr)} ops={ops:.0f}/s alloc={alloc:.1f}KB iters={b.get('iterations', 0)}x{b.get('samples', 0)}{dtag}{atag}")
    return "\n".join([f"{'FAIL' if regs else 'OK'} benches={len(benchmarks)} regressions={regs}", *rows])
