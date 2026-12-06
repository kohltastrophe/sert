"""`sert fuzz [specs...]`: coverage- and comparison-guided in-process Luau greybox fuzzer."""

from __future__ import annotations

from contextlib import suppress
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any

from sert import agent, config as config_mod, coverage as coverage_mod, fetch, graph, mutate, ouro_ast, run as run_mod
from sert.util import FAILED, SertError, add_format_args, as_list, expand_globs, has_glob, luau_string, posix, strip_jsonc, write_atomic

FUZZ_DIR = Path(".sert/fuzz")
CORPUS_DEFAULT_REL, DICT_REL, OVERLAY_REL, REGRESSIONS_REL = FUZZ_DIR / "corpus", FUZZ_DIR / "dict.json", FUZZ_DIR / "overlay", Path("test/.sert-regressions.toml")
_RE_V1_TOKEN, _RE_TAPE_TOKEN = re.compile(r"^v1:(-?\d+):(\d+):(.*)$"), re.compile(r"^v([12]):(-?\d+):(\d+):(.*)$")
_FUZZ_PREAMBLE = (
    'local _SF_OK, _SF_RT: any = pcall(require, "@__SERT_FUZZ"); '
    'local __SERT_F: any = if _SF_OK and type(_SF_RT) == "table" then _SF_RT elseif type(_G) == "table" then (_G :: any).__SERT_FUZZ else nil; '
    'local __SERT_FUZZ_EDGE: (number) -> () = if __SERT_F then __SERT_F.edge else function(_id: number) end; '
    'local __SERT_FUZZ_CMP: (number, string, any, any) -> boolean = if __SERT_F then __SERT_F.cmp else '
    'function(_id: number, op: string, a: any, b: any): boolean if op == "==" then return a == b elseif op == "~=" then return a ~= b '
    'elseif op == "<" then return a < b elseif op == "<=" then return a <= b elseif op == ">" then return a > b elseif op == ">=" then return a >= b end return false end; '
)
_FUZZ_RT_CODE = (
    "--!nonstrict\nlocal M: any = { ctrl = nil }\n"
    "function M.edge(id: number) local c = M.ctrl; if c ~= nil then c.edge(id) end end\n"
    'function M.cmp(id: number, op: string, a: any, b: any): boolean local c = M.ctrl; if c ~= nil then return c.cmp(id, op, a, b) end; '
    'if op == "==" then return a == b elseif op == "~=" then return a ~= b elseif op == "<" then return a < b '
    'elseif op == "<=" then return a <= b elseif op == ">" then return a > b elseif op == ">=" then return a >= b end; return false end\nreturn M\n'
)


def encode_v1_token(seed: int, size: int, tape: list[int]) -> str:
    return f"v1:{int(seed)}:{int(size)}:{''.join(f'{int(v) & 0xFFFFFFFF:08x}' for v in tape)}"


def encode_tape_token(seed: int, size: int, tape: list[int]) -> str:
    ints = [int(v) for v in tape]
    return f"v2:{int(seed)}:{int(size)}:{''.join(f'{max(0, v) & 0x1FFFFFFFFFFFFF:014x}' for v in ints)}" if any(v < 0 or v > 0xFFFFFFFF for v in ints) else encode_v1_token(seed, size, ints)


def decode_tape_token(token: str) -> tuple[int, int, list[int]] | None:
    if not isinstance(token, str) or not (m := _RE_TAPE_TOKEN.match(token.strip())):
        return None
    ver, seed, size, rest = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
    if not rest:
        return seed, size, []
    if ver == 1 and "," in rest:
        parts = [p.strip() for p in rest.split(",")]
        return (seed, size, [int(p) & 0xFFFFFFFF for p in parts]) if all(p.isdigit() for p in parts) else None
    w = 14 if ver == 2 else 8
    if len(rest) % w != 0 or not all(ch in "0123456789abcdefABCDEF" for ch in rest):
        return None
    tape = [int(rest[i : i + w], 16) for i in range(0, len(rest), w)]
    return None if (ver == 2 and any(v > 0x1FFFFFFFFFFFFF for v in tape)) else (seed, size, tape)


def decode_v1_token(token: str) -> tuple[int, int, list[int]] | None:
    return decode_tape_token(token) if isinstance(token, str) and _RE_V1_TOKEN.match(token.strip()) else None


def load_regressions_toml(root: Path) -> dict[str, list[str]]:
    return run_mod.load_regressions_by_test(Path(root))


