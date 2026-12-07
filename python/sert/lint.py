"""Run `sert lint`: StyLua, Selene, luau-lsp analyze + type probes (merged per solver), stub & extra checks."""

from __future__ import annotations

import argparse
from contextlib import suppress
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any

from . import agent, config as config_mod, coverage as coverage_mod, fetch, rules as rules_mod
from .util import FAILED, OK, SertError, add_format_args, annotate, as_list, expand_globs, need, posix, supported_kwargs, which

CHECKS, SOLVERS = ("stylua", "selene", "analyze", "types", "rules", "stub", "extra"), ("new", "old")
_DIAG_RE = re.compile(r"^(?P<file>.+?)\((?P<line>\d+),\d+\):\s*(?P<msg>.+)$")
_EXPECT_RE = re.compile(r"--\s*expect-error\b")
_LINT_CODES = frozenset({
    "LocalUnused", "DuplicateLocal", "SameLineStatement", "LocalShadow", "MultiLineStatement", "GlobalUsedAsLocal",
    "DeprecatedApi", "ImportUnused", "UnknownGlobal", "UninitializedLocal", "FunctionUnused", "UnreachableCode",
    "ComparisonPrecedence", "DivideByZero", "TableLiteral", "FormatString", "ImplicitReturn", "DuplicateCondition",
    "DuplicateFunction", "RedundantNativeAttribute", "LocalFunctionUnused", "IntegerParsing", "TableOperations",
})


def is_lint(message: str) -> bool:
    code = message.split(":", 1)[0].strip()
    return False if code in ("TypeError", "SyntaxError") else (code in _LINT_CODES or not code.endswith("Error"))


def solvers(raw: Any) -> list[str]:
    vals = [str(s) for s in as_list(raw)] if raw is not None else ["new"]
    if bad := [s for s in vals if s not in SOLVERS]:
        raise SertError(f"unknown solver {bad[0]!r} (expected one of {', '.join(SOLVERS)})")
    return vals


def expand(root: Path, globs: Any) -> tuple[list[str], list[str]]:
    missing: list[str] = []
    return [posix(p, root) for p in expand_globs(root, as_list(globs), missing=missing)], missing


def expected_lines(text: str) -> set[int]:
    return {i for i, line in enumerate(text.splitlines(), 1) if _EXPECT_RE.search(line)}


def compare(rel: str, expected: set[int], actual: set[int], solver: str) -> str | None:
    if not expected:
        return f"{rel} is in [types].fail but has no `-- expect-error` lines"
    if expected != actual:
        return f"{rel} should fail to type-check on lines {sorted(expected)}, but failed on {sorted(actual)} under the {solver} solver"
    return None


def _norm_diag_file(cfg: config_mod.Config, raw_file: str) -> str:
    if (p := Path(raw_file)).is_absolute():
        with suppress(ValueError):
            return p.resolve().relative_to(cfg.root.resolve()).as_posix()
    return raw_file.replace("\\", "/").removeprefix("./")


def diagnostics(cfg: config_mod.Config, output: str) -> list[tuple[str, int, str]]:
    return [(_norm_diag_file(cfg, m.group("file")), int(m.group("line")), m.group("msg").strip()) for line in output.splitlines() if (m := _DIAG_RE.match(line.strip()))]


def error_lines(cfg: config_mod.Config, output: str, *, errors_only: bool = True) -> dict[str, set[int]]:
    by_file: dict[str, set[int]] = {}
    for file, line, msg in diagnostics(cfg, output):
        if not (errors_only and is_lint(msg)):
            by_file.setdefault(file, set()).add(line)
    return by_file


def default_ignores(cfg: config_mod.Config) -> list[str]:
    return [".sert/**", *(str(g) for g in as_list(cfg.get("lint.ignore"))), *(f"**/{n}/**" for fd in as_list(cfg.get("types.fail")) if (n := str(fd).strip("/\\")))]


def default_paths(cfg: config_mod.Config) -> list[str]:
    return [str(p) for p in as_list(cfg.get("lint.paths"))] or [d for d in ("src", "test", "tests") if (cfg.root / d).exists()]


