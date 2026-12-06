"""`sert coverage [FILE] [--min N]`: summarize `luau --coverage` (LCOV) output."""

from __future__ import annotations

import colorsys
from contextlib import suppress
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from sert import config as config_mod, ouro_ast
from sert.util import FAILED, SertError, add_format_args, annotate, as_list, on_github_actions, step_summary, write_atomic

STAGE_PREFIXES = (".sert/stage/lexical/", ".sert/stage/files/", ".sert/stage/specs/", ".sert/mutate/overlay/")
_DRIVE_RE = re.compile(r"^[a-zA-Z]:[\\/]")
_HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_GIT_ESC_MAP = {ord("a"): 7, ord("b"): 8, ord("t"): 9, ord("n"): 10, ord("v"): 11, ord("f"): 12, ord("r"): 13, ord('"'): 34, ord("\\"): 92}


def _uncovered_ranges(lines: dict[int, int] | dict[int, bool], max_ranges: int = 6) -> str:
    missed = sorted(ln for ln, hits in lines.items() if not hits)
    if not missed:
        return ""
    ranges, start, end = [], missed[0], missed[0]
    for ln in missed[1:]:
        if ln == end + 1:
            end = ln
        else:
            ranges.append(f"L{start}" if start == end else f"L{start}-L{end}")
            start = end = ln
    ranges.append(f"L{start}" if start == end else f"L{start}-L{end}")
    return (", ".join(ranges[:max_ranges]) + ", ...") if max_ranges and len(ranges) > max_ranges else ", ".join(ranges)


def _unquote_git_path(raw: str) -> str:
    s = raw.strip()
    if len(s) < 2 or s[0] != '"' or s[-1] != '"':
        return s
    body, out, i, n = s[1:-1], bytearray(), 0, len(s) - 2
    while i < n:
        if body[i] == "\\" and i + 1 < n:
            nxt = body[i + 1]
            if "0" <= nxt <= "7":
                j = min(i + 4, n)
                while j > i + 1 and not all("0" <= c <= "7" for c in body[i + 1 : j]):
                    j -= 1
                out.append(int(body[i + 1 : j], 8) & 0xFF)
                i = j
            else:
                out.append(_GIT_ESC_MAP.get(ord(nxt), ord(nxt)))
                i += 2
        else:
            out.extend(body[i].encode("utf-8"))
            i += 1
    return out.decode("utf-8", errors="replace")