def save_regression_token(root: Path, test_name: str, spec_file: str, token: str) -> bool:
    test, tok = str(test_name or "").strip(), str(token or "").strip()
    return bool(test and tok and run_mod.save_regression_tokens(Path(root), [{"test": test, "file": str(spec_file or ""), "token": tok}]))


def instrument_fuzz_source(source_text: str, *, file_path: str = "<input>", start_edge_id: int = 1, start_cmp_id: int = 1, include_edges: bool = True, include_cmps: bool = True, ast_data: dict[str, Any] | None = None, luau_bin: str | None = None, runner: str = "luau") -> tuple[str, dict[str, Any]]:
    norm_path = file_path.replace("\\", "/")
    empty = {"file": norm_path, "edges": 0, "cmps": 0, "next_edge_id": start_edge_id, "next_cmp_id": start_cmp_id, "strings": [], "numbers": []}
    if norm_path.endswith(("core/mutant.luau", ".spec.luau", ".spec.lua")) or not source_text.strip():
        return source_text, empty
    if ast_data is None:
        ast_data = ouro_ast.extract_one("fuzz", source_text, file_path=file_path, luau_bin=luau_bin, runner=runner)
    if not ast_data.get("ok"):
        print(f"fuzz: skipping {ouro_ast.format_diagnostics(file_path, ast_data)}", file=sys.stderr)
        return source_text, empty
    strings, numbers, raw, edits, eid, cid = list(ast_data.get("strings") or ()), list(ast_data.get("numbers") or ()), source_text.encode("utf-8"), [], start_edge_id, start_cmp_id
    if include_edges:
        for off in ast_data.get("edges") or ():
            edits.append((int(off), int(off), 20, f" __SERT_FUZZ_EDGE({eid});".encode("utf-8"))); eid += 1
    if include_cmps:
        for cs in ast_data.get("cmps") or ():
            d = int(cs.get("depth", 1))
            edits += [(int(cs["lhsStart"]), int(cs["lhsStart"]), max(100, 1000 - d), f'__SERT_FUZZ_CMP({cid}, "{cs["op"]}", '.encode("utf-8")), (int(cs["opStart"]), int(cs["opFinish"]), 500, b", "), (int(cs["rhsFinish"]), int(cs["rhsFinish"]), min(99, max(1, d)), b")")]
            cid += 1
    if eid == start_edge_id and cid == start_cmp_id:
        return source_text, {**empty, "strings": strings, "numbers": numbers}
    fo = int(ast_data.get("firstCodeOffset", 0))
    edits.append((fo, fo, 2000, _FUZZ_PREAMBLE.encode("utf-8")))
    return mutate._apply_byte_edits(raw, edits), {"file": norm_path, "edges": eid - start_edge_id, "cmps": cid - start_cmp_id, "next_edge_id": eid, "next_cmp_id": cid, "strings": strings, "numbers": numbers}