def analyze_groups(cfg: config_mod.Config) -> list[dict[str, Any]]:
    if isinstance(raw := cfg.get("lint.analyze"), list) and raw:
        return [{"name": str(g.get("name", "")), **g} for g in raw if isinstance(g, dict)]
    return [{"name": "", "paths": paths}] if (paths := default_paths(cfg)) else []


def _project_file(cfg: config_mod.Config) -> Path | None:
    proj = cfg.get("lint.project")
    if proj is False:
        return None
    p = cfg.root / (proj if isinstance(proj, str) else "default.project.json")
    return p if p.is_file() else None


def _sourcemap_fingerprint(root: Path, proj: Path, rojo: str | None = None) -> str:
    h = hashlib.sha256(b"abs-nonscripts-v1\0")
    if rojo:
        h.update(str(rojo).encode("utf-8"))
        with suppress(OSError):
            st = Path(rojo).stat()
            h.update(f":{st.st_mtime_ns}:{st.st_size}".encode("utf-8"))
    with suppress(OSError):
        h.update(proj.read_bytes())
    entries = []
    for base, dirs, files in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in (".git", ".sert", "node_modules"))
        rb = Path(base).relative_to(root).as_posix()
        entries.extend((f"{rb}/{f}" if rb != "." else f) for f in sorted(files) if f.endswith((".luau", ".lua", ".json")))
    h.update("\n".join(entries).encode("utf-8"))
    return h.hexdigest()


class Workspace:
    def __init__(self, cfg: config_mod.Config, *, dry_run: bool = False) -> None:
        self.cfg, self.dry_run, self._tmp, self.dir, self.sourcemap = cfg, dry_run, None, cfg.root / ".sert/lint", None

    def __enter__(self) -> Workspace:
        if not self.dry_run:
            self._tmp = tempfile.TemporaryDirectory(prefix="sert-lint-")
            self.dir = Path(self._tmp.name)
        return self

    def __exit__(self, *_exc: object) -> None:
        if self._tmp is not None:
            with suppress(OSError):
                self._tmp.cleanup()
            self._tmp = None

    def settings_file(self, solver: str) -> Path:
        path = self.dir / f"{solver}-solver.json"
        if not self.dry_run:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps({"luau-lsp.fflags.enableNewSolver": solver == "new"}) + "\n", encoding="utf-8")
        return path

    def build_sourcemap(self) -> tuple[str, bool]:
        if (proj := _project_file(self.cfg)) is None:
            return "", True
        sm, meta = self.cfg.root / ".sert/sourcemap.json", self.cfg.root / ".sert/sourcemap.sha256"
        if self.dry_run:
            self.sourcemap = sm
            return f"rojo sourcemap {posix(proj, self.cfg.root)} --absolute --include-non-scripts --output {posix(sm, self.cfg.root)}", True
        if (rojo := which("rojo", self.cfg.root)) is None:
            self.sourcemap = None
            return "rojo not found on PATH; skipping sourcemap", False
        fp = _sourcemap_fingerprint(self.cfg.root, proj, rojo)
        if sm.is_file() and meta.is_file():
            with suppress(OSError):
                if meta.read_text(encoding="utf-8").strip() == fp:
                    self.sourcemap = sm
                    return "", True
        sm.parent.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run([rojo, "sourcemap", str(proj), "--absolute", "--include-non-scripts", "--output", str(sm)], cwd=self.cfg.root, capture_output=True, text=True)
        if proc.returncode != 0:
            self.sourcemap = None
            return (proc.stderr or proc.stdout or "rojo sourcemap failed").strip(), False
        with suppress(OSError):
            meta.write_text(fp + "\n", encoding="utf-8")
        self.sourcemap = sm
        return "", True

    def analyze_command(self, solver: str, defs: Path | None, files: list[str], ignore: list[str], *, platform: str | None = None, definitions: list[str] | None = None, sourcemap: bool = True) -> list[str]:
        lsp = "luau-lsp" if self.dry_run else need("luau-lsp", self.cfg.root)
        return [
            lsp, "analyze", f"--settings={self.settings_file(solver)}",
            *([f"--platform={platform}"] if platform else []),
            *([f"--defs={posix(defs, self.cfg.root)}"] if defs is not None else []),
            *(f"--defs={d}" for d in (definitions or ())),
            *([f"--sourcemap={posix(self.sourcemap, self.cfg.root)}"] if sourcemap and self.sourcemap is not None else []),
            *(f"--ignore={g}" for g in ignore),
            *files,
        ]


