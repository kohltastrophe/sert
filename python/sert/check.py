"""Orchestrate `sert check`: lint, tests, coverage, audit, incremental mutation, and Studio."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr, redirect_stdout, suppress
from dataclasses import dataclass
import io
from pathlib import Path
import sys
import time
from typing import Any

from . import agent, audit, config as config_mod, coverage, fetch, graph, lint, markers, run
from .util import FAILED, INFRA, OK, SertError, add_format_args, as_list, supported_kwargs, worst


@dataclass
class CheckContext:
    root: Path
    cfg: config_mod.Config
    diff_rev: str | None = None
    _diff_lines: dict[str, set[int]] | None = None
    _graph: Any = None
    _cov_files: dict[str, dict[int, bool]] | None = None
    _cov_loaded: bool = False
    _diff_loaded: bool = False

    def diff_lines(self) -> dict[str, set[int]]:
        if not self._diff_loaded:
            self._diff_loaded = True
            self._diff_lines = coverage.git_diff_lines(self.root, self.diff_rev) if self.diff_rev else {}
        return self._diff_lines or {}

    def dep_graph(self):
        if self._graph is None:
            self._graph = graph.build_graph(self.root)
        return self._graph

    def cov_files(self) -> dict[str, dict[int, bool]]:
        if not self._cov_loaded:
            self._cov_loaded = True
            cp = coverage.output_path(self.cfg, self.root)
            self._cov_files = coverage.parse(cp, root=self.root) if cp.is_file() else {}
        return self._cov_files or {}


def _is_real(fn: Any, expected_mod: str) -> bool:
    return getattr(fn, "__module__", "") == expected_mod


def _stage_record(name: str, code: int, detail: str = "", *, skipped: bool = False) -> dict[str, Any]:
    st = "skipped" if skipped else ("ok" if code == 0 else ("timeout" if code == 3 else "failed"))
    return {"name": name, "status": st, "exit_code": int(code), **({"detail": detail} if detail else {})}


def _watch_snapshot(root: Path) -> dict[str, int]:
    snap: dict[str, int] = {}
    for p in (*(root / n for n in ("sert.toml", "sert.local.toml", "default.project.json")), *(f for sub in ("src", "test", "tests") if (root / sub).is_dir() for f in (root / sub).rglob("*.luau"))):
        if p.is_file():
            with suppress(OSError):
                snap[p.relative_to(root).as_posix()] = p.stat().st_mtime_ns
    return snap


def watch_check_loop(args: argparse.Namespace, root: Path, cfg: Any, *, max_cycles: int | None = None, interval: float = 0.25, out=None, err=None) -> int:
    err_s, cycle, last_rc, prev = sys.stderr if err is None else err, 0, OK, _watch_snapshot(root)
    while max_cycles is None or cycle < max_cycles:
        cycle += 1
        ns = argparse.Namespace(**vars(args)); ns.watch = False
        try:
            last_rc = cmd_check(ns, root, config_mod.load(root))
        except SertError as exc:
            print(f"check --watch: error: {exc}", file=err_s, flush=True); last_rc = exc.code
        except KeyboardInterrupt:
            return 130
        if max_cycles is not None and cycle >= max_cycles:
            break
        while True:
            try:
                time.sleep(interval)
            except KeyboardInterrupt:
                return 130
            if (cur := _watch_snapshot(root)) != prev:
                changed = sorted((set(cur) ^ set(prev)) | {k for k in set(cur) & set(prev) if cur[k] != prev[k]})
                prev = cur
                print(f"changed: {', '.join(changed[:5])}", file=err_s, flush=True)
                break
    return last_rc


def _capture(quiet: bool, fn):
    buf = io.StringIO()
    with redirect_stdout(buf if quiet else sys.stdout), redirect_stderr(buf if quiet else sys.stderr):
        return fn(), buf.getvalue().strip()


def _invoke_lint(lint_args: argparse.Namespace, root: Path, cfg: Any, *, skip_fetch: bool | None = None, out=None, err=None) -> int:
    if not _is_real(lint.cmd_lint, "sert.lint"):
        return lint.cmd_lint(lint_args, root, cfg, **supported_kwargs(lint.cmd_lint, skip_fetch=skip_fetch))
    return lint.cmd_lint_streams(lint_args, root=root, cfg=cfg, **supported_kwargs(lint.cmd_lint_streams, skip_fetch=skip_fetch), out=out, err=err)


def _invoke_stage1_run(run_args: argparse.Namespace, root: Path, cfg: Any, *, skip_fetch: bool | None = None, affected_result=None, out=None, err=None):
    if not _is_real(run.cmd_run, "sert.run"):
        return run.cmd_run(run_args, root, cfg, **supported_kwargs(run.cmd_run, skip_fetch=skip_fetch)), None, []
    return run.execute_run(run_args, root=root, cfg=cfg, **supported_kwargs(run.execute_run, skip_fetch=skip_fetch, affected_result=affected_result, out=out, err=err))


def cmd_check(args: argparse.Namespace, root: Path | None = None, cfg: Any = None) -> int:
    rroot = config_mod.find_root(root if root is not None else getattr(args, "root", None))
    cfg = config_mod.load(rroot) if cfg is None else cfg
    if getattr(args, "watch", False):
        return watch_check_loop(args, rroot, cfg)

    fmt, changed_rev, strict = agent.output_format(args), getattr(args, "changed", None), bool(getattr(args, "strict", False))
    quiet, diff_rev = fmt != "human", getattr(args, "diff", None) or changed_rev
    want_audit = (bool(getattr(args, "audit", False)) or strict or changed_rev is not None) and not bool(getattr(args, "no_audit", False))
    want_mutate = (bool(getattr(args, "mutate", False)) or changed_rev is not None) and not bool(getattr(args, "no_mutate", False))
    has_studio = bool(config_mod.section_table(cfg, "studio"))
    want_studio, no_studio = bool(getattr(args, "studio", False)) or (changed_rev is not None and has_studio), bool(getattr(args, "no_studio", False))
    cov_min = getattr(args, "coverage_min", None)
    cov_min = getattr(args, "min", None) if cov_min is None else cov_min

    is_cfg = isinstance(cfg, config_mod.Config)
    real_lint = _is_real(_invoke_lint, "sert.check") and _is_real(lint.cmd_lint, "sert.lint")
    real_run = _is_real(_invoke_stage1_run, "sert.check") and _is_real(run.cmd_run, "sert.run")
    pre_fetched = False
    if is_cfg and real_lint and real_run:
        fetch.refresh_overrides(cfg); fetch.ensure_fetched(cfg); pre_fetched = True

    ctx = CheckContext(rroot, cfg if is_cfg else config_mod.Config(rroot, cfg if isinstance(cfg, dict) else {}, {}, False), diff_rev=diff_rev)
    stages, codes, sub_fmt = [], [], "agent" if quiet else "human"
    lint_args = argparse.Namespace(root=str(rroot), fix=bool(getattr(args, "fix", False)), dry_run=False, skip=[], only=None, format=sub_fmt, agent=False, files=[], changed=None)
    run_args = run.make_run_args(root=str(rroot), coverage=True, compact=bool(getattr(args, "compact", False)), affected=changed_rev, jobs=getattr(args, "jobs", None), timeout=getattr(args, "timeout", None), ci=bool(getattr(args, "ci", False)), format=sub_fmt, retry=0)

    lint_out, lint_err, run_out, run_err = io.StringIO(), io.StringIO(), io.StringIO(), io.StringIO()
    pre_affected = None
    if changed_rev is not None and is_cfg and real_run:
        modified = set(ctx.diff_lines())
        pre_affected = (graph.affected_specs_for_files(rroot, cfg, modified, dep_graph=ctx.dep_graph()) if modified else [], modified)

    def _call_lint(lo, le) -> int:
        return _invoke_lint(lint_args, rroot, cfg, **supported_kwargs(_invoke_lint, skip_fetch=True if pre_fetched else None, out=lo, err=le))

    def _call_run(ro, re_):
        return _invoke_stage1_run(run_args, rroot, cfg, **supported_kwargs(_invoke_stage1_run, skip_fetch=True if pre_fetched else None, affected_result=pre_affected, out=ro, err=re_))

    if not bool(getattr(args, "fix", False)) and real_lint and real_run:
        with ThreadPoolExecutor(max_workers=2) as pool:
            fl, fr = pool.submit(_call_lint, lint_out, lint_err), pool.submit(_call_run, run_out if quiet else sys.stdout, run_err if quiet else sys.stderr)
            lint_code = fl.result()
            run_code, run_res, parsed_list = fr.result()
        if not quiet:
            if lint_out.getvalue(): sys.stdout.write(lint_out.getvalue()); sys.stdout.flush()
            if lint_err.getvalue(): sys.stderr.write(lint_err.getvalue()); sys.stderr.flush()
    else:
        lint_code = _call_lint(lint_out if quiet else sys.stdout, lint_err if quiet else sys.stderr)
        run_code, run_res, parsed_list = _call_run(run_out if quiet else sys.stdout, run_err if quiet else sys.stderr)

    stages += [_stage_record("lint", lint_code, (lint_out.getvalue() + lint_err.getvalue()).strip()), _stage_record("tests", run_code, (run_out.getvalue() + run_err.getvalue()).strip())]
    codes += [lint_code, run_code]
    if (run_cov := getattr(run_res, "_cov_files", None)) is not None:
        ctx._cov_files, ctx._cov_loaded = run_cov, True

    if bool(config_mod.section_table(cfg, "coverage")) or coverage.output_path(ctx.cfg, rroot).is_file() or not _is_real(coverage.cmd_coverage, "sert.coverage"):
        cov_args = argparse.Namespace(root=str(rroot), file=None, diff=diff_rev, uncovered=bool(getattr(args, "uncovered", False)), min=cov_min, badge=False, format=sub_fmt, agent=False, include=None, exclude=None)
        if not _is_real(coverage.cmd_coverage, "sert.coverage"):
            cov_code, cov_detail = coverage.cmd_coverage(cov_args, rroot, cfg), ""
        else:
            def _do_cov():
                try:
                    return coverage.cmd_coverage(cov_args, root=rroot, cfg=cfg if is_cfg else None, **supported_kwargs(coverage.cmd_coverage, cov_files=ctx.cov_files() if is_cfg else None, diff_lines=ctx.diff_lines() if (diff_rev and is_cfg) else None))
                except SertError as exc:
                    print(exc); return exc.code
            cov_code, cov_detail = _capture(quiet, _do_cov)
        stages.append(_stage_record("coverage", cov_code, cov_detail)); codes.append(cov_code)

    if want_audit:
        comb = "\n".join(e.output for e in getattr(run_res, "entries", ())) if run_res is not None else ""
        if not comb and parsed_list: comb = "[sert-done] {}\n"
        ac, arep = audit.run_audit(rroot, cfg if is_cfg else None, diff=diff_rev, strict=strict, allow_unfuzzed_remotes=bool(getattr(args, "allow_unfuzzed_remotes", False)), run_output=comb or None, skip_run=not bool(comb), cov_files=ctx.cov_files() if is_cfg else None, diff_lines=ctx.diff_lines() if (diff_rev and is_cfg) else None, dep_graph=ctx.dep_graph() if (diff_rev and is_cfg) else None)
        atxt = audit._format_audit_output(sub_fmt, ac, arep, root=rroot)
        if not quiet and atxt: print(atxt, flush=True)
        stages.append(_stage_record("audit", ac, atxt)); codes.append(ac)

    if want_mutate:
        run_mut = True
        if changed_rev is not None and not getattr(args, "mutate", False):
            cm, dm = ctx.cov_files(), ctx.diff_lines()
            inc = [str(p) for p in as_list(ctx.cfg.get("mutate.include") or ctx.cfg.get("coverage.include") or ["src"])]
            exc = [str(p) for p in as_list(ctx.cfg.get("mutate.exclude") or ctx.cfg.get("coverage.exclude") or [])]
            run_mut = any(coverage.included(rel, inc) and not (exc and coverage.included(rel, exc)) and any(cm.get(rel, {}).get(ln) for ln in lns) for rel, lns in dm.items())
        if run_mut:
            from . import mutate as mutate_mod
            m_args = argparse.Namespace(root=str(rroot), paths=[], diff=diff_rev, no_coverage_run=True, jobs=getattr(args, "jobs", None), timeout=getattr(args, "timeout", None), max_mutants=None, min=None, operators=None, no_cache=False, strict_cache=False, coverage_file=None, format=sub_fmt, agent=False, program_args=[])
            mc, md = _capture(quiet, lambda: mutate_mod.main(m_args))
            stages.append(_stage_record("mutate", mc, md)); codes.append(mc)

    skips = {k: sum(int(p.skipped_by_reason.get(k, 0)) for p in parsed_list) for k in ("explicit", "roblox", "server", "client")}
    engine_skipped = skips["roblox"] + skips["server"] + skips["client"]
    if no_studio:
        if engine_skipped > 0 and not getattr(args, "allow_skipped_targets", False):
            msg = f"{engine_skipped} engine-targeted tests skipped under --no-studio; run `{'sert studio --affected ' + changed_rev if changed_rev else 'sert studio'}` (or pass --allow-skipped-targets)"
            if not quiet: print(f"check: {msg}", file=sys.stderr, flush=True)
            stages.append(_stage_record("studio", FAILED, msg)); codes.append(FAILED)
    elif want_studio and has_studio:
        from . import studio as studio_mod
        st_id = getattr(args, "studio_id", None)
        def _run_studio(chk: bool, wrm: bool, aff: str | None) -> int:
            argv = ["--root", str(rroot), *(["--check"] if chk else []), *(["--warm"] if wrm else []), *(["--studio", str(st_id)] if st_id else []), *(["--affected", str(aff)] if aff is not None else []), "--format", sub_fmt]
            if not _is_real(studio_mod.main, "sert.studio"):
                return studio_mod.main(studio_mod.build_parser(None, studio_mod.Hooks(), load_suite_hooks=False).parse_args(argv))
            return studio_mod.run(argv)
        if getattr(args, "studio", False) and changed_rev is None:
            sc, sd = _capture(quiet, lambda: _run_studio(True, False, None))
        else:
            sc, sd = _capture(quiet, lambda: _run_studio(False, True, changed_rev))
            if sc == INFRA:
                sc, sd = _capture(quiet, lambda: _run_studio(False, False, changed_rev))
        stages.append(_stage_record("studio", sc, sd)); codes.append(sc)

    exit_code = worst(codes)
    if fmt == "json":
        print(agent.json_dumps_compact(agent.json_envelope("check", exit_code, summary={"stages": len(stages), "passed": sum(1 for s in stages if s["status"] == "ok"), "failed": sum(1 for s in stages if s["status"] not in ("ok", "skipped")), "engine_skipped": engine_skipped}, data={"stages": stages})), flush=True)
    elif fmt == "agent":
        print(agent.format_check_agent(stages, exit_code=exit_code), flush=True)
    return exit_code


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("check")
    p.add_argument("--changed", nargs="?", const="HEAD", default=None, metavar="REV", help="run TIA-affected tests and closed-loop audit/mutate/Studio verification against REV (default: HEAD)")
    p.add_argument("--diff", nargs="?", const="HEAD", default=None, metavar="REV", help="evaluate coverage and audit over changes since REV (default: HEAD)")
    p.add_argument("--min", "--coverage-min", dest="coverage_min", type=float, default=None, metavar="PCT", help="override minimum coverage percentage")
    p.add_argument("--audit", action="store_true", help="run anti-reward-hacking & uncovered export audit stage")
    p.add_argument("--no-audit", action="store_true", help="skip audit stage even with --changed or --strict")
    p.add_argument("--mutate", action="store_true", help="run incremental mutation testing over covered modified src/ lines")
    p.add_argument("--no-mutate", action="store_true", help="skip incremental mutation testing")
    p.add_argument("--strict", action="store_true", help="fail audit stage on uncovered public exports (implies --audit)")
    p.add_argument("--allow-unfuzzed-remotes", action="store_true", help="waive missing remote fuzz coverage in audit")
    p.add_argument("--allow-skipped-targets", action="store_true", help="allow --no-studio even when roblox/server/client targets were skipped")
    p.add_argument("--compact", action="store_true", help="suppress passing lines during the test run")
    p.add_argument("--uncovered", action="store_true", help="print missed source lines in the coverage summary")
    p.add_argument("--fix", action="store_true", help="format files with StyLua before checking")
    p.add_argument("--watch", action="store_true", help="watch project files and re-run check on edits")
    p.add_argument("--studio", action="store_true", help="also run `sert studio --check` when [studio] is configured")
    p.add_argument("--no-studio", action="store_true", help="skip Studio execution")
    p.add_argument("--studio-id", default=None, metavar="ID", help="target a specific warm Roblox Studio instance")
    p.add_argument("--timeout", type=float, default=None, help="per-entry timeout in seconds")
    p.add_argument("-j", "--jobs", type=int, default=None, help="max parallel entries")
    p.add_argument("--ci", action="store_true", help="run in CI mode")
    add_format_args(p, agent_help="token-efficient summary for AI agents")
    p.set_defaults(func=main)


def main(args) -> int:
    cfg = config_mod.from_args(args)
    return cmd_check(args, cfg.root, cfg)