def _check_luau_compiles(luau_bin: str | None, source_text: str, check_dir: Path, wrap: bool = True) -> bool:
    if not luau_bin:
        return True
    probe = check_dir / "_fuzz_compile_probe.luau"
    probe.write_text(mutate.wrap_staged_source(source_text) if wrap else source_text, encoding="utf-8")
    try:
        return subprocess.run([luau_bin, str(probe)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=15.0).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False
    finally:
        probe.unlink(missing_ok=True)


def _batch_compile_check(luau_bin: str | None, items: dict[str, str], check_dir: Path) -> set[str]:
    if not luau_bin or not items:
        return set(items)
    cache_path, valid = fetch.cache_dir() / "fuzz-compile-cache.json", set()
    with suppress(OSError, ValueError):
        if isinstance(raw := json.loads(cache_path.read_text(encoding="utf-8")), list):
            valid = {str(x) for x in raw}
    passed, to_check = set(), []
    for key, src in items.items():
        if (h := hashlib.sha256(src.encode("utf-8")).hexdigest()) in valid:
            passed.add(key)
        else:
            to_check.append((key, src, h))
    if not to_check:
        return passed
    lines = ["--!nonstrict"]
    for i, (_, src, _) in enumerate(to_check):
        (check_dir / f"p_{i}.luau").write_text(mutate.wrap_staged_source(src), encoding="utf-8")
        lines.append(f'local _ok{i} = pcall(require, "./p_{i}"); print("{i}=" .. (_ok{i} and "1" or "0"))')
    probe = check_dir / "_batch_probe.luau"; probe.write_text("\n".join(lines) + "\n", encoding="utf-8")
    with suppress(OSError, subprocess.TimeoutExpired):
        cp = subprocess.run([luau_bin, "-O1", str(probe)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30.0)
        st = {int(k): v.strip() == "1" for ln in cp.stdout.splitlines() if "=" in ln and (k := ln.partition("=")[0]).isdigit() for v in (ln.partition("=")[2],)}
        added = False
        for i, (key, _, h) in enumerate(to_check):
            if st.get(i):
                passed.add(key); valid.add(h); added = True
        if added:
            with suppress(OSError):
                write_atomic(cache_path, json.dumps(sorted(valid)[-4096:]).encode("utf-8"))
    return passed


def instrument_and_validate(luau_bin: str | None, source_text: str, *, file_path: str, start_edge_id: int, start_cmp_id: int, check_dir: Path, ast_data: dict[str, Any] | None = None, runner: str = "luau") -> tuple[str, dict[str, Any]]:
    if ast_data is None and source_text.strip():
        ast_data = ouro_ast.extract_one("fuzz", source_text, file_path=file_path, luau_bin=luau_bin, runner=runner)
    inst, meta = instrument_fuzz_source(source_text, file_path=file_path, start_edge_id=start_edge_id, start_cmp_id=start_cmp_id, ast_data=ast_data, luau_bin=luau_bin, runner=runner)
    if (meta["edges"] > 0 or meta["cmps"] > 0) and _check_luau_compiles(luau_bin, inst, check_dir):
        return inst, meta
    if meta["cmps"] > 0:
        inst_e, meta_e = instrument_fuzz_source(source_text, file_path=file_path, start_edge_id=start_edge_id, start_cmp_id=start_cmp_id, include_cmps=False, ast_data=ast_data, luau_bin=luau_bin, runner=runner)
        if _check_luau_compiles(luau_bin, inst_e, check_dir):
            return inst_e, meta_e
    return source_text, {"file": file_path.replace("\\", "/"), "edges": 0, "cmps": 0, "next_edge_id": start_edge_id, "next_cmp_id": start_cmp_id, "strings": meta["strings"], "numbers": meta["numbers"]}


def _collect_target_files(cfg: config_mod.Config) -> list[str]:
    inc = [coverage_mod.norm(str(p)).rstrip("/") for p in (as_list(cfg.table("coverage").get("include")) or as_list(cfg.table("mutate").get("include")) or ["src"])]
    exc = [coverage_mod.norm(str(p)).rstrip("/") for p in as_list(cfg.table("mutate").get("exclude"))]
    found = expand_globs(cfg.root, [f"{p}/**/*.luau" if not has_glob(p) else p for p in inc], files=True)
    return sorted({rel for p in found if not (rel := posix(p, cfg.root)).endswith(("core/mutant.luau", "prop/fuzz.luau", ".spec.luau", ".spec.lua")) and not any(rel == ex or rel.startswith(ex + "/") for ex in exc)})


def build_fuzz_overlay(root: Path, mutated_rels: set[str] | None = None) -> Path:
    work = mutate.build_overlay(root, mutated_rels, work_dir=Path(os.path.abspath(root)) / OVERLAY_REL, include_sert=True)
    rt_dir = work / ".sert"; rt_dir.mkdir(parents=True, exist_ok=True)
    mutate._write_unlinked(rt_dir / "__fuzz_rt.luau", _FUZZ_RT_CODE)
    rt_target = str((rt_dir / "__fuzz_rt").resolve())
    if not (work / ".luaurc").exists():
        mutate._write_unlinked(work / ".luaurc", json.dumps({"aliases": {"__SERT_FUZZ": rt_target}}, indent=2) + "\n")
    for directory, dirs, files in os.walk(work):
        dirs[:] = [n for n in dirs if n not in mutate._SKIP_ANYWHERE]
        if ".luaurc" in files and not (rc := Path(directory) / ".luaurc").is_symlink():
            with suppress(OSError, ValueError):
                if isinstance(data := json.loads(strip_jsonc(rc.read_text(encoding="utf-8-sig"))), dict):
                    aliases = data.get("aliases") if isinstance(data.get("aliases"), dict) else {}
                    if aliases.get("__SERT_FUZZ") != rt_target:
                        aliases["__SERT_FUZZ"] = rt_target; data["aliases"] = aliases
                        mutate._write_unlinked(rc, json.dumps(data, indent=2) + "\n")
    return work


def _parse_dict_number(raw: str) -> int | float | None:
    if not (s := raw.replace("_", "").strip()):
        return None
    sign, body = (-1 if s.startswith("-") else 1), (s[1:] if s[0] in ("+", "-") else s)
    if not body:
        return None
    try:
        if body.lower().startswith("0b"): return sign * int(body[2:], 2)
        if body.lower().startswith("0x"): return sign * (float.fromhex(body) if ("." in body or "p" in body.lower()) else int(body[2:], 16))
        if any(c in body for c in ".eE"): return sign * v if math.isfinite(v := float(body)) else None
        return sign * int(body, 10)
    except ValueError:
        return None


def _load_extra_dict(dict_path: Path) -> tuple[list[str], list[int | float]]:
    if not dict_path.is_file():
        raise SertError(f"fuzz: --dict file not found: {dict_path}")
    text, strs, nums = dict_path.read_text(encoding="utf-8", errors="replace"), [], []
    try:
        raw = json.loads(text)
    except ValueError:
        for line in text.splitlines():
            if not (s := line.strip()) or s.startswith("#"):
                continue
            if (num := _parse_dict_number(s)) is not None: nums.append(num)
            elif 1 <= len(s) <= 64: strs.append(s)
        return strs, nums
    items = (list(raw.get("strings", ())) + list(raw.get("numbers", ()))) if isinstance(raw, dict) else (raw if isinstance(raw, list) else [])
    for it in items:
        if isinstance(it, str) and it: strs.append(it)
        elif isinstance(it, (int, float)) and not isinstance(it, bool): nums.append(it)
    return strs, nums


def _load_corpus(corpus_dir: Path) -> dict[str, list[dict[str, Any]]]:
    out: dict[str, list[dict[str, Any]]] = {}
    if not corpus_dir.is_dir():
        return out
    for entry in sorted(corpus_dir.rglob("*")):
        if not entry.is_file():
            continue
        if entry.suffix == ".json":
            with suppress(OSError, ValueError):
                if isinstance(d := json.loads(entry.read_text(encoding="utf-8")), dict) and (pn := str(d.get("prop") or "").strip()) and (dec := decode_tape_token(tok := str(d.get("token") or "").strip())):
                    out.setdefault(pn, []).append({"seed": dec[0], "size": dec[1], "tape": dec[2], "token": tok})
        elif entry.suffix == ".tok":
            with suppress(OSError):
                for ln in entry.read_text(encoding="utf-8").splitlines():
                    if dec := decode_tape_token(tok := ln.strip()):
                        out.setdefault(entry.parent.name, []).append({"seed": dec[0], "size": dec[1], "tape": dec[2], "token": tok})
    return out


def _save_corpus_seed(corpus_dir: Path, prop_name: str, token: str, *, edges: int, file_rel: str) -> Path:
    slug = f"{re.sub(r'[^A-Za-z0-9._-]+', '_', prop_name).strip('_.')[:40] or 'prop'}_{hashlib.sha256(prop_name.encode('utf-8')).hexdigest()[:8]}"
    sp = corpus_dir / slug / f"{hashlib.sha256(token.encode('utf-8')).hexdigest()[:16]}.json"
    if not sp.exists():
        write_atomic(sp, (json.dumps({"prop": prop_name, "file": file_rel, "token": token, "edges": edges}, sort_keys=True) + "\n").encode("utf-8"))
    return sp


def _resolve_fuzz_specs(cfg: config_mod.Config, args) -> tuple[list[str], list[str], list[str]]:
    explicit = [str(s) for s in (getattr(args, "specs", None) or []) if str(s).strip()]
    all_disc, entries, setups = graph.discover_specs(cfg.root, cfg), run_mod.resolve_entries(cfg), []
    if setup_cfg := cfg.get("test.setup"):
        if not (sp := cfg.root / str(setup_cfg)).is_file():
            raise SertError(f"[test].setup: {setup_cfg} not found")
        setups.append(posix(sp, cfg.root))
    if explicit:
        expanded = []
        for pat in explicit:
            p = cfg.root / pat
            if not has_glob(pat) and p.is_dir(): expanded.append(pat.rstrip("/") + "/**/*.spec.luau")
            elif not has_glob(pat) and not p.is_file(): raise SertError(f"fuzz: spec file not found: {pat}")
            else: expanded.append(pat)
        if not (specs := sorted({posix(p, cfg.root) for p in expand_globs(cfg.root, expanded, files=True)})):
            raise SertError(f"fuzz: no spec files matched {', '.join(explicit)}")
    elif all_disc:
        specs = sorted(all_disc)
    else:
        if not (usable := [e for e in entries if e != ".sert/run.luau" and (cfg.root / e).is_file()]):
            raise SertError("fuzz: no spec files or test entries found")
        return [], usable, setups
    for cr in run_mod.discover_directory_configs(cfg.root, specs):
        if cr not in setups:
            setups.append(cr)
    return specs, [], setups


def _normalize_greps(grep) -> list[str]:
    return [] if not grep else ([grep] if isinstance(grep, str) else [str(g) for g in grep if str(g)])


def _grep_matches_estimate(g: str, rn: str) -> bool:
    if g.lower() in rn.lower():
        return True
    pat = re.sub(
        r"%([^a-zA-Z0-9])|%([a-zA-Z])",
        lambda m: re.escape(m.group(1)) if m.group(1) is not None else ("\\" + m.group(2) if m.group(2) in "dDsSwW" else m.group(2)),
        g,
    )
    try:
        return re.search(pat, rn) is not None
    except re.error:
        return True


def _estimate_prop_count(root: Path, rels: list[str], *, files: list[str], filt: str | None, grep, ast_cache: dict[str, dict] | None = None) -> int:
    greps = _normalize_greps(grep)
    nk = lambda p: re.sub(r"\.spec$", "", re.sub(r"\.luau?$", "", p.strip().lstrip("@=").replace("\\", "/").removeprefix("./"))).lower()
    wanted = [nk(f) for f in files if f.strip()]
    matched = [r for r in rels if not wanted or any((n := nk(r)) == w or n.rsplit("/", 1)[-1] == w or n.endswith("/" + w) for w in wanted)]
    if ast_cache is not None and all(r in ast_cache for r in matched):
        ast_by_rel = ast_cache
    else:
        sources = {r: p.read_text(encoding="utf-8", errors="replace") for r in matched if (p := root / r).is_file()}
        if not sources:
            return 1
        ast_by_rel = ouro_ast.analyze_batch(sources)
    count = 0
    for r in matched:
        for rn in (ast_by_rel.get(r) or {}).get("propCalls") or ():
            if isinstance(rn, str):
                if filt and filt.lower() not in rn.lower(): continue
                if greps and not any(_grep_matches_estimate(g, rn) for g in greps): continue
            count += 1
    return max(1, count)


def _render_fuzz_config(*, seed: int, budget_sec: float, max_runs: int | None, prop_count_hint: int, filt: str | None, grep, files: list[str], dict_strings: list[str], dict_numbers: list[int | float], corpus_by_prop: dict[str, list[dict[str, Any]]], regressions_by_test: dict[str, list[str]], setup_requires: list[tuple[str, str]], spec_requires: list[tuple[str, str]], entry_requires: list[tuple[str, str]]) -> str:
    if not (math.isfinite(budget_sec) and budget_sec > 0):
        raise SertError(f"fuzz: --budget must be a finite number > 0, got {budget_sec!r}")
    greps, nl = _normalize_greps(grep), (lambda n: str(n) if isinstance(n, int) else repr(float(n)))
    rb = lambda nm, reqs: [f"\t{nm} = {{", *[f"\t\t{{ file = {luau_string(r)}, load = function() return require({luau_string(t)}) end }}," for r, t in reqs], "\t},"]
    return "\n".join([
        "--!nonstrict", "-- Auto-generated by `sert fuzz`; do not edit.", "return {",
        f"\tseed = {seed},", f"\tbudget = {budget_sec:.6f},", f"\tmaxRuns = {str(max_runs) if max_runs is not None else 'nil'},",
        f"\tpropCountHint = {max(1, int(prop_count_hint))},", f"\tfilter = {luau_string(filt) if filt else 'nil'},",
        f"\tgrep = {luau_string(greps[0]) if len(greps) == 1 else 'nil'},",
        "\tgreps = { " + ", ".join(luau_string(g) for g in greps) + " },",
        "\tfiles = { " + ", ".join(luau_string(f) for f in files) + " },",
        "\tdictStrings = { " + ", ".join(luau_string(s) for s in dict_strings) + " },",
        "\tdictNumbers = { " + ", ".join(nl(n) for n in dict_numbers) + " },",
        "\tcorpus = {", *[ln for pn, sds in sorted(corpus_by_prop.items()) for ln in [f"\t\t[{luau_string(pn)}] = {{", *[f"\t\t\t{{ seed = {s['seed']}, size = {s['size']}, tape = {{ {', '.join(str(v) for v in s['tape'])} }} }}," for s in sds], "\t\t},"]], "\t},",
        "\tregressions = {", *[f"\t\t[{luau_string(tn)}] = {{ {', '.join(luau_string(t) for t in toks)} }}," for tn, toks in sorted(regressions_by_test.items())], "\t},",
        *rb("setups", setup_requires), *rb("specs", spec_requires), *rb("entries", entry_requires), "}",
    ]) + "\n"


def _render_fuzz_driver(sert_req: str, dt_req: str | None, roblox_globals: bool) -> str:
    dt = [f"local _dt: any = require({luau_string(dt_req)})", 'if type(_dt) == "table" and type(_dt.installGlobals) == "function" then _dt.installGlobals() end'] if (roblox_globals and dt_req) else []
    return "\n".join(["--!nonstrict", *dt, 'local cfg: any = require("./fuzz_config")', f"local sert: any = require({luau_string(sert_req)})", f"require({luau_string(sert_req.rstrip('/') + '/prop/fuzz')}).run(cfg, sert)"]) + "\n"


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("fuzz")
    p.add_argument("specs", nargs="*", help="optional spec files or directories to fuzz")
    p.add_argument("--filter", metavar="SUBSTR", help="only run properties whose name contains SUBSTR or matches Lua pattern")
    p.add_argument("-g", "--grep", action="append", default=[], metavar="PAT", help="only run properties matching Luau pattern PAT (repeatable)")
    p.add_argument("--file", action="append", default=[], metavar="FILE", help="restrict fuzzing to specs matching FILE")
    p.add_argument("--budget", type=float, default=5.0, metavar="SEC", help="total wall-clock fuzzing budget in seconds (default: 5.0)")
    p.add_argument("--runs", type=int, default=None, metavar="N", help="fixed trial count per property instead of time budget")
    p.add_argument("--seed", type=int, default=None, metavar="N", help="PRNG seed for deterministic fuzzing")
    p.add_argument("--dict", metavar="FILE", help="additional dictionary file (JSON or line-separated tokens)")
    p.add_argument("--corpus", metavar="DIR", help=f"corpus directory (default: {CORPUS_DEFAULT_REL.as_posix()})")
    p.add_argument("--no-save-regressions", action="store_true", help="do not save failing replay tokens into test/.sert-regressions.toml")
    add_format_args(p, agent_help="emit concise agent-friendly output")
    p.set_defaults(func=main)


def main(args) -> int:
    fmt, cfg = agent.output_format(args), config_mod.from_args(args)
    fetch.refresh_overrides(cfg); fetch.ensure_fetched(cfg)
    budget_sec = float(args.budget if getattr(args, "budget", None) is not None else 5.0)
    if not (math.isfinite(budget_sec) and budget_sec > 0):
        raise SertError(f"fuzz: --budget must be a finite number > 0, got {budget_sec!r}")
    if (max_runs := getattr(args, "runs", None)) is not None and int(max_runs) < 1:
        raise SertError("fuzz: --runs must be >= 1")
    seed = int(args.seed) if getattr(args, "seed", None) is not None else 0x5EED
    corpus_dir = Path(os.path.abspath((cfg.root / args.corpus) if getattr(args, "corpus", None) else (cfg.root / CORPUS_DEFAULT_REL)))
    save_regs = not bool(getattr(args, "no_save_regressions", False))
    if stage_spec := cfg.get("test.stage"):
        run_mod.stage_project(cfg, str(stage_spec))
    spec_rels, entry_rels, setup_rels = _resolve_fuzz_specs(cfg, args)
    luau_bin = run_mod.luau_command(cfg.root, "luau")
    if os.sep in luau_bin or (os.altsep and os.altsep in luau_bin):
        luau_bin = os.path.abspath(luau_bin)

    target_files, dict_strings, dict_numbers, seen_s, seen_n = _collect_target_files(cfg), [], [], set(), set()
    def add_dict(strs, nums):
        for s in strs:
            if s not in seen_s: seen_s.add(s); dict_strings.append(s)
        for n in nums:
            if (nk := (type(n).__name__, repr(n))) not in seen_n: seen_n.add(nk); dict_numbers.append(n)
    if dict_arg := getattr(args, "dict", None):
        add_dict(*_load_extra_dict(Path(dict_arg) if Path(dict_arg).is_absolute() else (cfg.root / str(dict_arg))))

    srcs = {r: (cfg.root / r).read_text(encoding="utf-8", errors="replace") for r in target_files}
    ast_by_rel = ouro_ast.extract_batch("fuzz", srcs, luau_bin=luau_bin, runner="luau")
    cand_inst, edge_id, cmp_id = {}, 1, 1
    for rel in target_files:
        inst, meta = instrument_fuzz_source(srcs[rel], file_path=rel, start_edge_id=edge_id, start_cmp_id=cmp_id, ast_data=ast_by_rel.get(rel), luau_bin=luau_bin, runner="luau")
        cand_inst[rel] = (inst, meta); edge_id, cmp_id = int(meta["next_edge_id"]), int(meta["next_cmp_id"])
    instrumented_by_rel, total_edges, total_cmps = {}, 0, 0
    with tempfile.TemporaryDirectory(prefix="sert-fuzz-chk-") as tmp_chk:
        chk_dir = Path(tmp_chk)
        valid_set = _batch_compile_check(luau_bin, {r: inst for r, (inst, m) in cand_inst.items() if m["edges"] > 0 or m["cmps"] > 0}, chk_dir)
        for rel in target_files:
            inst, meta = cand_inst[rel]
            fi, fm = (inst, meta) if (rel in valid_set or (meta["edges"] == 0 and meta["cmps"] == 0)) else instrument_and_validate(luau_bin, srcs[rel], file_path=rel, start_edge_id=int(meta["next_edge_id"]) - int(meta["edges"]), start_cmp_id=int(meta["next_cmp_id"]) - int(meta["cmps"]), check_dir=chk_dir, ast_data=ast_by_rel.get(rel), runner="luau")
            total_edges += int(fm["edges"]); total_cmps += int(fm["cmps"]); add_dict(fm["strings"], fm["numbers"]); instrumented_by_rel[rel] = fi

    write_atomic(cfg.root / DICT_REL, (json.dumps({"strings": dict_strings, "numbers": dict_numbers}, indent=2) + "\n").encode("utf-8"))
    skip_rels = set(instrumented_by_rel) | ({f".sert/stage/lexical/{r}" for r in instrumented_by_rel} if stage_spec else set())
    work_root = build_fuzz_overlay(cfg.root, skip_rels)
    try:
        for rel, inst_src in instrumented_by_rel.items():
            mutate._write_unlinked(mutate._guard_inside(work_root, work_root / rel), inst_src)
            if stage_spec:
                mutate._write_unlinked(mutate._guard_inside(work_root, work_root / ".sert/stage/lexical" / rel), mutate.wrap_staged_source(inst_src))
        mutate.retarget_luaurc_aliases(cfg.root, work_root)
        run_mod._sync_sert_luaurc(work_root, include_game=(work_root / ".sert/stage/game").is_dir())
        rg = str(cfg.get("test.globals", "")).lower() == "roblox"
        stage_srcs = {r: (work_root / r).read_text(encoding="utf-8", errors="replace") for r in (*setup_rels, *spec_rels, *entry_rels) if (work_root / r).is_file()}
        stage_ast = ouro_ast.analyze_batch(stage_srcs) if stage_srcs else {}
        mk_reqs = lambda rels: [(r, run_mod.stage_zero_return_luau(work_root, r, ast_data=stage_ast.get(r))) for r in rels]
        file_filters, filt_arg, grep_arg = [str(f) for f in (getattr(args, "file", None) or ())], getattr(args, "filter", None), getattr(args, "grep", None)
        prop_hint = _estimate_prop_count(cfg.root, spec_rels + entry_rels, files=file_filters, filt=filt_arg, grep=grep_arg, ast_cache=stage_ast)
        ddir = work_root / ".sert"; ddir.mkdir(parents=True, exist_ok=True)
        (ddir / "fuzz_config.luau").write_text(_render_fuzz_config(seed=seed, budget_sec=budget_sec, max_runs=int(max_runs) if max_runs is not None else None, prop_count_hint=prop_hint, filt=filt_arg, grep=grep_arg, files=file_filters, dict_strings=dict_strings, dict_numbers=dict_numbers, corpus_by_prop=_load_corpus(corpus_dir), regressions_by_test=load_regressions_toml(cfg.root), setup_requires=mk_reqs(setup_rels), spec_requires=mk_reqs(spec_rels), entry_requires=mk_reqs(entry_rels)), encoding="utf-8")
        (ddir / "fuzz_driver.luau").write_text(_render_fuzz_driver(run_mod._sert_require_target(work_root), run_mod._sert_datatypes_require_target(work_root) if rg else None, rg), encoding="utf-8")
        cmd, pto = run_mod.entry_command("luau", luau_bin, ".sert/fuzz_driver.luau", [], coverage=False, codegen=bool(cfg.get("test.codegen", True))), max(budget_sec + 30.0, 30.0)
        try:
            proc = subprocess.run(cmd, cwd=work_root, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=pto)
        except subprocess.TimeoutExpired as exc:
            raise SertError(f"fuzz: timed out after {pto:g}s") from exc
        failures, saved_tokens, new_corpus, done_stats, errors = [], [], 0, {}, []
        for line in (proc.stdout or "").split("\n"):
            if (sl := line.strip()).startswith("[sert-fuzz] "):
                with suppress(ValueError):
                    if isinstance(ev := json.loads(sl[12:]), dict):
                        k = ev.get("event")
                        if k == "corpus" and (tok := str(ev.get("token") or "")):
                            _save_corpus_seed(corpus_dir, str(ev.get("prop") or "property"), tok, edges=int(ev.get("edges") or 0), file_rel=str(ev.get("file") or "")); new_corpus += 1
                        elif k == "failure":
                            tok, pn, fr = str(ev.get("token") or ""), str(ev.get("name") or "(property)"), str(ev.get("file") or "")
                            failures.append({"name": pn, "file": fr, "line": ev.get("line"), "message": str(ev.get("message") or ""), "counterexample": ev.get("counterexample"), "replay": tok, "seed": ev.get("seed")})
                            if save_regs and tok:
                                save_regression_token(cfg.root, pn, fr, tok)
                                if tok not in saved_tokens: saved_tokens.append(tok)
                        elif k == "error": errors.append(str(ev.get("message") or "fuzz error"))
                        elif k == "done": done_stats = ev
        if proc.returncode != 0 and not done_stats:
            detail = (proc.stderr or proc.stdout or "").strip()
            raise SertError(f"fuzz: Luau fuzz driver failed (exit {proc.returncode})" + (f"\n{detail[-2000:]}" if detail else ""))
    finally:
        shutil.rmtree(work_root, ignore_errors=True)

    iters, passed = int(done_stats.get("iterations", 0) or 0), int(done_stats.get("passed", 0) or 0)
    failed, edges_cov, best_cmp = int(done_stats.get("failed", len(failures) + len(errors)) or 0), int(done_stats.get("edges", 0) or 0), int(done_stats.get("bestCmp", 0) or 0)
    has_fail = failed > 0 or bool(failures) or bool(errors)
    code = FAILED if has_fail else 0
    report = {"iterations": iters, "runs": iters, "passed": passed, "failed": failed, "seed": seed, "edges_covered": edges_cov, "edges_total": total_edges, "comparisons_total": total_cmps, "best_cmp_improvements": best_cmp, "corpus_new": new_corpus, "failures": failures, "regressions": saved_tokens, "errors": errors}
    if fmt == "agent":
        print(agent.format_fuzz_agent(report, root=cfg.root))
    elif fmt == "json":
        print(agent.json_dumps_compact(agent.json_envelope("fuzz", "failed" if has_fail else "ok", summary={"iterations": iters, "passed": passed, "failed": failed, "seed": seed, "edges_covered": edges_cov, "edges_total": total_edges, "corpus_new": new_corpus, "regressions_saved": len(saved_tokens)}, errors=errors, data={"failures": failures, "regressions": saved_tokens, "dict": {"strings": len(dict_strings), "numbers": len(dict_numbers)}}, exit_code=code)))
    else:
        print(f"fuzz: {'FAIL' if has_fail else 'OK'} iterations={iters} passed={passed} failed={failed} edges={edges_cov}/{total_edges} corpus_new={new_corpus} seed={seed}")
        for f in failures:
            print(f"  FAIL {f['name']} ({f.get('file') or 'spec'}): {f['message']}")
            if f.get("counterexample") is not None: print(f"    counterexample: {f['counterexample']}")
            if f.get("replay"): print(f"    replay: {f['replay']}")
        for e in errors:
            print(f"  ERROR {e}", file=sys.stderr)
    return code


cmd_fuzz = main