def git_diff_lines(root: Path, rev: str = "HEAD") -> dict[str, set[int]]:
    modified: dict[str, set[int]] = {}
    with suppress(OSError, subprocess.SubprocessError):
        p = subprocess.run(["git", "-c", "diff.mnemonicPrefix=false", "-c", "core.quotePath=false", "diff", "-U0", rev], cwd=root, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=15)
        if p.returncode == 0:
            modified = parse_diff_lines(p.stdout, root=root)
    with suppress(OSError, subprocess.SubprocessError):
        u = subprocess.run(["git", "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "--", "*.luau", "*.lua"], cwd=root, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=15)
        if u.returncode == 0:
            for raw in u.stdout.split("\n"):
                if (rel := norm(_unquote_git_path(raw.strip()), root)) and (target := Path(root) / rel).is_file():
                    with suppress(OSError):
                        if cnt := len(target.read_text(encoding="utf-8", errors="replace").splitlines()):
                            modified.setdefault(rel, set()).update(range(1, cnt + 1))
    return modified


def parse_diff_lines(diff_text: str, root: Path | None = None) -> dict[str, set[int]]:
    modified: dict[str, set[int]] = {}
    cur_file = prev_minus = None
    expect_plus, rem_old, rem_new = False, 0, 0
    for line in diff_text.split("\n"):
        line = line.removesuffix("\r")
        in_hunk = rem_old > 0 or rem_new > 0
        if line.startswith("diff --git "):
            cur_file = prev_minus = None
            expect_plus, rem_old, rem_new = False, 0, 0
        elif not in_hunk and line.startswith("--- "):
            prev_minus, expect_plus = _unquote_git_path(line[4:]), True
        elif expect_plus and line.startswith("+++ "):
            expect_plus, target = False, _unquote_git_path(line[4:])
            if target == "/dev/null":
                if prev_minus and prev_minus != "/dev/null" and (d := norm(prev_minus.removeprefix("a/"), root)):
                    modified.setdefault(d, set())
                cur_file = None
            else:
                cur_file = norm(target.removeprefix("b/"), root)
        elif cur_file is not None and (m := _HUNK_RE.match(line)):
            expect_plus = False
            rem_old = int(m.group(2)) if m.group(2) is not None else 1
            start, rem_new = int(m.group(3)), int(m.group(4)) if m.group(4) is not None else 1
            bucket = modified.setdefault(cur_file, set())
            if rem_new > 0:
                bucket.update(range(start, start + rem_new))
        elif in_hunk:
            if line.startswith("+"):
                rem_new = max(0, rem_new - 1)
            elif line.startswith("-"):
                rem_old = max(0, rem_old - 1)
            elif line.startswith(" "):
                rem_old, rem_new = max(0, rem_old - 1), max(0, rem_new - 1)
    return modified


def filter_diff_files(files: dict[str, dict[int, bool]], diff_lines: dict[str, set[int]]) -> dict[str, dict[int, bool]]:
    return {name: sub for name, lns in files.items() if name in diff_lines and (sub := {ln: hit for ln, hit in lns.items() if ln in diff_lines[name]})} if diff_lines else {}


def _executable_lines(source: str, *, ast_data: dict[str, object] | None = None) -> set[int]:
    data = ast_data if ast_data is not None else ouro_ast.analyze_one(source)
    return {int(ln) for ln in raw} if isinstance(raw := data.get("execLines"), list) else set()


def inject_uncovered_diff_files(filtered: dict[str, dict[int, bool]], all_cov_files: dict[str, dict[int, bool]], diff_lines: dict[str, set[int]], root: Path, include: list[str], exclude: list[str] = ()) -> None:
    excl, pending = list(exclude), {}
    for rel, mod_lns in diff_lines.items():
        if rel not in all_cov_files and mod_lns and Path(rel).suffix in (".luau", ".lua") and included(rel, include) and not included(rel, excl) and (target := root / rel).is_file():
            with suppress(OSError):
                pending[rel] = (mod_lns, target.read_text(encoding="utf-8", errors="replace"))
    if pending:
        ast_by_rel = ouro_ast.analyze_batch({r: s for r, (_, s) in pending.items()})
        for rel, (mod_lns, src) in pending.items():
            exec_lns = _executable_lines(src, ast_data=ast_by_rel[rel])
            if uncov := sorted(ln for ln in mod_lns if ln in exec_lns):
                filtered[rel] = {ln: False for ln in uncov}


def norm(name: str, root: Path | None = None, *, _resolved_root: Path | None = None) -> str:
    clean = name.replace("\\", "/")
    base = _resolved_root if _resolved_root is not None else (Path(root).resolve() if root is not None else None)
    if base is not None:
        if clean.startswith("/") or _DRIVE_RE.match(clean) or os.path.isabs(name):
            with suppress(OSError, ValueError):
                res = Path(name).resolve()
                if os.path.normcase(os.path.commonpath([res, base])) == os.path.normcase(str(base)):
                    clean = os.path.relpath(res, base).replace(os.sep, "/")
        elif clean.startswith("../"):
            with suppress(OSError, ValueError):
                res = (base / clean).resolve()
                if os.path.normcase(os.path.commonpath([res, base])) == os.path.normcase(str(base)):
                    clean = os.path.relpath(res, base).replace(os.sep, "/")
                else:
                    cand = clean
                    while cand.startswith("../"):
                        cand = cand[3:]
                        if cand and (base / cand).is_file():
                            clean = cand
                            break
    clean = clean.removeprefix("./")
    for prefix in STAGE_PREFIXES:
        if clean.startswith(prefix):
            clean = clean[len(prefix) :]
            if "__dot_" in clean:
                clean = "/".join(("." + p[6:]) if p.startswith("__dot_") else p for p in clean.split("/"))
            break
    return clean


def parse_all(path, root: Path | None = None) -> tuple[dict[str, dict[int, bool]], dict[str, dict[int, bool]]]:
    files, fn_hits, norm_cache, fn_lines = {}, {}, {}, {}
    cur = cur_rel = cur_max = None
    res_root = Path(root).resolve() if root is not None else None
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if line.startswith("SF:"):
                raw_sf = line[3:].strip()
                if (cached := norm_cache.get(raw_sf)) is None:
                    nsf, max_ln = norm(raw_sf, root, _resolved_root=res_root), None
                    if res_root is not None and any(p in raw_sf.replace("\\", "/") for p in STAGE_PREFIXES) and (rf := res_root / nsf).is_file():
                        with suppress(OSError):
                            max_ln = len(rf.read_text(encoding="utf-8", errors="replace").splitlines())
                    cached = norm_cache[raw_sf] = (nsf, max_ln)
                cur_rel, cur_max = cached
                cur, fn_lines = files.setdefault(cur_rel, {}), {}
            elif line.startswith("end_of_record"):
                cur = cur_rel = None
                fn_lines = {}
            elif cur_rel is None:
                continue
            elif line.startswith("DA:") and cur is not None:
                parts = line[3:].strip().split(",")
                if len(parts) < 2:
                    raise SertError(f"coverage: malformed LCOV DA record in {path}: {line.strip()!r}")
                try:
                    num, hits = int(parts[0]), int(parts[1])
                except ValueError as err:
                    raise SertError(f"coverage: invalid LCOV DA numbers in {path}: {line.strip()!r}") from err
                if cur_max is None or num <= cur_max:
                    cur[num] = cur.get(num, False) or hits > 0
            elif line.startswith("FN:"):
                raw_ln, _, raw_nm = line[3:].rstrip("\r\n").partition(",")
                if raw_nm and raw_nm != "<main>" and raw_ln.isdigit():
                    ln = int(raw_ln)
                    fn_lines[raw_nm] = ln
                    fn_hits.setdefault(cur_rel, {}).setdefault(ln, False)
            elif line.startswith("FNDA:"):
                raw_h, _, raw_nm = line[5:].rstrip("\r\n").partition(",")
                if raw_nm and raw_nm != "<main>":
                    hits = int(raw_h) if raw_h.isdigit() else 0
                    ln = fn_lines.get(raw_nm)
                    if ln is None and ":" in raw_nm and (tail := raw_nm.rsplit(":", 1)[1]).isdigit():
                        ln = int(tail)
                    if ln is not None:
                        fm = fn_hits.setdefault(cur_rel, {})
                        fm[ln] = fm.get(ln, False) or hits > 0
    return files, fn_hits


def parse(path, root: Path | None = None) -> dict[str, dict[int, bool]]:
    return parse_all(path, root)[0]


def parse_function_hits(path, root: Path | None = None) -> dict[str, dict[int, bool]]:
    return parse_all(path, root)[1]


def _glob_to_regex(pattern: str) -> str:
    out, i, n = [], 0, len(pattern)
    while i < n:
        ch = pattern[i]
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                out.append("(?:.+/)?" if i + 2 < n and pattern[i + 2] == "/" else ".*")
                i += 3 if i + 2 < n and pattern[i + 2] == "/" else 2
            else:
                out.append("[^/]*"); i += 1
        elif ch == "?":
            out.append("[^/]"); i += 1
        elif ch == "[":
            j = i + 1 + (1 if i + 1 < n and pattern[i + 1] in ("!", "^") else 0)
            if j < n and pattern[j] == "]":
                j += 1
            while j < n and pattern[j] != "]":
                j += 1
            if j >= n:
                out.append(r"\["); i += 1
            else:
                inner = pattern[i + 1 : j]
                out.append("[" + (("^" + inner[1:]) if inner.startswith("!") else inner).replace("\\", r"\\") + "]")
                i = j + 1
        else:
            out.append(re.escape(ch)); i += 1
    return "".join(out)


def _matches_pattern(name: str, pattern: str) -> bool:
    clean = pattern.rstrip("/")
    if not clean:
        return False
    if name == clean or name.startswith(clean + "/"):
        return True
    if any(c in clean for c in "*?["):
        try:
            return re.fullmatch(_glob_to_regex(clean), name) is not None
        except re.error:
            return False
    return False


def included(name: str, include: list[str]) -> bool:
    return any(_matches_pattern(name, p) for p in include)


def chosen_files(files, include: list[str], exclude: list[str] = ()) -> dict[str, dict[int, bool]]:
    excl = list(exclude)
    return {k: v for k, v in files.items() if included(k, include) and not included(k, excl) and v}


def markdown(files, include: list[str], exclude: list[str] = (), minimum: float | None = None) -> str:
    chosen = chosen_files(files, include, exclude)
    total_cov = sum(sum(1 for h in lns.values() if h) for lns in chosen.values())
    total = sum(len(lns) for lns in chosen.values())
    pct = 100 * total_cov / total if total else 0.0
    floor = f" (minimum {minimum:g}%)" if minimum is not None else ""
    mark = "" if minimum is None else (" :white_check_mark:" if pct >= minimum else " :x:")
    rows = [f"### Coverage: {pct:.1f}%{floor}{mark}", "", "| File | Coverage | Lines |", "| --- | ---: | ---: |"]
    rows += [f"| `{n}` | {100 * (c := sum(1 for h in chosen[n].values() if h)) / len(chosen[n]):.1f}% | {c}/{len(chosen[n])} |" for n in sorted(chosen)]
    return "\n".join([*rows, f"| **Total** | **{pct:.1f}%** | **{total_cov}/{total}** |"]) + "\n"


def summarize(files, include: list[str], out=None, exclude: list[str] = (), *, uncovered: bool = False, root: Path | None = None) -> float:
    out, chosen = sys.stderr if out is None else out, chosen_files(files, include, exclude)
    if not files:
        raise SertError("coverage: the LCOV file holds no records (did the spec run?)")
    if not chosen:
        raise SertError(f"coverage: no records under {', '.join(include)}: set [coverage].include to your source directories")
    width, total_cov, total = max(28, *(len(n) for n in chosen)), 0, 0
    print(f"{'file':{width}} {'cov%':>6}  covered/total", file=out)
    for name in sorted(chosen):
        cov, tot = sum(1 for h in chosen[name].values() if h), len(chosen[name])
        total_cov, total = total_cov + cov, total + tot
        mr = _uncovered_ranges(chosen[name]) if cov < tot else ""
        print(f"{name:{width}} {100 * cov / tot:5.1f}%  {cov}/{tot}{f'  [missed: {mr}]' if mr else ''}", file=out)
        if uncovered and cov < tot and root is not None and (sp := Path(root) / name).is_file():
            with suppress(OSError):
                sl = sp.read_text(encoding="utf-8", errors="replace").splitlines()
                for ln in sorted(ln for ln, h in chosen[name].items() if not h)[:15]:
                    if 1 <= ln <= len(sl):
                        print(f"  L{ln}: {sl[ln - 1]}", file=out)
    pct = 100 * total_cov / total
    print("-" * (width + 22), file=out)
    print(f"{'TOTAL':{width}} {pct:5.1f}%  {total_cov}/{total}", file=out)
    return pct


def badge_color(pct: float, min_range: float = 50.0, max_range: float = 90.0) -> str:
    ratio = 1.0 if max_range <= min_range else (max(min_range, min(max_range, float(pct))) - min_range) / (max_range - min_range)
    return "#" + "".join(f"{int(round(c * 255, 6) + 0.5):02x}" for c in colorsys.hls_to_rgb(ratio * (120.0 / 360.0), 0.40, 0.75))


def badge_payload(pct: float, label: str = "coverage") -> dict[str, object]:
    return {"schemaVersion": 1, "label": label, "message": f"{pct:.1f}%", "color": badge_color(pct)}


def write_badge(path: Path, pct: float, label: str = "coverage") -> bytes:
    data = (json.dumps(badge_payload(pct, label), indent=2) + "\n").encode("utf-8")
    write_atomic(path, data)
    return data


def output_path(cfg, root: Path | None = None, file_arg: str | Path | None = None) -> Path:
    path = Path(file_arg or config_mod.section_table(cfg, "coverage").get("file") or "coverage.out")
    if path.is_absolute():
        return path
    return (Path(root) if root is not None else (Path(cfg.root) if getattr(cfg, "root", None) else Path("."))) / path


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("coverage")
    p.add_argument("file", nargs="?", help="LCOV file (default: <root>/coverage.out)")
    p.add_argument("--min", type=float, help="fail below this percentage (default: [coverage].min)")
    p.add_argument("--include", action="append", default=None, metavar="PATH", help="source path/glob to include (repeatable, overrides [coverage].include)")
    p.add_argument("--exclude", action="append", default=None, metavar="PATH", help="source path/glob to exclude (repeatable)")
    p.add_argument("--uncovered", action="store_true", help="print up to 15 missed source lines under each file")
    p.add_argument("--diff", nargs="?", const="HEAD", default=None, metavar="REV", help="compute coverage over lines modified in git diff since REV (default: HEAD)")
    p.add_argument("--badge", nargs="?", const=True, default=None, metavar="FILE", help="write local Shields.io endpoint JSON")
    add_format_args(p, agent_help="token-minimal coverage summary for AI agents")
    p.set_defaults(func=lambda a: main(a))


def cmd_coverage(args, root: Path | None = None, cfg: config_mod.Config | dict | None = None, *, cov_files=None, diff_lines=None) -> int:
    from sert import agent

    cfg = cfg if isinstance(cfg, config_mod.Config) else config_mod.from_args(args)
    root, table = Path(root) if root is not None else cfg.root, cfg.table("coverage")
    include = [norm(str(p)).rstrip("/") for p in as_list(getattr(args, "include", None) or table.get("include", ["src"]))]
    exclude = [norm(str(p)).rstrip("/") for p in [*as_list(table.get("exclude")), *as_list(getattr(args, "exclude", None))]]
    minimum = getattr(args, "min", None)
    minimum = table.get("min") if minimum is None else minimum
    path = output_path(cfg, root, getattr(args, "file", None))
    if cov_files is not None:
        files = {k: dict(v) for k, v in cov_files.items()}
    else:
        if not path.is_file():
            raise SertError(f"coverage: {path} not found: run `{config_mod.command('run --coverage')}` first")
        try:
            files = parse(path, root=root)
        except OSError as err:
            raise SertError(f"coverage: cannot read {path}: {err}")
    fmt, diff_rev = agent.output_format(args), getattr(args, "diff", None)
    if diff_rev:
        rd = git_diff_lines(root, str(diff_rev)) if diff_lines is None else diff_lines
        filtered = filter_diff_files(files, rd)
        inject_uncovered_diff_files(filtered, files, rd, root, include, exclude)
        files = filtered
        if sum(len(lns) for lns in chosen_files(files, include, exclude).values()) == 0:
            if fmt == "agent":
                print("OK coverage=100.0% (0/0) no covered lines modified in diff")
            elif fmt == "json":
                print(agent.json_dumps_compact(agent.json_envelope("coverage", 0, summary={"pct": 100.0, "covered": 0, "total": 0, "diff": str(diff_rev)}, data={"files": {}, "no_covered_lines_in_diff": True})))
            else:
                print("coverage: no covered lines modified in diff")
            return 0
    chosen, min_f = chosen_files(files, include, exclude), (float(minimum) if minimum is not None else None)
    pct = summarize(files, include, out=(io.StringIO() if fmt != "human" else None), exclude=exclude, uncovered=bool(getattr(args, "uncovered", False)), root=root)
    step_summary(markdown(files, include, exclude, min_f))
    raw_badge = getattr(args, "badge", None)
    if raw_badge is None and not diff_rev:
        raw_badge = table.get("badge")
    if raw_badge not in (None, False):
        bp = Path("coverage.json" if raw_badge is True or str(raw_badge).strip() == "" else str(raw_badge))
        write_badge(bp if bp.is_absolute() else (root / bp), pct)
    code = FAILED if (min_f is not None and pct < min_f) else 0
    if fmt == "agent":
        print(agent.format_coverage_agent(chosen, minimum=min_f))
    elif fmt == "json":
        tot, cov = sum(len(l) for l in chosen.values()), sum(1 for l in chosen.values() for h in l.values() if h)
        gaps = {r: _uncovered_ranges(l) for r, l in sorted(chosen.items()) if any(not h for h in l.values())}
        print(agent.json_dumps_compact(agent.json_envelope("coverage", code, summary={"pct": round(pct, 2), "covered": cov, "total": tot, **({"min": min_f} if min_f is not None else {})}, errors=([f"coverage {pct:.1f}% below floor {min_f:g}%"] if code else []), data={"uncovered": gaps})))
    else:
        print(f"{pct:.1f}")
        if code:
            print(f"coverage: {pct:.1f}% is below the {min_f:g}% floor", file=sys.stderr)
            if on_github_actions():
                annotate("error", f"coverage {pct:.1f}% is below the {min_f:g}% floor", title="sert coverage")
                for rel, lm in list((r, lm) for r, lm in sorted(chosen.items()) if any(not h for h in lm.values()))[:20]:
                    annotate("error", f"uncovered lines: {_uncovered_ranges(lm)}", file=rel, line=min(ln for ln, h in lm.items() if not h), title="sert coverage")
    return code


main = cmd_coverage