def run_analyze(cfg: config_mod.Config, argv: list[str]) -> tuple[int, str]:
    proc = subprocess.run(argv, cwd=cfg.root, capture_output=True, text=True, encoding="utf-8", errors="replace")
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def shipped_stub() -> bytes:
    return fetch.stub_bytes()


def stub_problem(root: Path) -> str | None:
    stub = Path(root) / "tools/sert.py"
    if not stub.is_file() or stub.read_bytes().replace(b"\r\n", b"\n") == shipped_stub().replace(b"\r\n", b"\n"):
        return None
    return "tools/sert.py differs from the stub shipped with sert (run `sert init --force` or update tools/sert.py)"


def _gather_probe_files(root: Path, raw_paths: Any) -> list[str]:
    files: list[str] = []
    for rel in expand(root, raw_paths)[0]:
        p = root / rel
        if p.is_file() and p.suffix == ".luau":
            files.append(rel)
        elif p.is_dir():
            files.extend(posix(c, root) for c in sorted(p.rglob("*.luau")))
    return sorted(dict.fromkeys(files))


def _resolve_scope_files(cfg: config_mod.Config, raw_files: list[str], changed: str | None) -> list[str] | None:
    if not raw_files and changed is None:
        return None
    items = [posix(Path(f).resolve(), cfg.root) if Path(f).is_absolute() else rules_mod._strip_dot_slash(f) for f in raw_files]
    if changed is not None:
        items.extend(p for p in sorted(coverage_mod.git_diff_lines(cfg.root, changed)) if p.endswith(".luau") and (cfg.root / p).is_file())
    return sorted(dict.fromkeys(items))


class Lint:
    def __init__(self, cfg: config_mod.Config, dry_run: bool = False, skip: set[str] | None = None, *, only: set[str] | None = None, fix: bool = False, skip_fetch: bool = False, fmt: str = "human", out=None, err=None, files: list[str] | None = None) -> None:
        self.cfg, self.dry_run, self.skip, self.only, self.fix, self.skip_fetch, self.fmt = cfg, dry_run, set(skip or ()), set(only) if only else None, fix, skip_fetch, fmt
        self.out, self.err, self.scope_files = sys.stdout if out is None else out, sys.stderr if err is None else err, files
        self.failed: list[str] = []
        self.checks_run: list[str] = []
        self.diagnostics: list[dict[str, Any]] = []

    def enabled(self, name: str) -> bool:
        return (name in self.only) if self.only is not None else (name not in self.skip)

    def say(self, msg: str) -> None:
        if self.fmt == "human" and self.dry_run:
            print(msg, file=self.out, flush=True)

    def _record_diag(self, check: str, message: str, *, file: str = "", line: int | None = None, severity: str = "error", code: str = "") -> None:
        self.diagnostics.append({"check": check, "file": file, "line": line, "severity": severity, "code": code or check, "message": message})

    def fail(self, check: str, message: str) -> None:
        if check not in self.failed:
            self.failed.append(check)
        if self.fmt == "human":
            print(f"lint ({check}): {message}", file=self.err, flush=True)

    def tool(self, name: str) -> str:
        return name if self.dry_run else need(name, self.cfg.root)

    def _run_tool_cmd(self, check: str, argv: list[str], fail_msg: str, on_fail=None) -> None:
        self.say("$ " + " ".join(argv))
        if self.dry_run:
            return
        code, combined = run_analyze(self.cfg, argv)
        if self.fmt == "human" and combined:
            print(combined, end="" if combined.endswith("\n") else "\n", file=self.out if code == 0 else self.err, flush=True)
        if code != 0:
            if on_fail:
                on_fail(combined)
            self.fail(check, fail_msg)

    def _can_merge_analyze_and_types(self, groups: list[dict[str, Any]], pass_files: list[str], fail_files: list[str]) -> bool:
        if self.dry_run or self.scope_files is not None or not (self.enabled("analyze") and self.enabled("types")) or not (pass_files or fail_files) or len(groups) != 1:
            return False
        g, cfg = groups[0], self.cfg
        if g.get("platform") or g.get("defs") is False or g.get("sourcemap") is False or cfg.get("types.defs") is False or cfg.get("types.sourcemap") is False:
            return False
        if [str(d) for d in as_list(g.get("definitions"))] != [str(d) for d in as_list(cfg.get("types.definitions"))]:
            return False
        return set(solvers(g.get("solvers", cfg.get("lint.solvers")))) >= set(solvers(cfg.get("types.solvers", cfg.get("lint.solvers"))))

    def _record_lsp_output(self, solver: str, output: str, *, check: str = "analyze") -> bool:
        had_err = False
        for file, line, msg in diagnostics(self.cfg, output):
            sev = "warning" if is_lint(msg) else "error"
            had_err = had_err or sev == "error"
            self._record_diag(check, msg, file=file, line=line, severity=sev, code=msg.split(":", 1)[0].strip())
            if self.fmt == "human":
                annotate(sev, msg, file=file, line=line, title=f"luau-lsp ({solver} solver)", out=self.out)
        return had_err

    def _evaluate_probes(self, solver: str, pass_files: list[str], fail_files: list[str], err_map: dict[str, set[int]]) -> None:
        for rel in pass_files:
            if err_map.get(rel):
                msg = f"{rel} should analyze clean under the {solver} solver, but failed on {sorted(err_map[rel])}"
                self._record_diag("types", msg, file=rel, line=min(err_map[rel]))
                self.fail("types", msg)
        for rel in fail_files:
            exp = expected_lines((self.cfg.root / rel).read_text(encoding="utf-8", errors="replace"))
            if prob := compare(rel, exp, err_map.get(rel, set()), solver):
                self._record_diag("types", prob, file=rel, line=min(exp) if exp else None)
                self.fail("types", prob)

    def _run_merged(self, ws: Workspace, group: dict[str, Any], defs: Path | None, pass_files: list[str], fail_files: list[str]) -> None:
        cfg = self.cfg
        files, unmatched = expand(cfg.root, group["paths"])
        for g in unmatched:
            self.fail("analyze", f"{g} matches nothing")
        targets = list(dict.fromkeys([*files, *pass_files, *fail_files]))
        ignore = [".sert/**", *(str(g) for g in as_list(cfg.get("lint.ignore"))), *(str(g) for g in as_list(group.get("ignore")))]
        fail_set, type_solvers = set(fail_files), set(solvers(cfg.get("types.solvers", cfg.get("lint.solvers"))))
        defs_list = [str(d) for d in [*as_list(cfg.get("lint.definitions")), *as_list(group.get("definitions"))]]
        had_type_fail = "types" in self.failed
        for solver in solvers(group.get("solvers", cfg.get("lint.solvers"))):
            code, output = run_analyze(cfg, ws.analyze_command(solver, defs, targets, ignore, definitions=defs_list, sourcemap=True))
            nf_lines, any_diag = [], False
            for rl in output.splitlines():
                if m := _DIAG_RE.match(rl.strip()):
                    any_diag = True
                    if _norm_diag_file(cfg, m.group("file")) not in fail_set:
                        nf_lines.append(rl)
                elif rl.strip():
                    nf_lines.append(rl)
            if self.fmt == "human" and nf_lines:
                print("\n".join(nf_lines), file=self.out, flush=True)
            if self._record_lsp_output(solver, "\n".join(nf_lines)) or (code != 0 and not any_diag):
                self.fail("analyze", f"luau-lsp analyze ({solver} solver) reported problems")
            if solver in type_solvers:
                self._evaluate_probes(solver, pass_files, fail_files, error_lines(cfg, output, errors_only=True))
        if not had_type_fail and "types" not in self.failed and self.fmt == "human":
            print(f"types: {len(pass_files)} clean and {len(fail_files)} failing probes hold under {' and '.join(solvers(cfg.get('types.solvers', cfg.get('lint.solvers'))))}", file=self.out, flush=True)

    def analyze(self, ws: Workspace, group: dict[str, Any], defs: Path | None) -> None:
        cfg = self.cfg
        files, unmatched = ([f for f in self.scope_files if f.endswith(".luau") or (cfg.root / f).is_dir()], []) if self.scope_files is not None else expand(cfg.root, group["paths"])
        if self.scope_files is not None and not files:
            return
        label = f"[[lint.analyze]] {group['name']}: " if group.get("name") else ""
        for g in unmatched:
            self.fail("analyze", f"{label}{g} matches nothing")
        ignore = default_ignores(cfg) + [str(g) for g in as_list(group.get("ignore"))]
        defs_list = [str(d) for d in [*as_list(cfg.get("lint.definitions")), *as_list(group.get("definitions"))]]
        for solver in solvers(group.get("solvers", cfg.get("lint.solvers"))):
            argv = ws.analyze_command(solver, defs if group.get("defs", True) else None, files, ignore, platform=group.get("platform"), definitions=defs_list, sourcemap=group.get("sourcemap", True))
            self.say("$ " + " ".join(argv))
            if not self.dry_run:
                code, output = run_analyze(cfg, argv)
                if self.fmt == "human" and output:
                    print(output, end="" if output.endswith("\n") else "\n", file=self.out, flush=True)
                self._record_lsp_output(solver, output)
                if code != 0:
                    self.fail("analyze", f"{label}luau-lsp analyze ({solver} solver) reported problems")

    def _run_types(self, ws: Workspace, defs: Path | None, pass_files: list[str], fail_files: list[str]) -> None:
        cfg = self.cfg
        t_solvers, defs_arg = solvers(cfg.get("types.solvers", cfg.get("lint.solvers"))), defs if cfg.get("types.defs", True) else None
        defs_list, ignore, sm, failed_before = [str(d) for d in as_list(cfg.get("types.definitions"))], [".sert/**", *(str(g) for g in as_list(cfg.get("types.ignore")))], bool(cfg.get("types.sourcemap", True)), "types" in self.failed
        for solver in t_solvers:
            for flist, is_pass in ((pass_files, True), (fail_files, False)):
                if not flist:
                    continue
                argv = ws.analyze_command(solver, defs_arg, flist, ignore, definitions=defs_list, sourcemap=sm)
                self.say("$ " + " ".join(argv))
                if not self.dry_run:
                    _, out = run_analyze(cfg, argv)
                    self._evaluate_probes(solver, flist if is_pass else [], [] if is_pass else flist, error_lines(cfg, out, errors_only=True))
        if not self.dry_run and not failed_before and "types" not in self.failed and self.fmt == "human":
            print(f"types: {len(pass_files)} clean and {len(fail_files)} failing probes hold under {' and '.join(t_solvers)}", file=self.out, flush=True)

    def run(self) -> int:
        cfg = self.cfg
        if not self.dry_run and not self.skip_fetch:
            fetch.refresh_overrides(cfg)
            if self.enabled("analyze") or self.enabled("types"):
                fetch.ensure_fetched(cfg)
        paths = self.scope_files if self.scope_files is not None else default_paths(cfg)
        if self.enabled("stylua") and cfg.get("lint.stylua", True) is not False and paths:
            self.checks_run.append("stylua")
            self._run_tool_cmd("stylua", [self.tool("stylua"), *([] if self.fix else ["--check"]), *paths], "stylua formatting check failed (run `sert lint --fix`)", lambda out: [self._record_diag("stylua", f"needs formatting ({m.group(1)})", file=m.group(1)) for ln in out.splitlines() if (m := re.match(r"Diff in (.+?):", ln))])
        if self.enabled("selene") and cfg.get("lint.selene", (cfg.root / "selene.toml").is_file()):
            if st := (self.scope_files if self.scope_files is not None else ([str(p) for p in as_list(cfg.get("lint.selene_paths"))] or paths)):
                self.checks_run.append("selene")
                self._run_tool_cmd("selene", [self.tool("selene"), *st], "selene reported problems", lambda out: self._record_diag("selene", out.strip().splitlines()[0] if out.strip() else "selene failed"))

        groups = analyze_groups(cfg) if self.enabled("analyze") else []
        fail_files = _gather_probe_files(cfg.root, cfg.get("types.fail")) if self.enabled("types") else []
        pass_files = [f for f in (_gather_probe_files(cfg.root, cfg.get("types.pass")) if self.enabled("types") else []) if f not in set(fail_files)]
        if groups or pass_files or fail_files:
            defs = dp if (dp := cfg.root / ".sert/types/globalTypes.d.luau").is_file() else None
            with Workspace(cfg, dry_run=self.dry_run) as ws:
                sm_msg, sm_ok = ws.build_sourcemap()
                if sm_msg:
                    self.say("$ " + sm_msg) if self.dry_run else (None if sm_ok else self.fail("analyze", sm_msg))
                if self._can_merge_analyze_and_types(groups, pass_files, fail_files):
                    self.checks_run.extend(["analyze", "types"])
                    self._run_merged(ws, groups[0], defs, pass_files, fail_files)
                else:
                    if groups:
                        self.checks_run.append("analyze")
                        for grp in groups:
                            self.analyze(ws, grp, defs)
                    if pass_files or fail_files:
                        self.checks_run.append("types")
                        self._run_types(ws, defs, pass_files, fail_files)
        if self.enabled("rules") and rules_mod.is_configured(cfg):
            self.checks_run.append("rules")
            if self.dry_run:
                self.say("check [lint.rules] / [[lint.rule]] / [[lint.rojo_drift]]")
            else:
                rule_diags = rules_mod.run_rules(cfg, scope_files=self.scope_files, default_ignores=default_ignores(cfg))
                for d in rule_diags:
                    self._record_diag("rules", d["message"], file=d.get("file", ""), line=d.get("line"), severity=d.get("severity", "error"), code=d.get("code", "rules"))
                    if self.fmt == "human":
                        loc = f"{d['file']}:{d['line']}" if d.get("file") and d.get("line") else (d.get("file") or "")
                        prefix = f"{loc}: " if loc else ""
                        print(f"{prefix}[{d.get('code', 'rules')}] {d['message']}", file=self.err, flush=True)
                        annotate("error", d["message"], file=d.get("file") or None, line=d.get("line"), title=f"sert rules ({d.get('code', 'rules')})", out=self.out)
                if rule_diags:
                    self.fail("rules", f"{len(rule_diags)} rule violation(s)")
        is_sert_repo = (cfg.root / "python/sert").is_dir() and (cfg.root / "tools/sert.py").is_file()
        if self.enabled("stub") and cfg.get("lint.stub", True) is not False and (cfg.root / "tools/sert.py").is_file() and not is_sert_repo and not (os.environ.get("SERT_SOURCE") or cfg.overrides.get("sert")):
            self.checks_run.append("stub")
            if self.dry_run:
                self.say("check tools/sert.py matches canonical stub")
            elif msg := stub_problem(cfg.root):
                self._record_diag("stub", msg, file="tools/sert.py"); self.fail("stub", msg)
        if self.enabled("extra") and (extras := cfg.get("lint.extra") or []):
            self.checks_run.append("extra")
            for cmd in extras:
                argv = [str(x) for x in cmd] if isinstance(cmd, list) else [str(cmd)]
                self._run_tool_cmd("extra", argv, f"command failed: {' '.join(argv)}", lambda _out, a=argv: self._record_diag("extra", f"extra command failed: {' '.join(a)}"))

        code = FAILED if self.failed else OK
        if self.fmt in ("json", "agent"):
            if self.fmt == "agent" and self.dry_run:
                print(f"OK lint=0 checks={len(self.checks_run)} dry_run=true", file=self.out, flush=True)
                return OK
            for fchk in self.failed:
                if not any(d.get("check") == fchk for d in self.diagnostics):
                    self._record_diag(fchk, f"{fchk} failed")
            if self.fmt == "json":
                print(agent.json_dumps_compact(agent.json_envelope("lint", code, summary={"checks": self.checks_run, "failed_checks": list(self.failed), "diagnostics": len(self.diagnostics), "dry_run": self.dry_run}, data={"diagnostics": self.diagnostics}, errors=[d["message"] for d in self.diagnostics if d.get("severity") == "error"])), file=self.out, flush=True)
            else:
                print(agent.format_lint_agent(self.diagnostics, root=cfg.root), file=self.out, flush=True)
            return code
        if self.dry_run:
            return OK
        print(f"lint: failed: {', '.join(self.failed)}" if self.failed else "lint: ok", file=self.err if self.failed else self.out, flush=True)
        return code


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("lint")
    p.add_argument("files", nargs="*", help="optional files or directories to scope stylua, selene, and analyze")
    p.add_argument("--changed", nargs="?", const="HEAD", default=None, metavar="REV", help="scope lint to Luau files changed since REV (default: HEAD)")
    p.add_argument("--fix", action="store_true", help="format files in place with StyLua")
    p.add_argument("--dry-run", action="store_true", help="print checks and commands without running them")
    p.add_argument("--skip", action="append", default=[], choices=CHECKS, help="skip a check (repeatable)")
    p.add_argument("--only", action="append", default=[], choices=CHECKS, help="run only these checks (repeatable)")
    add_format_args(p, agent_help="compact AI-agent-friendly lint output")
    p.set_defaults(func=main)


def cmd_lint_streams(args, root: Path | None = None, cfg: config_mod.Config | None = None, *, skip_fetch: bool = False, out=None, err=None) -> int:
    fmt = agent.output_format(args)
    if not isinstance(cfg, config_mod.Config):
        cfg = config_mod.load(root, require=False) if root is not None else config_mod.from_args(args, require=False)
        if not cfg.exists and not ((cfg.root / "default.project.json").is_file() or any((cfg.root / d).is_dir() for d in ("src", "test", "tests"))):
            raise SertError(f"no {config_mod.CONFIG}, src/, test/, or default.project.json in {cfg.root} (run `{config_mod.command('init')}`)")
    scope = _resolve_scope_files(cfg, list(getattr(args, "files", None) or []), getattr(args, "changed", None))
    return Lint(cfg, bool(getattr(args, "dry_run", False)), set(getattr(args, "skip", None) or []), only=set(args.only) if getattr(args, "only", None) else None, fix=bool(getattr(args, "fix", False)), skip_fetch=skip_fetch, fmt=fmt, out=out, err=err, files=scope).run()


def cmd_lint(args, root: Path | None = None, cfg: config_mod.Config | None = None, *, skip_fetch: bool = False, out=None, err=None) -> int:
    ns = argparse.Namespace(root=str(root) if root is not None else getattr(args, "root", None), files=list(getattr(args, "files", None) or []), changed=getattr(args, "changed", None), dry_run=bool(getattr(args, "dry_run", False)), fix=bool(getattr(args, "fix", False)), skip=list(getattr(args, "skip", None) or []), only=getattr(args, "only", None), format="human", agent=False)
    return cmd_lint_streams(ns, root=root, cfg=cfg, **supported_kwargs(cmd_lint_streams, skip_fetch=True if skip_fetch else None), out=out, err=err)


def main(args) -> int:
    try:
        return cmd_lint_streams(args)
    except SertError as err:
        if agent.output_format(args) == "json":
            print(agent.json_dumps_compact(agent.json_envelope("lint", err.code, errors=[str(err)])), flush=True)
            return err.code
        raise
